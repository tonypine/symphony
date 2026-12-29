defmodule SymphonyElixir.OrchestratorDispatchSkippedTest do
  use SymphonyElixir.TestSupport

  alias SymphonyElixir.{
    CiWait,
    Infrastructure,
    Messages,
    Pauses,
    Questions,
    RunStore,
    SelfHeal,
    Situation,
    TicketEvents,
    TicketPlan,
    TicketSignals,
    TicketState
  }

  alias SymphonyElixir.Conductor.{Message, Tree}
  alias SymphonyElixir.Config.{Cache, Schema}
  alias SymphonyElixir.PrWatch.{Competitors, Repo, Sweep}
  alias SymphonyElixir.RemoteRuns.HostRun

  @waiting "Waiting on sub-tickets"
  @active_states ["Todo", "In Progress", "Merging", "Rework", @waiting]

  setup do
    test_root = Path.join(System.tmp_dir!(), "symphony-dispatch-skipped-#{System.unique_integer([:positive])}")
    fake_claude = Path.join(test_root, "fake-claude")
    File.mkdir_p!(test_root)

    File.write!(fake_claude, """
    #!/bin/sh
    cat > /dev/null
    printf '%s\\n' '{"type":"system","subtype":"init","session_id":"sess-skipped","cwd":"/tmp","tools":[],"mcp_servers":[{"name":"symphony","status":"connected"}],"model":"claude-opus-5-5","permissionMode":"default","apiKeySource":"env"}'
    printf '%s\\n' '{"type":"result","subtype":"success","duration_ms":5,"duration_api_ms":4,"is_error":false,"num_turns":1,"result":"Done.","session_id":"sess-skipped","total_cost_usd":0.0,"usage":{"input_tokens":1,"output_tokens":1,"cache_creation_input_tokens":0,"cache_read_input_tokens":0}}'
    exit 0
    """)

    File.chmod!(fake_claude, 0o755)

    on_exit(fn ->
      Application.delete_env(:symphony_elixir, :memory_tracker_issues)
      File.rm_rf(test_root)
    end)

    ctx = %{test_root: test_root, fake_claude: fake_claude}
    write_skipped_workflow!(ctx)
    ctx
  end

  test "with free slots and queued epics that cannot run, a standalone Todo ticket dispatches on the next poll", ctx do
    # The epics TP-912 reported: max_total 5, with no slot reserved for epics.
    write_skipped_workflow!(ctx, max_concurrent_agents: 5)
    parts = for n <- 1..6, do: issue("p#{n}", "MT-#{n}1", "Todo")
    epics = for {part, n} <- Enum.with_index(parts, 1), do: epic("e#{n}", "MT-#{n}0", [part])
    fix = issue("fix", "MT-99", "In Progress")
    yielded = epic("ey", "MT-90", [%{id: "y1", identifier: "MT-91", state: "Plan Review"}])
    standalone = issue("standalone", "MT-888", "Todo", priority: 3)
    candidates = epics ++ [yielded, fix, standalone | parts]
    tracked([standalone])
    on_exit(fn -> RunStore.clear() end)
    # Each part depends on the fix ticket, stored by Symphony: the dependency gate holds it.
    for ticket <- [fix | parts], do: record!(ticket)
    for part <- parts, do: :ok = RunStore.add_dependency(part.id, fix.id, :done)

    state = %{orchestrator_state() | max_concurrent_agents: nil}
    state = Orchestrator.dispatch_chosen_issues_for_test(candidates, run(state, fix))

    assert Map.has_key?(state.running, "standalone")
    # Every candidate passed over says why; the one dispatched does not appear.
    skipped = Map.new(snapshot_of(state).dispatch_skipped, &{&1.identifier, &1.reason})
    refute Map.has_key?(skipped, "MT-888")
    assert skipped["MT-11"] == "waiting for MT-99 to be done"
    assert skipped["MT-10"] == "waiting on its sub-tickets"
    assert skipped["MT-99"] == "already running"
  end

  test "a ticket outside tickets.priorities is listed with the filter that holds it, and logged once", ctx do
    write_skipped_workflow!(ctx, tickets: %{priorities: ["urgent", "high"]})
    medium = issue("medium", "MT-MED", "Todo", priority: 3, repo_key: "web")
    unset = issue("unset", "MT-UNSET", "Todo", priority: nil)

    {state, log} = dispatch_with_log([medium, unset], orchestrator_state())

    assert state.running == %{}
    assert state.slot_waiting == %{}
    assert %{rule: :priority} = state.dispatch_skipped["medium"]

    assert [
             %{issue_id: "medium", identifier: "MT-MED", state: "Todo", repo_key: "web", reason: "priority medium is not in tickets.priorities (urgent, high)", since: since},
             %{identifier: "MT-UNSET", reason: "priority none is not in tickets.priorities (urgent, high)"}
           ] = snapshot_of(state).dispatch_skipped

    assert log =~ "Skipping dispatch: issue_id=medium issue_identifier=MT-MED state=\"Todo\"; priority medium is not in tickets.priorities (urgent, high)"

    # The next poll keeps the entry's `since` and logs nothing new while the reason stays.
    {state, log} = dispatch_with_log([medium], state)
    assert %{since: ^since} = state.dispatch_skipped["medium"]
    refute log =~ "Skipping dispatch"
    refute Map.has_key?(state.dispatch_skipped, "unset")

    # A changed reason is logged again, with a new `since`.
    {state, log} = dispatch_with_log([medium], %{state | budget_exhausted: MapSet.new(["medium"])})
    assert %{reason: "its token budget is spent (agent.max_tokens_per_issue)"} = state.dispatch_skipped["medium"]
    assert log =~ "issue_identifier=MT-MED state=\"Todo\"; its token budget is spent"
  end

  test "a ticket whose run spent its budget before its question was asked gets it on the pass and shows its pause (TP-1418)", ctx do
    write_skipped_workflow!(ctx, max_tokens_per_issue: 100_000_000)
    on_exit(fn -> RunStore.clear() end)
    spent = issue("spent", "MT-SPENT", "In Progress")

    {state, _log} = dispatch_with_log([spent], %{orchestrator_state() | budget_exhausted: MapSet.new(["spent"])})

    assert state.running == %{}
    refute MapSet.member?(state.budget_exhausted, "spent")
    assert %{reason: "Its token budget is spent (100M)"} = state.dispatch_skipped["spent"]

    assert %{title: "MT-SPENT spent its token budget", why: why, options: options} = Questions.held({:ticket, "default", "spent"})
    assert why =~ "The last run reached the limit of 100M tokens a ticket's run may spend."
    assert Enum.map(options, & &1.label) == ["Give it another budget", "Start it over from main", "Keep it paused"]

    # The next pass asks nothing twice: the open question is the one held.
    {_state, _log} = dispatch_with_log([spent], state)
    assert length(Questions.open({:ticket, "default", "spent"})) == 1
  end

  test "a spent ticket whose question can't be asked stays held by its budget and is asked again on the next pass (TP-1418)", ctx do
    write_skipped_workflow!(ctx, max_tokens_per_issue: 100_000_000)
    on_exit(fn -> RunStore.clear() end)
    # A title naming a branch is refused by the plain-words check, as a store that refuses would.
    spent = issue("spent-refused", "auto/MT-1", "In Progress")

    {state, log} = dispatch_with_log([spent], %{orchestrator_state() | budget_exhausted: MapSet.new(["spent-refused"])})

    assert MapSet.member?(state.budget_exhausted, "spent-refused")
    assert %{reason: "its token budget is spent (agent.max_tokens_per_issue)"} = state.dispatch_skipped["spent-refused"]
    assert log =~ "Failed to ask what now for issue_id=spent-refused"
    assert Questions.open({:ticket, "default", "spent-refused"}) == []
  end

  test "each closed gate names itself" do
    state =
      orchestrator_state()
      |> run(issue("running", "MT-RUN", "In Progress"))
      |> Map.merge(%{
        claimed: MapSet.new(["running", "claimed"]),
        budget_exhausted: MapSet.new(["spent"]),
        merging_ci_waits: %{"landing" => %{commit_sha: "abc1234"}}
      })

    _question = ask!("skipped-decision", "Which reading is right?")
    # Waiting for the running app to include a blocker's fix, as the update hold wrote it on the pause.
    update_reason = %{kind: :build, waits_on: %{pull_request: 5}, text: "Waiting for a Symphony update that includes MT-5's fix"}
    {:ok, _pause} = Pauses.set({:ticket, "default", "update"}, update_reason, set_by: %{kind: :rule, name: "App update hold"})
    on_exit(fn -> Pauses.clear({:ticket, "default", "update"}) end)
    # The poll paused the blocked ticket on its named blocker.
    {:ok, _pause} = Pauses.set({:ticket, "default", "blocked"}, Pauses.ticket_reason(:dependency, "MT-7"))
    on_exit(fn -> Pauses.clear({:ticket, "default", "blocked"}) end)

    candidates = [
      issue("unassigned", "MT-UNASSIGNED", "Todo", assigned_to_worker: false),
      issue("done", "MT-DONE", "Done"),
      issue("backlog", "MT-BACKLOG", "Backlog"),
      issue("untitled", "MT-UNTITLED", "Todo", title: nil),
      issue("blocked", "MT-BLOCKED", "Todo"),
      issue("skipped-decision", "MT-DECISION", "In Progress"),
      issue("update", "MT-UPDATE", "Todo"),
      issue("landing", "MT-LANDING", "Merging"),
      issue("running", "MT-RUN", "In Progress"),
      issue("claimed", "MT-CLAIMED", "Todo"),
      issue("spent", "MT-SPENT", "Todo")
    ]

    state = Orchestrator.dispatch_chosen_issues_for_test(candidates, state)

    assert Map.new(state.dispatch_skipped, fn {issue_id, entry} -> {issue_id, entry.reason} end) == %{
             "unassigned" => "not assigned to this Symphony's worker",
             "done" => "Done is a terminal state",
             "backlog" => "Backlog is not an active state",
             "untitled" => "Linear returned it without an id, identifier or title",
             "blocked" => "Waiting for MT-7 to finish",
             "skipped-decision" => "Waiting for your answer: Which reading is right?",
             "update" => "Waiting for a Symphony update that includes MT-5's fix",
             "landing" => "held in Merging until CI settles on abc1234",
             "running" => "already running",
             "claimed" => "claimed by a retry or a Linear update in flight",
             "spent" => "its token budget is spent (agent.max_tokens_per_issue)"
           }

    # Every other gate names what closed, which a ticket read words it from (`SymphonyElixir.Situation`).
    assert Map.new(Enum.reject(state.dispatch_skipped, fn {_issue_id, entry} -> entry.rule end), fn {issue_id, entry} -> {issue_id, entry.gate} end) == %{
             "done" => :not_candidate,
             "backlog" => :not_candidate,
             "untitled" => :not_candidate,
             "blocked" => :paused,
             "skipped-decision" => :paused,
             "update" => :update_hold,
             "landing" => :merging_ci,
             "running" => :running,
             "claimed" => :claimed
           }

    # Only a rule's gate names its rule: a ticket read says those as paused (`SymphonyElixir.Situation`).
    assert Map.new(Enum.filter(state.dispatch_skipped, fn {_issue_id, entry} -> entry.rule end), fn {issue_id, entry} -> {issue_id, entry.rule} end) == %{
             "unassigned" => :not_assigned,
             "spent" => :token_budget
           }

    # The entry carries the ticket's connections (`SymphonyElixir.Connected`): a pause reason is not a
    # dependency, and Linear's blocker links are not read.
    assert %{blocked_by: [], parent: nil} = state.dispatch_skipped["blocked"].connected
  end

  # `/api/v1/state`'s `dispatch_skipped` and `slot_waiting` and the ticket read's situation are read
  # from one snapshot, so they never disagree: a ticket the pass skipped never waits for a slot, and
  # one it left waiting for a slot does.
  test "the skip list and the situation agree for every ticket of one pass", ctx do
    on_exit(fn -> RunStore.clear() end)
    write_skipped_workflow!(ctx, max_concurrent_agents: 1)

    {:ok, _pause} = Pauses.set({:ticket, "default", "blocked"}, Pauses.ticket_reason(:dependency, "MT-7"))
    _question = ask!("asked", "Which reading is right?")
    subs = [%{id: "s1", identifier: "MT-71", state: "Todo"}]

    candidates = [
      issue("running", "MT-RUN", "In Progress"),
      issue("claimed", "MT-CLAIMED", "Todo"),
      issue("blocked", "MT-BLOCKED", "Todo"),
      issue("asked", "MT-ASKED", "In Progress"),
      issue("landing", "MT-LANDING", "Merging"),
      issue("backlog", "MT-BACKLOG", "Backlog"),
      issue("spent", "MT-SPENT", "Todo"),
      epic("epic", "MT-70", subs),
      issue("free-1", "MT-FREE1", "Todo"),
      issue("free-2", "MT-FREE2", "Todo", priority: 4)
    ]

    state =
      orchestrator_state()
      |> Map.put(:max_concurrent_agents, 1)
      |> run(hd(candidates))
      |> Map.merge(%{
        claimed: MapSet.new(["running", "claimed"]),
        budget_exhausted: MapSet.new(["spent"]),
        merging_ci_waits: %{
          "landing" => %{
            identifier: "MT-LANDING",
            title: "Land",
            repo_key: "default",
            pull_request_url: nil,
            commit_sha: "abc1234",
            since: DateTime.utc_now()
          }
        }
      })

    state = Orchestrator.dispatch_chosen_issues_for_test(candidates, state)
    snapshot = snapshot_of(state)
    live = Situation.live_facts(snapshot)
    skipped = Map.new(snapshot.dispatch_skipped, &{&1.issue_id, &1})
    waiting = Map.new(snapshot.slot_waiting, &{&1.issue_id, &1})

    assert Map.keys(waiting) |> Enum.sort() == ["free-1", "free-2", "landing"]

    for %Issue{id: issue_id, state: phase} = issue <- candidates do
      fields = %{
        repo_key: "default",
        issue_id: issue_id,
        issue_identifier: issue.identifier,
        phase: phase
      }

      # A paused ticket's record holds its pause already.
      :ok =
        if RunStore.get_ticket_state(issue_id),
          do: RunStore.update_ticket_state(issue_id, fields),
          else: RunStore.put_ticket_state(fields)

      situation = Situation.read(issue_id |> RunStore.get_ticket_state() |> TicketState.normalize(), live)
      said = inspect({issue.identifier, skipped[issue_id], waiting[issue_id], situation})

      cond do
        Map.has_key?(skipped, issue_id) -> refute situation.kind == "waiting_for_slot", said
        waiting[issue_id][:ci_wait] -> assert situation.kind == "waiting_for_ci", said
        Map.has_key?(waiting, issue_id) -> assert situation.kind == "waiting_for_slot", said
        true -> assert situation.kind == "working", said
      end
    end

    assert Situation.read(TicketState.normalize(RunStore.get_ticket_state("epic")), live).kind == "waiting_on_sub_tickets"
  end

  describe "a ticket read of what dispatch skipped" do
    # `tickets` are the other tickets' records, which say which are its sub-tickets.
    defp situation(state, issue_id, phase, attrs \\ %{}, tickets \\ []) do
      record = TicketState.normalize(Map.merge(%{repo_key: "default", issue_id: issue_id, issue_identifier: issue_id, phase: phase}, attrs))
      Situation.compute(record, [], Situation.live_facts(snapshot_of(state)), tickets)
    end

    test "a running ticket's own skip leaves it working" do
      running = issue("running", "MT-RUN", "In Progress")
      state = Orchestrator.dispatch_chosen_issues_for_test([running], run(orchestrator_state(), running))

      assert %{reason: "already running", rule: nil} = state.dispatch_skipped["running"]
      assert situation(state, "running", "In Progress").kind == "working"
    end

    test "a claimed ticket is starting, neither paused nor waiting for a slot" do
      state = Orchestrator.dispatch_chosen_issues_for_test([issue("claimed", "MT-CLAIMED", "Todo")], %{orchestrator_state() | claimed: MapSet.new(["claimed"])})

      assert %{gate: :claimed, rule: nil} = state.dispatch_skipped["claimed"]
      assert %{kind: "working", word: "Starting", cause: "The implementation run is starting."} = situation(state, "claimed", "Todo")
    end

    test "a ticket whose run lives on a host, or whose run's end waits on GitHub, is not dispatched again" do
      on_host = issue("on-host", "MT-HOST", "In Progress")
      :ok = SymphonyElixir.RunStore.put_run_spec("run-on-host", %{run_id: "run-on-host", host_id: "hst_1", ticket: %{repo_key: "default", issue_id: "on-host"}})
      on_exit(fn -> SymphonyElixir.RunStore.delete_run_spec("run-on-host") end)

      awaiting = issue("awaiting", "MT-AWAIT", "In Progress")
      record!(awaiting)

      for {type, payload} <- [{"run.finished", %{outcome: "passed"}}, {"run.awaiting", %{reason: "CI runs on the run's head", head: "sha-1", handed_off: true}}] do
        {:ok, _event} = SymphonyElixir.TicketEvents.record("default", "awaiting", type, Map.put(payload, :run_id, "run-awaiting"), run_id: "run-awaiting")
      end

      state = Orchestrator.dispatch_chosen_issues_for_test([on_host, awaiting], orchestrator_state())

      assert %{gate: :host_run, reason: "its run works on host hst_1"} = state.dispatch_skipped["on-host"]
      assert %{gate: :host_run_awaiting, reason: "its run's end waits on GitHub: CI runs on the run's head"} = state.dispatch_skipped["awaiting"]
      assert %{kind: "waiting_for_ci", word: "Waiting on GitHub"} = situation(state, "awaiting", "In Progress")
      refute MapSet.member?(state.claimed, "on-host")
    end

    test "a ticket whose run lives on a host is not retried: its claim is released, and the poll lists it held" do
      on_host = issue("retry-on-host", "MT-RHOST", "In Progress")
      record!(on_host)
      :ok = RunStore.put_run_spec("run-retry-on-host", %{run_id: "run-retry-on-host", host_id: "hst_1", ticket: %{repo_key: "default", issue_id: "retry-on-host"}})
      on_exit(fn -> RunStore.delete_run_spec("run-retry-on-host") end)

      state = %{orchestrator_state() | claimed: MapSet.new(["retry-on-host"])}
      metadata = %{identifier: "MT-RHOST", repo_key: "default", continuation: true, delay_type: :continuation}
      fetcher = fn ["retry-on-host"] -> {:ok, [on_host]} end
      result = fn -> Orchestrator.handle_retry_issue_for_test(state, "retry-on-host", 1, metadata, fetcher) end
      log = capture_log(fn -> send(self(), {:result, result.()}) end)

      assert_received {:result, {:noreply, state}}
      assert state.running == %{}
      assert state.retry_attempts == %{}
      refute MapSet.member?(state.claimed, "retry-on-host")
      assert log =~ "Not dispatching issue_id=retry-on-host issue_identifier=MT-RHOST again: its run works on host hst_1; releasing its claim"

      state = Orchestrator.dispatch_chosen_issues_for_test([on_host], state)
      assert %{gate: :host_run} = state.dispatch_skipped["retry-on-host"]
    end

    test "a run its recreated host lost ends as lost: its ticket is no longer held, and its waiting task learns the run ended" do
      lost = issue("lost", "MT-LOST", "In Progress")
      record!(lost)
      :ok = RunStore.put_run(%{repo_key: "default", run_id: "run-lost", issue_id: "lost", issue_identifier: "MT-LOST"})

      {:ok, %{token: token}} = Infrastructure.mint_enrolment_token("pac_owned")
      {:ok, %{host: machine}} = Infrastructure.enrol_host(token, %{name: "tony-pc", agent_version: "0.3.0", kind: "machine"})
      {:ok, %{host: host}} = Infrastructure.enrol_host_vm(machine.id)
      :ok = RunStore.put_run_spec("run-lost", %{run_id: "run-lost", host_id: host.id, ticket: %{repo_key: "default", issue_id: "lost"}})
      on_exit(fn -> RunStore.delete_run_spec("run-lost") end)

      held = Orchestrator.dispatch_chosen_issues_for_test([lost], orchestrator_state())
      assert %{gate: :host_run} = held.dispatch_skipped["lost"]

      # The orchestrator's task that waits on the run.
      {:ok, _owner} = Registry.register(HostRun, "run-lost", nil)
      {:ok, _host} = Infrastructure.recover_host_vm(host.id, :recreate, "director")
      # Symphony's yes, which the machine asks for right before it erases the VM.
      {:ok, _enrolled} = Infrastructure.enrol_host_vm(machine.id)

      assert_receive {HostRun, "run-lost", {:ended, "lost", error}}, 5_000
      assert error =~ "was recreated"
      assert [%{payload: %{outcome: "lost"}}] = TicketEvents.query("lost", types: ["run.finished"])

      state = Orchestrator.dispatch_chosen_issues_for_test([lost], orchestrator_state())
      refute Map.get(state.dispatch_skipped, "lost")[:gate] in [:host_run, :host_run_awaiting]
      refute situation(state, "lost", "In Progress").word == "Working on a host"
    end

    test "a run's end that only the ticket's next run ends lets that run start: landing on a green head, CI Fix on a red one, a closed PR's run", ctx do
      write_skipped_workflow!(ctx, max_concurrent_agents: 5)
      SymphonyElixir.HostDispatchDouble.install()
      on_exit(fn -> RunStore.clear() end)

      tickets = [
        {issue("green", "MT-GREEN", "Merging"), "CI passed on the run's head; the ticket waits where it is"},
        {issue("red", "MT-RED", "CI Fix"), "CI failed on the run's head"},
        {issue("closed", "MT-CLOSED", "In Progress"), "The ticket's pull request is closed"}
      ]

      for {ticket, reason} <- tickets do
        record!(ticket)
        run_id = "run-#{ticket.id}"

        awaiting = %{reason: reason, head: "sha-1", handed_off: false, ends_on: "next_run"}

        for {type, payload} <- [{"run.finished", %{outcome: "passed"}}, {"run.awaiting", awaiting}] do
          {:ok, _event} = SymphonyElixir.TicketEvents.record("default", ticket.id, type, Map.put(payload, :run_id, run_id), run_id: run_id)
        end
      end

      state = Orchestrator.dispatch_chosen_issues_for_test(Enum.map(tickets, &elem(&1, 0)), %{orchestrator_state() | max_concurrent_agents: 5})

      assert %{run_profile: %{kind: :landing}} = state.running["green"]
      assert %{run_profile: %{kind: :ci_fix}} = state.running["red"]
      # The closed PR's run starts as it did before a host ran the ticket: the run meets the closed PR.
      assert %{run_profile: %{kind: :implementation}} = state.running["closed"]
      refute Enum.any?(Map.values(state.dispatch_skipped), &(&1[:gate] == :host_run_awaiting))
    end

    test "a ticket that waits for a Mac's place is told to the GitHub runners, which share the Mac's places, until it waits no more" do
      SymphonyElixir.HostDispatchDouble.install()
      on_exit(fn -> RunStore.clear() end)
      waiting = issue("mac", "MT-MAC", "In Progress")
      record!(waiting)
      Process.register(self(), SymphonyElixir.GitHubRunners)

      SymphonyElixir.HostDispatchDouble.hold_for({:mac_full, "tony-mac"})
      state = Orchestrator.dispatch_chosen_issues_for_test([waiting], orchestrator_state())
      assert %{reason: "tony-mac runs as many macOS VMs as macOS allows at once", gate: :mac_full} = state.dispatch_skipped["mac"]
      assert_receive {:"$gen_cast", {:tickets_wait_for_mac, [%{issue_id: "mac", identifier: "MT-MAC"}]}}

      # Held for something else, it leaves the Mac's place to the jobs; the passes after say nothing more.
      SymphonyElixir.HostDispatchDouble.hold_for(:no_free_slot)
      state = Orchestrator.dispatch_chosen_issues_for_test([waiting], state)
      assert_receive {:"$gen_cast", {:tickets_wait_for_mac, []}}
      _state = Orchestrator.dispatch_chosen_issues_for_test([waiting], state)
      refute_receive {:"$gen_cast", {:tickets_wait_for_mac, _tickets}}, 50
    end

    test "a place that came free on a host has a dispatch cycle run at once" do
      busy = %{orchestrator_state() | poll_check_in_progress: true}
      assert {:noreply, %{cycle_requested: true}} = Orchestrator.handle_cast(:place_freed, busy)
    end

    test "MOT-70: an epic held for its sub-tickets waits on them, never for a slot" do
      subs = [%{id: "s1", identifier: "MT-71", state: "Done"}, %{id: "s2", identifier: "MT-72", state: "In Progress"}]
      parent = epic("epic", "MT-70", subs)
      state = Orchestrator.dispatch_chosen_issues_for_test([parent], orchestrator_state())

      assert %{reason: "waiting on its sub-tickets", gate: :sub_tickets} = state.dispatch_skipped["epic"]

      assert %{kind: "waiting_on_sub_tickets", word: "Waiting on its sub-tickets", cause: "1 of 2 done.", waits_on: %{sub_tickets: ["MT-72"]}} =
               situation(state, "epic", @waiting, %{}, for(sub <- subs, do: TicketState.new("default", sub.id, %{issue_identifier: sub.identifier, phase: sub.state, parent: %{identifier: "epic"}})))

      # No record may name it as parent yet: the pass's hold still says what it waits on.
      assert %{kind: "waiting_on_sub_tickets", cause: "Its sub-tickets are still open."} = situation(state, "epic", @waiting)
    end

    test "a Merging ticket held until CI settles waits for CI" do
      wait = %{
        identifier: "MT-LANDING",
        title: "Land",
        repo_key: "default",
        pull_request_url: nil,
        commit_sha: "abc1234",
        since: DateTime.utc_now()
      }

      waiting = %{orchestrator_state() | merging_ci_waits: %{"landing" => wait}}
      state = Orchestrator.dispatch_chosen_issues_for_test([issue("landing", "MT-LANDING", "Merging")], waiting)

      assert %{rule: nil} = state.dispatch_skipped["landing"]
      assert [%{issue_id: "landing", ci_wait: true}] = snapshot_of(state).slot_waiting
      assert %{kind: "waiting_for_ci", next: "Merging starts when they pass."} = situation(state, "landing", "Merging")
    end

    test "a ticket a rule holds is paused" do
      state = Orchestrator.dispatch_chosen_issues_for_test([issue("spent", "MT-SPENT", "Todo")], %{orchestrator_state() | budget_exhausted: MapSet.new(["spent"])})

      assert %{kind: "paused_by_rule", cause: "Its token budget is spent (agent.max_tokens_per_issue).", next: "Starts when that clears."} = situation(state, "spent", "Todo")
    end
  end

  test "a stopped ticket, and one paused on anything else, are skipped with their pause's text; an unpaused one runs" do
    on_exit(fn -> RunStore.clear() end)
    :ok = Pauses.stop({:ticket, "default", "stopped"}, ~U[2026-10-20 08:41:25Z])
    {:ok, _pause} = Pauses.set({:ticket, "default", "waiting"}, %{kind: :ticket, waits_on: %{identifier: "MT-9"}})

    stopped = issue("stopped", "MT-STOP", "Todo")
    waiting = issue("waiting", "MT-WAIT", "Todo")
    free = issue("free", "MT-FREE", "Todo")
    tracked([stopped, waiting, free])
    state = Orchestrator.dispatch_chosen_issues_for_test([stopped, waiting, free], orchestrator_state())

    assert Map.keys(state.running) == ["free"]

    assert %{
             "MT-STOP" => "Stopped by you at 2026-10-20 08:41:25 UTC. Unblock runs it again; Restart starts it over from main.",
             "MT-WAIT" => "Waiting for MT-9 to finish"
           } == Map.new(snapshot_of(state).dispatch_skipped, &{&1.identifier, &1.reason})
  end

  test "a ticket held back by a block report's tickets, a fix ticket or a question is skipped with its pause's text (TP-1234)" do
    on_exit(fn -> RunStore.clear() end)
    for identifier <- ["MT-1", "MT-2"], do: {:ok, _pause} = Pauses.set({:ticket, "default", "blocked"}, Pauses.ticket_reason(:dependency, identifier))

    {:ok, _pause} = Pauses.set({:ticket, "default", "fixing"}, Pauses.ticket_reason(:fix_ticket, "MT-9"))

    request = SymphonyElixir.TransitionGuard.block_report_question("MT-ASK")
    {:ok, %{id: _question_id}} = SymphonyElixir.Questions.ask({:ticket, "default", "asking"}, request)

    # One whose pause the backfill gave a retired hold's own words (an access or CI-wait hold's
    # `:environment` reason) reads those words.
    environment = %{kind: :environment, waits_on: %{condition: "ci_wait"}, text: "ci_wait: CI on abc was still running after 30 minutes"}
    {:ok, _pause} = Pauses.set({:ticket, "default", "waiting"}, environment, backfilled: true)

    issues = [
      issue("blocked", "MT-BLOCKED", "Todo"),
      issue("fixing", "MT-FIX", "In Progress"),
      issue("asking", "MT-ASK", "In Progress"),
      issue("waiting", "MT-WAIT", "In Progress")
    ]

    tracked(issues)
    state = Orchestrator.dispatch_chosen_issues_for_test(issues, orchestrator_state())
    reasons = Map.new(snapshot_of(state).dispatch_skipped, &{&1.identifier, &1.reason})

    assert reasons == %{
             "MT-BLOCKED" => "Waiting for MT-1 to finish; Waiting for MT-2 to finish",
             "MT-FIX" => "Waiting for MT-9 to finish: it fixes what stopped this ticket",
             "MT-ASK" => "Waiting for your answer: The run on MT-ASK cannot continue on its own",
             "MT-WAIT" => "ci_wait: CI on abc was still running after 30 minutes"
           }

    # The PR watch sweep labels every one of them by its gate.
    for {identifier, reason} <- reasons do
      line = ~s(Skipping dispatch: issue_id=x issue_identifier=#{identifier} state="In Progress"; #{reason})
      assert {:skipped, "gate: " <> _gate} = Sweep.classify(line)
    end
  end

  test "a paused ticket reads every reason of its pause, whatever its kind, in the order they were set (TP-1242)" do
    on_exit(fn -> RunStore.clear() end)
    :ok = Pauses.stop({:ticket, "default", "stopped"}, ~U[2026-10-20 08:41:25Z])
    {:ok, _pause} = Pauses.add_reason({:ticket, "default", "stopped"}, Pauses.ticket_reason(:dependency, "MT-1"))

    {:ok, _pause} = Pauses.set({:ticket, "default", "held"}, %{kind: :person, waits_on: %{action: "unblock"}})
    {:ok, _pause} = Pauses.add_reason({:ticket, "default", "held"}, %{kind: :build, waits_on: %{version: "0.0.1.731"}})
    {:ok, _pause} = Pauses.add_reason({:ticket, "default", "held"}, %{kind: :environment, waits_on: %{condition: "qa"}})

    issues = [issue("stopped", "MT-STOP", "Todo"), issue("held", "MT-HELD", "In Progress")]
    tracked(issues)
    state = Orchestrator.dispatch_chosen_issues_for_test(issues, orchestrator_state())
    reasons = Map.new(snapshot_of(state).dispatch_skipped, &{&1.identifier, &1.reason})

    assert reasons == %{
             "MT-STOP" => "Stopped by you at 2026-10-20 08:41:25 UTC. Unblock runs it again; Restart starts it over from main.; Waiting for MT-1 to finish",
             "MT-HELD" => "Waiting for you to unblock it; Waiting for Symphony version 0.0.1.731, which has the fix; Waiting for the environment to be ready"
           }

    for {identifier, reason} <- reasons do
      line = ~s(Skipping dispatch: issue_id=x issue_identifier=#{identifier} state="In Progress"; #{reason})
      assert {:skipped, "gate: " <> _gate} = Sweep.classify(line)
    end
  end

  test "a ticket waiting on its competing PRs, on CI or on its QA environment is skipped with its pause's text (TP-1250)" do
    on_exit(fn -> RunStore.clear() end)
    competitors = [%{issue_identifier: "MT-1", pr_number: 1, files: ["SPEC.md"]}, %{pr_number: 12, title: "Bump deps", files: ["SPEC.md"]}]

    for reason <- Competitors.landing_reasons(competitors), do: {:ok, _pause} = Pauses.set({:ticket, "default", "landing"}, reason)

    {:ok, _pause} = CiWait.pause("default", "ci", "26758a2471558f89")

    {:ok, _pause} = Pauses.set({:ticket, "default", "qa"}, SelfHeal.environment_reason("worker_host"))

    issues = [issue("landing", "MT-LAND", "Merging"), issue("ci", "MT-CI", "Epic Review"), issue("qa", "MT-QA", "QA")]

    tracked(issues)
    state = Orchestrator.dispatch_chosen_issues_for_test(issues, orchestrator_state())
    reasons = Map.new(snapshot_of(state).dispatch_skipped, &{&1.identifier, &1.reason})

    assert reasons == %{
             "MT-LAND" => "Waiting for MT-1 to land: it changes the same files; Waiting for PR #12 (Bump deps) to land: it changes the same files",
             "MT-CI" => "Waiting for CI on 26758a247155 to finish",
             "MT-QA" => "The QA machine is not reachable"
           }

    for {identifier, reason} <- reasons do
      line = ~s(Skipping dispatch: issue_id=x issue_identifier=#{identifier} state="QA"; #{reason})
      assert {:skipped, "gate: " <> _gate} = Sweep.classify(line)
    end
  end

  # TP-1019: dispatch reads the issue again by id, and that read carries no repo key. The dispatch's
  # own goes on the refreshed copy, so its holds are read where they are kept.
  test "dispatch reads the issue again under its repo key: a held copy is skipped and nothing is read with no repo key" do
    polled = issue("held", "MT-HELD", "QA")
    unkeyed = %{polled | repo_key: nil}
    fetcher = fn ["held"] -> {:ok, [unkeyed]} end

    # A green head, so the QA ticket's own gate is open and only the hold holds it back.
    SymphonyElixir.PrWatchSupport.put_watch!("default", "held", phase: :qa)
    on_exit(fn -> RunStore.delete_ticket_state("held") end)

    question = ask!("held", "Investigate the qa_environment by hand?")

    revalidate = fn -> send(self(), {:result, Orchestrator.revalidate_issue_for_dispatch_for_test(polled, fetcher)}) end
    log = capture_log(revalidate)

    assert_received {:result, {:skip, %Issue{repo_key: "default"}}}
    refute log =~ "with no repo key"

    {:ok, _answered} = Questions.answer({:ticket, "default", "held"}, question.id, "Yes")
    assert {:ok, %Issue{repo_key: "default"}} = Orchestrator.revalidate_issue_for_dispatch_for_test(polled, fetcher)
  end

  test "with several repos, an issue with no repo key is not dispatched and says why", ctx do
    write_skipped_workflow!(ctx,
      repos: [
        [key: "default", workflow: Workflow.workflow_file_path(), team: "Test"],
        [key: "api", workflow: Workflow.workflow_file_path(), team: "API"]
      ]
    )

    # A candidate read from its record carries the record's repo key; one with none is held.
    unkeyed = issue("unkeyed", "MT-UNKEYED", "Todo", repo_key: nil)

    refute Orchestrator.should_dispatch_issue_for_test(unkeyed, orchestrator_state())
    refute Orchestrator.dispatch_revalidated_issue_for_test(unkeyed, true)
  end

  test "a usage-limit hold and a dispatch that starts nothing are listed too" do
    now = DateTime.utc_now()

    hold = %{
      provider: "anthropic",
      scope: :all,
      reason: "claude_usage_limit",
      window: "five_hour",
      since: now,
      resets_at: DateTime.add(now, 3600),
      resume_at: DateTime.add(now, 3720),
      source: :rate_limit_event,
      phase: :paused,
      issue_identifier: "MT-HELD"
    }

    held = issue("held", "MT-HELD-2", "Todo")
    held_state = %{orchestrator_state() | usage_limits: %{{"anthropic", :all} => hold}}
    state = Orchestrator.dispatch_chosen_issues_for_test([held], held_state)
    assert %{reason: "Claude 5-hour limit reached", rule: :usage_limit} = state.dispatch_skipped["held"]

    # The issue's record, which an earlier build marked removed, when dispatch reads it again.
    gone = issue("gone", "MT-GONE", "Todo")
    file_tickets!([gone])
    :ok = RunStore.update_ticket_state(gone.id, %{removed_at: DateTime.utc_now()})
    state = Orchestrator.dispatch_chosen_issues_for_test([gone], orchestrator_state())

    assert %{reason: "not started: the issue read again before dispatch was no longer dispatchable, or no worker was free"} =
             state.dispatch_skipped["gone"]
  end

  test "a pause lists every candidate it holds back, with the gate that would hold it anyway first", ctx do
    write_skipped_workflow!(ctx, max_tokens_per_day: 10)
    tracked([])
    {:ok, pid} = Orchestrator.start_link(name: Module.concat(__MODULE__, :PausedOrchestrator))
    on_exit(fn -> stop_process(pid) end)
    wait_until(pid, &(is_nil(&1.repo_poll_task_ref) and not &1.poll_check_in_progress))

    runnable = issue("runnable", "MT-RUNNABLE", "Todo")
    blocked = issue("blocked", "MT-BLOCKED", "Todo")
    {:ok, _pause} = Pauses.set({:ticket, "default", "blocked"}, Pauses.ticket_reason(:dependency, "MT-7"))
    on_exit(fn -> RunStore.clear() end)
    waiting = issue("waiting", "MT-WAITING", "Todo")
    slot_waiting = %{"waiting" => %{identifier: "MT-WAITING", reason: "work slots full", since: DateTime.utc_now()}}
    readiness = %{kind: :poll, issues: [runnable, blocked, waiting]}

    skipped_after = fn pause ->
      ref = make_ref()
      replace = Map.merge(%{dispatch_readiness_tasks: %{ref => readiness}, slot_waiting: slot_waiting}, pause)
      :sys.replace_state(pid, &Map.merge(&1, replace))
      result = %{now_ms: System.monotonic_time(:millisecond), age_gc_result: :skipped, quota: nil}
      send(pid, {ref, {:dispatch_readiness_result, result}})
      state = :sys.get_state(pid)
      assert state.running == %{}
      Map.new(state.dispatch_skipped, fn {issue_id, entry} -> {issue_id, entry.reason} end)
    end

    # An update's pause is nobody's: neither its skip line nor its log line names the operator (TP-1315).
    {:ok, _pause} = Pauses.set(:symphony, Pauses.dispatch_reason("updating to v0.0.1.756"))

    # The orchestrator's own tick may log the pause before the capture starts, and logs it once;
    # each check below starts from a pause not yet logged (TP-1546).
    log =
      capture_log(fn ->
        assert skipped_after.(%{operator_pause_logged: false}) == %{
                 "runnable" => "dispatch is paused: updating to v0.0.1.756",
                 "blocked" => "Waiting for MT-7 to finish"
               }
      end)

    assert log =~ ~s(Dispatch pause active kind=build reason="updating to v0.0.1.756")
    refute log =~ "operator"

    {:ok, nil} = Pauses.clear(:symphony)
    {:ok, _pause} = Pauses.set(:symphony, Pauses.dispatch_reason("deploy window"))

    log =
      capture_log(fn ->
        assert %{"runnable" => "dispatch is paused by the operator: deploy window"} = skipped_after.(%{operator_pause_logged: false})
      end)

    assert log =~ ~s(Dispatch pause active kind=person reason="deploy window")
    refute log =~ "kind=build"

    {:ok, _pause} = Pauses.set(:symphony, Pauses.dispatch_reason("updating to v0.0.1.756"))

    log =
      capture_log(fn ->
        assert %{"runnable" => "dispatch is paused by the operator: deploy window; dispatch is paused: updating to v0.0.1.756"} =
                 skipped_after.(%{operator_pause_logged: false})
      end)

    assert log =~ "kind=person"
    assert log =~ "kind=build"

    {:ok, nil} = Pauses.clear(:symphony)
    quota = %{paused: true, reason: "workspace free space is low"}

    assert %{"runnable" => "new dispatch is paused: workspace free space is low"} =
             skipped_after.(%{workspace_lifecycle_quota: quota})

    today = Date.utc_today()
    budget = %{workspace_lifecycle_quota: %{paused: false}, budget_daily_used: 10, budget_day_started_on: today}
    assert %{"runnable" => "the daily token budget is spent (agent.max_tokens_per_day)"} = skipped_after.(budget)
  end

  test "a retry due during Symphony's pause is held as it was, listed with the pause's reason, and dispatched at the lift (TP-1319)" do
    held = issue("held", "MT-HELD", "In Progress")
    tracked([])
    pid = start_orchestrator(:PauseHeldRetryOrchestrator)
    {:ok, _pause} = Pauses.set(:symphony, Pauses.dispatch_reason("deploy window"))
    on_exit(fn -> Pauses.clear(:symphony) end)

    retry_token = make_ref()
    due_at = DateTime.add(DateTime.utc_now(), -60, :second)
    persisted = %{repo_key: "default", issue_id: "held", identifier: "MT-HELD", attempt: 3, due_at: due_at, error: "agent exited: :boom"}
    :ok = RunStore.put_retry(persisted)

    retry = %{
      attempt: 3,
      timer_ref: nil,
      retry_token: retry_token,
      due_at_ms: System.monotonic_time(:millisecond),
      identifier: "MT-HELD",
      title: "Ticket MT-HELD",
      error: "agent exited: :boom",
      repo_key: "default"
    }

    :sys.replace_state(pid, &%{&1 | retry_attempts: %{"held" => retry}, claimed: MapSet.put(&1.claimed, "held")})

    log = capture_log(fn -> send(pid, {:retry_issue, "held", retry_token}) && :sys.get_state(pid) end)
    assert log =~ "Not dispatching retry of issue_id=held issue_identifier=MT-HELD while Symphony is paused"

    # Nothing counted, nothing rescheduled: the retry keeps its attempt, error, token and persisted due time.
    state = :sys.get_state(pid)

    assert %{attempt: 3, error: "agent exited: :boom", retry_token: ^retry_token, timer_ref: nil, held_by_pause: true} =
             state.retry_attempts["held"]

    assert [%{attempt: 3, error: "agent exited: :boom", due_at: ^due_at}] = RunStore.list_retries(:all)
    assert %{identifier: "MT-HELD", reason: "dispatch is paused by the operator: deploy window", rule: :symphony_pause, since: %DateTime{}} = state.dispatch_skipped["held"]

    assert %{retrying: [], dispatch_skipped: [%{issue_id: "held", reason: "dispatch is paused by the operator: deploy window"}]} =
             Orchestrator.snapshot(pid, 5_000)

    # A poll during the pause lists the held ticket with the pause's reason, not its claim.
    ref = make_ref()
    :sys.replace_state(pid, &%{&1 | dispatch_readiness_tasks: %{ref => %{kind: :poll, issues: [held]}}})
    result = %{now_ms: System.monotonic_time(:millisecond), age_gc_result: :skipped, quota: nil}
    send(pid, {ref, {:dispatch_readiness_result, result}})
    state = :sys.get_state(pid)
    assert state.running == %{}
    assert %{"held" => %{state: "In Progress", reason: "dispatch is paused by the operator: deploy window"}} = state.dispatch_skipped
    assert %{attempt: 3, held_by_pause: true} = state.retry_attempts["held"]

    # The lift sends the held retry on at once, with the attempt it had. The running entry lives
    # only as long as the fake agent, and `wait_until/2` gives up silently after two seconds on a
    # loaded runner (TP-1325): the run's record, written as it starts, is what stays.
    file_tickets!([held])
    assert {:ok, %{paused: false}} = Orchestrator.resume_dispatch(pid)
    # A continuation may follow it once it ends; the first run is the retry's.
    assert %{issue_id: "held", attempt: 3} = "default" |> await_issue_runs("held") |> List.last()
  end

  describe "a ticket that waits on a blocker its own run filed (TP-1692)" do
    setup do
      on_exit(fn -> RunStore.clear() end)
      parent = issue("waits-parent", "MT-50", "Rework")
      blocker = issue("waits-blocker", "MT-51", "Todo")
      tracked([parent, blocker])
      for ticket <- [parent, blocker], do: record!(ticket)
      # The rework run filed MT-51 to block it and handed off with no change.
      :ok = RunStore.add_dependency(parent.id, blocker.id, :done)
      {:ok, _event} = TicketEvents.record("default", parent.id, "ticket.filed", %{identifier: "MT-51", kind: "split_off", title: "The fault on main"})
      %{parent: parent, blocker: blocker}
    end

    test "starts no run while the blocker is open, on a continuation, a retry and the poll, and asks nothing", %{parent: parent} do
      fetcher = fn [_id] -> {:ok, [parent]} end

      for metadata <- [%{continuation: true, delay_type: :continuation}, %{error: "the run ended"}] do
        state = %{orchestrator_state() | claimed: MapSet.new([parent.id])}
        metadata = Map.merge(%{identifier: "MT-50", repo_key: "default"}, metadata)
        assert {:noreply, state} = Orchestrator.handle_retry_issue_for_test(state, parent.id, 1, metadata, fetcher)
        assert state.running == %{}
        assert state.retry_attempts == %{}
        refute MapSet.member?(state.claimed, parent.id)
      end

      state = Orchestrator.dispatch_chosen_issues_for_test([parent], orchestrator_state())
      assert state.running == %{}
      assert %{gate: :depends_on, reason: "waiting for MT-51 to be done"} = state.dispatch_skipped[parent.id]
      assert Orchestrator.dispatch_refusal_for_test(parent) == "issue_held?"

      # No loop question and no quiet-handoff question: the ticket only waits.
      assert Questions.open({:ticket, "default", parent.id}) == []
      # Its situation names the blocker, from its record alone as from the pass that held it.
      record = TicketState.normalize(RunStore.get_ticket_state(parent.id))
      tickets = [%{issue_identifier: "MT-51", phase: "Todo"}]

      for live <- [Situation.live_facts(snapshot_of(orchestrator_state())), Situation.live_facts(snapshot_of(state))] do
        assert %{kind: "blocked_by_ticket", word: "Blocked by MT-51", waits_on: %{ticket: "MT-51"}} = Situation.compute(record, [], live, tickets)
      end
    end

    test "once the blocker is done, no run starts before the Conductor's turn has read it", %{parent: parent} do
      path = Workflow.symphony_file_path()
      File.write!(path, File.read!(path) <> "conductor:\n  enabled: true\n")
      Cache.clear()
      :ok = TicketSignals.record_phase("default", "waits-blocker", "Done")
      done = %{parent | sub_issues: [%{id: "waits-blocker", identifier: "MT-51", state: "Done"}]}

      state = Orchestrator.dispatch_chosen_issues_for_test([done], orchestrator_state())
      assert state.running == %{}
      assert %{gate: :conductor_turn, reason: "the Conductor reads the sub-ticket that ended before it runs again"} = state.dispatch_skipped[parent.id]
      record = TicketState.normalize(RunStore.get_ticket_state(parent.id))
      live = Situation.live_facts(snapshot_of(state))
      assert %{kind: "paused_by_rule", word: "Waiting on the Conductor"} = Situation.compute(record, [], live, [%{issue_identifier: "MT-51", phase: "Done"}])

      # The turn read it: the ticket starts again where the turn left it, at the turn's end and not at the next poll.
      :ok = Tree.seen("default", done, ["Done", "Canceled"])
      ref = make_ref()
      reading = %{kind: :tree_turn, issue_ids: [parent.id], junction: "sub_ticket_ended"}
      later = System.monotonic_time(:millisecond) + 60_000
      state = %{state | tracker_tasks: %{ref => reading}, poll_check_in_progress: false, next_poll_due_at_ms: later}
      assert {:noreply, state} = Orchestrator.handle_info({ref, {:tracker_task_result, :ok}}, state)
      assert state.next_poll_due_at_ms <= System.monotonic_time(:millisecond)

      state = Orchestrator.dispatch_chosen_issues_for_test([done], orchestrator_state())
      refute match?(%{gate: :conductor_turn}, state.dispatch_skipped[parent.id])
    end
  end

  describe "a ticket whose Conductor reads a message" do
    test "starts no run while the turn is owed or runs, and starts at once when it ends" do
      ticket = issue("read-first", "MT-60", "Todo")
      tracked([ticket])
      record!(ticket)

      reading = %{kind: :tree_turn, issue_ids: [ticket.id]}
      ref = make_ref()

      owed = %{orchestrator_state() | conductor_owed: MapSet.new([ticket.id])}
      working = %{orchestrator_state() | tracker_tasks: %{ref => reading}}

      for state <- [owed, working] do
        # A turn of the bare state never ends here, so the choice is read without its tasks.
        refute Orchestrator.should_dispatch_issue_for_test(ticket, state)
      end

      later = System.monotonic_time(:millisecond) + 60_000
      working = %{working | poll_check_in_progress: false, next_poll_due_at_ms: later}
      assert {:noreply, state} = Orchestrator.handle_info({ref, {:tracker_task_result, {:ok, :done}}}, working)
      assert state.next_poll_due_at_ms <= System.monotonic_time(:millisecond)
      assert Orchestrator.should_dispatch_issue_for_test(ticket, state)
    end

    # MA-82: messaged while it waited behind its sibling, it read "Waiting on Symphony" (`waiting_for_ci`) for
    # the eleven minutes its Conductor groomed it.
    test "a never-run ticket groomed for a message reads as groomed, from the first turn to the reply, whatever pass goes by", ctx do
      write_skipped_workflow!(ctx, max_concurrent_agents: 1)
      path = Workflow.symphony_file_path()
      File.write!(path, File.read!(path) <> "conductor:\n  enabled: true\n")
      Cache.clear()
      on_exit(fn -> RunStore.clear() end)

      sibling = issue("ma-81", "MA-81", "In Progress")
      ticket = issue("ma-82", "MA-82", "Todo")
      tracked([sibling, ticket])
      for issue <- [sibling, ticket], do: record!(issue)

      # One slot, which the sibling's run holds. No provider takes the turns the orchestrator itself starts, so
      # this test runs each turn in its place.
      providers = for profile <- Config.runs(Config.settings!(), :conductor), into: MapSet.new(), do: profile.provider
      state = run(%{orchestrator_state() | max_concurrent_agents: 1, conductor_owed_read: true}, sibling)
      state = Orchestrator.dispatch_chosen_issues_for_test([ticket], state)
      assert %{kind: "waiting_for_slot"} = shown(state, ticket)

      {:ok, message} = Messages.send_message("default", ticket.id, "Keep the search text too.")
      # A pass goes by while the turn is owed.
      state = Orchestrator.dispatch_chosen_issues_for_test([ticket], %{state | conductor_owed: MapSet.new([ticket.id])})
      assert %{gate: :conductor_turn, reason: "the Conductor reads what was written to it before its next run"} = state.dispatch_skipped[ticket.id]
      assert %{kind: "paused_by_rule", word: "Waiting on the Conductor", cause: "The Conductor reads what was written to it before its next run."} = shown(state, ticket)

      # The turn starts, and no run of it works yet.
      state = %{state | paused_providers: providers}
      {:noreply, state} = Orchestrator.handle_cast({:conductor_owed, ticket.id}, state)
      ref = turn_in_flight(state)
      assert %{word: "Waiting on the Conductor"} = shown(state, ticket)

      # The first draft: that pass's skip still stands, and the ticket reads as one groomed at its dispatch does.
      assert {:again, [{"grooming", drafting}]} = conduct(state, ticket)
      assert %{kind: "working", word: "Tracing the plan", cause: "Round 1 of the plan's trace.", next: "The Conductor answers the message once the plan is written."} = drafting

      # Between two steps, and through the trace.
      {:noreply, state} = Orchestrator.handle_info({ref, {:tracker_task_result, {:ok, :again}}}, state)
      ref = turn_in_flight(state)
      assert state.dispatch_skipped[ticket.id].gate == :conductor_turn
      assert %{kind: "working", word: "Tracing the plan"} = shown(state, ticket)
      assert {:again, [{"plan_trace", tracing}]} = conduct(state, ticket)
      assert %{kind: "working", word: "Tracing the plan", cause: "Round 1 of the plan's trace."} = tracing

      # The plan is written, and the message answered.
      {:noreply, state} = Orchestrator.handle_info({ref, {:tracker_task_result, {:ok, :again}}}, state)
      ref = turn_in_flight(state)
      assert {:done, [{"message", answering}]} = conduct(state, ticket)
      assert %{kind: "working", word: "With the Conductor", cause: "The Conductor is answering what was written to it."} = answering
      message_id = message.id
      assert [%{parent: ^message_id}] = TicketEvents.query(ticket.id, types: ["conductor.update"], limit: :all) |> Enum.filter(& &1.parent)

      # The hold ends with the turn, before any pass: the ticket waits for its slot again.
      {:noreply, state} = Orchestrator.handle_info({ref, {:tracker_task_result, {:ok, :done}}}, state)
      refute Map.has_key?(state.dispatch_skipped, ticket.id)
      assert %{kind: "waiting_for_slot"} = shown(state, ticket)
      state = Orchestrator.dispatch_chosen_issues_for_test([ticket], %{state | paused_providers: MapSet.new()})
      assert %{kind: "waiting_for_slot"} = shown(state, ticket)

      changes = for %{payload: payload} <- TicketEvents.query(ticket.id, types: ["situation.changed"], limit: :all), do: payload.to
      assert changes == ["waiting_for_slot", "paused_by_rule", "working", "waiting_for_slot"]
    end
  end

  describe "a ticket whose plan comes before its first run, with no room on the hosts" do
    setup ctx do
      write_skipped_workflow!(ctx, max_concurrent_agents: 1)
      SymphonyElixir.HostDispatchDouble.install()
      SymphonyElixir.HostDispatchDouble.hold_for(:no_free_slot)
      on_exit(fn -> RunStore.clear() end)
      ticket = issue("plan-first", "MA-146", "Todo")
      tracked([ticket])
      record!(ticket)
      %{ticket: ticket}
    end

    # MA-146: its plan was drafted in 1 min 46 s, then waited 2 min 30 s for a host before the plan was traced.
    test "is planned meanwhile: the Conductor plans on this Mac, and only the run waits for the host", %{ticket: ticket} do
      conductor_on!()
      assert Orchestrator.should_dispatch_issue_for_test(ticket, orchestrator_state())

      draft = Map.put(draft("single"), :began_at, "2026-12-29T16:12:18Z")
      {:ok, _event} = TicketEvents.record("default", ticket.id, "plan.drafted", draft, run_id: "conductor-1")
      assert Orchestrator.should_dispatch_issue_for_test(ticket, orchestrator_state())

      planned!(ticket, "single")
      refute Orchestrator.should_dispatch_issue_for_test(ticket, orchestrator_state())
      assert %{gate: :no_free_slot} = Orchestrator.dispatch_chosen_issues_for_test([ticket], orchestrator_state()).dispatch_skipped[ticket.id]
    end

    test "is split into its sub-tickets meanwhile: a split starts no run", %{ticket: ticket} do
      conductor_on!()
      planned!(ticket, "split")
      assert Orchestrator.should_dispatch_issue_for_test(ticket, orchestrator_state())
    end

    test "waits as before when what holds it needs someone, or no Conductor plans", %{ticket: ticket} do
      refute Orchestrator.should_dispatch_issue_for_test(ticket, orchestrator_state())

      conductor_on!()
      SymphonyElixir.HostDispatchDouble.hold_for(:no_clone)
      refute Orchestrator.should_dispatch_issue_for_test(ticket, orchestrator_state())
    end

    defp conductor_on! do
      path = Workflow.symphony_file_path()
      File.write!(path, File.read!(path) <> "conductor:\n  enabled: true\n")
      Cache.clear()
    end

    defp draft(shape) do
      check = %{id: "c1", kind: "evidence", statement: "The filter survives a reload.", proof: "test"}
      words = %{summary: "The list keeps its filter.", text: "Store it.", reason: "Grooming", by: "grooming"}
      Map.merge(words, %{shape: shape, layers: ["logic"], checks: [check], size: %{tokens: 1, runs: 1}, version: 1})
    end

    defp planned!(ticket, shape) do
      {:ok, _event} = TicketEvents.record("default", ticket.id, "plan.written", draft(shape), run_id: "conductor-1")
    end
  end

  describe "the Conductor's look before a merge" do
    setup do
      path = Workflow.symphony_file_path()
      File.write!(path, File.read!(path) <> "conductor:\n  enabled: true\n")
      Cache.clear()
      on_exit(fn -> RunStore.clear() end)
      # The orchestrator's own place: it publishes only from the process that owns the table.
      :ets.new(:symphony_orchestrator_snapshot, [:named_table, :public])
      # The PR watcher's own place, which is told when to read the ticket.
      {:via, Registry, {registry, key}} = Repo.name("default")
      {:ok, _pid} = Registry.register(registry, key, nil)
      :ok
    end

    test "is published as the QA run that led to it ends, and its end has the PR watcher read the ticket" do
      ticket = issue("look", "MA-91", "Merging")
      tracked([ticket])
      record!(ticket)
      state = run(orchestrator_state(), ticket)
      entry = Map.merge(state.running[ticket.id], %{run_id: "run-look", repo_key: "default", run_profile: %{kind: :qa, model: nil, effort: nil, provider: "anthropic"}})
      {:ok, _event} = TicketEvents.record("default", ticket.id, "run.started", %{run_id: "run-look", run_kind: "qa", run_number: 1}, run_id: "run-look")

      {:noreply, state} = Orchestrator.handle_info({:DOWN, entry.ref, :process, self(), :normal}, %{state | running: %{ticket.id => entry}})

      assert [%{issue_id: "look", junction: "before_merge"}] = published_turns()
      assert [{ref, %{kind: :tree_turn, junction: "before_merge"}}] = Map.to_list(state.tracker_tasks)
      assert_receive {^ref, {:tracker_task_result, {:ok, :done}}}, 10_000
      refute_received {:"$gen_cast", {:read_ticket, "look"}}

      {:noreply, state} = Orchestrator.handle_info({ref, {:tracker_task_result, {:ok, :done}}}, state)
      assert state.tracker_tasks == %{}
      assert published_turns() == []
      assert_received {:"$gen_cast", {:read_ticket, "look"}}
    end

    test "an answer to a message releases a ticket in Merging alone, and only once no turn follows it" do
      merging = issue("answered", "MA-92", "Merging")
      coding = issue("coding", "MA-93", "In Progress")
      for ticket <- [merging, coding], do: record!(ticket)
      [ended, other] = [make_ref(), make_ref()]
      turn = fn issue_id -> %{kind: :tree_turn, issue_ids: [issue_id], started_at: DateTime.utc_now()} end
      done = {ended, {:tracker_task_result, {:ok, :done}}}
      ends = fn tasks -> Orchestrator.handle_info(done, %{orchestrator_state() | tracker_tasks: tasks}) end

      {:noreply, _state} = ends.(%{ended => turn.("coding")})
      {:noreply, _state} = ends.(%{ended => turn.("answered"), other => turn.("answered")})
      refute_received {:"$gen_cast", {:read_ticket, _issue_id}}

      {:noreply, _state} = ends.(%{ended => turn.("answered")})
      assert_received {:"$gen_cast", {:read_ticket, "answered"}}
    end

    defp published_turns do
      {:ok, %{snapshot: %{conductor_turns: turns}}} = Orchestrator.snapshot_cache_entry(self())
      turns
    end
  end

  describe "a Conductor turn whose task stops" do
    setup do
      path = Workflow.symphony_file_path()
      File.write!(path, File.read!(path) <> "conductor:\n  enabled: true\n")
      Cache.clear()
      on_exit(fn -> RunStore.clear() end)
      # No provider takes the turns the orchestrator itself starts: each test runs them in its place.
      providers = for profile <- Config.runs(Config.settings!(), :conductor), into: MapSet.new(), do: profile.provider
      %{state: %{orchestrator_state() | paused_providers: providers}}
    end

    defp messaged!(phase, planned?) do
      ticket = issue("stops", "MA-90", phase)
      tracked([ticket])
      record!(ticket)

      if planned? do
        {:ok, _asked} = TicketPlan.record_ask("default", ticket.id, "Keep my filter.")
        check = %{id: "c1", kind: "evidence", statement: "The filter survives a reload.", proof: "test"}

        plan = %{
          shape: "single",
          layers: ["logic"],
          summary: "It keeps its filter.",
          text: "Store it.",
          checks: [check],
          size: %{tokens: 1, runs: 1},
          reason: "Grooming",
          by: "grooming"
        }

        {:ok, _written} = TicketPlan.write("default", ticket.id, plan)
      end

      {:ok, message} = Messages.send_message("default", ticket.id, "Keep the search text too.")
      {ticket, message}
    end

    # The poll starts the owed turn, whose task is killed at work: the state once the orchestrator counted the try.
    defp stopped_at_work(state, ticket) do
      {:noreply, state} = Orchestrator.handle_cast({:conductor_owed, ticket.id}, state)
      ref = turn_in_flight(state)

      task =
        Task.Supervisor.async_nolink(SymphonyElixir.TaskSupervisor, fn ->
          owner = self()
          Message.tend(ticket.id, turn_opts(fn _plan, _issue, _run_id, _prompt -> Process.exit(owner, :kill) end))
        end)

      %{ref: task_ref, pid: pid} = task
      assert_receive {:DOWN, ^task_ref, :process, ^pid, reason}, 5_000

      {:noreply, state} = Orchestrator.handle_info({:DOWN, ref, :process, pid, reason}, state)
      # The count is no turn of the Conductor's.
      assert [{counting, %{counts_stopped: true}}] = Map.to_list(state.tracker_tasks)
      assert snapshot_of(state).conductor_turns == []
      assert_receive {^counting, {:tracker_task_result, result}}, 5_000
      {:noreply, state} = Orchestrator.handle_info({counting, {:tracker_task_result, result}}, state)
      assert state.stopped_turns == %{}
      state
    end

    defp notes(ticket), do: for(%{payload: %{status: true, text: text}} <- TicketEvents.query(ticket.id, types: ["note"], limit: :all), do: text)
    defp conductor_ends(ticket), do: for(%{payload: %{run_kind: "conductor", exit: exit}} <- TicketEvents.query(ticket.id, types: ["run.ended"], limit: :all), do: exit)

    test "leaves the message owed, with the cause on the ticket, and the next turn answers it, in Backlog too", %{state: state} do
      {ticket, message} = messaged!("Backlog", true)

      # A start of Symphony finds the message owed, with nothing written since.
      state = Orchestrator.tend_owed_turns_for_test(state)
      assert state.conductor_owed == MapSet.new([ticket.id])
      assert %{kind: "paused_by_rule", cause: "It is in Backlog."} = shown(state, ticket)

      state = stopped_at_work(state, ticket)
      assert state.conductor_owed == MapSet.new([ticket.id])
      assert conductor_ends(ticket) == ["failed (killed)"]
      assert ["The Conductor could not answer a message (the turn stopped before it ended: killed). Symphony tries again."] = notes(ticket)
      assert %{cause: "It is in Backlog."} = shown(state, ticket)

      {:noreply, state} = Orchestrator.handle_cast({:conductor_owed, ticket.id}, state)
      ref = turn_in_flight(state)
      assert {:done, [{"message", %{kind: "working", word: "With the Conductor"}}]} = conduct(state, ticket)
      {:noreply, state} = Orchestrator.handle_info({ref, {:tracker_task_result, {:ok, :done}}}, state)
      assert %{kind: "paused_by_rule", cause: "It is in Backlog."} = shown(state, ticket)
      message_id = message.id
      assert [%{parent: ^message_id, payload: %{text: "The plan holds it already."}}] = TicketEvents.query(ticket.id, types: ["conductor.update"], limit: :all)
      assert Message.owed_tickets() == []
    end

    test "every time is tried three times, then Symphony says on the message what stopped it", %{state: state} do
      {ticket, message} = messaged!("Todo", true)
      state = Enum.reduce(1..3, state, fn _try, state -> stopped_at_work(state, ticket) end)

      assert state.conductor_owed == MapSet.new()
      assert Message.owed_tickets() == []
      assert conductor_ends(ticket) == ["failed (killed)", "failed (killed)", "failed (killed)"]
      message_id = message.id
      assert [%{parent: ^message_id, payload: %{text: text}}] = TicketEvents.query(ticket.id, types: ["conductor.update"], limit: :all)
      assert text =~ "What went wrong the last time: the turn stopped before it ended: killed."
    end

    test "at Grooming is a failed step of it: the Director is asked after the second, and the message stays owed", %{state: state} do
      {ticket, message} = messaged!("Todo", false)
      state = Enum.reduce(1..2, state, fn _try, state -> stopped_at_work(state, ticket) end)

      assert state.conductor_owed == MapSet.new([ticket.id])
      assert ["Grooming did not finish: the turn stopped before it ended: killed." | _second] = notes(ticket)
      assert {:done, []} = conduct(state, ticket)
      assert [%{title: "The plan could not be finished"}] = Questions.open({:ticket, "default", ticket.id})
      refute Enum.any?(TicketEvents.query(ticket.id, types: ["conductor.update"], limit: :all), &(&1.parent == message.id))
    end

    test "is counted before another turn starts, and one that never started, or a read of what is owed that failed, is made again", %{state: state} do
      {ticket, _message} = messaged!("Todo", true)
      {:noreply, state} = Orchestrator.handle_cast({:conductor_owed, ticket.id}, state)
      ref = turn_in_flight(state)
      error = {%RuntimeError{message: "boom"}, []}
      {:noreply, state} = Orchestrator.handle_info({:DOWN, ref, :process, self(), error}, state)
      assert [{counting, _context}] = Map.to_list(state.tracker_tasks)
      assert_receive {^counting, _counted}, 5_000

      # The count itself stopped: nothing starts at once, and the next poll counts first.
      {:noreply, state} = Orchestrator.handle_info({:DOWN, counting, :process, self(), :killed}, state)
      assert state.tracker_tasks == %{}
      assert state.conductor_owed == MapSet.new([ticket.id])
      {:noreply, state} = Orchestrator.handle_cast({:conductor_owed, ticket.id}, state)
      assert [{counting, %{counts_stopped: true}}] = Map.to_list(state.tracker_tasks)
      assert_receive {^counting, {:tracker_task_result, result}}, 5_000
      {:noreply, state} = Orchestrator.handle_info({counting, {:tracker_task_result, result}}, state)
      assert {state.stopped_turns, state.conductor_owed} == {%{}, MapSet.new([ticket.id])}
      assert List.first(notes(ticket)) =~ "the turn stopped before it ended: boom"

      reading = make_ref()
      state = %{state | conductor_owed_read: true, tracker_tasks: %{reading => %{kind: :conductor_owed, issue_ids: []}}}
      {:noreply, state} = Orchestrator.handle_info({:DOWN, reading, :process, self(), :killed}, state)
      refute state.conductor_owed_read
    end
  end

  # What the ticket reads now, as `/api/v1/state` serves it, and its `situation.changed` as the recorder writes it.
  defp shown(state, %Issue{id: issue_id}) do
    live = Situation.live_facts(snapshot_of(state))
    record = RunStore.get_ticket_state(issue_id)
    _written_or_unchanged = Situation.sync(record, live)
    Situation.read(record, live)
  end

  # The Conductor turn the orchestrator started on the ticket, once its own task (which no provider takes) ended.
  defp turn_in_flight(state) do
    assert [{ref, %{kind: :tree_turn}}] = Map.to_list(state.tracker_tasks)
    assert_receive {^ref, {:tracker_task_result, _owed}}, 5_000
    ref
  end

  # Runs the turns the ticket is owed now, and what it read during each, by junction.
  defp conduct(state, ticket) do
    test = self()

    turn = fn %{junction: junction}, _issue, _run_id, _prompt ->
      send(test, {:conducted, junction, shown(state, ticket)})
      {:ok, [Jason.encode!(turn_answer(junction))], 10}
    end

    {Message.tend(ticket.id, turn_opts(turn)), conducted()}
  end

  defp turn_opts(turn), do: [settings: %Schema.Conductor{enabled: true}, turn: turn, worker_host: "elsewhere", start: fn task -> task.() end, running: fn _id -> nil end]

  defp conducted do
    receive do
      {:conducted, junction, situation} -> [{junction, situation} | conducted()]
    after
      0 -> []
    end
  end

  defp turn_answer("grooming") do
    check = %{"kind" => "outcome", "statement" => "The filter survives a reload.", "type" => "test"}
    plan = %{"shape" => "single", "layers" => ["logic"], "summary" => "The list keeps its filter.", "text" => "Store it.", "checks" => [check], "size" => %{"tokens" => 1, "runs" => 1}}
    %{"plan" => plan, "update" => "One small change."}
  end

  defp turn_answer("plan_trace") do
    segment = %{"id" => "p1", "name" => "The list", "where" => "the app", "exists" => "yes", "evidence" => "read", "owner" => "c1", "tested_by" => "a test"}
    %{"segments" => [segment], "gaps" => []}
  end

  defp turn_answer("message"), do: %{"update" => "The plan holds it already."}

  describe "a repository's pause (TP-1237)" do
    @focus "focusing on Symphony this week"

    setup ctx do
      write_skipped_workflow!(ctx,
        repos: [
          [key: "default", workflow: Workflow.workflow_file_path(), team: "Test"],
          [key: "hub", workflow: Workflow.workflow_file_path(), team: "HUB"]
        ]
      )

      on_exit(fn -> Pauses.clear({:repository, "hub"}) end)
      :ok
    end

    test "skips the paused repository's candidates with the Director's reason while another repository's dispatch; resume dispatches them" do
      hub = issue("hub-todo", "HUB-1", "Todo", repo_key: "hub", priority: 1)
      own = issue("own-todo", "MT-OWN", "Todo")
      tracked([hub, own])

      reply = call({:pause_repository, "hub", @focus}, orchestrator_state())
      assert {:reply, {:ok, %{repo_key: "hub", pause: %{since: since}}}, state} = reply

      state = Orchestrator.dispatch_chosen_issues_for_test([hub, own], state)

      assert Map.has_key?(state.running, "own-todo")
      refute Map.has_key?(state.running, "hub-todo")
      at = Calendar.strftime(since, "%Y-%m-%d %H:%M UTC")
      assert %{repo_key: "hub", reason: reason, rule: :repository_pause} = state.dispatch_skipped["hub-todo"]
      assert reason == "the repository is paused by you since #{at}: #{@focus}"
      refute Orchestrator.should_dispatch_issue_for_test(hub, orchestrator_state())

      # The state payload reads each configured repository's pause from its record.
      assert [%{repo_key: "default", pause: nil}, %{repo_key: "hub", pause: %{reasons: [%{kind: :person, text: @focus}]}}] =
               snapshot_of(state).repositories

      assert {:reply, {:ok, %{repo_key: "hub", pause: nil}}, _state} = call({:resume_repository, "hub"}, orchestrator_state())
      state = Orchestrator.dispatch_chosen_issues_for_test([hub], orchestrator_state())
      assert Map.has_key?(state.running, "hub-todo")
      refute Map.has_key?(state.dispatch_skipped, "hub-todo")
    end

    test "a repository Symphony isn't configured with can't be paused or resumed" do
      for message <- [{:pause_repository, "nope", nil}, {:resume_repository, "nope"}] do
        assert {:reply, {:error, :repository_not_found}, _state} = call(message, orchestrator_state())
      end

      refute Pauses.paused?({:repository, "nope"})
    end

    test "a running ticket of a paused repository finishes its run and is not dispatched again" do
      hub = issue("hub-running", "HUB-2", "In Progress", repo_key: "hub")
      tracked([hub])
      {:reply, {:ok, _status}, _state} = call({:pause_repository, "hub", @focus}, orchestrator_state())

      # Its run ended and asked for a continuation: the claim is released instead.
      state = %{orchestrator_state() | claimed: MapSet.new(["hub-running"])}
      metadata = %{identifier: "HUB-2", repo_key: "hub", continuation: true, delay_type: :continuation}

      fetcher = fn ["hub-running"] -> {:ok, [hub]} end
      result = fn -> Orchestrator.handle_retry_issue_for_test(state, "hub-running", 1, metadata, fetcher) end
      log = capture_log(fn -> send(self(), {:result, result.()}) end)

      assert_received {:result, {:noreply, state}}
      assert state.running == %{}
      assert state.retry_attempts == %{}
      refute MapSet.member?(state.claimed, "hub-running")
      assert log =~ "Not dispatching issue_id=hub-running issue_identifier=HUB-2 again: the repository is paused by you"

      # The next poll lists it as skipped with the pause's line.
      state = Orchestrator.dispatch_chosen_issues_for_test([hub], state)
      assert state.dispatch_skipped["hub-running"].reason =~ "the repository is paused by you since"
    end

    test "through the orchestrator: the retry is released, the pause survives a restart and resume asks for a tick" do
      hub = issue("hub-retry", "HUB-3", "In Progress", repo_key: "hub", team: %{key: "HUB"})
      tracked([hub])
      assert Orchestrator.pause_repository("hub", @focus) == :unavailable
      assert Orchestrator.resume_repository("hub") == :unavailable

      pid = start_orchestrator(:RepositoryPauseOrchestrator)
      assert {:ok, %{repo_key: "hub", pause: %{}}} = Orchestrator.pause_repository(pid, "hub", @focus)

      stop_process(pid)
      pid = start_orchestrator(:RepositoryPauseRestarted)

      assert %{repositories: [%{repo_key: "default", pause: nil}, %{repo_key: "hub", pause: %{}}]} =
               Orchestrator.snapshot(pid, 5_000)

      retry_token = make_ref()

      :sys.replace_state(pid, fn state ->
        retry = %{attempt: 1, timer_ref: nil, retry_token: retry_token, due_at_ms: 0, identifier: "HUB-3", repo_key: "hub"}
        %{state | retry_attempts: %{"hub-retry" => retry}, claimed: MapSet.put(state.claimed, "hub-retry")}
      end)

      send(pid, {:retry_issue, "hub-retry", retry_token})
      wait_until(pid, &(not MapSet.member?(&1.claimed, "hub-retry") and &1.retry_attempts == %{}))
      assert :sys.get_state(pid).running == %{}

      assert {:ok, %{repo_key: "hub", pause: nil}} = Orchestrator.resume_repository(pid, "hub")
      refute Pauses.paused?({:repository, "hub"})
    end

    defp call(message, state), do: Orchestrator.handle_call(message, {self(), make_ref()}, state)

    defp start_orchestrator(name) do
      {:ok, pid} = Orchestrator.start_link(name: Module.concat(__MODULE__, name))
      on_exit(fn -> stop_process(pid) end)
      wait_until(pid, &(is_nil(&1.repo_poll_task_ref) and not &1.poll_check_in_progress))
      pid
    end
  end

  defp await_issue_runs(repo_key, issue_id, tries \\ 1_000) do
    case RunStore.list_issue_runs(repo_key, issue_id) do
      [_run | _] = runs -> runs
      _none when tries > 0 -> Process.sleep(10) && await_issue_runs(repo_key, issue_id, tries - 1)
      none -> flunk("#{issue_id} was never dispatched: #{inspect(none)}")
    end
  end

  defp wait_until(pid, predicate) do
    Enum.reduce_while(1..200, nil, fn _attempt, _acc ->
      if predicate.(:sys.get_state(pid)), do: {:halt, :ok}, else: Process.sleep(10) && {:cont, nil}
    end)
  end

  defp write_skipped_workflow!(ctx, overrides \\ []) do
    write_workflow_file!(
      Workflow.workflow_file_path(),
      Keyword.merge(
        [
          tracker_terminal_states: ["Done", "Canceled"],
          workspace_root: Path.join(ctx.test_root, "workspaces"),
          agent_kind: "claude",
          agent_command: ctx.fake_claude,
          max_turns: 1,
          quality_gate: %{enabled: false}
        ],
        overrides
      )
    )
  end

  defp dispatch_with_log(issues, state) do
    dispatch = fn -> send(self(), {:state, Orchestrator.dispatch_chosen_issues_for_test(issues, state)}) end
    log = capture_log([level: :debug], dispatch)
    assert_received {:state, state}
    {state, log}
  end

  defp tracked(issues), do: Application.put_env(:symphony_elixir, :memory_tracker_issues, issues)

  defp snapshot_of(state) do
    {:reply, snapshot, _state} = Orchestrator.handle_call(:snapshot, {self(), make_ref()}, state)
    snapshot
  end

  defp record!(%Issue{} = issue) do
    :ok = RunStore.put_ticket_state(TicketState.new("default", issue.id, %{issue_identifier: issue.identifier, title: issue.title, phase: issue.state}))
  end

  defp epic(id, identifier, sub_issues) do
    issue(id, identifier, @waiting, labels: ["breakdown"], priority: 2, sub_issues: Enum.map(sub_issues, &Map.take(&1, [:id, :identifier, :state])))
  end

  defp issue(id, identifier, state, attrs \\ []) do
    struct!(
      %Issue{
        id: id,
        identifier: identifier,
        title: "Ticket #{identifier}",
        description: "Finish it",
        state: state,
        priority: 3,
        team: %{key: "Test"},
        labels: [],
        repo_key: "default",
        url: "https://example.org/issues/#{identifier}"
      },
      attrs
    )
  end

  defp run(state, %Issue{} = issue) do
    entry = %{
      pid: self(),
      ref: make_ref(),
      identifier: issue.identifier,
      issue: issue,
      run_profile: %{kind: :implementation, model: nil, effort: nil, provider: "anthropic"},
      session_id: nil,
      turn_count: 0,
      last_codex_message: nil,
      last_codex_timestamp: nil,
      last_codex_event: nil,
      started_at: DateTime.utc_now()
    }

    %{state | running: Map.put(state.running, issue.id, entry), claimed: MapSet.put(state.claimed, issue.id)}
  end

  defp orchestrator_state do
    %Orchestrator.State{
      repo_key: "default",
      max_concurrent_agents: 3,
      running: %{},
      claimed: MapSet.new(),
      codex_totals: %{input_tokens: 0, output_tokens: 0, total_tokens: 0, seconds_running: 0},
      retry_attempts: %{}
    }
  end

  # A decision request asked on the ticket, which pauses it until it is answered.
  defp ask!(issue_id, title) do
    request = %{
      title: title,
      question: title,
      why: "Only a person can say.",
      if_unanswered: "The ticket waits.",
      recommendation_reason: "It is the safe reading.",
      options: [%{label: "Yes", effect: "It goes on.", recommended: true}, %{label: "No", effect: "It stops."}]
    }

    {:ok, question} = Questions.ask({:ticket, "default", issue_id}, request, request: true)
    on_exit(fn -> RunStore.delete_ticket_state(issue_id) end)
    question
  end
end
