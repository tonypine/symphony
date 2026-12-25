defmodule SymphonyElixir.OrchestratorHostRunRestartTest do
  # A run on a host outlives Symphony's restart: the orchestrator that starts takes back every
  # ticket's run whose spec is kept, so it is the same running run after the start as before it.
  use SymphonyElixir.TestSupport

  alias SymphonyElixir.{Infrastructure, Pauses, TicketEvents}
  alias SymphonyElixir.Infrastructure.{CommandStream, Host, Store}
  alias SymphonyElixir.RemoteRuns.HostRun

  @repo_key "default"
  @started_at ~U[2026-12-09 22:40:00.000000Z]
  @last_event_at ~U[2026-12-09 22:47:00.000000Z]

  setup do
    test_root = Path.join(System.tmp_dir!(), "symphony-host-run-restart-#{System.unique_integer([:positive])}")
    File.mkdir_p!(test_root)

    write_workflow_file!(Workflow.workflow_file_path(),
      tracker_terminal_states: ["Done", "Canceled"],
      workspace_root: Path.join(test_root, "workspaces"),
      max_concurrent_agents: 2,
      quality_gate: %{enabled: false}
    )

    :ok = RunStore.clear()

    on_exit(fn ->
      Pauses.clear(:symphony)
      Application.delete_env(:symphony_elixir, :memory_tracker_issues)
      RunStore.clear()
      File.rm_rf(test_root)
    end)

    :ok
  end

  defp host!(name) do
    {:ok, %{token: token}} = Infrastructure.mint_enrolment_token("pac_owned")
    {:ok, %{host: host}} = Infrastructure.enrol_host(token, %{name: name, agent_version: "0.1.4"})
    host.id
  end

  defp report!(host_id, runs) do
    capacity = %{host_kind: "linux", slots_total: 2, slots_used: 1}
    report = %{status: "live", services: %{}, machine: %{}, capacity: capacity, runs: runs}
    {:ok, _host} = Infrastructure.report_host(host_id, report)
  end

  defp issue(id, identifier) do
    issue = %Issue{id: id, identifier: identifier, title: "Ticket #{identifier}", description: "Do it"}
    %{issue | state: "In Progress", priority: 1, labels: [], repo_key: @repo_key}
  end

  # A run of `issue` on `host_id` as a Symphony that stopped left it: its spec kept, its row in the
  # run list (`record` over the row a working run has) and its start on the ticket's record.
  defp kept_run!(%Issue{} = issue, run_id, host_id, record \\ %{}) do
    ticket = %{repo_key: @repo_key, issue_id: issue.id, identifier: issue.identifier}
    agent = %{harness: "claude", model: "opus", effort: "high"}
    spec = %{run_id: run_id, host_id: host_id, kind: "implementation", agent: agent, ticket: ticket}
    :ok = RunStore.put_run_spec(run_id, spec)
    said = %{event: :agent_text, timestamp: @last_event_at, payload: %{params: %{msg: %{content: "Writing the change."}}}}
    tokens = %{uncached_input_tokens: 10, cached_input_tokens: 20, cache_creation_input_tokens: 5, output_tokens: 7}

    row = %{
      run_id: run_id,
      repo_key: @repo_key,
      issue_id: issue.id,
      issue_identifier: issue.identifier,
      title: issue.title,
      state: issue.state,
      status: "running",
      attempt: 1,
      started_at: @started_at,
      run_kind: "implementation",
      model: "opus",
      effort: "high",
      provider: "anthropic",
      session_id: "sess-host",
      turn_count: 3,
      tokens: Map.put(tokens, :total_tokens, 42),
      transcript_buffer: [said],
      last_event: :agent_text,
      last_event_at: @last_event_at
    }

    if record != :no_row, do: :ok = RunStore.put_run(Map.merge(row, record))

    started = %{run_id: run_id, run_kind: "implementation", run_number: 2, state: issue.state}
    started = Map.merge(started, %{model: "opus", effort: "high"})
    dispatched = %{run_id: run_id, host_id: host_id, kind: "implementation"}
    {:ok, _event} = TicketEvents.record(@repo_key, issue.id, "run.dispatched", dispatched, run_id: run_id)
    {:ok, _event} = TicketEvents.record(@repo_key, issue.id, "run.started", started, run_id: run_id, at: @started_at)
    {:ok, _event} = TicketEvents.record(@repo_key, issue.id, "run.prepared", %{run_id: run_id}, run_id: run_id)
    ticket
  end

  defp orchestrator_state do
    %Orchestrator.State{
      repo_key: @repo_key,
      max_concurrent_agents: 2,
      running: %{},
      claimed: MapSet.new(),
      codex_totals: %{input_tokens: 0, output_tokens: 0, total_tokens: 0, seconds_running: 0},
      retry_attempts: %{}
    }
  end

  defp take_back(state), do: Orchestrator.take_back_host_runs_for_test(state, HostRun.kept(), self())

  defp usage(input, output), do: %{input_tokens: input, uncached_input_tokens: input, cached_input_tokens: 0, cache_creation_input_tokens: 0, output_tokens: output, total_tokens: input + output}

  defp snapshot_of(state) do
    {:reply, snapshot, _state} = Orchestrator.handle_call(:snapshot, {self(), make_ref()}, state)
    snapshot
  end

  defp run_row(run_id), do: Enum.find(RunStore.list_runs(@repo_key, :all), &(&1.run_id == run_id))

  describe "a kept run taken back" do
    test "is the same running run as before the stop: its number's run, kind, model, start, host by name, session, turns, tokens and live lines" do
      issue = issue("issue-back", "MA-9")
      kept_run!(issue, "run-back", host!("linux-vm"))

      state = take_back(orchestrator_state())

      entry = state.running["issue-back"]
      assert %{run_id: "run-back", started_at: @started_at, last_event_at: @last_event_at} = entry
      assert %{session_id: "sess-host", turn_count: 3} = entry
      assert %{kind: :implementation, model: "opus", effort: "high", provider: "anthropic"} = entry.run_profile
      assert entry.run_profile.harness == "claude"
      assert %{host_id: "hst_" <> _id, host_name: "linux-vm", setup: %{phase: "running"}} = entry.host_run
      assert %{uncached_input_tokens: 10, cached_input_tokens: 20, cache_creation_input_tokens: 5} = entry
      assert %{output_tokens: 7, total_tokens: 42, codex_input_tokens: 35} = entry
      assert %Issue{id: "issue-back", identifier: "MA-9", title: "Ticket MA-9", state: "In Progress"} = entry.issue
      assert entry.issue.repo_key == @repo_key
      assert MapSet.member?(state.claimed, "issue-back")
      assert %{"issue-back" => %{slot: 1}} = state.slot_holders

      assert [running] = snapshot_of(state).running
      assert %{issue_id: "issue-back", run_id: "run-back", started_at: @started_at, total_tokens: 42} = running
      assert %{turn_count: 3, host_run: %{host_name: "linux-vm"}} = running
      assert [%{event: :agent_text}] = running.transcript_buffer

      # A task waits on it again, and what its agent reports from now on reaches the orchestrator.
      eventually(fn -> HostRun.awaited?("run-back") end)
      :ok = HostRun.notify_activity("run-back", %{event: :agent_text, timestamp: DateTime.utc_now(), payload: %{}})
      assert_receive {:codex_worker_update, "issue-back", %{event: :agent_text}}
    end

    # MA-39, 2026-12-25: the next count of a turn that went on through a restart was added whole.
    test "adds only what its agent spent since the stop, the count it was in going on, and a new count whole" do
      issue = issue("issue-tokens", "MA-15")
      kept_run!(issue, "run-tokens", host!("linux-vm"), %{tokens: nil, reported_tokens: nil})

      told = fn state, usage, series ->
        payload = %{method: "token_count", usage: usage}
        counted = %{event: :token_count, usage: usage, usage_series: series, payload: payload}
        update = Map.put(counted, :timestamp, DateTime.utc_now())
        {:noreply, state} = Orchestrator.handle_info({:codex_worker_update, "issue-tokens", update}, state)
        state
      end

      before = orchestrator_state() |> take_back() |> told.(usage(100, 20), 7) |> told.(usage(1_000, 200), 8)
      assert %{total_tokens: 1_320, uncached_input_tokens: 1_100, output_tokens: 220} = before.running["issue-tokens"]
      # The orchestrator that stops writes the run's row as it last stood (its writes are on a cadence).
      {:noreply, _stopped} = Orchestrator.handle_info({:run_step, "issue-tokens", {:machine, %{id: "tests"}}}, before)
      Process.exit(before.running["issue-tokens"].pid, :kill)

      state = take_back(orchestrator_state())
      assert %{total_tokens: 1_320} = state.running["issue-tokens"]

      state = told.(state, usage(1_050, 230), 8)
      assert %{total_tokens: 1_400, uncached_input_tokens: 1_150, output_tokens: 250} = state.running["issue-tokens"]
      assert %{total_tokens: 80} = state.codex_totals

      state = told.(state, usage(40, 10), 9)
      assert %{total_tokens: 1_450} = state.running["issue-tokens"]
    end

    test "can be stopped, which stops it on its host, and cannot be started" do
      issue = issue("issue-stop", "MA-10")
      host_id = host!("linux-vm")
      kept_run!(issue, "run-stop", host_id)
      Application.put_env(:symphony_elixir, :memory_tracker_issues, [issue])
      state = take_back(orchestrator_state())
      from = {self(), make_ref()}

      start = Orchestrator.handle_call({:start_issue, issue, nil}, from, state)
      assert {:reply, {:error, {:start_refused, "A run is already working on it."}}, ^state} = start

      assert {:reply, {:ok, %{stopped: true}}, stopped} = Orchestrator.handle_call({:stop_running, "MA-10"}, from, state)
      refute Map.has_key?(stopped.running, "issue-stop")
      assert CommandStream.pending?(host_id, "run-stop", "run.stop")
      assert %{status: "stopped"} = run_row("run-stop")
    end

    test "ends through its task as any run's end does" do
      issue = issue("issue-end", "MA-11")
      kept_run!(issue, "run-end", host!("linux-vm"))
      Application.put_env(:symphony_elixir, :memory_tracker_issues, [issue])
      state = take_back(orchestrator_state())
      %{ref: ref, pid: pid} = state.running["issue-end"]

      eventually(fn -> HostRun.awaited?("run-end") end)
      :ok = HostRun.notify_end("run-end", :decided)
      assert_receive {:DOWN, ^ref, :process, ^pid, :normal}

      {:noreply, ended} = Orchestrator.handle_info({:DOWN, ref, :process, pid, :normal}, state)
      refute Map.has_key?(ended.running, "issue-end")
      assert %{status: "success", ended_at: %DateTime{}} = run_row("run-end")
      ended_events = RunStore.list_ticket_events("issue-end", types: ["run.ended"])
      assert [%{payload: %{run_id: "run-end", run_number: 2}}] = ended_events
    end

    test "whose row a Symphony before this one ended at its restart reads running again" do
      issue = issue("issue-reopen", "MA-12")
      ended = %{status: "failure", error: RunStore.restart_error(), ended_at: @last_event_at}
      kept_run!(issue, "run-reopen", host!("linux-vm"), Map.merge(ended, %{tokens: nil, transcript_buffer: nil, last_event_at: nil}))

      state = take_back(orchestrator_state())

      assert %{run_id: "run-reopen", total_tokens: 0, last_event_at: @started_at} = state.running["issue-reopen"]
      assert %{status: "running", ended_at: nil, error: nil} = run_row("run-reopen")
    end

    test "is left to the dispatch gate, which a Start does not pass, when nothing says what it started as" do
      rowless = issue("issue-rowless", "MA-13")
      odd = issue("issue-odd", "MA-14")
      host_id = host!("linux-vm")
      kept_run!(rowless, "run-rowless", host_id, :no_row)
      kept_run!(odd, "run-odd", host_id, %{run_kind: "polish"})
      state = orchestrator_state()

      log = capture_log(fn -> assert take_back(state) == state end)
      assert log =~ "The run on a host was not taken back: issue_id=issue-rowless run_id=run-rowless"
      assert log =~ ":no_run_record"
      assert log =~ "{:unknown_run_kind, \"polish\"}"

      unread = fn -> run_store_table_unreadable(:symphony_run_store_runs, fn -> take_back(state) end) end
      log = capture_log(fn -> assert unread.() == state end)
      assert log =~ ":run_records_unread"

      Application.put_env(:symphony_elixir, :memory_tracker_issues, [rowless])
      start = Orchestrator.handle_call({:start_issue, rowless, nil}, {self(), make_ref()}, state)
      assert {:reply, {:error, {:start_refused, "Its run is working on a host."}}, ^state} = start
    end
  end

  describe "Symphony's start" do
    test "takes back the kept run its host still reports, and ends lost through its task the one its host reports gone" do
      live = issue("issue-live", "MA-20")
      gone = issue("issue-gone", "MA-21")
      host_id = host!("linux-vm")
      kept_run!(live, "run-live", host_id)
      kept_run!(gone, "run-gone", host_id)
      file_tickets!([live, gone])
      Application.put_env(:symphony_elixir, :memory_tracker_issues, [live, gone])
      # The stop of a Symphony is the state the next one starts from: nothing is dispatched here.
      {:ok, _pause} = Pauses.set(:symphony, Pauses.dispatch_reason("restart test"))
      capture_log(fn -> report!(host_id, [%{run_id: "run-live", runner_gone: false}]) end)
      reported = [%{"run_id" => "run-live", "runner_gone" => false}, %{"run_id" => "run-gone", "runner_gone" => true}]
      stored = %{last_report: %{"runs" => reported}}

      {:ok, _host, []} =
        Store.write(fn ->
          with {:ok, host} <- Store.update(Host, host_id, stored, DateTime.utc_now()), do: {:ok, host, []}
        end)

      log =
        capture_log(fn ->
          {:ok, pid} = Orchestrator.start_link(name: Module.concat(__MODULE__, :Restarted))
          on_exit(fn -> if Process.alive?(pid), do: GenServer.stop(pid) end)

          eventually(fn -> not Map.has_key?(:sys.get_state(pid).running, "issue-gone") end)
          state = :sys.get_state(pid)
          send(self(), {:state, state})
        end)

      assert_received {:state, state}
      live_entry = state.running["issue-live"]
      assert %{run_id: "run-live", started_at: @started_at, host_run: %{host_name: "linux-vm"}} = live_entry
      assert %{status: "running"} = run_row("run-live")
      assert HostRun.awaited?("run-live")
      assert RunStore.list_ticket_events("issue-live", types: ["run.ended", "run.finished"]) == []

      # The run its host reports gone ended lost, and its end came through the orchestrator's task.
      assert log =~ "Run run-gone on host #{host_id} is lost"
      assert [%{payload: %{outcome: "lost"}}] = RunStore.list_ticket_events("issue-gone", types: ["run.finished"])
      assert [%{payload: %{run_id: "run-gone"}}] = RunStore.list_ticket_events("issue-gone", types: ["run.ended"])
      assert RunStore.get_run_spec("run-gone") == nil
      assert %{status: "failure"} = run_row("run-gone")
    end
  end
end
