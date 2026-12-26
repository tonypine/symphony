defmodule SymphonyElixir.OrchestratorUsageReadingsTest do
  # A run's `rate_limit_event` goes from the Claude harness's event stream, through the run's hook,
  # to the orchestrator, which stores it in the history with the run that reported it (TP-1685).
  use SymphonyElixir.TestSupport

  alias SymphonyElixir.ClaudeCode.AppServer, as: ClaudeAppServer
  alias SymphonyElixir.Harnesses.EventStream
  alias SymphonyElixir.{ProviderUsage, UsageReadingFiles, UsageReadings}

  setup do
    test_root = Path.join(System.tmp_dir!(), "symphony-usage-readings-#{System.unique_integer([:positive])}")
    File.mkdir_p!(test_root)
    :ok = RunStore.clear()

    on_exit(fn ->
      Application.delete_env(:symphony_elixir, :memory_tracker_issues)
      RunStore.clear()
      File.rm_rf(test_root)
    end)

    write_workflow_file!(Workflow.workflow_file_path(), workspace_root: Path.join(test_root, "workspaces"), agent_kind: "claude", max_turns: 1)
    %{test_root: test_root}
  end

  defp start_orchestrator do
    # Its own usage reader, which reads nothing: the shared one keeps the latest windows other tests read.
    reader = Module.concat(__MODULE__, "Reader#{System.unique_integer([:positive])}")
    start_supervised!({SymphonyElixir.ProviderUsage, name: reader, reader: fn _provider -> {:error, :no_key} end})
    name = Module.concat(__MODULE__, "Orchestrator#{System.unique_integer([:positive])}")
    {:ok, pid} = Orchestrator.start_link(name: name, provider_usage: reader)

    on_exit(fn ->
      try do
        if Process.alive?(pid), do: GenServer.stop(pid)
      catch
        :exit, _reason -> :ok
      end
    end)

    # The boot poll stops any run the memory tracker does not list: wait for it before faking one.
    wait_until(fn ->
      state = :sys.get_state(pid)
      poll_idle? = not state.poll_check_in_progress and is_nil(state.repo_poll_task_ref)
      poll_idle? and is_nil(state.startup_workspace_lifecycle_task_ref)
    end)

    pid
  end

  defp start_run!(pid, %Issue{} = issue) do
    worker_pid = spawn(fn -> receive do: (:finish -> :ok) end)

    entry = %{
      pid: worker_pid,
      ref: Process.monitor(worker_pid),
      run_id: "run-#{issue.id}",
      identifier: issue.identifier,
      issue: issue,
      worker_host: nil,
      workspace_path: "/tmp/workspaces/#{issue.identifier}",
      session_id: nil,
      last_codex_message: nil,
      last_codex_timestamp: nil,
      last_codex_event: nil,
      codex_input_tokens: 0,
      codex_output_tokens: 0,
      codex_total_tokens: 0,
      turn_count: 0,
      retry_attempt: 0,
      repo_key: Config.repo_key!(),
      started_at: DateTime.utc_now(),
      run_profile: %{kind: :work, provider: "anthropic", model: "claude-opus-5-5", effort: "high"}
    }

    :sys.replace_state(pid, fn state ->
      %{state | running: Map.put(state.running, issue.id, entry), claimed: MapSet.put(state.claimed, issue.id)}
    end)

    on_exit(fn -> send(worker_pid, :finish) end)
  end

  # The turn as the Claude harness reads it: the run's lines on stdout, parsed and streamed to the
  # run's own hook, which forwards each message to the orchestrator.
  defp stream_turn(lines, on_message) do
    script = Enum.map_join(lines, "; ", &"printf '%s\\n' '#{&1}'") <> "; exit 0"
    port = Port.open({:spawn_executable, "/bin/sh"}, [:binary, :exit_status, {:line, 4096}, args: ["-c", script]])
    EventStream.read(port, on_message, 10_000, 0, parse: &ClaudeAppServer.parse_event/1, provider: "anthropic", label: "Claude")
  end

  defp wait_until(fun, timeout_ms \\ 15_000), do: do_wait_until(fun, System.monotonic_time(:millisecond) + timeout_ms)

  defp do_wait_until(fun, deadline) do
    if fun.() do
      :ok
    else
      if System.monotonic_time(:millisecond) > deadline, do: flunk("condition not met in time")
      Process.sleep(25)
      do_wait_until(fun, deadline)
    end
  end

  @allowed ~s({"type":"rate_limit_event","rate_limit_info":{"status":"allowed_warning","resetsAt":1764590400,"rateLimitType":"seven_day","utilization":0.83456},"session_id":"sess-1"})
  @result ~s({"type":"result","subtype":"success","is_error":false,"num_turns":1,"result":"Done.","session_id":"sess-1","usage":{"input_tokens":1,"output_tokens":1}})

  test "a run's rate_limit_event is stored with its time, window, raw utilization and the run that reported it" do
    pid = start_orchestrator()
    issue = %Issue{id: "issue-reading", identifier: "TP-1685", title: "Readings", state: "In Progress", labels: []}
    start_run!(pid, issue)
    before = DateTime.utc_now()

    # The same reading twice in one turn: both are kept.
    assert {:ok, _result} = stream_turn([@allowed, @allowed, @result], AgentRunner.codex_message_handler(pid, issue))
    :sys.get_state(pid)

    run = %{id: "run-issue-reading", ticket_id: "issue-reading", ticket: "TP-1685", kind: "work", model: "claude-opus-5-5", effort: "high"}

    assert [first, second] = UsageReadingFiles.list()

    for reading <- [first, second] do
      assert %{provider: "anthropic", window: "seven_day", utilization: 0.83456, status: "allowed_warning", resets_at: ~U[2025-12-01 12:00:00Z], run: ^run} = reading
      assert DateTime.compare(reading.received_at, before) in [:gt, :eq]
    end

    assert DateTime.compare(first.received_at, second.received_at) in [:lt, :eq]
    # The latest window is still the orchestrator's own, as before.
    assert %{{"anthropic", "seven_day"} => %{utilization: 0.83456}} = :sys.get_state(pid).usage_windows
  end

  test "a start shows the windows last read before it, but for one that reset since" do
    now = DateTime.utc_now()
    read = %{received_at: DateTime.add(now, -60), provider: "anthropic", window: "seven_day", utilization: 0.96, resets_at: DateTime.add(now, 3600), status: "allowed_warning", run: nil}
    :ok = UsageReadings.record(%{read | received_at: DateTime.add(now, -120), utilization: 0.95}, nil)
    :ok = UsageReadings.record(read, nil)
    :ok = UsageReadings.record(%{read | window: "five_hour", resets_at: DateTime.add(now, -30)}, nil)

    pid = start_orchestrator()

    assert %{usage_windows: %{{"anthropic", "seven_day"} => %{utilization: 0.96}} = windows, provider_usage: reader} = :sys.get_state(pid)
    refute is_map_key(windows, {"anthropic", "five_hour"})
    assert %{"seven_day" => %{utilization: 0.96, status: "allowed_warning"}} = ProviderUsage.latest("anthropic", server: reader)
  end

  test "a reading for a ticket with no run in flight is stored with no run" do
    pid = start_orchestrator()
    reading = %{received_at: ~U[2026-12-01 10:00:00Z], provider: "anthropic", window: "five_hour", utilization: 1.0, resets_at: nil, status: "rejected", run: nil}

    send(pid, {:codex_worker_update, "issue-gone", {:usage_reading, reading}})
    :sys.get_state(pid)

    assert UsageReadingFiles.list() == [reading]
  end
end
