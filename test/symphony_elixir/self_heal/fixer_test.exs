defmodule SymphonyElixir.SelfHeal.FixerTest do
  # TP-1729: a fix ticket (and a ticket the Conductor files through the same filer) is created in
  # Symphony's record first; its Linear issue is created from the record afterwards.
  use SymphonyElixir.TestSupport

  alias SymphonyElixir.{Linear, RepoTeams, SelfHeal, TicketIssuer, TicketPlan, TicketState}
  alias SymphonyElixir.SelfHeal.Fixer

  # `issues` settings with no team and no project, whatever the test config names.
  @no_issues_scope %{team: nil, project_slug: nil}

  # The run store the fixer reads the fix ticket's record from.
  defmodule Store do
    def get_ticket_state(_issue_id), do: nil
    def list_all_ticket_states, do: Process.get(:records, [])
    def update_ticket_state(_issue_id, _attrs), do: {:error, :ticket_state_not_found}
  end

  # A store that refuses the record's write.
  defmodule RefusingStore do
    def create_ticket(_repo_key, _identity, _build, _opts), do: {:error, :disk_full}
  end

  # The tracker the fixer comments on.
  defmodule CommentTracker do
    def set_machine_label(_issue_id, _label), do: :ok
    def clear_machine_label(_issue_id, _label), do: :ok

    def create_comment(issue_id, body) do
      Process.put(:comment, {issue_id, body})
      Process.get(:comment_result, :ok)
    end

    def update_issue_title(issue_id, title) do
      Process.put(:title, {issue_id, title})
      Process.get(:title_result, :ok)
    end
  end

  # The Linear client the adapter's projects lookup calls.
  defmodule LinearClient do
    def graphql(query, _variables) do
      if query =~ "SymphonyProjectsAndTeams",
        do: Process.get(:projects_result),
        else: flunk("Symphony made a Linear request while filing: #{query}")
    end
  end

  setup do
    previous = Application.get_env(:symphony_elixir, :linear_client_module)
    Application.put_env(:symphony_elixir, :linear_client_module, LinearClient)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:symphony_elixir, :linear_client_module, previous),
        else: Application.delete_env(:symphony_elixir, :linear_client_module)
    end)

    scope = Config.repo_key!()
    {:ok, prefix} = TicketIssuer.prefix(scope)
    %{scope: scope, prefix: prefix}
  end

  # The scope repo, and the issue filter its route polls with (no assignee unless a test gives one).
  # The Linear copy is left to a later reconcile, so nothing reaches Linear.
  defp repo(team, projects, scope_filter \\ {:ok, %{}}) do
    [
      repo: fn _scope -> {:ok, %{team: team, projects: projects}} end,
      scope_filter: fn _repo -> scope_filter end,
      tracker: CommentTracker,
      creation: [linear: :later]
    ]
  end

  defp assignee_filter(ids), do: {:ok, %{"assignee" => %{"id" => %{"in" => ids}}}}

  defp create_attrs(scope) do
    %{scope: scope, component: "qa_environment", title: "Self-heal: repair the qa_environment block", description: "the evidence"}
  end

  defp record(id), do: id |> RunStore.get_ticket_state() |> TicketState.normalize()

  describe "create/2" do
    test "files the fix ticket in Symphony's record, in Todo, at high priority, in the scope repo's team and project",
         %{scope: scope, prefix: prefix} do
      assert {:ok, %{id: id, identifier: identifier, url: nil}} = Fixer.create(create_attrs(scope), repo("TP", ["Fix Project"]))
      assert identifier == "#{prefix}-1"

      record = record(id)

      assert %{
               repo_key: ^scope,
               issue_identifier: ^identifier,
               title: "Self-heal: repair the qa_environment block",
               description: "the evidence",
               phase: "Todo",
               priority: 2,
               assignee: nil,
               parent: nil,
               observed_from: :created
             } = record

      assert %{key: "TP"} = record.team
      assert %{slug_id: "Fix Project"} = record.project
      assert TicketState.linear_behind?(record)
      # No ask is recorded for a fix ticket: Grooming takes its description.
      assert TicketPlan.ask(id) == []
    end

    test "assigns the fix ticket to the user the scope repo's route polls with, so Symphony picks it up", %{scope: scope} do
      opts =
        Keyword.merge(repo("TP", ["Fix Project"]),
          repo: fn _scope -> {:ok, %{team: "TP", projects: ["Fix Project"], assignee: "me"}} end,
          scope_filter: fn repo ->
            send(self(), {:scope_filter, repo})
            assignee_filter(["viewer-id"])
          end
        )

      assert {:ok, %{id: id}} = Fixer.create(Map.put(create_attrs(scope), :issue, %Issue{assignee_id: "someone-else"}), opts)

      assert_received {:scope_filter, %{assignee: "me"}}
      assert record(id).assignee == "viewer-id"
    end

    test "a route with no assignee gives the fix ticket the affected ticket's assignee", %{scope: scope} do
      issue = %Issue{assignee_id: "affected-assignee"}

      assert {:ok, %{id: id}} = Fixer.create(Map.put(create_attrs(scope), :issue, issue), repo("TP", ["Fix Project"]))
      assert record(id).assignee == "affected-assignee"

      assert {:ok, %{id: id}} = Fixer.create(Map.put(create_attrs(scope), :issue, issue), repo("TP", ["Fix Project"], assignee_filter([])))
      assert record(id).assignee == "affected-assignee"
    end

    test "an assignee that cannot be resolved still files the fix ticket, with the affected ticket's assignee", %{scope: scope} do
      opts = repo("TP", ["Fix Project"], {:error, :missing_linear_api_token})

      log =
        capture_log(fn ->
          issue = %Issue{id: "affected-id", identifier: "TP-1", assignee_id: "affected-assignee"}
          assert {:ok, %{id: id}} = Fixer.create(Map.put(create_attrs(scope), :issue, issue), opts)
          send(self(), {:filed, id})
        end)

      assert log =~ "issue_id=affected-id issue_identifier=TP-1 repo=#{scope} reason=:missing_linear_api_token"
      assert_received {:filed, id}
      assert record(id).assignee == "affected-assignee"

      log =
        capture_log(fn ->
          assert {:ok, %{id: id}} = Fixer.create(create_attrs(scope), opts)
          send(self(), {:filed, id})
        end)

      assert log =~ "issue_id= issue_identifier= repo=#{scope}"
      assert_received {:filed, id}
      assert record(id).assignee == nil
    end

    test "the fix ticket's priority follows the affected ticket's when more urgent than High", %{scope: scope} do
      for {priority, expected} <- [{1, 1}, {2, 2}, {nil, 2}, {0, 2}, {3, 2}, {4, 2}] do
        assert {:ok, %{id: id}} = Fixer.create(Map.put(create_attrs(scope), :issue, %Issue{priority: priority}), repo("TP", ["Fix Project"]))
        assert record(id).priority == expected
      end
    end

    test "an explicit priority and a repo with no project are carried through", %{scope: scope} do
      attrs = Map.merge(create_attrs(scope), %{issue: %Issue{project: nil}, repo_key: scope})
      assert {:ok, %{id: id}} = Fixer.create(attrs, repo("TP", []) ++ [priority: 1])

      assert %{priority: 1, project: nil} = record(id)
    end

    test "a repo routed only by project files in the affected ticket's team and project", %{scope: scope} do
      issue = %Issue{id: "affected-id", team: %{key: "TP", name: "Tony"}, project: %{id: "p2", name: "Symphony", slug_id: nil}}

      assert {:ok, %{id: id}} = Fixer.create(Map.merge(create_attrs(scope), %{issue: issue, repo_key: scope}), repo(nil, ["a1abb875ac02"]))

      record = record(id)
      assert %{key: "TP"} = record.team
      assert %{id: "p2", name: "Symphony"} = record.project
    end

    test "an affected ticket whose project names nothing files in the repo's routed project", %{scope: scope} do
      issue = %Issue{id: "affected-id", team: %{key: "TP", name: "Tony"}, project: %{id: nil, name: "", slug_id: nil}}

      assert {:ok, %{id: id}} = Fixer.create(Map.merge(create_attrs(scope), %{issue: issue, repo_key: scope}), repo(nil, ["a1abb875ac02"]))
      assert %{slug_id: "a1abb875ac02"} = record(id).project
    end

    test "a fix for another repo files in that repo's routed project, by its slug id", %{scope: scope} do
      issue = %Issue{id: "affected-id", team: %{key: "TP", name: "Tony"}, project: %{id: "p2", name: "Symphony"}}

      assert {:ok, %{id: id}} = Fixer.create(Map.merge(create_attrs(scope), %{issue: issue, repo_key: "repo-other"}), repo("", ["a1abb875ac02"]))
      assert %{slug_id: "a1abb875ac02"} = record(id).project
    end

    test "a repo routed only by project files in its project's team when the affected ticket carries none", %{scope: scope} do
      project = %{"id" => "p1", "name" => "Fix Project", "slugId" => "a1abb875ac02", "teams" => %{"nodes" => [%{"key" => "TP"}]}}
      Process.put(:projects_result, {:ok, %{"data" => %{"projects" => %{"nodes" => [project]}, "teams" => %{"nodes" => []}}}})

      # Through the Linear adapter's projects lookup, whichever tracker the test config names.
      lookup = fn -> with {:ok, %{projects: projects}} <- Linear.Adapter.projects_and_teams(), do: {:ok, projects} end
      routed_teams = &RepoTeams.routed_teams(&1, tracker: @no_issues_scope, projects: lookup)
      opts = Keyword.put(repo(nil, ["a1abb875ac02"]), :routed_teams, routed_teams)

      assert {:ok, %{id: id}} = Fixer.create(Map.merge(create_attrs(scope), %{issue: %Issue{id: "affected-id"}}), opts)
      assert %{key: "TP"} = record(id).team
      assert %{slug_id: "a1abb875ac02"} = record(id).project
    end

    test "the first routed team counts, as `RepoTeams` resolves it", %{scope: scope} do
      opts = Keyword.put(repo(nil, []), :routed_teams, fn _repo -> ["TP", "OPS"] end)

      assert {:ok, %{id: id}} = Fixer.create(create_attrs(scope), opts)
      assert %{key: "TP"} = record(id).team
    end

    test "reports a repo that cannot own a fix ticket, one that cannot be resolved, and a record that cannot be written",
         %{scope: scope} do
      # No route team, no `issues` team or project, no project and no polled issue to find one in.
      routed_teams = &RepoTeams.routed_teams(&1, tracker: @no_issues_scope)
      opts = Keyword.put(repo(nil, []), :routed_teams, routed_teams)
      assert {:error, {:self_heal_team_unknown, ^scope}} = Fixer.create(create_attrs(scope), opts)

      assert {:error, :repo_not_found} = Fixer.create(create_attrs(scope), repo: fn _scope -> {:error, :repo_not_found} end)

      refusing = Keyword.put(repo("TP", ["Fix Project"]), :creation, linear: :later, store: RefusingStore)
      assert {:error, {:store, message}} = Fixer.create(create_attrs(scope), refusing)
      assert message =~ "The disk is full."
      assert RunStore.list_all_ticket_states() == []
    end
  end

  describe "a fix ticket it files" do
    test "is on Symphony's records at once, under its parent, so its evidence attaches with no read of Linear", %{scope: scope} do
      parent = %Issue{id: "affected-id", identifier: "TP-1", title: "The affected ticket"}
      attrs = Map.merge(create_attrs(scope), %{issue: parent, parent_id: "affected-id", labels: ["Tech Debt"]})
      assert {:ok, %{id: id, identifier: identifier}} = Fixer.create(attrs, repo("TP", ["Fix Project"]))

      assert %{parent: %{identifier: "TP-1", title: "The affected ticket"}, labels: ["tech debt"]} = record(id)

      assert :ok = Fixer.attach(identifier, "the evidence", tracker: CommentTracker)
      assert Process.get(:comment) == {id, "the evidence"}
    end

    test "the next heal finds it on the records and attaches its evidence, with no webhook or poll between", %{scope: scope} do
      :ok = RunStore.put_ticket_state(TicketState.new(scope, "affected-id", %{issue_identifier: "TP-816", phase: "In Progress"}))
      issue = %Issue{id: "affected-id", identifier: "TP-816", repo_key: scope}
      outcome = %{verdict: :blocked, cause: :environment_unreachable, reason: ":environment_unreachable", findings: [], needs_person: false}

      opts =
        repo("TP", ["Fix Project"]) ++
          [outcome: outcome, repo_key: scope, symphony_repo_key: scope, terminal_states: ["Done", "Canceled"]]

      # Another ticket blocked by the same failure finds the fix ticket the first one filed.
      :ok = RunStore.put_ticket_state(TicketState.new(scope, "affected-2", %{issue_identifier: "TP-817", phase: "In Progress"}))
      other = %Issue{id: "affected-2", identifier: "TP-817", repo_key: scope}

      capture_log(fn ->
        assert :filed = SelfHeal.heal(issue, opts)
        assert :filed = SelfHeal.heal(other, opts)
      end)

      affected = ["affected-id", "affected-2"]
      records = RunStore.list_all_ticket_states()
      assert [fix] = for(record <- records, record.issue_id not in affected, do: TicketState.normalize(record))
      assert fix.title == "Self-heal: repair the qa_environment block"
      assert {fix_id, evidence} = Process.get(:comment)
      assert fix_id == fix.issue_id
      assert evidence =~ ":environment_unreachable"
    end

    test "a parent_id that is not the affected ticket's files it with no parent", %{scope: scope} do
      attrs = Map.merge(create_attrs(scope), %{issue: %Issue{id: "affected-id"}, parent_id: "someone-else"})
      assert {:ok, %{id: id}} = Fixer.create(attrs, repo("TP", ["Fix Project"]))
      assert record(id).parent == nil
    end
  end

  describe "a ticket the Conductor files" do
    test "carries its dependencies, its ask and where it came from on the record from the start", %{scope: scope} do
      :ok = RunStore.put_ticket_state(TicketState.new(scope, "parent-id", %{issue_identifier: "TP-1", phase: "In Progress"}))
      parent = %Issue{id: "parent-id", identifier: "TP-1", title: "The parent"}

      attrs =
        Map.merge(create_attrs(scope), %{
          issue: parent,
          parent_id: "parent-id",
          depends_on: [{"sibling-id", :done}],
          after_parent: true,
          ask_opts: [source: "parent", from: "TP-1"],
          filed_from: {%{from: "TP-1", by: "conductor", kind: "follow_up"}, []}
        })

      assert {:ok, %{id: id}} = Fixer.create(attrs, repo("TP", ["Fix Project"]))

      record = record(id)
      assert %{phase: "Todo", parent: %{identifier: "TP-1"}} = record
      assert [%{issue_id: "sibling-id"}, %{issue_id: "parent-id", identifier: "TP-1", kind: :done}] = record.depends_on
      assert [%{text: "the evidence", source: "parent", from: "TP-1"}] = TicketPlan.ask(id)
      assert [{"ticket.filed_from", %{from: "TP-1", kind: "follow_up"}}] = ticket_events(scope, id, "ticket.filed_from")
    end

    test "for another repo goes to that repo's team, not the affected ticket's", %{scope: scope} do
      issue = %Issue{id: "affected-id", team: %{key: "MOT", name: "Cycle"}, project: %{id: "p9", name: "Cycle"}}
      opts = Keyword.put(repo("TP", ["Fix Project"]), :routed_teams, fn _repo -> ["TP"] end)
      attrs = create_attrs(scope) |> Map.merge(%{issue: issue, repo_key: "repo-cycle", team: :scope})

      assert {:ok, %{id: id}} = Fixer.create(attrs, opts)
      assert %{key: "TP"} = record(id).team
      assert %{slug_id: "Fix Project"} = record(id).project

      # Its own repo's ticket stays in the affected ticket's team and project.
      own = %{attrs | repo_key: scope, issue: %Issue{issue | team: %{key: "TP", name: "Tony"}, project: %{id: "p2", name: "Symphony"}}}
      assert {:ok, %{id: id}} = Fixer.create(own, opts)
      assert %{id: "p2"} = record(id).project
    end
  end

  describe "attach/2" do
    test "comments the body on the fix ticket" do
      Process.put(:records, [TicketState.new("repo-symphony", "fix-id", %{issue_identifier: "TP-900"})])

      assert :ok = Fixer.attach("TP-900", "the evidence", tracker: CommentTracker, store: Store)
      assert Process.get(:comment) == {"fix-id", "the evidence"}
    end

    test "reports an unreadable ticket and a failed comment" do
      assert {:error, :ticket_record_not_found} = Fixer.attach("TP-900", "the evidence", tracker: CommentTracker, store: Store)

      Process.put(:records, [TicketState.new("repo-symphony", "fix-id", %{issue_identifier: "TP-900"})])
      Process.put(:comment_result, {:error, :rate_limited})

      assert {:error, :rate_limited} = Fixer.attach("TP-900", "the evidence", tracker: CommentTracker, store: Store)
    end
  end

  describe "retitle/3" do
    test "the record takes the title at once, and its Linear copy after the identifier" do
      :ok = RunStore.put_ticket_state(TicketState.new("repo-symphony", "fix-id", %{issue_identifier: "SY-55", title: "backend-ci failed on main"}))

      assert :ok = Fixer.retitle("SY-55", "Flaky in CI: a test (M)", tracker: CommentTracker)
      assert record("fix-id").title == "Flaky in CI: a test (M)"
      assert Process.get(:title) == {"fix-id", "SY-55 Flaky in CI: a test (M)"}

      # A Linear write that fails leaves the record's title and marks it for the reconcile to write again.
      Process.put(:title_result, {:error, :rate_limited})
      assert capture_log(fn -> assert :ok = Fixer.retitle("SY-55", "Flaky in CI: b", tracker: CommentTracker) end) =~ "the reconcile writes it again"
      assert %{title: "Flaky in CI: b", pending_projection: [%{type: :title, error: ":rate_limited"}]} = record("fix-id")
    end

    test "reports an unreadable ticket and a record the store refuses" do
      assert {:error, :ticket_record_not_found} = Fixer.retitle("TP-900", "Flaky", tracker: CommentTracker, store: Store)
      Process.put(:records, [TicketState.new("repo-symphony", "fix-id", %{issue_identifier: "TP-900"})])
      assert {:error, :ticket_state_not_found} = Fixer.retitle("TP-900", "Flaky", tracker: CommentTracker, store: Store)
      assert Process.get(:title) == nil
    end
  end
end
