defmodule SymphonyElixir.TicketIssuedIdentityTest do
  # TP-1727: a Linear issue Symphony sees for the first time is filed under a Symphony-issued id and
  # the repo's next identifier, with Linear's id, key and URL in its `linear` reference only.
  use SymphonyElixir.TestSupport

  import ExUnit.CaptureLog
  import SymphonyElixir.WorkspaceTestSupport

  alias SymphonyElixir.{DirectorQueue, Orchestrator, PromptBuilder, TicketIssuer, TicketObservation}
  alias SymphonyElixir.{TicketRecord, TicketSignals, TicketState, Tracker}

  @now ~U[2026-12-01 09:00:00Z]
  @url "https://linear.app/acme/issue/ACME-7"

  # The by-id read a webhook delivery of a new ticket makes: the issues the test put in the env.
  defmodule ByIdTracker do
    def fetch_issue_states_by_ids(ids) do
      issues = Application.get_env(:symphony_elixir, :issued_identity_by_id, [])
      {:ok, Enum.filter(issues, &(&1.id in ids))}
    end
  end

  setup do
    :ok = RunStore.clear()
    TicketObservation.reset()

    on_exit(fn ->
      Application.delete_env(:symphony_elixir, :issued_identity_by_id)
      Application.delete_env(:symphony_elixir, :memory_tracker_recipient)
    end)

    repo_key = Config.repo_key!()
    {:ok, prefix} = TicketIssuer.prefix(repo_key)
    %{repo_key: repo_key, prefix: prefix}
  end

  defp linear_issue(attrs \\ %{}) do
    struct!(
      %Issue{
        id: "lin-7",
        identifier: "ACME-7",
        title: "Number me",
        description: "Filed in Linear by a person.",
        team: %{key: "ACME", name: "Acme"},
        state: "Todo",
        labels: [],
        sub_issues: [],
        url: @url,
        created_at: ~U[2026-11-30 08:00:00Z],
        updated_at: ~U[2026-11-30 08:00:00Z]
      },
      attrs
    )
  end

  # The Linear issue `id` with the key `key`.
  defp issue(id, key, attrs \\ %{}), do: linear_issue(Map.merge(%{id: id, identifier: key}, attrs))

  # A read of `issue`, by default under Symphony's numbering.
  defp observe(issue, opts \\ []), do: TicketObservation.observe(Config.repo_key!(), issue, [now: @now] ++ opts)

  # The repo poll's read of `issues`.
  defp poll(issues, opts \\ []) do
    TicketObservation.reconcile_all(Config.repo_key!(), issues, [now: @now, tracker: ByIdTracker] ++ opts)
  end

  defp stored(id), do: id |> RunStore.get_ticket_state() |> TicketState.normalize()
  defp record_for(linear_id), do: linear_id |> TicketRecord.ticket_id_for_linear() |> stored()
  defp issued(repo_key), do: RunStore.list_issued_identifiers(repo_key)
  defp sub(id, key), do: %{id: id, identifier: key, state: "Todo"}
  defp parent_link(key), do: %{identifier: key, title: "Parent"}

  defp put_record!(id, attrs) do
    :ok = RunStore.put_ticket_state(TicketState.new(Config.repo_key!(), id, attrs))
  end

  describe "c1: a new Linear issue gets Symphony's own identity" do
    test "the poll files it under an issued id and the repo's next identifier, with Linear's id, key and URL as its reference",
         %{repo_key: repo_key, prefix: prefix} do
      assert %{updated: 1, errors: 0} = poll([linear_issue()])

      record = record_for("lin-7")
      assert record.issue_identifier == "#{prefix}-1"
      refute record.issue_id == "lin-7"
      assert [%{ticket_id: ticket_id, identifier: identifier}] = issued(repo_key)
      assert {record.issue_id, record.issue_identifier} == {ticket_id, identifier}
      assert record.references == [%{system: "linear", id: "lin-7", key: "ACME-7", url: @url}]
      assert %{phase: "Todo", title: "Number me", observed_from: :poll, url: @url} = record
      assert RunStore.get_ticket_state("lin-7") == nil

      assert {:ok, :updated} = observe(issue("lin-8", "ACME-8"))
      assert record_for("lin-8").issue_identifier == "#{prefix}-2"
    end

    test "the orchestrator's poll dispatches it under its Symphony identifier, with what the polled issue adds",
         %{repo_key: repo_key, prefix: prefix} do
      polled = linear_issue(%{branch_name: "acme-7-number-me"})
      state = %Orchestrator.State{poll_interval_ms: 100}
      fetcher = fn _repo -> {:ok, [polled]} end
      repos = [%{name: repo_key}]

      assert {:ok, %{dispatchable: [issue]}, _state} =
               Orchestrator.poll_candidate_issue_buckets_for_test(state, repos, fetcher, 0, identity: :issued)

      assert %Issue{identifier: identifier, branch_name: "acme-7-number-me"} = issue
      assert identifier == "#{prefix}-1"
      assert issue.id == record_for("lin-7").issue_id
    end

    test "a webhook delivery of a new issue files it the same way, from its by-id read", %{repo_key: repo_key, prefix: prefix} do
      Application.put_env(:symphony_elixir, :issued_identity_by_id, [linear_issue()])
      delivery = {:issue, :create, %{linear_issue() | sub_issues: :unknown}, @now}
      scope = %{team: nil, project_slug: nil, labels: [], assignee: nil}

      opts = [
        repos: [%{name: repo_key, team: "ACME", default: true}],
        tracker: ByIdTracker,
        tracker_settings: fn _repo_key -> {:ok, scope} end,
        orchestrator: self(),
        now: @now
      ]

      assert TicketObservation.observe_delivery(delivery, opts) == :updated

      record = record_for("lin-7")
      assert %{issue_identifier: identifier, observed_from: :webhook} = record
      assert identifier == "#{prefix}-1"
      assert TicketState.linear_id(record) == "lin-7"
      refute record.issue_id == "lin-7"
    end

    test "a repo whose prefix is one of its Linear team keys files nothing, and the next read tries again", %{repo_key: repo_key} do
      path = Workflow.workflow_file_path()
      write_workflow_file!(path, repos: [%{key: repo_key, workflow: path, team: "ACME", prefix: "SY"}])
      refused = fn _repo -> ["SY"] end

      log = capture_log(fn -> assert %{updated: 0, errors: 1} = poll([linear_issue()], team_keys: refused) end)

      assert log =~ "prefix_refused"
      assert RunStore.list_all_ticket_states() == []
      assert issued(repo_key) == []

      assert {:ok, :updated} = observe(linear_issue())
      assert record_for("lin-7").issue_identifier == "SY-1"
    end

    test "a read with no options and a routed read with none number a new issue by default",
         %{repo_key: repo_key, prefix: prefix} do
      assert {:ok, :updated} = TicketObservation.observe(repo_key, linear_issue())
      assert record_for("lin-7").issue_identifier == "#{prefix}-1"

      assert %{updated: 1} = TicketObservation.observe_routed([issue("lin-9", "ACME-9", %{repo_key: repo_key})])
      assert record_for("lin-9").issue_identifier == "#{prefix}-2"
    end

    test "the sub-issues a read lists are not kept on the ticket's record: its sub-tickets are the records that name it" do
      sub_issues = [%{identifier: "ACME-11", state: "Todo"}, %{id: "lin-11", identifier: "ACME-12", state: "Todo"}]
      assert {:ok, :updated} = observe(linear_issue(%{sub_issues: sub_issues}))
      assert record_for("lin-7").sub_issues == []
      assert {:ok, %Issue{sub_issues: []}} = TicketRecord.fetch(record_for("lin-7").issue_id)
    end

    test "a store that refuses the filing files nothing and is an error" do
      {:atomic, :ok} = :mnesia.delete_table(:symphony_run_store_ticket_sequences)

      try do
        assert {:error, {:no_exists, _table}} = observe(linear_issue())
      after
        definition = [attributes: [:repo_key, :last_number], disc_copies: [node()]]
        {:atomic, :ok} = :mnesia.create_table(:symphony_run_store_ticket_sequences, definition)
      end

      assert RunStore.list_all_ticket_states() == []
    end
  end

  describe "c2: the same issue seen again is the same ticket" do
    test "a later poll, a webhook and a by-id read find it through its reference; no second ticket, no second number",
         %{repo_key: repo_key} do
      {:ok, :updated} = observe(linear_issue())
      stored = RunStore.get_ticket_state(TicketRecord.ticket_id_for_linear("lin-7"))

      for source <- [:poll, :webhook, :by_id, :watcher] do
        assert {:ok, :unchanged} = observe(linear_issue(%{title: "Again"}), source: source)
      end

      assert %{unchanged: 1} = poll([linear_issue()])
      assert length(RunStore.list_all_ticket_states()) == 1
      assert length(issued(repo_key)) == 1
      assert RunStore.get_ticket_state(stored.issue_id) == stored
    end

    test "two reads of the same new issue at the same moment file one ticket and issue one number", %{repo_key: repo_key} do
      outcomes =
        1..8
        |> Enum.map(fn _ -> Task.async(fn -> observe(linear_issue()) end) end)
        |> Enum.map(&Task.await(&1, 10_000))

      assert Enum.count(outcomes, &(&1 == {:ok, :updated})) == 1
      assert Enum.all?(outcomes, &(&1 in [{:ok, :updated}, {:ok, :unchanged}]))
      assert length(RunStore.list_all_ticket_states()) == 1
      assert length(issued(repo_key)) == 1
    end

    test "a read whose view of the records is stale finds the ticket at the filing's own find, and files no second one",
         %{repo_key: repo_key} do
      {:ok, :updated} = observe(linear_issue())
      assert {:ok, :unchanged} = observe(linear_issue(), ticket_ids: %{})
      assert length(issued(repo_key)) == 1

      # A record a move wrote before any read, held under its own id with the issue as its reference:
      # the filing finds it and files it under that id, issuing nothing.
      reference = %{system: "linear", id: "lin-8", key: "ACME-8", url: nil}
      put_record!("sym-8", %{issue_identifier: "SY-8", phase: "Backlog", references: [reference]})
      assert {:ok, :updated} = observe(issue("lin-8", "ACME-8"), ticket_ids: %{})
      assert %{issue_id: "sym-8", issue_identifier: "SY-8", phase: "Backlog", observed_at: @now} = stored("sym-8")
      assert length(issued(repo_key)) == 1
    end

    test "the store's filing finds a record held under the issue's own id and issues nothing", %{repo_key: repo_key} do
      :ok = TicketSignals.record_phase(repo_key, "lin-7", "Backlog")
      build = fn _issued -> flunk("nothing is built for a held issue") end

      assert {:ok, {:held, %{issue_id: "lin-7"}}} = RunStore.file_ticket(repo_key, "lin-7", {"sym-new", "SY"}, build)
      assert issued(repo_key) == []
    end

    test "a poll whose records can't be read files nothing and counts each issue as an error" do
      capture_log(fn ->
        assert %{updated: 0, errors: 1} = ticket_records_unreadable(fn -> poll([linear_issue()]) end)
      end)
    end

    test "after the store restarts, the issue still resolves to its ticket", %{repo_key: repo_key} do
      {:ok, :updated} = observe(linear_issue())
      %{issue_id: ticket_id} = record_for("lin-7")
      restart_run_store()

      assert {:ok, :unchanged} = observe(linear_issue(), source: :webhook)
      assert TicketRecord.ticket_id_for_linear("lin-7") == ticket_id
      assert length(issued(repo_key)) == 1
    end
  end

  describe "c3: an existing ticket keeps its id and identifier" do
    test "a record stored under Linear's id before keeps them when the read files it; a filed one is left as it is",
         %{repo_key: repo_key} do
      :ok = TicketSignals.record_phase(repo_key, "lin-7", "Backlog")
      {:ok, :updated} = observe(issue("lin-9", "ACME-9"), identity: :linear)

      assert {:ok, :updated} = observe(linear_issue())
      assert {:ok, :unchanged} = observe(issue("lin-9", "ACME-9"))

      assert %{issue_id: "lin-7", issue_identifier: "ACME-7", phase: "Backlog"} = RunStore.get_ticket_state("lin-7")
      assert %{issue_id: "lin-9", issue_identifier: "ACME-9"} = RunStore.get_ticket_state("lin-9")
      assert issued(repo_key) == []
    end

    test "a record found through its reference keeps its own identifier, whatever Linear's key", %{repo_key: repo_key} do
      reference = %{system: "linear", id: "lin-7", key: "ACME-1", url: nil}
      put_record!("sym-7", %{issue_identifier: "SY-7", phase: "Todo", references: [reference]})

      assert {:ok, :updated} = observe(linear_issue())
      assert %{issue_id: "sym-7", issue_identifier: "SY-7"} = stored("sym-7")
      assert issued(repo_key) == []
    end
  end

  describe "c4: a run of a new-scheme ticket works under its Symphony identifier" do
    test "its branch, its workspace folder and the identifier its prompt gives are the Symphony one" do
      test_root = Path.join(System.tmp_dir!(), "symphony-issued-identity-#{System.unique_integer([:positive])}")

      try do
        primary_repo = Path.join(test_root, "primary")
        create_primary_repo!(primary_repo)

        write_workflow_file!(Workflow.workflow_file_path(),
          workspace_root: Path.join(test_root, "workspaces"),
          workspace_strategy: "worktree",
          workspace_repo: primary_repo,
          workspace_fetch_before_dispatch: false,
          prompt: "Ticket {{ issue.identifier }}"
        )

        {:ok, :updated} = observe(linear_issue())
        assert {:ok, %Issue{identifier: identifier} = issue} = TicketRecord.fetch("ACME-7")
        refute identifier == "ACME-7"

        assert {:ok, workspace} = Workspace.create_for_issue(issue)
        assert Path.basename(workspace) == identifier
        assert String.trim(git!(workspace, ["rev-parse", "--abbrev-ref", "HEAD"])) == "auto/#{identifier}"
        assert git_branch_exists?(primary_repo, "auto/#{identifier}")
        refute git_branch_exists?(primary_repo, "auto/ACME-7")

        assert PromptBuilder.build_prompt(issue) =~ "Ticket #{identifier}"
      after
        File.rm_rf(test_root)
      end
    end

    test "a move of a new-scheme ticket reaches its Linear issue" do
      Application.put_env(:symphony_elixir, :memory_tracker_recipient, self())
      {:ok, :updated} = observe(linear_issue())
      %{issue_id: ticket_id} = record_for("lin-7")

      assert :ok = Tracker.update_issue_state(ticket_id, "In Progress")
      assert_received {:memory_tracker_state_update, "lin-7", "In Progress"}
    end
  end

  describe "c6: links hold between a Linear-given identifier and a Symphony one" do
    test "a new-scheme sub-ticket lists under an old-scheme parent, in place of its Linear entry" do
      {:ok, :updated} = observe(issue("lin-p", "ACME-1", %{sub_issues: [sub("lin-c", "ACME-2")]}), identity: :linear)

      {:ok, :updated} = observe(issue("lin-c", "ACME-2", %{parent: parent_link("ACME-1")}))
      %{issue_id: child_id, issue_identifier: child_identifier} = child = record_for("lin-c")

      assert child.parent.identifier == "ACME-1"
      assert {:ok, %Issue{sub_issues: [%{id: ^child_id, identifier: ^child_identifier}]}} = TicketRecord.fetch("ACME-1")
    end

    test "an old-scheme sub-ticket lists under a new-scheme parent, and names it by its Symphony identifier" do
      {:ok, :updated} = observe(issue("lin-p", "ACME-1", %{sub_issues: [sub("lin-c", "ACME-2")]}))
      %{issue_identifier: parent_identifier} = record_for("lin-p")

      child = issue("lin-c", "ACME-2", %{state: "In Progress", parent: parent_link("ACME-1")})
      {:ok, :updated} = observe(child, identity: :linear)

      assert %{parent: %{identifier: ^parent_identifier}} = stored("lin-c")
      assert {:ok, %Issue{sub_issues: [entry]}} = TicketRecord.fetch(parent_identifier)
      assert %{id: "lin-c", identifier: "ACME-2", state: "In Progress"} = entry
    end

    test "a sub-ticket filed before its new-scheme parent is named under the parent once the parent is filed" do
      {:ok, :updated} = observe(issue("lin-c", "ACME-2", %{parent: parent_link("ACME-1")}))
      %{issue_id: child_id, issue_identifier: child_identifier} = record_for("lin-c")

      {:ok, :updated} = observe(issue("lin-p", "ACME-1", %{sub_issues: [sub("lin-c", "ACME-2")]}))
      %{issue_identifier: parent_identifier} = record_for("lin-p")

      assert record_for("lin-c").parent.identifier == parent_identifier
      assert {:ok, %Issue{sub_issues: [entry]}} = TicketRecord.fetch(parent_identifier)
      assert %{id: ^child_id, identifier: ^child_identifier} = entry
    end

    test "a parent with a Symphony identifier lists the sub-ticket a person filed in Linear under its Linear key" do
      {:ok, :updated} = observe(issue("lin-p", "ACME-1", %{state: "Waiting on sub-tickets"}))
      %{issue_id: parent_id, issue_identifier: parent_identifier} = record_for("lin-p")
      refute parent_identifier == "ACME-1"

      # The read that files the sub-ticket names its parent by Linear's key; its record keeps the
      # parent's own identifier, which is what the parent's sub-tickets are derived by.
      {:ok, :updated} = observe(issue("lin-c", "ACME-2", %{state: "In Progress", parent: parent_link("ACME-1")}))
      %{issue_id: child_id, issue_identifier: child_identifier} = child = record_for("lin-c")
      assert child.parent.identifier == parent_identifier

      listed = [%{id: child_id, identifier: child_identifier, state: "In Progress"}]
      assert {:ok, %Issue{sub_issues: ^listed}} = TicketRecord.fetch(parent_id)
      assert {:ok, %Issue{sub_issues: ^listed}} = TicketRecord.fetch("ACME-1")
      assert TicketState.sub_tickets(RunStore.list_all_ticket_states(), parent_identifier) == listed

      # Its move is seen by the next read of the parent.
      :ok = SymphonyElixir.TicketSignals.record_phase(Config.repo_key!(), child_id, "Done")
      assert {:ok, %Issue{sub_issues: [%{state: "Done"}]}} = TicketRecord.fetch(parent_identifier)
    end

    test "the one-time repair finds a listed sub-ticket by its Linear id and key when its own id and identifier are Symphony's" do
      {:ok, :updated} = observe(issue("lin-c", "ACME-2", %{state: "Done"}))
      {:ok, :updated} = observe(issue("lin-k", "ACME-3", %{state: "Todo"}))
      %{issue_id: child_id, issue_identifier: child_identifier} = record_for("lin-c")
      %{issue_id: keyed_id} = record_for("lin-k")
      refute child_id == "lin-c"

      # What an older build stored on the parent's record: Linear's ids and keys, one by key alone.
      stale = [%{id: "lin-c", identifier: "ACME-2", state: "Todo"}, %{id: nil, identifier: "ACME-3", state: "Todo"}]
      put_record!("epic", %{issue_identifier: "TP-1", title: "The epic", phase: "Waiting on sub-tickets", sub_issues: stale})

      assert SymphonyElixir.TicketSignals.backfill_listed_parents(terminal_states: ["Done"]) == 2
      assert %{parent: %{identifier: "TP-1", title: "The epic"}} = stored(child_id)
      assert %{parent: %{identifier: "TP-1"}} = stored(keyed_id)
      # No record was made under the Linear id.
      assert RunStore.get_ticket_state("lin-c") == nil

      assert {:ok, %Issue{sub_issues: sub_issues}} = TicketRecord.fetch("TP-1")
      assert length(sub_issues) == length(stale)
      assert %{id: child_id, identifier: child_identifier, state: "Done"} in sub_issues
    end

    test "dependencies and queue places work in both directions" do
      {:ok, :updated} = observe(issue("lin-old", "ACME-3"), identity: :linear)
      {:ok, :updated} = observe(linear_issue())
      %{issue_id: new_id, issue_identifier: new_identifier} = record_for("lin-7")

      assert :ok = RunStore.add_dependency(new_id, "lin-old", :done)
      assert [%{issue_id: "lin-old", identifier: "ACME-3"}] = stored(new_id).depends_on
      assert :ok = RunStore.remove_dependency(new_id, "lin-old")
      assert :ok = RunStore.add_dependency("lin-old", new_id, :done)
      assert [%{issue_id: ^new_id, identifier: ^new_identifier}] = stored("lin-old").depends_on

      move = fn identifier, target -> DirectorQueue.move(identifier, target, orchestrator: :no_orchestrator) end
      assert {:ok, %{order: [^new_identifier, "ACME-3"]}} = move.(new_identifier, {:before, "ACME-3"})
      # The old-scheme ticket depends on the new-scheme one, so the queue keeps it below.
      assert {:error, {:conflict, _reason}} = move.("ACME-3", {:before, new_identifier})

      assert :ok = RunStore.remove_dependency("lin-old", new_id)
      assert {:ok, %{order: ["ACME-3", ^new_identifier]}} = move.("ACME-3", {:before, new_identifier})
      # The control API resolves a Linear key to the ticket's own identifier before the move.
      assert {:ok, %{order: [^new_identifier, "ACME-3"]}} = move.(TicketRecord.canonical_identifier("ACME-7"), :top)
    end
  end

  defp restart_run_store do
    case Supervisor.terminate_child(SymphonyElixir.Supervisor, RunStore) do
      :ok ->
        {:ok, _pid} = Supervisor.restart_child(SymphonyElixir.Supervisor, RunStore)
        :ok

      {:error, :not_found} ->
        if pid = Process.whereis(RunStore), do: GenServer.stop(pid)
        {:ok, _pid} = GenServer.start(RunStore, [], name: RunStore)
        :ok
    end
  end
end
