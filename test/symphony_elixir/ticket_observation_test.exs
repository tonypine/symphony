defmodule SymphonyElixir.TicketObservationTest do
  use SymphonyElixir.TestSupport

  import ExUnit.CaptureLog

  alias SymphonyElixir.AgentTools.Linear, as: LinearTools
  alias SymphonyElixir.Situation.Recorder
  alias SymphonyElixir.{TicketEvents, TicketObservation, TicketSignals, TicketState, TransitionGuard}

  @linear_at ~U[2026-10-29 09:00:00Z]
  @now ~U[2026-10-29 09:05:00Z]
  @created_at ~U[2026-10-01 08:00:00Z]
  @phase_at ~U[2026-10-29 09:01:00Z]
  # The reconcile's follow-ups run under this supervisor, so a test waits for them (`settle/0`).
  @moves SymphonyElixir.TicketObservationTest.Moves

  # The reconcile's Linear writes and by-id read: each call is sent to the test (`ReconcileProbe`) and
  # answers what the test set for it (`reply/2`), `:raise` raising and a function what it returns once
  # run, as what happens elsewhere while Linear is written.
  defmodule ReconcileTracker do
    def update_issue_state(issue_id, state), do: answer({:update_issue_state, issue_id, state}, :ok)
    def set_machine_label(issue_id, name), do: answer({:set_machine_label, issue_id, name}, :ok)
    def clear_machine_label(issue_id, name), do: answer({:clear_machine_label, issue_id, name}, :ok)
    def fetch_issue_states_by_ids(issue_ids), do: answer({:fetch_issue_states_by_ids, issue_ids}, {:ok, []})
    def create_reply(issue_id, comment_id, body), do: answer({:create_reply, issue_id, comment_id, body}, :ok)
    def update_issue_description(issue_id, description), do: answer({:update_issue_description, issue_id, description}, :ok)
    def update_issue_title(issue_id, title), do: answer({:update_issue_title, issue_id, title}, :ok)

    defp answer(call, default) do
      send(ReconcileProbe, {:tracker, call})

      case :persistent_term.get({__MODULE__, elem(call, 0)}, default) do
        :raise -> raise "Linear is down"
        meanwhile when is_function(meanwhile, 0) -> meanwhile.()
        result -> result
      end
    end
  end

  setup do
    TicketObservation.reset()
    on_exit(&TicketObservation.reset/0)
    start_supervised!({Task.Supervisor, name: @moves})
    %{repo_key: Config.repo_key!()}
  end

  defp linear_issue(attrs \\ %{}) do
    struct!(
      %Issue{
        id: "issue-observed",
        identifier: "ACME-7",
        title: "File it once",
        description: "## Why\n\nThe record learns from the read that files it.",
        team: %{key: "Test", name: "Test"},
        project: %{id: "project-1", name: "Symphony", slug_id: "symphony-1a2b"},
        state: "Todo",
        labels: ["backend"],
        priority: 2,
        assignee_id: "user-1",
        sub_issues: [%{id: "issue-c", identifier: "ACME-8", state: "Todo"}],
        url: "https://linear.app/acme/issue/ACME-7",
        created_at: @created_at,
        updated_at: @linear_at
      },
      attrs
    )
  end

  test "a record the store can't read is an error, and nothing is written", %{repo_key: repo_key} do
    observe = fn -> observe_existing(repo_key, linear_issue(), now: @now) end

    assert {:error, {:no_exists, _table}} = ticket_records_unreadable(observe)
    assert RunStore.get_ticket_state("issue-observed") == nil
  end

  test "a ticket without a record is filed with what Linear says, from the poll by default, with no ledger event", %{repo_key: repo_key} do
    assert {:ok, :updated} = observe_existing(repo_key, linear_issue(), now: @now)

    record = RunStore.get_ticket_state("issue-observed")

    assert %{
             issue_identifier: "ACME-7",
             phase: "Todo",
             phase_owner: :external,
             title: "File it once",
             description: "## Why\n\nThe record learns from the read that files it.",
             team: %{key: "Test", name: "Test"},
             project: %{id: "project-1", name: "Symphony", slug_id: "symphony-1a2b"},
             labels: ["backend"],
             priority: 2,
             assignee: "user-1",
             # The read's list of its sub-issues is not kept: they are the records that name it as parent.
             sub_issues: [],
             parent: nil,
             url: "https://linear.app/acme/issue/ACME-7",
             created_at: @created_at,
             source_updated_at: @linear_at,
             observed_at: @now,
             observed_from: :poll
           } = record

    assert ticket_events(repo_key, "issue-observed") == []
    refute Map.has_key?(record, :blockers)
  end

  test "a ticket filed under Linear's identity holds a linear reference with the issue's id, key and URL, and keeps Linear's identifier", %{repo_key: repo_key} do
    assert {:ok, :updated} = observe_existing(repo_key, linear_issue(), now: @now)

    record = TicketState.normalize(RunStore.get_ticket_state("issue-observed"))
    assert record.issue_identifier == "ACME-7"
    assert record.references == [%{system: "linear", id: "issue-observed", key: "ACME-7", url: "https://linear.app/acme/issue/ACME-7"}]
  end

  test "a read finds the ticket whose linear reference is the issue, whatever the ticket's own id", %{repo_key: repo_key} do
    reference = %{system: "linear", id: "issue-observed", key: "OLD-7", url: nil}
    :ok = RunStore.put_ticket_state(TicketState.new(repo_key, "sym-7", %{issue_identifier: "QA-7", phase: "Backlog", references: [reference]}))

    assert {:ok, :updated} = observe_existing(repo_key, linear_issue(), now: @now)
    assert RunStore.get_ticket_state("issue-observed") == nil

    record = TicketState.normalize(RunStore.get_ticket_state("sym-7"))
    assert %{issue_id: "sym-7", phase: "Backlog", observed_at: @now} = record
    assert record.references == [%{system: "linear", id: "issue-observed", key: "ACME-7", url: "https://linear.app/acme/issue/ACME-7"}]

    assert {:ok, :unchanged} = observe_existing(repo_key, linear_issue(%{title: "Again"}), now: @now)
  end

  # TP-1712 c6: once filed, a ticket changes through Symphony only. A later read of Linear, whatever
  # it says of the ticket's state, labels, priority, assignee, title or project, and from whichever
  # repo's poll, writes nothing, records nothing and announces nothing.
  test "a later read of a filed ticket leaves its record as it is, whatever Linear says", %{repo_key: repo_key} do
    {:ok, :updated} = observe_existing(repo_key, linear_issue(), now: @now)
    :ok = TicketSignals.record_phase(repo_key, "issue-observed", "In Progress")
    stored = RunStore.get_ticket_state("issue-observed")
    :ok = SymphonyElixirWeb.ObservabilityPubSub.subscribe_ticket_records()

    changed =
      linear_issue(%{
        state: "Done",
        labels: ["frontend"],
        priority: 1,
        assignee_id: "user-9",
        title: "Renamed in Linear",
        project: %{id: "project-2", name: "Hub", slug_id: "hub-3c4d"},
        sub_issues: [],
        updated_at: DateTime.add(@linear_at, 60)
      })

    sources = [{repo_key, :poll}, {"observation-moved-repo", :poll}, {repo_key, :by_id}, {repo_key, :watcher}, {repo_key, :webhook}]

    for {repo, source} <- sources do
      assert {:ok, :unchanged} = observe_existing(repo, changed, now: DateTime.add(@now, 60), source: source)
    end

    assert RunStore.get_ticket_state("issue-observed") == stored
    refute_received {:ticket_record, _repo_key, _issue_id, :changed, _fields}
    assert %{updated: 1, unchanged: 5} = counts()
  end

  # TP-1712 c7: a phase Symphony wrote before any read observed the ticket is the record's: the read
  # that files the ticket takes Linear's other fields and keeps that phase.
  test "a record a move of Symphony's wrote before the ticket was filed keeps its phase when the poll files it", %{repo_key: repo_key} do
    :ok = TicketSignals.record_phase(repo_key, "issue-observed", "Backlog")

    assert {:ok, :updated} = observe_existing(repo_key, linear_issue(%{state: "Todo"}), now: @now)
    assert %{phase: "Backlog", phase_owner: :symphony, issue_identifier: "ACME-7", observed_at: @now} = RunStore.get_ticket_state("issue-observed")
  end

  # A ticket a person filed in Linear under a parent: the read that files it names the parent.
  test "a sub-ticket filed in Linear by hand gets its parent at its first read, and its parent's sub-tickets follow its record", %{repo_key: repo_key} do
    {:ok, :updated} = observe_existing(repo_key, linear_issue(%{state: "Waiting on sub-tickets"}), now: @now)
    # Linear listed it on the parent, with the state it had then: that list is not kept.
    assert sub_tickets("ACME-7") == []
    :ok = SymphonyElixirWeb.ObservabilityPubSub.subscribe_ticket_records()

    parent = %{identifier: "ACME-7", title: "File it once", done: 0, total: 0, children: []}
    child = linear_issue(%{id: "issue-c", identifier: "ACME-8", state: "In Progress", sub_issues: [], parent: parent})
    assert {:ok, :updated} = observe_existing(repo_key, child, now: @now)
    assert %{parent: ^parent} = RunStore.get_ticket_state("issue-c")
    assert sub_tickets("ACME-7") == [%{id: "issue-c", identifier: "ACME-8", state: "In Progress"}]
    assert_received {:ticket_record, ^repo_key, "issue-observed", :changed, [:sub_issues]}

    :ok = TicketSignals.record_phase(repo_key, "issue-c", "Done")
    assert sub_tickets("ACME-7") == [%{id: "issue-c", identifier: "ACME-8", state: "Done"}]
    assert_received {:ticket_record, ^repo_key, "issue-observed", :changed, [:sub_issues]}
    assert RunStore.get_ticket_state("issue-observed").sub_issues == []
  end

  defp sub_tickets(identifier), do: TicketState.sub_tickets(RunStore.list_all_ticket_states(), identifier)

  test "a repo Symphony has no settings for still gets the record" do
    assert {:ok, :updated} = observe_existing("observation-other-repo", linear_issue())

    record = RunStore.get_ticket_state("issue-observed")
    assert record.repo_key == "observation-other-repo"
    assert %DateTime{} = record.observed_at
  end

  test "a store refusal is returned and counted" do
    assert {:error, :invalid_repo_key} = observe_existing("  ", linear_issue(), now: @now, terminal_states: [])
    assert TicketObservation.summary().errors == 1
  end

  test "observe_routed files each issue under the repo it routes to and skips the ones no repo takes", %{repo_key: _repo_key} do
    routed = linear_issue(%{team: %{key: "Test", name: "Test"}})
    keyed = linear_issue(%{id: "issue-observed-keyed", identifier: "OTHER-1", repo_key: "observation-routed-repo"})
    unrouted = linear_issue(%{id: "issue-observed-unrouted", team: %{key: "NOPE", name: "Nope"}})

    assert TicketObservation.observe_routed([routed, keyed, unrouted, :junk], now: @now, identity: :linear) ==
             %{updated: 2, unchanged: 0, errors: 0}

    assert RunStore.get_ticket_state("issue-observed").issue_identifier == "ACME-7"
    assert RunStore.get_ticket_state("issue-observed-keyed").issue_identifier == "OTHER-1"
    assert RunStore.get_ticket_state("issue-observed-unrouted") == nil

    # With no repos, only an issue that carries its repo key is observed.
    assert TicketObservation.observe_routed([routed, keyed], now: @now, repos: [], identity: :linear) ==
             %{updated: 0, unchanged: 1, errors: 0}
  end

  test "observe_routed routes nothing while the repos cannot be read" do
    File.write!(Workflow.symphony_file_path(), "repositories: [\n")
    Cache.clear()
    assert {:error, _reason} = Config.repos()

    issue = linear_issue(%{id: "issue-observed-unreadable", team: %{key: "Test", name: "Test"}})
    assert TicketObservation.observe_routed([issue], identity: :linear) == %{updated: 0, unchanged: 0, errors: 0}
  end

  test "without the server, observing still writes and the summary is all zeros", %{repo_key: repo_key} do
    assert :ok = Supervisor.terminate_child(SymphonyElixir.Supervisor, TicketObservation)
    on_exit(fn -> Supervisor.restart_child(SymphonyElixir.Supervisor, TicketObservation) end)

    assert {:ok, :updated} = observe_existing(repo_key, linear_issue(), now: @now, source: :webhook)
    assert {:ok, :unchanged} = observe_existing(repo_key, linear_issue(), now: @now)

    assert TicketObservation.summary() ==
             %{
               updated: 0,
               unchanged: 0,
               unrouted: 0,
               errors: 0,
               reconcile: %{last_run_at: nil, reapplied: 0, unobserved_filled: 0}
             }

    assert %{unchanged: 0} = TicketObservation.reconcile_all(repo_key, [], now: @now, task_supervisor: @moves)
    settle()
    assert TicketObservation.summary().reconcile == %{last_run_at: nil, reapplied: 0, unobserved_filled: 0}

    assert :ok = TicketObservation.reset()
    assert {:ok, _pid} = Supervisor.restart_child(SymphonyElixir.Supervisor, TicketObservation)
  end

  test "a new record is announced with every field it observed, except by the poll and a by-id read, whose cycle dispatches from it",
       %{repo_key: repo_key} do
    :ok = SymphonyElixirWeb.ObservabilityPubSub.subscribe_ticket_records()

    {:ok, :updated} = observe_existing(repo_key, linear_issue(), now: @now)
    {:ok, :updated} = observe_existing(repo_key, linear_issue(%{id: "issue-by-id"}), now: @now, source: :by_id)
    refute_received {:ticket_record, _repo_key, _issue_id, :changed, _fields}

    {:ok, :updated} = observe_existing(repo_key, linear_issue(%{id: "issue-watched"}), now: @now, source: :watcher)
    assert_received {:ticket_record, ^repo_key, "issue-watched", :changed, fields}
    assert :phase in fields and :title in fields
    refute :sub_issues in fields
    refute :blockers in fields
  end

  test "a ticket the poll files, which announces nothing, is a reason to compute the ticket's situation", %{repo_key: repo_key} do
    waiting = linear_issue(%{state: "Waiting on sub-tickets", labels: ["plan"]})
    {:ok, :updated} = observe_existing(repo_key, waiting, now: @now)
    child = linear_issue(%{id: "issue-c", identifier: "ACME-8", sub_issues: [], parent: %{identifier: "ACME-7"}})
    {:ok, :updated} = observe_existing(repo_key, child, now: @now)

    recorder = start_supervised!(Recorder)
    Recorder.snapshot_published(%{running: [], retrying: [], slot_waiting: [], dispatch_skipped: []})
    settle_recorder(recorder)
    assert situation_kinds() == ["waiting_on_sub_tickets"]
  end

  # The notice in its mailbox, then the flush it queued behind it.
  defp settle_recorder(recorder) do
    :sys.get_state(recorder)
    :sys.get_state(recorder)
  end

  defp situation_kinds do
    for %{payload: payload} <- TicketEvents.query("issue-observed", types: ["situation.changed"], limit: :all), do: payload.to
  end

  describe "observe_delivery/2" do
    defp delivery(attrs \\ %{}) do
      issue = linear_issue(Map.merge(%{team: %{key: "Test", name: "Test"}, sub_issues: :unknown}, attrs))
      {:issue, :update, issue, issue.updated_at}
    end

    # The record the regular poll filed.
    defp poll!(repo_key, attrs) do
      {:ok, :updated} = observe_existing(repo_key, linear_issue(attrs), now: @now, terminal_states: [])
      RunStore.get_ticket_state("issue-observed")
    end

    # The operator's routes: a project named by its slug, which a delivery's project never carries,
    # beside a team default the delivery's team alone would match.
    @project_repo "observation-project-repo"
    @default_repo "observation-default-repo"
    @slug_routes [
      %{name: @default_repo, team: "Test", default: true},
      %{name: @project_repo, team: "Test", projects: ["building-the-harness-f469eb38bbc5"]}
    ]
    @project %{id: "project-harness", name: "Building the harness"}
    @project_with_url Map.put(@project, :url, "https://linear.app/acme/project/building-the-harness-f469eb38bbc5")
    @new_ticket_routes [
      %{name: @default_repo, team: "Other", default: true},
      %{name: @project_repo, team: "Test", projects: ["building-the-harness-f469eb38bbc5"]}
    ]

    # A new ticket's routing reads no settings of these test repos, and its by-id read is the test's.
    defp new_ticket_opts do
      if Process.whereis(ReconcileProbe) != self() do
        Process.register(self(), ReconcileProbe)
        on_exit(fn -> :persistent_term.erase({ReconcileTracker, :fetch_issue_states_by_ids}) end)
      end

      scope = %{team: nil, project_slug: nil, labels: [], assignee: nil}
      routing = [tracker: ReconcileTracker, tracker_settings: fn _repo_key -> {:ok, scope} end]
      [now: @now, terminal_states: ["Done"], orchestrator: self(), identity: :linear] ++ routing
    end

    # TP-1712 c4: a delivery about a ticket Symphony holds changes nothing, whatever it carries: no
    # write, no event, no announcement, no poll, no read of Linear.
    test "a delivery about a filed ticket is unchanged and changes nothing, whatever it carries" do
      poll!(@project_repo, %{project: @project})
      :ok = TicketSignals.record_phase(@project_repo, "issue-observed", "In Progress")
      stored = RunStore.get_ticket_state("issue-observed")
      events = RunStore.list_ticket_events("issue-observed", [])
      :ok = SymphonyElixirWeb.ObservabilityPubSub.subscribe_ticket_records()
      later = DateTime.add(@linear_at, 60)

      for attrs <- [%{state: "Done"}, %{labels: ["frontend"]}, %{priority: 1}, %{assignee_id: "user-9"}, %{title: "Renamed", description: "Rewritten"}] do
        edited = delivery(Map.merge(%{project: @project_with_url, updated_at: later}, attrs))
        assert TicketObservation.observe_delivery(edited, [repos: @new_ticket_routes, now: DateTime.add(@now, 60)] ++ new_ticket_opts()) == :unchanged
      end

      assert RunStore.get_ticket_state("issue-observed") == stored
      assert RunStore.list_ticket_events("issue-observed", []) == events
      refute_received {:tracker, _call}
      refute_received {:"$gen_cast", _request}
      refute_received {:ticket_record, _repo_key, _issue_id, :changed, _fields}
      assert %{unchanged: 5} = counts()
    end

    test "a delivery about a ticket held under its own id finds it by its linear reference and changes nothing" do
      reference = %{system: "linear", id: "issue-observed", key: "ACME-7", url: nil}
      :ok = RunStore.put_ticket_state(TicketState.new(@project_repo, "sym-7", %{issue_identifier: "QA-7", observed_at: @now, references: [reference]}))
      stored = RunStore.get_ticket_state("sym-7")

      opts = [repos: @new_ticket_routes] ++ new_ticket_opts()
      assert TicketObservation.observe_delivery(delivery(), opts ++ [identity: :linear]) == :unchanged
      assert RunStore.get_ticket_state("sym-7") == stored
      assert RunStore.get_ticket_state("issue-observed") == nil
      refute_received {:tracker, _call}
    end

    test "a ticket no repo has a record of and no repo's poll scope takes is unrouted and writes nothing" do
      assert TicketObservation.observe_delivery(delivery(), now: @now) == :unrouted
      assert TicketObservation.observe_delivery(delivery(%{team: %{key: "NOPE", name: "Nope"}}), now: @now) == :unrouted
      assert RunStore.get_ticket_state("issue-observed") == nil
    end

    test "a new ticket's delivery two repos' poll scopes take is unrouted, writes nothing and reads nothing" do
      created = delivery(%{project: @project_with_url})
      assert TicketObservation.observe_delivery(created, [repos: @slug_routes] ++ new_ticket_opts()) == :unrouted
      assert RunStore.get_ticket_state("issue-observed") == nil
      refute_received {:tracker, _call}
      refute_received {:"$gen_cast", _request}
    end

    # TP-1712 c5.
    test "a new ticket's create delivery files its record under the one repo whose poll scope takes it, read by id, and asks for a cycle" do
      :ok = SymphonyElixirWeb.ObservabilityPubSub.subscribe_ticket_records()
      read = linear_issue(%{project: Map.put(@project, :slug_id, "f469eb38bbc5"), title: "Read by id", parent: %{identifier: "ACME-1", title: "The epic"}})
      reply(:fetch_issue_states_by_ids, {:ok, [linear_issue(%{id: "issue-other"}), read]})

      created = {:issue, :create, elem(delivery(%{project: @project_with_url}), 2), @linear_at}
      assert TicketObservation.observe_delivery(created, [repos: @new_ticket_routes] ++ new_ticket_opts()) == :updated

      assert_received {:tracker, {:fetch_issue_states_by_ids, ["issue-observed"]}}
      assert_receive {:"$gen_cast", {:request_refresh, @project_repo, :now}}
      assert_received {:ticket_record, @project_repo, "issue-observed", :changed, fields}
      assert :phase in fields and :parent in fields

      record = RunStore.get_ticket_state("issue-observed")
      assert %{repo_key: @project_repo, issue_identifier: "ACME-7", phase: "Todo", title: "Read by id", observed_from: :webhook} = record
      assert record.references == [%{system: "linear", id: "issue-observed", key: "ACME-7", url: "https://linear.app/acme/issue/ACME-7"}]
      assert record.project == %{id: "project-harness", name: "Building the harness", slug_id: "f469eb38bbc5"}
      # The by-id read names the parent a person filed it under, which the delivery does not.
      assert %{identifier: "ACME-1", title: "The epic"} = record.parent
      assert record.sub_issues == []
    end

    test "a ticket a move of Symphony's recorded before any read is filed from its delivery, keeping its phase" do
      :ok = TicketSignals.record_phase(@project_repo, "issue-observed", "Backlog")
      reply(:fetch_issue_states_by_ids, {:ok, [linear_issue(%{project: Map.put(@project, :slug_id, "f469eb38bbc5")})]})

      created = delivery(%{project: @project_with_url})
      assert TicketObservation.observe_delivery(created, [repos: @new_ticket_routes] ++ new_ticket_opts()) == :updated

      assert %{phase: "Backlog", phase_owner: :symphony, issue_identifier: "ACME-7", observed_from: :webhook} =
               RunStore.get_ticket_state("issue-observed")
    end

    test "a new ticket the by-id read doesn't return is unrouted; a failed read is an error, and both write nothing" do
      created = delivery(%{project: @project_with_url})
      assert TicketObservation.observe_delivery(created, [repos: @new_ticket_routes] ++ new_ticket_opts()) == :unrouted

      reply(:fetch_issue_states_by_ids, {:error, :unavailable})

      log =
        capture_log(fn ->
          assert TicketObservation.observe_delivery(created, [repos: @new_ticket_routes] ++ new_ticket_opts()) == :error
        end)

      assert log =~ "Ticket observation failed for issue_id=issue-observed issue_identifier=ACME-7 repo_key=#{@project_repo}: {:by_id_read, :unavailable}"
      assert RunStore.get_ticket_state("issue-observed") == nil
      assert %{unrouted: 1, errors: 1} = counts()
      refute_received {:"$gen_cast", _request}
    end

    test "a store refusal is logged and is an error" do
      log =
        capture_log(fn ->
          repos = [:junk, %{name: @default_repo}]
          observe = fn -> TicketObservation.observe_delivery(delivery(), now: @now, repos: repos, identity: :linear) end
          assert ticket_records_unreadable(observe) == :error
        end)

      assert log =~ "Ticket observation failed for issue_id=issue-observed issue_identifier=ACME-7 repo_key=#{@default_repo}: {:no_exists"
      assert counts().errors == 1
    end

    test "a delivery Symphony doesn't read is not observed" do
      assert TicketObservation.observe_delivery(:ignored) == nil
      assert TicketObservation.observe_delivery({:error, :malformed}) == nil
    end

    test "an observation that crashes or hangs is logged and is an error, never raised" do
      log =
        capture_log(fn ->
          crash = fn _parsed, _opts -> raise "boom" end
          assert TicketObservation.observe_delivery(delivery(), observe_fun: crash) == :error

          hang = fn _parsed, _opts -> Process.sleep(:infinity) end
          assert TicketObservation.observe_delivery(delivery(), observe_fun: hang, timeout_ms: 10) == :error
        end)

      assert log =~ "Linear webhook observation failed for issue_id=issue-observed: {:exit, {%RuntimeError{message: \"boom\"}"
      assert log =~ "Linear webhook observation failed for issue_id=issue-observed: :timeout"
      assert counts().errors == 2
    end
  end

  describe "reconcile_all/3" do
    # Linear's read before any move of Symphony's: older than every phase the tests write.
    @read_at ~U[2026-01-01 00:00:00Z]

    setup do
      Process.register(self(), ReconcileProbe)
      on_exit(fn -> for call <- [:update_issue_state, :set_machine_label, :clear_machine_label, :fetch_issue_states_by_ids, :create_reply], do: :persistent_term.erase({ReconcileTracker, call}) end)
      :ok
    end

    test "a move whose Linear write failed is re-applied on the next reconcile, once, and its mark cleared", %{repo_key: repo_key} do
      issue = linear_issue(%{state: "In Progress", updated_at: @read_at})
      {:ok, :updated} = observe_existing(repo_key, issue, now: @now)
      reply(:update_issue_state, {:error, :unavailable})

      capture_log(fn ->
        ctx = %{target: "Code Review", repo_key: repo_key}
        assert :ok = TransitionGuard.perform("issue-observed", :director_move, ctx, tracker: ReconcileTracker)
      end)

      assert_received {:tracker, {:update_issue_state, "issue-observed", "Code Review"}}
      assert %{phase: "Code Review", pending_projection: [%{type: :phase, error: ":unavailable"}]} = record(repo_key)

      reply(:update_issue_state, :ok)
      assert %{unchanged: 1} = reconcile(repo_key, [issue])
      assert_received {:tracker, {:update_issue_state, "issue-observed", "Code Review"}}
      assert %{phase: "Code Review", pending_projection: []} = record(repo_key)
      assert %{reapplied: 1, last_run_at: @now} = TicketObservation.summary().reconcile

      # The next reconcile finds nothing to project.
      reconcile(repo_key, [issue])
      refute_received {:tracker, {:update_issue_state, _issue_id, _state}}
      assert TicketObservation.summary().reconcile.reapplied == 1
    end

    test "a title Symphony gave whose Linear write failed is written until Linear holds it, and its mark cleared", %{repo_key: repo_key} do
      on_exit(fn -> :persistent_term.erase({ReconcileTracker, :update_issue_title}) end)
      marked!(repo_key, "In Progress", :title)
      :ok = RunStore.update_ticket_state("issue-observed", %{title: "Flaky in CI: a test (M)"})
      polled = linear_issue(%{state: "In Progress", updated_at: @read_at})

      reply(:update_issue_title, {:error, :linear_down})
      capture_log(fn -> reconcile(repo_key, [polled]) end)
      assert_received {:tracker, {:update_issue_title, "issue-observed", "ACME-7 Flaky in CI: a test (M)"}}
      assert [%{type: :title}] = record(repo_key).pending_projection

      reply(:update_issue_title, :ok)
      reconcile(repo_key, [polled])
      assert_received {:tracker, {:update_issue_title, "issue-observed", "ACME-7 Flaky in CI: a test (M)"}}
      assert %{title: "Flaky in CI: a test (M)", pending_projection: []} = record(repo_key)

      # A poll that already shows the title drops the mark with no write.
      :ok = TicketSignals.mark_projection(repo_key, "issue-observed", :title, :linear_down)
      reconcile(repo_key, [%{polled | title: "ACME-7 Flaky in CI: a test (M)"}])
      refute_received {:tracker, {:update_issue_title, _issue_id, _title}}
      assert record(repo_key).pending_projection == []
    end

    test "the summary block and the review brief a run wrote while Linear was down are written once it answers", %{repo_key: repo_key} do
      {:ok, _outcome} = observe_existing(repo_key, linear_issue(%{updated_at: ~U[2026-01-01 00:00:00Z]}), now: @now)
      down = fn _query, _variables, _opts -> {:error, {:linear_api_request, %Req.TransportError{reason: :closed}}} end
      context = %{issue_id: "issue-observed"}

      summary = %{"status" => "PR open", "changelog_entry" => "Opened the PR"}
      assert {:ok, %{"result" => "kept"}} = LinearTools.update_issue_summary(context, summary, linear_client: down)
      assert {:ok, %{"result" => "kept"}} = LinearTools.write_review_brief(context, "Check the new row", linear_client: down)
      assert ["description", "review_brief"] = pending_types(repo_key)

      # Linear is still down for one poll.
      reply(:update_issue_description, {:error, :linear_down})
      on_exit(fn -> :persistent_term.erase({ReconcileTracker, :update_issue_description}) end)
      capture_log(fn -> reconcile(repo_key, [linear_issue()], linear_client: down) end)
      assert_received {:tracker, {:update_issue_description, "issue-observed", _text}}
      assert ["description", "review_brief"] = pending_types(repo_key)

      reply(:update_issue_description, :ok)
      reconcile(repo_key, [linear_issue()], linear_client: brief_client(self()))
      assert_received {:tracker, {:update_issue_description, "issue-observed", written}}
      assert written =~ "**Status:** PR open"
      assert_received {:brief_written, "Check the new row"}
      assert pending_types(repo_key) == []
      assert %{url: "https://linear.app/acme/brief"} = brief = record(repo_key).review_brief
      refute Map.has_key?(brief, :pending_body)
    end

    test "what a run wrote waits while the ticket's Linear issue is not created yet", %{repo_key: repo_key} do
      marked!(repo_key, "In Progress", :description)
      record = TicketState.mark_projection(record(repo_key), :linear_issue, :linear_down, @phase_at)
      mark = Enum.find(record.pending_projection, &(&1.type == :linear_issue))

      # The issue's own create is the next run's: this one lists the marks before it.
      :ok = RunStore.put_ticket_state(%{record | removed_at: nil, pending_projection: Enum.reject(record.pending_projection, &(&1 == mark)) ++ [mark]})
      capture_log(fn -> reconcile(repo_key, []) end)
      assert "description" in pending_types(repo_key)
      refute_received {:tracker, {:update_issue_description, _issue_id, _text}}
    end

    test "the labels the pause projector could not write are written once Linear answers, and no decision reaches the description (TP-1243)", %{repo_key: repo_key} do
      ticket = {:ticket, repo_key, "issue-observed"}
      on_exit(fn -> for call <- [:update_issue_description], do: :persistent_term.erase({ReconcileTracker, call}) end)

      # Answered while Linear was down: the record is right, its projection pending.
      marked!(repo_key, "In Progress", :pause)
      {:ok, _pause} = SymphonyElixir.Pauses.set(ticket, SymphonyElixir.Pauses.ticket_reason(:dependency, "TP-12"))
      entry = SymphonyElixir.Decisions.entry("comment-1", ~D[2026-10-30], "Add the signing secret", "Add the secret?", "Drop signing")
      {:ok, _decisions} = RunStore.record_ticket_decisions(repo_key, "issue-observed", [entry])

      Application.put_env(:symphony_elixir, :pause_projector, true)
      on_exit(fn -> Application.put_env(:symphony_elixir, :pause_projector, false) end)

      reply(:set_machine_label, {:error, :linear_down})
      capture_log(fn -> reconcile(repo_key, [linear_issue(%{state: "In Progress", updated_at: @read_at})]) end)
      assert_received {:tracker, {:set_machine_label, "issue-observed", "Blocked"}}
      assert [%{type: :pause}] = Enum.filter(record(repo_key).pending_projection, &(&1.type == :pause))

      reply(:set_machine_label, :ok)
      reconcile(repo_key, [linear_issue(%{state: "In Progress", updated_at: @read_at})])
      assert_received {:tracker, {:set_machine_label, "issue-observed", "Blocked"}}
      # The decision lives on the record alone: the description is not written for it.
      refute_received {:tracker, {:update_issue_description, _issue_id, _description}}
      assert [%{key: "comment-1", answer: "Drop signing"}] = SymphonyElixir.Decisions.stored(%{id: "issue-observed"})
      assert Enum.filter(record(repo_key).pending_projection, &(&1.type == :pause)) == []

      # Nothing left to project: the next reconcile writes nothing.
      reconcile(repo_key, [linear_issue(%{state: "In Progress", updated_at: @read_at})])
      refute_received {:tracker, {:set_machine_label, _issue_id, _name}}
      refute_received {:tracker, {:update_issue_description, _issue_id, _description}}
    end

    test "a Director's answer Linear refused is replied under its request and recorded on the record once Linear answers (TP-1240)",
         %{repo_key: repo_key} do
      ticket = {:ticket, repo_key, "issue-observed"}

      request = %{
        title: "Add the signing secret",
        question: "Add the secret?",
        why: "Releases fail to sign.",
        if_unanswered: "Every release stays unsigned.",
        recommendation_reason: "Signing is a one-time setup.",
        options: [%{label: "Add it", effect: "Releases sign again.", recommended: true}, %{label: "Drop signing", effect: "Unsigned builds."}]
      }

      marked!(repo_key, "In Progress", :phase)
      {:ok, question} = SymphonyElixir.Questions.ask(ticket, request)
      {:ok, _answered} = SymphonyElixir.Questions.answer(ticket, question.id, "Drop signing")
      :ok = TicketSignals.mark_projection(repo_key, "issue-observed", {:question_answer, question.id, "comment-1"}, :linear_down)

      reply(:create_reply, {:error, :linear_down})
      capture_log(fn -> reconcile(repo_key, [linear_issue(%{state: "In Progress", updated_at: @read_at})]) end)
      assert_received {:tracker, {:create_reply, "issue-observed", "comment-1", _refused}}
      assert [%{type: :question_answer, comment: "comment-1"}] = record(repo_key).pending_projection

      reply(:create_reply, :ok)
      reconcile(repo_key, [linear_issue(%{state: "In Progress", updated_at: @read_at})])
      assert_received {:tracker, {:create_reply, "issue-observed", "comment-1", "Decision from the Director:\n\n1. Add the secret?\n   **Decision:** Drop signing"}}
      refute_received {:tracker, {:update_issue_description, _issue_id, _description}}
      assert [%{answer: "Drop signing"}] = SymphonyElixir.Decisions.stored(%{id: "issue-observed"})
      assert record(repo_key).pending_projection == []

      # A question the Director reopened meanwhile has no answer to project: its mark goes with no write.
      {:ok, _reopened} = SymphonyElixir.Questions.reopen(ticket, question.id)
      :ok = TicketSignals.mark_projection(repo_key, "issue-observed", {:question_answer, question.id, nil}, :linear_down)
      reconcile(repo_key, [linear_issue(%{state: "In Progress", updated_at: @read_at})])
      refute_received {:tracker, {:create_reply, _issue_id, _comment_id, _body}}
      assert record(repo_key).pending_projection == []
    end

    test "a failed write that fails again keeps its mark for the next run", %{repo_key: repo_key} do
      marked!(repo_key, "Code Review", :phase)
      reply(:update_issue_state, {:error, :unavailable})

      log = capture_log(fn -> reconcile(repo_key, []) end)
      assert log =~ "Ticket reconcile: projecting :phase again failed issue_id=issue-observed issue_identifier=ACME-7: :unavailable"
      assert [%{type: :phase}] = record(repo_key).pending_projection

      reply(:update_issue_state, :raise)
      log = capture_log(fn -> reconcile(repo_key, []) end)
      assert log =~ "projecting :phase again failed"
      assert [%{type: :phase}] = record(repo_key).pending_projection
      assert TicketObservation.summary().reconcile.reapplied == 0
    end

    test "a mark written while the reconciler writes Linear stays for the next run", %{repo_key: repo_key} do
      marked!(repo_key, "Code Review", :phase)

      # Symphony moves the ticket on meanwhile, and Linear refuses that move too.
      reply(:update_issue_state, fn ->
        :ok = TicketSignals.record_phase(repo_key, "issue-observed", "Rework")
        :ok = TicketSignals.mark_projection(repo_key, "issue-observed", :phase, :linear_down)
      end)

      reconcile(repo_key, [])
      assert_received {:tracker, {:update_issue_state, "issue-observed", "Code Review"}}
      assert %{phase: "Rework", pending_projection: [%{type: :phase, error: ":linear_down"}]} = record(repo_key)

      reply(:update_issue_state, :ok)
      reconcile(repo_key, [])
      assert_received {:tracker, {:update_issue_state, "issue-observed", "Rework"}}
      assert record(repo_key).pending_projection == []
    end

    test "each write projects the record as it is right before it, not as the run listed it", %{repo_key: repo_key} do
      marked!(repo_key, "Code Review", :phase)
      paused!(repo_key)
      :ok = TicketSignals.mark_projection(repo_key, "issue-observed", :pause, :linear_down)

      # The label is written first (the newest mark); dispatch moves the ticket meanwhile.
      reply(:set_machine_label, fn -> TicketSignals.record_phase(repo_key, "issue-observed", "In Progress") end)
      on_exit(fn -> reply(:set_machine_label, :ok) end)

      reconcile(repo_key, [])
      assert_received {:tracker, {:set_machine_label, "issue-observed", "Blocked"}}
      assert_received {:tracker, {:update_issue_state, "issue-observed", "In Progress"}}
      assert record(repo_key).pending_projection == []
      assert TicketObservation.summary().reconcile.reapplied == 2
    end

    test "a mark another run dropped, or a record deleted, before its write is not projected", %{repo_key: repo_key} do
      for meanwhile <- [&drop_phase_mark/1, fn _repo_key -> RunStore.delete_ticket_state("issue-observed") end] do
        # Each round starts from no record, so the projector has applied nothing yet.
        RunStore.delete_ticket_state("issue-observed")
        marked!(repo_key, "Code Review", :phase)
        paused!(repo_key)
        :ok = TicketSignals.mark_projection(repo_key, "issue-observed", :pause, :linear_down)
        reply(:set_machine_label, fn -> meanwhile.(repo_key) end)

        reconcile(repo_key, [])
        assert_received {:tracker, {:set_machine_label, "issue-observed", "Blocked"}}
        refute_received {:tracker, {:update_issue_state, _issue_id, _state}}
      end

      reply(:set_machine_label, :ok)
    end

    test "a mark Linear already shows, one whose phase is not Symphony's, and a removed ticket's are dropped with no write",
         %{repo_key: repo_key} do
      marked!(repo_key, "Code Review", :phase)
      reconcile(repo_key, [linear_issue(%{state: "Code Review", updated_at: @read_at})])
      assert record(repo_key).pending_projection == []

      external = RunStore.get_ticket_state("issue-observed") |> Map.put(:phase_owner, :external) |> TicketState.mark_projection(:phase, :down, @now)
      :ok = RunStore.put_ticket_state(external)
      reconcile(repo_key, [])
      assert record(repo_key).pending_projection == []

      # A ticket an older build marked removed.
      removed =
        "issue-observed"
        |> RunStore.get_ticket_state()
        |> Map.put(:removed_at, @now)
        |> TicketState.mark_projection(:pause, :down, @now)

      :ok = RunStore.put_ticket_state(removed)
      reconcile(repo_key, [])
      assert record(repo_key).pending_projection == []

      refute_received {:tracker, _call}
      assert TicketObservation.summary().reconcile.reapplied == 0
    end

    test "a hold's label mark a record kept from before the holds were retired is the pause projector's", %{repo_key: repo_key} do
      marked!(repo_key, "Todo", :phase)
      paused!(repo_key)
      old_mark = %{type: :hold_label, hold: :needs_decision, error: "down", at: @now}
      kept = %{record(repo_key) | pending_projection: [old_mark]}
      :ok = RunStore.put_ticket_state(kept)

      reconcile(repo_key, [])
      assert_received {:tracker, {:set_machine_label, "issue-observed", "Blocked"}}
      refute_received {:tracker, {:set_machine_label, _issue_id, "Needs Decision"}}
      assert record(repo_key).pending_projection == []
    end

    # TP-1712 c5 and c6: the poll files a ticket Symphony has not seen, and takes nothing for one it holds.
    test "the poll files a new ticket and leaves the record of one Symphony holds as it is", %{repo_key: repo_key} do
      {:ok, :updated} = observe_existing(repo_key, linear_issue(), now: @now)
      :ok = TicketSignals.record_phase(repo_key, "issue-observed", "In Progress")
      held = RunStore.get_ticket_state("issue-observed")

      moved_in_linear = linear_issue(%{state: "Done", labels: [], priority: 4, assignee_id: "user-9", updated_at: DateTime.add(@linear_at, 60)})
      new_ticket = linear_issue(%{id: "issue-new", identifier: "ACME-9"})

      assert %{updated: 1, unchanged: 1, errors: 0} = reconcile(repo_key, [moved_in_linear, new_ticket])
      assert %{issue_identifier: "ACME-9", phase: "Todo"} = RunStore.get_ticket_state("issue-new")
      assert RunStore.get_ticket_state("issue-observed") == held
      assert %{last_run_at: @now} = TicketObservation.summary().reconcile
    end

    test "each polled issue is observed, and the ones it could not are logged", %{repo_key: repo_key} do
      other = linear_issue(%{id: "issue-observed-2", identifier: "ACME-8"})

      log =
        capture_log(fn ->
          issues = [linear_issue(), other, %Issue{id: nil, identifier: "ACME-9"}, :junk]
          assert reconcile(repo_key, issues) == %{updated: 2, unchanged: 0, errors: 2}
        end)

      assert log =~ "Ticket observation failed for issue_id= issue_identifier=ACME-9 repo_key=#{repo_key}: :invalid_issue"
      assert log =~ "issue_id= issue_identifier= repo_key=#{repo_key}"
      assert RunStore.get_ticket_state("issue-observed-2").issue_identifier == "ACME-8"
      assert counts() == %{updated: 2, unchanged: 0, unrouted: 0, errors: 2}
    end

    test "records no read observed are read by id and filled; removed and polled ones are not read", %{repo_key: repo_key} do
      for {id, attrs} <- [{"never-1", %{}}, {"never-removed", %{removed_at: @now}}, {"never-polled", %{}}],
          do: :ok = RunStore.put_ticket_state(TicketState.new(repo_key, id, attrs))

      filled = linear_issue(%{id: "never-1", identifier: "ACME-11", state: "Done"})
      reply(:fetch_issue_states_by_ids, {:ok, [filled]})

      reconcile(repo_key, [linear_issue(%{id: "never-polled", identifier: "ACME-12"})])
      assert_received {:tracker, {:fetch_issue_states_by_ids, ["never-1"]}}
      assert %{issue_identifier: "ACME-11", phase: "Done", observed_from: :by_id} = RunStore.get_ticket_state("never-1")
      assert TicketObservation.summary().reconcile.unobserved_filled == 1

      # Nothing left unobserved: no read.
      reconcile(repo_key, [])
      refute_received {:tracker, {:fetch_issue_states_by_ids, _ids}}
    end

    test "a record Linear does not return by id is marked not found and read no more, so the next run reads the next ones",
         %{repo_key: repo_key} do
      ids = for n <- 1..51, do: "never-#{String.pad_leading(Integer.to_string(n), 2, "0")}"
      for id <- ids, do: :ok = RunStore.put_ticket_state(TicketState.new(repo_key, id))

      # Archived or deleted in Linear: the by-id read returns none of the first 50.
      reconcile(repo_key, [])
      assert_received {:tracker, {:fetch_issue_states_by_ids, first}}
      assert length(first) == 50

      assert %{not_found_at: @now, observed_at: nil, removed_at: nil} =
               RunStore.get_ticket_state(hd(first))

      filled = linear_issue(%{id: hd(ids -- first), identifier: "ACME-51"})
      reply(:fetch_issue_states_by_ids, {:ok, [filled]})
      reconcile(repo_key, [])
      assert_received {:tracker, {:fetch_issue_states_by_ids, [last]}}
      assert last == hd(ids -- first)
      assert %{issue_identifier: "ACME-51", not_found_at: nil} = RunStore.get_ticket_state(last)

      # Every record observed or found missing: the run makes no read beyond the poll's.
      reconcile(repo_key, [])
      refute_received {:tracker, {:fetch_issue_states_by_ids, _ids}}
      assert TicketObservation.summary().reconcile.unobserved_filled == 1
    end

    test "a not-found mark the store refuses is logged", %{repo_key: repo_key} do
      :ok = RunStore.put_ticket_state(TicketState.new(repo_key, "never-1"))

      # The record is deleted while Linear is read.
      reply(:fetch_issue_states_by_ids, fn ->
        :ok = RunStore.delete_ticket_state("never-1")
        {:ok, []}
      end)

      log = capture_log(fn -> reconcile(repo_key, []) end)
      assert log =~ "Ticket reconcile: marking a record not found failed issue_id=never-1 repo_key=#{repo_key}: :ticket_state_not_found"
    end

    test "a by-id read that fails or crashes is logged and fills nothing", %{repo_key: repo_key} do
      :ok = RunStore.put_ticket_state(TicketState.new(repo_key, "never-1"))

      for result <- [{:error, :unavailable}, :raise] do
        reply(:fetch_issue_states_by_ids, result)
        log = capture_log(fn -> reconcile(repo_key, []) end)
        assert log =~ "Ticket reconcile: reading the unobserved records failed repo_key=#{repo_key}"
      end

      assert TicketObservation.summary().reconcile.unobserved_filled == 0
    end

    test "a follow-up that can't start or can't read the records is logged; the observations still count", %{repo_key: repo_key} do
      # Without `:now` the run is stamped now.
      opts = [tracker: ReconcileTracker, task_supervisor: SymphonyElixir.TicketObservationTest.Missing]
      log = capture_log(fn -> assert %{updated: 1} = reconcile_unsupervised(repo_key, opts) end)
      assert log =~ "Ticket reconcile: the follow-up did not start repo_key=#{repo_key}"

      log = capture_log(fn -> reconcile("", []) end)
      assert log =~ "Ticket reconcile: the records could not be read repo_key="
    end
  end

  # Waits for every reconcile follow-up under way to finish.
  defp settle do
    for pid <- Task.Supervisor.children(@moves) do
      ref = Process.monitor(pid)
      assert_receive {:DOWN, ^ref, :process, ^pid, _reason}, 5_000
    end

    :ok
  end

  defp counts, do: Map.drop(TicketObservation.summary(), [:reconcile])

  # Reconciles with the fake tracker, and waits for the follow-up.
  defp pending_types(repo_key), do: record(repo_key).pending_projection |> Enum.map(&to_string(&1.type)) |> Enum.sort()

  # A Linear that takes the review brief: the edit of a comment it does not hold, then the create.
  defp brief_client(test_pid) do
    fn query, variables, _opts ->
      cond do
        query =~ "SymphonyAgentUpdateComment" ->
          {:ok, %{"errors" => [%{"message" => "Entity not found: Comment"}], "data" => nil}}

        query =~ "SymphonyAgentExistingComment" ->
          {:ok, %{"data" => %{"comments" => %{"nodes" => []}}}}

        query =~ "SymphonyAgentCreateReviewBrief" ->
          send(test_pid, {:brief_written, variables.body})
          {:ok, %{"data" => %{"commentCreate" => %{"success" => true, "comment" => %{"id" => variables.id, "url" => "https://linear.app/acme/brief"}}}}}

        query =~ "SymphonyAgentUpdateIssueDescription" ->
          {:ok, %{"data" => %{"issueUpdate" => %{"success" => true, "issue" => %{"id" => variables.id}}}}}
      end
    end
  end

  defp reconcile(repo_key, issues, more \\ []) do
    opts = [now: @now, tracker: ReconcileTracker, task_supervisor: @moves] ++ more
    counts = TicketObservation.reconcile_all(repo_key, issues, opts ++ [identity: :linear])
    settle()
    counts
  end

  defp reconcile_unsupervised(repo_key, opts) do
    TicketObservation.reconcile_all(repo_key, [linear_issue()], opts ++ [identity: :linear])
  end

  defp record(_repo_key), do: RunStore.get_ticket_state("issue-observed")

  # A record whose phase Symphony wrote, with a failed projection marked.
  defp marked!(repo_key, phase, projection) do
    {:ok, _outcome} = observe_existing(repo_key, linear_issue(%{updated_at: ~U[2026-01-01 00:00:00Z]}), now: @now)
    record = RunStore.get_ticket_state("issue-observed") |> TicketState.put_phase(phase, @phase_at)
    :ok = RunStore.put_ticket_state(TicketState.mark_projection(record, projection, :unavailable, @phase_at))
  end

  # The ticket paused on a blocker, which the pause projector shows as `Blocked`.
  defp paused!(repo_key) do
    {:ok, _pause} = SymphonyElixir.Pauses.set({:ticket, repo_key, "issue-observed"}, SymphonyElixir.Pauses.ticket_reason(:dependency, "TP-12"))
    :ok
  end

  defp drop_phase_mark(repo_key) do
    [mark] = Enum.filter(record(repo_key).pending_projection, &(&1.type == :phase))
    RunStore.clear_ticket_projection(repo_key, "issue-observed", mark)
  end

  defp reply(call, result), do: :persistent_term.put({ReconcileTracker, call}, result)
end
