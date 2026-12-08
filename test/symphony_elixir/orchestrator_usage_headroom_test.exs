defmodule SymphonyElixir.OrchestratorUsageHeadroomTest do
  use SymphonyElixir.TestSupport

  alias SymphonyElixir.{Notifications, Pauses, UsageLimit}

  @anthropic {"anthropic", :all}

  setup do
    test_root = Path.join(System.tmp_dir!(), "symphony-usage-headroom-#{System.unique_integer([:positive])}")
    fake_claude = Path.join(test_root, "fake-claude")
    File.mkdir_p!(test_root)

    File.write!(fake_claude, """
    #!/bin/sh
    cat > /dev/null
    printf '%s\\n' '{"type":"system","subtype":"init","session_id":"sess-headroom","cwd":"/tmp","tools":[],"mcp_servers":[{"name":"symphony","status":"connected"}],"model":"claude-opus-5-5","permissionMode":"default","apiKeySource":"env"}'
    printf '%s\\n' '{"type":"result","subtype":"success","duration_ms":5,"duration_api_ms":4,"is_error":false,"num_turns":1,"result":"Done.","session_id":"sess-headroom","total_cost_usd":0.0,"usage":{"input_tokens":1,"output_tokens":1,"cache_creation_input_tokens":0,"cache_read_input_tokens":0}}'
    exit 0
    """)

    File.chmod!(fake_claude, 0o755)

    # A fixed instant, so a reset an hour ahead stays on the same day whatever the wall clock says.
    now = ~U[2026-10-03 12:00:00Z]
    {:ok, clock} = Agent.start_link(fn -> now end)

    on_exit(fn ->
      Application.delete_env(:symphony_elixir, :memory_tracker_issues)
      RunStore.put_usage_limits(%{})
      RunStore.put_headroom_lifts(%{})
      File.rm_rf(test_root)
    end)

    %{test_root: test_root, fake_claude: fake_claude, now: now, clock: clock}
  end

  defp write_headroom_workflow!(ctx, overrides \\ []) do
    write_workflow_file!(
      Workflow.workflow_file_path(),
      Keyword.merge(
        [
          workspace_root: Path.join(ctx.test_root, "workspaces"),
          agent_kind: "claude",
          agent_command: ctx.fake_claude,
          max_turns: 1,
          tracker_active_states: ["Todo", "In Progress", "Rework", "Merging"],
          execution_providers: %{anthropic: %{reserve: 0.9}}
        ],
        overrides
      )
    )
  end

  defp start_orchestrator(ctx, name, opts \\ []) do
    clock = ctx.clock
    {:ok, pid} = Orchestrator.start_link([name: Module.concat(__MODULE__, name), clock: fn -> Agent.get(clock, & &1) end] ++ opts)

    on_exit(fn ->
      try do
        if Process.alive?(pid), do: GenServer.stop(pid)
      catch
        :exit, _reason -> :ok
      end
    end)

    await_boot_poll(pid)
    pid
  end

  # The boot tick starts an async poll whose running-state refresh stops any run the memory
  # tracker does not list. Wait for it to finish so it cannot end the runs `start_run!` fakes.
  defp await_boot_poll(pid) do
    wait_until(fn ->
      state = :sys.get_state(pid)
      poll_idle? = not state.poll_check_in_progress and is_nil(state.repo_poll_task_ref)
      poll_idle? and is_nil(state.startup_workspace_lifecycle_task_ref)
    end)
  end

  defp set_clock(ctx, %DateTime{} = now), do: Agent.update(ctx.clock, fn _ -> now end)

  defp issue(id, identifier, attrs \\ %{}) do
    struct!(
      %Issue{
        id: id,
        identifier: identifier,
        title: "Headroom #{identifier}",
        description: "Leave room for interactive sessions",
        state: "In Progress",
        team: %{key: "Test"},
        labels: [],
        url: "https://example.org/issues/#{identifier}"
      },
      attrs
    )
  end

  defp start_run!(pid, %Issue{} = issue, attrs \\ %{}) do
    worker_pid = spawn(fn -> receive do: (:finish -> :ok) end)
    worker_ref = Process.monitor(worker_pid)

    entry = %{
      pid: worker_pid,
      ref: worker_ref,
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
      started_at: DateTime.utc_now()
    }

    entry = Map.merge(entry, attrs)

    :sys.replace_state(pid, fn state ->
      %{state | running: Map.put(state.running, issue.id, entry), claimed: MapSet.put(state.claimed, issue.id)}
    end)

    on_exit(fn -> send(worker_pid, :finish) end)
    {worker_pid, worker_ref}
  end

  defp warning_update(utilization, resets_at, status \\ "allowed_warning") do
    %{
      event: :notification,
      timestamp: DateTime.utc_now(),
      payload: "rate_limit five_hour #{status}",
      usage_windows: %{"five_hour" => %{status: status, resets_at: resets_at, utilization: utilization}}
    }
  end

  defp headroom_hold(ctx, attrs \\ %{}) do
    Map.merge(
      %{
        provider: "anthropic",
        scope: :all,
        reason: "claude_usage_headroom",
        window: "five_hour",
        since: ctx.now,
        resets_at: DateTime.add(ctx.now, 3600),
        resume_at: DateTime.add(ctx.now, 3720),
        source: :rate_limit_event,
        phase: :headroom,
        canary_issue_id: nil,
        issue_identifier: "MT-RUNNING",
        utilization: 0.92,
        reserve: 0.9
      },
      attrs
    )
  end

  # A retry reads its issue again in a task; the state is read once its answer is handled.
  defp retry_handled_state(pid) do
    wait_until(fn ->
      state = :sys.get_state(pid)
      state.tracker_tasks == %{} and state
    end)
  end

  defp wait_until(fun, timeout_ms \\ 15_000) do
    deadline = System.monotonic_time(:millisecond) + timeout_ms
    do_wait_until(fun, deadline)
  end

  defp do_wait_until(fun, deadline) do
    case fun.() do
      falsy when falsy in [nil, false, []] ->
        if System.monotonic_time(:millisecond) > deadline, do: flunk("condition not met in time")
        Process.sleep(25)
        do_wait_until(fun, deadline)

      value ->
        value
    end
  end

  test "crossing the threshold holds new runs, leaves the running one alone and lets landing runs through", ctx do
    write_headroom_workflow!(ctx)
    pid = start_orchestrator(ctx, :CrossingOrchestrator)
    running = issue("issue-headroom-running", "MT-RUNNING")
    start_run!(pid, running)
    :ok = Notifications.subscribe()
    resets_at = DateTime.add(ctx.now, 3600)
    resume_at = DateTime.add(ctx.now, 3720)

    log =
      capture_log(fn ->
        send(pid, {:codex_worker_update, running.id, warning_update(0.92, resets_at)})
        # The same window reported higher raises the held utilization; reported again it changes nothing.
        send(pid, {:codex_worker_update, running.id, warning_update(0.93, resets_at)})
        send(pid, {:codex_worker_update, running.id, warning_update(0.93, resets_at)})
        :sys.get_state(pid)
      end)

    assert log =~
             "Usage limit headroom hold provider=anthropic utilization=0.92 reserve=0.9 scope=all window=five_hour " <>
               "resets_at=#{DateTime.to_iso8601(resets_at)} resume_at=#{DateTime.to_iso8601(resume_at)} issue_identifier=MT-RUNNING"

    assert log =~ "Usage limit headroom hold provider=anthropic utilization=0.93 reserve=0.9"
    assert length(String.split(log, "Usage limit headroom hold")) == 3

    state = :sys.get_state(pid)

    assert %{phase: :headroom, reason: "claude_usage_headroom", resume_at: ^resume_at, utilization: 0.93, reserve: 0.9} =
             state.usage_limits[@anthropic]

    assert is_reference(state.usage_limit_timers[@anthropic])
    assert %{@anthropic => %{phase: :headroom}} = RunStore.get_usage_limits()
    assert Map.has_key?(state.running, running.id)

    refute Orchestrator.should_dispatch_issue_for_test(issue("issue-headroom-new", "MT-NEW"), state)
    assert Orchestrator.should_dispatch_issue_for_test(issue("issue-headroom-land", "MT-LAND", %{state: "Merging"}), state)

    assert_receive {:notification_event, %Notifications.Event{event: "usage_limit_headroom"} = event}, 1_000
    assert event.issue_identifier == "MT-RUNNING"

    assert event.reason ==
             "Anthropic at its 90% reserve: holding new runs (Claude 5-hour limit at 92%) until #{DateTime.to_iso8601(resume_at)}"

    refute_receive {:notification_event, %Notifications.Event{event: "usage_limit_" <> _}}, 100

    # Landing runs still go out, so dispatch stays active with the hold listed.
    snapshot = GenServer.call(pid, :snapshot)
    assert [%{phase: :headroom, utilization: 0.93}] = snapshot.usage_limits
    assert %{active?: true, blockers: [blocker]} = snapshot.dispatch_state
    assert %{kind: :usage_limit, phase: :headroom, resume_at: ^resume_at} = blocker
    assert UsageLimit.banner(hd(snapshot.usage_limits), ctx.now, to_local: & &1) == "Holding new runs: Anthropic at its 90% reserve, resets ~13:00"
  end

  test "below the reserve, a refused window or no reserve holds nothing", ctx do
    resets_at = DateTime.add(ctx.now, 3600)
    running = issue("issue-headroom-off", "MT-OFF")

    for {name, overrides, update} <- [
          {:BelowOrchestrator, [], warning_update(0.89, resets_at)},
          {:RejectedOrchestrator, [], warning_update(0.95, resets_at, "rejected")},
          {:NullOrchestrator, [execution_providers: nil], warning_update(0.99, resets_at)}
        ] do
      write_headroom_workflow!(ctx, overrides)
      pid = start_orchestrator(ctx, name)
      start_run!(pid, running)
      send(pid, {:codex_worker_update, running.id, update})
      state = :sys.get_state(pid)

      assert state.usage_limits == %{}
      assert Orchestrator.should_dispatch_issue_for_test(issue("issue-headroom-other", "MT-OTHER"), state)
      GenServer.stop(pid)
    end
  end

  test "a pause in place is left alone, and a pause over a headroom hold replaces it as a new pause", ctx do
    write_headroom_workflow!(ctx)
    pid = start_orchestrator(ctx, :PauseOrchestrator)
    running = issue("issue-headroom-pause", "MT-PAUSE")
    {worker_pid, worker_ref} = start_run!(pid, running)
    paused = %{headroom_hold(ctx) | phase: :paused, reason: "claude_usage_limit", resume_at: DateTime.add(ctx.now, 600)}
    :sys.replace_state(pid, &%{&1 | usage_limits: %{@anthropic => paused}})

    send(pid, {:codex_worker_update, running.id, warning_update(0.95, DateTime.add(ctx.now, 3600))})
    assert :sys.get_state(pid).usage_limits == %{@anthropic => paused}

    :sys.replace_state(pid, &%{&1 | usage_limits: %{@anthropic => headroom_hold(ctx)}})
    :ok = Notifications.subscribe()
    info = %{provider: "anthropic", window: "five_hour", scope: :all, resets_at: DateTime.add(ctx.now, 3600), utilization: 1.0, source: :rate_limit_event}

    log =
      capture_log(fn ->
        send(pid, {:DOWN, worker_ref, :process, worker_pid, {:usage_limited, info}})
        :sys.get_state(pid)
      end)

    assert log =~ "Usage limit pause provider=anthropic scope=all window=five_hour"
    assert %{phase: :paused, reason: "claude_usage_limit", since: since} = :sys.get_state(pid).usage_limits[@anthropic]
    assert since == ctx.now
    assert_receive {:notification_event, %Notifications.Event{event: "usage_limit_paused", issue_identifier: "MT-PAUSE"}}, 1_000

    # A held run's retry names the headroom hold until the pause replaced it.
    held = issue("issue-headroom-held", "MT-HELD")
    state = %{:sys.get_state(pid) | usage_limits: %{@anthropic => headroom_hold(ctx)}}

    assert {:noreply, state} =
             Orchestrator.handle_retry_issue_for_test(state, held.id, 2, %{identifier: held.identifier}, fn _ids -> {:ok, [held]} end)

    assert %{attempt: 2, delay_type: :usage_limit, usage_limit_key: @anthropic, error: error} = state.retry_attempts[held.id]
    assert error == "provider at its reserve (provider=anthropic reserve=0.9 scope=all); resuming at #{DateTime.to_iso8601(DateTime.add(ctx.now, 3720))}"
    Process.cancel_timer(state.retry_attempts[held.id].timer_ref)
  end

  test "a continuation of a run that just ended is not held", ctx do
    write_headroom_workflow!(ctx)
    pid = start_orchestrator(ctx, :ContinuationOrchestrator)
    continuing = issue("issue-headroom-continue", "MT-CONTINUE")
    tracked!([continuing])
    state = %{:sys.get_state(pid) | usage_limits: %{@anthropic => headroom_hold(ctx)}}
    metadata = %{identifier: continuing.identifier, continuation: true}

    assert {:noreply, state} = Orchestrator.handle_retry_issue_for_test(state, continuing.id, 1, metadata, fn _ids -> {:ok, [continuing]} end)

    assert Map.has_key?(state.running, continuing.id)
    refute Map.has_key?(state.retry_attempts, continuing.id)
  end

  test "a continuation deferred behind a dispatch readiness task stays a continuation and runs under the hold", ctx do
    write_headroom_workflow!(ctx, poll_interval_ms: 600_000)
    continuing = issue("issue-headroom-deferred", "MT-DEFERRED")
    # Listed after the boot poll, or it dispatches a run whose continuation replaces the planted retry.
    pid = start_orchestrator(ctx, :DeferredContinuationOrchestrator)
    tracked!([continuing])
    token = make_ref()

    :sys.replace_state(pid, fn state ->
      %{
        state
        | usage_limits: %{@anthropic => headroom_hold(ctx)},
          dispatch_readiness_tasks: %{make_ref() => %{kind: :poll, issues: []}},
          retry_attempts: %{
            continuing.id => %{attempt: 1, retry_token: token, identifier: continuing.identifier, delay_type: :continuation, repo_key: Config.repo_key!()}
          },
          claimed: MapSet.new([continuing.id])
      }
    end)

    capture_log(fn ->
      send(pid, {:retry_issue, continuing.id, token})
      state = retry_handled_state(pid)

      assert %{attempt: 1, delay_type: :continuation, retry_token: rescheduled} = state.retry_attempts[continuing.id]
      assert rescheduled != token
      refute Map.has_key?(state.slot_waiting, continuing.id)
      assert MapSet.member?(state.claimed, continuing.id)

      :sys.replace_state(pid, &%{&1 | dispatch_readiness_tasks: %{}})
      send(pid, {:retry_issue, continuing.id, rescheduled})

      wait_until(fn -> Enum.any?(RunStore.list_runs(:all), &(&1.issue_id == continuing.id)) end)
      assert %{phase: :headroom} = :sys.get_state(pid).usage_limits[@anthropic]
    end)
  end

  test "a continuation deferred behind a quality gate task stays a continuation and runs under the hold", ctx do
    write_headroom_workflow!(ctx, poll_interval_ms: 600_000)
    continuing = issue("issue-headroom-gate-deferred", "MT-GATE-DEFERRED")
    # Listed after the boot poll, or it dispatches a run whose continuation replaces the planted retry.
    pid = start_orchestrator(ctx, :GateDeferredContinuationOrchestrator)
    tracked!([continuing])
    token = make_ref()

    :sys.replace_state(pid, fn state ->
      %{
        state
        | usage_limits: %{@anthropic => headroom_hold(ctx)},
          quality_gate_tasks: %{make_ref() => :poll},
          retry_attempts: %{
            continuing.id => %{attempt: 1, retry_token: token, identifier: continuing.identifier, delay_type: :continuation, repo_key: Config.repo_key!()}
          },
          claimed: MapSet.new([continuing.id])
      }
    end)

    capture_log(fn ->
      send(pid, {:retry_issue, continuing.id, token})
      state = retry_handled_state(pid)

      assert %{attempt: 1, delay_type: :continuation, retry_token: rescheduled, error: "quality gate task already in flight; deferred"} =
               state.retry_attempts[continuing.id]

      assert rescheduled != token
      assert MapSet.member?(state.claimed, continuing.id)

      :sys.replace_state(pid, &%{&1 | quality_gate_tasks: %{}})
      send(pid, {:retry_issue, continuing.id, rescheduled})

      wait_until(fn -> Enum.any?(RunStore.list_runs(:all), &(&1.issue_id == continuing.id)) end)
      assert %{phase: :headroom} = :sys.get_state(pid).usage_limits[@anthropic]
    end)
  end

  test "a failure retry deferred behind a quality gate task does not become a continuation", ctx do
    write_headroom_workflow!(ctx, poll_interval_ms: 600_000)
    failed = issue("issue-headroom-gate-failure", "MT-GATE-FAILURE")
    # Listed after the boot poll, or it dispatches a run whose continuation replaces the planted retry.
    pid = start_orchestrator(ctx, :GateDeferredFailureOrchestrator)
    tracked!([failed])
    token = make_ref()

    :sys.replace_state(pid, fn state ->
      %{
        state
        | quality_gate_tasks: %{make_ref() => :poll},
          retry_attempts: %{failed.id => %{attempt: 2, retry_token: token, identifier: failed.identifier, repo_key: Config.repo_key!()}},
          claimed: MapSet.new([failed.id])
      }
    end)

    capture_log(fn ->
      send(pid, {:retry_issue, failed.id, token})

      assert %{attempt: 2, delay_type: nil, retry_token: rescheduled, error: "quality gate task already in flight; deferred"} =
               retry_handled_state(pid).retry_attempts[failed.id]

      assert rescheduled != token
    end)
  end

  test "the hold clears at resetsAt plus the margin without a canary and releases held runs", ctx do
    write_headroom_workflow!(ctx)
    pid = start_orchestrator(ctx, :ClearOrchestrator)
    held = issue("issue-headroom-release", "MT-RELEASE")
    state = %{:sys.get_state(pid) | usage_limits: %{@anthropic => headroom_hold(ctx)}}
    {:noreply, state} = Orchestrator.handle_retry_issue_for_test(state, held.id, 2, %{identifier: held.identifier}, fn _ids -> {:ok, [held]} end)
    :sys.replace_state(pid, fn _ -> state end)
    :ok = Notifications.subscribe()

    # A timer that fires early is armed again.
    set_clock(ctx, DateTime.add(ctx.now, 3719))
    send(pid, {:usage_limit_resume, @anthropic})
    state = :sys.get_state(pid)
    assert %{phase: :headroom} = state.usage_limits[@anthropic]
    assert is_reference(state.usage_limit_timers[@anthropic])

    set_clock(ctx, DateTime.add(ctx.now, 3720))

    log =
      capture_log(fn ->
        send(pid, {:usage_limit_resume, @anthropic})
        :sys.get_state(pid)
      end)

    state = :sys.get_state(pid)
    assert state.usage_limits == %{}
    assert RunStore.get_usage_limits() == %{}
    assert log =~ "Usage limit resumed provider=anthropic scope=all paused_for_s=3720"
    refute log =~ "Usage limit canary"
    refute Map.has_key?(state.retry_attempts, held.id)
    assert_receive {:notification_event, %Notifications.Event{event: "usage_limit_resumed", reason: "Claude 5-hour limit"}}, 1_000
  end

  test "a headroom hold survives a restart as a headroom hold", ctx do
    write_headroom_workflow!(ctx)
    :ok = RunStore.put_usage_limits(%{@anthropic => headroom_hold(ctx)})

    state = :sys.get_state(start_orchestrator(ctx, :RestartOrchestrator))

    assert %{phase: :headroom} = state.usage_limits[@anthropic]
    assert is_reference(state.usage_limit_timers[@anthropic])
  end

  # The ticket walkthrough: a fake `claude` warns at 92% of the five-hour window once, then succeeds.
  test "the running issue finishes and continues, new runs wait, and they dispatch after the reset", ctx do
    # The window resets an hour from the injected clock; the test moves the clock there.
    resets_at = DateTime.add(ctx.now, 3600)
    warned_once = Path.join(ctx.test_root, "warned-once")
    fake_claude = Path.join(ctx.test_root, "fake-claude-warning")

    File.write!(fake_claude, """
    #!/bin/sh
    cat > /dev/null
    printf '%s\\n' '{"type":"system","subtype":"init","session_id":"sess-headroom","cwd":"/tmp","tools":[],"mcp_servers":[{"name":"symphony","status":"connected"}],"model":"claude-opus-5-5","permissionMode":"default","apiKeySource":"env"}'
    if [ ! -f #{warned_once} ]; then
      touch #{warned_once}
      printf '{"type":"rate_limit_event","rate_limit_info":{"status":"allowed_warning","resetsAt":%s,"rateLimitType":"five_hour","utilization":0.92},"session_id":"sess-headroom"}\\n' #{DateTime.to_unix(resets_at)}
    fi
    printf '%s\\n' '{"type":"result","subtype":"success","duration_ms":5,"duration_api_ms":4,"is_error":false,"num_turns":1,"result":"Done.","session_id":"sess-headroom","total_cost_usd":0.0,"usage":{"input_tokens":1,"output_tokens":1,"cache_creation_input_tokens":0,"cache_read_input_tokens":0}}'
    exit 0
    """)

    File.chmod!(fake_claude, 0o755)

    write_headroom_workflow!(%{ctx | fake_claude: fake_claude},
      agent_usage_limit: %{resume_margin_seconds: 0},
      execution_providers: %{anthropic: %{reserve: 0.9}},
      tracker_active_states: ["Todo", "In Progress", "Merging"],
      poll_interval_ms: 250
    )

    first = issue("issue-headroom-walk", "MT-WALK", %{state: "Merging"})
    queued = issue("issue-headroom-queued", "MT-QUEUED", %{state: "Merging"})
    tracked!([first])
    name = Module.concat(__MODULE__, :WalkthroughOrchestrator)
    runs_for = fn issue_id -> Enum.filter(RunStore.list_runs(:all), &(&1.issue_id == issue_id)) end

    # The snapshot waits up to 15 s: under the full suite the orchestrator can be busy for over a
    # second starting a run, and a timed-out snapshot has no usage_limits key.
    capture_log(fn ->
      pid = start_orchestrator(ctx, :WalkthroughOrchestrator)

      # 1. The warning puts the hold in place and the running issue finishes normally.
      wait_until(fn -> SymphonyElixirWeb.Presenter.state_payload(name, 15_000).usage_limits != [] end)
      tracked!([first, queued])

      # 2. The state API carries the banner; the issue's continuation runs while new work waits.
      payload = SymphonyElixirWeb.Presenter.state_payload(name, 15_000)
      assert [%{phase: "headroom", reason: "claude_usage_headroom", utilization: 0.92, reserve: 0.9} = hold] = payload.usage_limits
      assert UsageLimit.banner(hold, ctx.now, to_local: & &1) == "Holding new runs: Anthropic at its 90% reserve, resets ~13:00"
      assert payload.dispatch_state.active? == true

      wait_until(fn -> length(runs_for.(first.id)) >= 2 end)
      assert Enum.all?(runs_for.(first.id), &(&1.status != "usage_limited"))
      assert :sys.get_state(pid).usage_limits != %{}
      assert runs_for.(queued.id) == []

      # 3. Past the reset the hold clears and the queued issue dispatches.
      set_clock(ctx, resets_at)
      send(pid, {:usage_limit_resume, @anthropic})
      wait_until(fn -> SymphonyElixirWeb.Presenter.state_payload(name, 15_000).usage_limits == [] end)
      wait_until(fn -> runs_for.(queued.id) != [] end)
    end)
  end

  describe "OpenCode Go's usage, read from its usage API (TP-1642)" do
    @opencode_go {"opencode-go", :all}
    @go_run %{provider: "opencode-go", model: "deepseek-v4.1-flash", fallback: nil, kind: :implementation}

    defp go_windows(ctx, weekly, status \\ "allowed") do
      %{
        "five_hour" => %{status: "allowed", utilization: 0.3, resets_at: DateTime.add(ctx.now, 2 * 3600)},
        "seven_day" => %{status: status, utilization: weekly, resets_at: DateTime.add(ctx.now, 3 * 86_400)},
        "monthly" => %{status: "allowed", utilization: 0.55, resets_at: DateTime.add(ctx.now, 20 * 86_400)}
      }
    end

    defp go_workflow!(ctx, reserves) do
      write_headroom_workflow!(ctx,
        execution_providers: reserves,
        agent_run_profiles: %{"implementation" => %{"provider" => "opencode-go", "model" => "deepseek-v4.1-flash"}}
      )
    end

    defp go_provider(pid), do: Enum.find(GenServer.call(pid, :snapshot).providers, &(&1.provider == "opencode-go"))

    test "its windows show on its provider entry, and a window at its reserve holds new runs on it until it resets", ctx do
      go_workflow!(ctx, %{anthropic: %{reserve: 0.9}, "opencode-go": %{reserve: 0.9}})
      pid = start_orchestrator(ctx, :GoReserveOrchestrator)
      new_run = issue("issue-go-new", "MT-GO-NEW")
      assert Orchestrator.should_dispatch_issue_for_test(new_run, :sys.get_state(pid))

      log =
        capture_log(fn ->
          send(pid, {:provider_usage_read, "opencode-go", {:ok, go_windows(ctx, 0.92)}})
          :sys.get_state(pid)
        end)

      state = :sys.get_state(pid)
      resets_at = DateTime.add(ctx.now, 3 * 86_400)

      assert %{phase: :headroom, provider: "opencode-go", window: "seven_day", utilization: 0.92, reserve: 0.9, resets_at: ^resets_at} =
               state.usage_limits[@opencode_go]

      refute Map.has_key?(state.usage_limits, @anthropic)
      refute Orchestrator.should_dispatch_issue_for_test(new_run, state)
      assert log =~ "Usage limit headroom hold provider=opencode-go utilization=0.92 reserve=0.9"
      assert UsageLimit.hold_label(state.usage_limits[@opencode_go]) == "OpenCode Go at its 90% reserve: holding new runs"

      assert %{usage_windows: windows, reserve: 0.9, at_reserve: true, held: true} = go_provider(pid)

      assert windows == [
               %{name: "five_hour", utilization: 0.3, resets_at: DateTime.add(ctx.now, 2 * 3600)},
               %{name: "seven_day", utilization: 0.92, resets_at: resets_at},
               %{name: "monthly", utilization: 0.55, resets_at: DateTime.add(ctx.now, 20 * 86_400)}
             ]

      # Anthropic's own windows stay apart.
      assert Enum.find(GenServer.call(pid, :snapshot).providers, &(&1.provider == "anthropic")).usage_windows == []

      # Past the reset the hold clears and runs go out on OpenCode Go again.
      set_clock(ctx, DateTime.add(resets_at, 3600))
      send(pid, {:usage_limit_resume, @opencode_go})
      wait_until(fn -> :sys.get_state(pid).usage_limits == %{} end)
      assert Orchestrator.should_dispatch_issue_for_test(new_run, :sys.get_state(pid))
    end

    test "a used-up window holds at the reserve too; below it, or with no reserve, nothing is held", ctx do
      go_workflow!(ctx, %{"opencode-go": %{reserve: 0.9}})
      pid = start_orchestrator(ctx, :GoUsedUpOrchestrator)
      send(pid, {:provider_usage_read, "opencode-go", {:ok, go_windows(ctx, 1.0, "rejected")}})
      assert %{phase: :headroom, window: "seven_day", utilization: 1.0} = :sys.get_state(pid).usage_limits[@opencode_go]
      GenServer.stop(pid)
      # The run store keeps the hold across a restart; each case below starts from none.
      RunStore.put_usage_limits(%{})

      for {name, reserves, weekly} <- [
            {:GoBelowOrchestrator, %{"opencode-go": %{reserve: 0.9}}, 0.89},
            {:GoNoReserveOrchestrator, %{anthropic: %{reserve: 0.9}}, 1.0}
          ] do
        go_workflow!(ctx, reserves)
        pid = start_orchestrator(ctx, name)
        send(pid, {:provider_usage_read, "opencode-go", {:ok, go_windows(ctx, weekly)}})
        state = :sys.get_state(pid)

        assert state.usage_limits == %{}
        assert state.usage_windows[{"opencode-go", "seven_day"}].utilization == weekly
        assert Orchestrator.should_dispatch_issue_for_test(issue("issue-go-free", "MT-GO-FREE"), state)
        GenServer.stop(pid)
        RunStore.put_usage_limits(%{})
      end
    end

    test "a failed read keeps the last windows and holds nothing", ctx do
      go_workflow!(ctx, %{"opencode-go": %{reserve: 0.9}})
      pid = start_orchestrator(ctx, :GoFailedReadOrchestrator)
      send(pid, {:provider_usage_read, "opencode-go", {:ok, go_windows(ctx, 0.5)}})
      before = :sys.get_state(pid).usage_windows

      log =
        capture_log(fn ->
          send(pid, {:provider_usage_read, "opencode-go", {:error, {:http_status, 403}}})
          :sys.get_state(pid)
        end)

      state = :sys.get_state(pid)
      assert state.usage_windows == before
      assert state.usage_limits == %{}
      assert log =~ "Provider usage read failed; keeping the last windows provider=opencode-go"
      assert log =~ "HTTP 403"
    end

    test "it is read at boot and when a run on it ends; a working run's updates read nothing", ctx do
      test = self()
      windows = go_windows(ctx, 0.5)

      reader = fn provider ->
        send(test, {:usage_read, provider})
        if provider == "opencode-go", do: {:ok, windows}, else: {:error, :rate_limits_unavailable}
      end

      go_workflow!(ctx, %{"opencode-go": %{reserve: 0.9}})
      pid = start_orchestrator(ctx, :GoTriggersOrchestrator, provider_usage: start_reader!(reader))

      # Boot: both providers.
      assert_receive {:usage_read, "anthropic"}, 5_000
      assert_receive {:usage_read, "opencode-go"}, 5_000
      wait_until(fn -> :sys.get_state(pid).usage_windows[{"opencode-go", "five_hour"}] end)

      # A run on OpenCode Go working reads nothing.
      go = issue("issue-go-run", "MT-GO-RUN")
      {worker_pid, worker_ref} = start_run!(pid, go, %{run_profile: @go_run})
      send(pid, {:codex_worker_update, go.id, %{event: :notification, timestamp: DateTime.utc_now(), payload: "working"}})
      :sys.get_state(pid)
      refute_receive {:usage_read, _provider}, 200

      # The run ends: read at once.
      capture_log(fn ->
        send(pid, {:DOWN, worker_ref, :process, worker_pid, :normal})
        assert_receive {:usage_read, "opencode-go"}, 5_000
        :sys.get_state(pid)
      end)
    end
  end

  describe "a fresh read before a run starts (TP-1735)" do
    # The tickets these tests start are coding runs, which start on a host: the stand-in takes them.
    setup do
      SymphonyElixir.HostDispatchDouble.install()
    end

    # A reader whose reads wait for the test's answer: each read tells the test it started.
    defp gated_reader do
      test = self()

      fn provider ->
        send(test, {:usage_read, provider, self()})

        receive do
          {:answer, result} -> result
        after
          15_000 -> {:error, :timeout}
        end
      end
    end

    defp failed_read(_provider), do: {:error, :timeout}

    defp anthropic_windows(ctx, weekly) do
      %{"seven_day" => %{status: "allowed", utilization: weekly, resets_at: DateTime.add(ctx.now, 3 * 86_400)}}
    end

    # Starts the orchestrator with one ticket ready on Anthropic, right after a start with no run
    # having reported usage: the first walk finds the boot read of Anthropic still in flight, so the
    # ticket waits for it. OpenCode Go's boot read answers no key. Returns the orchestrator, the
    # ticket and the Anthropic read, which the test answers.
    defp waiting_for_read!(ctx, name) do
      write_headroom_workflow!(ctx, tracker_active_states: ["Todo", "In Progress"], poll_interval_ms: 60_000)
      ticket = issue("issue-fresh-#{name}", "MT-FRESH-#{name}", %{state: "Todo"})
      tracked!([ticket])
      pid = start_orchestrator(ctx, name, provider_usage: start_reader!(gated_reader()))

      assert_receive {:usage_read, "opencode-go", go_reader}, 5_000
      send(go_reader, {:answer, {:error, :no_key}})
      assert_receive {:usage_read, "anthropic", reader}, 5_000

      state = wait_until(fn -> Map.has_key?(:sys.get_state(pid).slot_waiting, ticket.id) and :sys.get_state(pid) end)
      assert state.slot_waiting[ticket.id].reason == "reading Anthropic's usage before the run starts"
      assert {:pending, _since} = state.usage_reads["anthropic"]
      {pid, ticket, reader}
    end

    defp runs_for(issue_id), do: Enum.filter(RunStore.list_runs(:all), &(&1.issue_id == issue_id))

    test "right after a start, a ticket whose fresh read is at the reserve is held, not started", ctx do
      capture_log(fn ->
        {pid, ticket, reader} = waiting_for_read!(ctx, :FreshHeldOrchestrator)

        # The read is in flight and the orchestrator still answers; no run starts, and a walk meanwhile
        # asks for no second read.
        assert %{running: []} = GenServer.call(pid, :snapshot)
        send(pid, :tick)
        await_boot_poll(pid)
        assert {:pending, _since} = :sys.get_state(pid).usage_reads["anthropic"]
        refute_received {:usage_read, "anthropic", _reader}
        assert runs_for(ticket.id) == []

        send(reader, {:answer, {:ok, anthropic_windows(ctx, 0.95)}})
        wait_until(fn -> :sys.get_state(pid).usage_limits[@anthropic] end)
        hold = :sys.get_state(pid).usage_limits[@anthropic]
        assert %{phase: :headroom, window: "seven_day", utilization: 0.95, reserve: 0.9} = hold
        wait_until(fn -> match?(%{rule: :usage_limit}, :sys.get_state(pid).dispatch_skipped[ticket.id]) end)
        assert runs_for(ticket.id) == []

        # A ticket the hold holds is skipped before the read check: a walk asks for no read.
        send(pid, :tick)
        await_boot_poll(pid)
        refute_receive {:usage_read, "anthropic", _reader}, 300
        assert match?(%{rule: :usage_limit}, :sys.get_state(pid).dispatch_skipped[ticket.id])
      end)
    end

    # A failure retry Symphony kept from before the restart, due at once: it comes due right after the
    # start, while the boot read of Anthropic is in flight, and waits for that read with its attempt.
    defp retry_waiting_for_read!(ctx, name) do
      write_headroom_workflow!(ctx, poll_interval_ms: 60_000)
      ticket = issue("issue-retry-#{name}", "MT-RETRY-#{name}")
      tracked!([ticket])
      due_at = DateTime.add(DateTime.utc_now(), -60, :second)
      persisted = %{repo_key: Config.repo_key!(), issue_id: ticket.id, identifier: ticket.identifier, attempt: 2, due_at: due_at, error: "agent exited: :boom"}
      :ok = RunStore.put_retry(persisted)
      on_exit(fn -> RunStore.delete_retry(persisted.repo_key, ticket.id) end)

      pid = start_orchestrator(ctx, name, provider_usage: start_reader!(gated_reader()))
      assert_receive {:usage_read, "opencode-go", go_reader}, 5_000
      send(go_reader, {:answer, {:error, :no_key}})
      assert_receive {:usage_read, "anthropic", reader}, 5_000

      waiting = wait_until(fn -> :sys.get_state(pid).slot_waiting[ticket.id] end)
      assert %{attempt: 2, reason: "reading Anthropic's usage before the run starts"} = waiting
      assert runs_for(ticket.id) == []
      {pid, ticket, reader}
    end

    test "right after a start, a retry waits for the fresh read: held at the reserve, started below it or on a failed read", ctx do
      capture_log(fn ->
        {pid, ticket, reader} = retry_waiting_for_read!(ctx, :RetryHeldOrchestrator)

        # The retry joined the read in flight: no second read.
        refute_receive {:usage_read, "anthropic", _reader}, 300

        send(reader, {:answer, {:ok, anthropic_windows(ctx, 0.95)}})
        state = wait_until(fn -> match?(%{usage_limit_key: @anthropic}, :sys.get_state(pid).retry_attempts[ticket.id]) and :sys.get_state(pid) end)
        assert %{attempt: 2} = state.retry_attempts[ticket.id]
        assert MapSet.member?(state.claimed, ticket.id)
        assert runs_for(ticket.id) == []

        # The held retry asks for no read when a walk passes it.
        send(pid, :tick)
        await_boot_poll(pid)
        refute_receive {:usage_read, "anthropic", _reader}, 300
        GenServer.stop(pid)

        # The next starts begin with no hold and no retry kept from this one.
        RunStore.put_usage_limits(%{})
        RunStore.delete_retry(Config.repo_key!(), ticket.id)

        answers = [
          {:RetryBelowOrchestrator, {:ok, anthropic_windows(ctx, 0.5)}},
          {:RetryFailedOrchestrator, {:error, :timeout}}
        ]

        for {name, answer} <- answers do
          {pid, ticket, reader} = retry_waiting_for_read!(ctx, name)
          send(reader, {:answer, answer})
          wait_until(fn -> runs_for(ticket.id) != [] end)
          assert :sys.get_state(pid).usage_limits == %{}
          GenServer.stop(pid)
        end
      end)
    end

    test "a continuation retry starts without waiting for a read", ctx do
      write_headroom_workflow!(ctx)
      pid = start_orchestrator(ctx, :ContinuationReadOrchestrator, provider_usage: start_reader!(&failed_read/1))
      continuing = issue("issue-fresh-continue", "MT-FRESH-CONTINUE")
      tracked!([continuing])
      state = %{:sys.get_state(pid) | usage_reads: %{}}
      assert Orchestrator.usage_read_gate_for_test(state, continuing) == "anthropic"

      metadata = %{identifier: continuing.identifier, continuation: true}
      assert {:noreply, state} = Orchestrator.handle_retry_issue_for_test(state, continuing.id, 1, metadata, fn _ids -> {:ok, [continuing]} end)
      assert Map.has_key?(state.running, continuing.id)
      refute Map.has_key?(state.slot_waiting, continuing.id)
    end

    test "with the fresh read below the reserve, or a failed read, the ticket starts", ctx do
      capture_log(fn ->
        answers = [
          {:FreshBelowOrchestrator, {:ok, anthropic_windows(ctx, 0.5)}},
          {:FreshFailedOrchestrator, {:error, :timeout}}
        ]

        for {name, answer} <- answers do
          {pid, ticket, reader} = waiting_for_read!(ctx, name)
          assert runs_for(ticket.id) == []

          send(reader, {:answer, answer})
          wait_until(fn -> runs_for(ticket.id) != [] end)
          assert :sys.get_state(pid).usage_limits == %{}
          GenServer.stop(pid)
        end
      end)
    end

    test "a read that never answers holds nothing past its wait, and the next start asks again", ctx do
      capture_log(fn ->
        {pid, ticket, reader} = waiting_for_read!(ctx, :FreshStuckOrchestrator)
        {:pending, ref} = :sys.get_state(pid).usage_reads["anthropic"]

        # The end of an earlier wait is ignored.
        send(pid, {:usage_read_wait_over, "anthropic", make_ref()})
        assert {:pending, ^ref} = :sys.get_state(pid).usage_reads["anthropic"]
        assert runs_for(ticket.id) == []

        # The wait runs out: the ticket starts, as on a failed read.
        send(pid, {:usage_read_wait_over, "anthropic", ref})
        wait_until(fn -> runs_for(ticket.id) != [] end)

        # The next ticket asks for a read again and waits for it, here joining the read still in
        # flight; its answer at the reserve holds the ticket.
        next = issue("issue-fresh-next", "MT-FRESH-NEXT", %{state: "Todo"})
        tracked!([ticket, next])
        send(pid, :tick)
        waiting = wait_until(fn -> :sys.get_state(pid).slot_waiting[next.id] end)
        assert waiting.reason == "reading Anthropic's usage before the run starts"
        assert {:pending, new_ref} = :sys.get_state(pid).usage_reads["anthropic"]
        assert new_ref != ref

        send(reader, {:answer, {:ok, anthropic_windows(ctx, 0.95)}})
        wait_until(fn -> match?(%{rule: :usage_limit}, :sys.get_state(pid).dispatch_skipped[next.id]) end)
        assert runs_for(next.id) == []
      end)
    end

    test "the wait for a read ends by itself: a read that never answers lets the run start", ctx do
      capture_log(fn ->
        write_headroom_workflow!(ctx, tracker_active_states: ["Todo", "In Progress"], poll_interval_ms: 60_000)
        ticket = issue("issue-fresh-timer", "MT-FRESH-TIMER", %{state: "Todo"})
        tracked!([ticket])
        reader = start_reader!(gated_reader())
        pid = start_orchestrator(ctx, :FreshTimerOrchestrator, provider_usage: reader, usage_read_wait_ms: 200)

        assert_receive {:usage_read, "anthropic", _reader}, 5_000
        wait_until(fn -> runs_for(ticket.id) != [] end)
        assert :sys.get_state(pid).usage_limits == %{}
      end)
    end

    # A reader that starts after the orchestrator subscribed, or never did: the read before a start
    # still answers the orchestrator, and its answer at the reserve holds the ticket.
    defp held_by_a_later_reader!(ctx, pid, reader_name, ticket_name) do
      start_supervised!({SymphonyElixir.ProviderUsage, name: reader_name, reader: gated_reader()}, id: reader_name)
      assert :sys.get_state(reader_name).subscribers == %{}

      ticket = issue("issue-#{ticket_name}", "MT-#{ticket_name}", %{state: "Todo"})
      tracked!([ticket])
      send(pid, :tick)
      assert_receive {:usage_read, "anthropic", reader}, 5_000
      send(reader, {:answer, {:ok, anthropic_windows(ctx, 0.95)}})

      wait_until(fn -> match?(%{rule: :usage_limit}, :sys.get_state(pid).dispatch_skipped[ticket.id]) end)
      assert %{phase: :headroom, utilization: 0.95} = :sys.get_state(pid).usage_limits[@anthropic]
      assert runs_for(ticket.id) == []
    end

    test "a reader that restarts after boot still answers the read before a start, and holds at the reserve", ctx do
      capture_log(fn ->
        write_headroom_workflow!(ctx, tracker_active_states: ["Todo", "In Progress"], poll_interval_ms: 60_000)
        tracked!([])
        name = Module.concat(__MODULE__, RestartedReader)
        start_supervised!({SymphonyElixir.ProviderUsage, name: name, reader: &failed_read/1}, id: name)
        pid = start_orchestrator(ctx, :RestartedReaderOrchestrator, provider_usage: name)
        assert Map.has_key?(:sys.get_state(name).subscribers, pid)

        # The new reader does not know the orchestrator subscribed to the one before it.
        :ok = stop_supervised(name)
        held_by_a_later_reader!(ctx, pid, name, "RESTARTED")
      end)
    end

    test "a reader not running at boot that starts later answers the read before a start, and holds at the reserve", ctx do
      capture_log(fn ->
        write_headroom_workflow!(ctx, tracker_active_states: ["Todo", "In Progress"], poll_interval_ms: 60_000)
        tracked!([])
        name = Module.concat(__MODULE__, LateReader)
        pid = start_orchestrator(ctx, :LateReaderOrchestrator, provider_usage: name)
        held_by_a_later_reader!(ctx, pid, name, "LATE")
      end)
    end

    test "a landing run, a provider with no reserve and one Symphony can't read start without a read", ctx do
      write_headroom_workflow!(ctx)
      pid = start_orchestrator(ctx, :FreshGateOrchestrator, provider_usage: start_reader!(&failed_read/1))
      state = :sys.get_state(pid)

      assert Orchestrator.usage_read_gate_for_test(state, issue("issue-fresh-new", "MT-NEW", %{state: "Todo"})) == "anthropic"
      assert Orchestrator.usage_read_gate_for_test(state, issue("issue-fresh-land", "MT-LAND", %{state: "Merging"})) == nil
      assert Orchestrator.usage_read_gate_for_test(%{state | usage_reads: %{"anthropic" => :read}}, issue("issue-fresh-read", "MT-READ")) == nil

      # A ticket of a repo whose settings do not load is left to the dispatch, which revalidates it first.
      assert Orchestrator.usage_read_gate_for_test(state, issue("issue-fresh-unknown", "MT-UNKNOWN", %{repo_key: "no-such-repo"})) == nil

      write_headroom_workflow!(ctx, execution_providers: nil)
      assert Orchestrator.usage_read_gate_for_test(state, issue("issue-fresh-none", "MT-NONE")) == nil

      openrouter = %{"implementation" => %{"provider" => "openrouter", "model" => "acme/model"}}
      write_headroom_workflow!(ctx, agent_run_profiles: openrouter)
      assert Orchestrator.usage_read_gate_for_test(state, issue("issue-fresh-openrouter", "MT-OPENROUTER")) == nil
    end

    test "with no usage reader running, the orchestrator starts and says so", ctx do
      write_headroom_workflow!(ctx)

      log =
        capture_log(fn ->
          pid = start_orchestrator(ctx, :NoReaderOrchestrator, provider_usage: Module.concat(__MODULE__, NoReader))
          assert Process.alive?(pid)
        end)

      assert log =~ "Provider usage reader not running; usage is read from runs only"
    end

    test "a reading a run sends counts at its time: it shows in the state and holds at the reserve", ctx do
      write_headroom_workflow!(ctx)
      Application.put_env(:symphony_elixir, :provider_usage_reader, fn _provider -> {:error, :timeout} end)

      on_exit(fn ->
        Application.delete_env(:symphony_elixir, :provider_usage_reader)
        :sys.replace_state(SymphonyElixir.ProviderUsage, &%{&1 | latest: %{}})
      end)

      capture_log(fn ->
        pid = start_orchestrator(ctx, :RunReadingOrchestrator)
        running = issue("issue-run-reading", "MT-RUN-READING")
        start_run!(pid, running)
        resets_at = DateTime.add(ctx.now, 3600)
        send(pid, {:codex_worker_update, running.id, warning_update(0.92, resets_at)})
        assert %{phase: :headroom, window: "five_hour"} = :sys.get_state(pid).usage_limits[@anthropic]

        # The state's read fails: the run's reading is shown, not an empty list.
        :sys.get_state(SymphonyElixir.ProviderUsage)
        payload = SymphonyElixirWeb.Presenter.state_payload(Module.concat(__MODULE__, :RunReadingOrchestrator), 15_000)
        anthropic = Enum.find(payload.providers, &(&1.provider == "anthropic"))
        assert anthropic.usage_windows == [%{name: "five_hour", utilization: 0.92, resets_at: DateTime.to_iso8601(resets_at)}]
      end)
    end

    test "a per-model weekly window at the reserve holds that model's runs, not the others", ctx do
      write_headroom_workflow!(ctx)
      pid = start_orchestrator(ctx, :ScopedWeekOrchestrator, provider_usage: start_reader!(&failed_read/1))

      windows = %{
        "seven_day" => %{status: "allowed", utilization: 0.61, resets_at: DateTime.add(ctx.now, 5 * 86_400)},
        "seven_day_opus" => %{status: "allowed", utilization: 0.93, resets_at: DateTime.add(ctx.now, 5 * 86_400)}
      }

      capture_log(fn ->
        send(pid, {:provider_usage_read, "anthropic", {:ok, windows}})
        :sys.get_state(pid)
      end)

      state = :sys.get_state(pid)
      assert %{phase: :headroom, scope: "opus", window: "seven_day_opus", utilization: 0.93} = state.usage_limits[{"anthropic", "opus"}]
      refute Map.has_key?(state.usage_limits, @anthropic)
      assert UsageLimit.holding(state.usage_limits, %{provider: "anthropic", model: "claude-opus-5-5"})
      refute UsageLimit.holding(state.usage_limits, %{provider: "anthropic", model: "claude-sonnet-5-5"})
    end
  end

  describe "a reserve changed in the settings, or lifted by a person (TP-1604)" do
    @condition "usage_limit:anthropic:all"

    defp reload!(pid) do
      send(pid, {:config_reloaded, Workflow.symphony_file_path()})
      :sys.get_state(pid)
    end

    # A hold at reserve 0.9 with one retry held on it, its reason on Symphony's pause.
    defp held_on_reserve!(ctx, name, hold_attrs \\ %{}) do
      write_headroom_workflow!(ctx)
      pid = start_orchestrator(ctx, name)
      held = issue("issue-reserve-held-#{name}", "MT-HELD")
      hold = headroom_hold(ctx, Map.merge(%{utilization: 0.93}, hold_attrs))
      state = %{:sys.get_state(pid) | usage_limits: %{@anthropic => hold}}
      {:noreply, state} = Orchestrator.handle_retry_issue_for_test(state, held.id, 2, %{identifier: held.identifier}, fn _ids -> {:ok, [held]} end)
      :sys.replace_state(pid, fn _ -> state end)
      :ok = UsageLimit.sync_reasons(state.usage_limits, ctx.now)
      assert {:ok, %{reasons: [%{waits_on: %{condition: @condition}}]}} = Pauses.get(:symphony)
      {pid, held}
    end

    defp reason_text do
      {:ok, %{reasons: [%{waits_on: %{condition: @condition}, text: text}]}} = Pauses.get(:symphony)
      text
    end

    test "raising the reserve above the usage last read clears the hold in the reload itself and releases its runs", ctx do
      {pid, held} = held_on_reserve!(ctx, :RaisedOrchestrator)
      :ok = Notifications.subscribe()
      write_headroom_workflow!(ctx, execution_providers: %{anthropic: %{reserve: 0.95}})

      # No timer fires and no poll runs: the clock never moves and the reload is the only message.
      log = capture_log(fn -> reload!(pid) end)
      state = :sys.get_state(pid)

      assert state.usage_limits == %{}
      assert state.reserves == %{"anthropic" => 0.95}
      assert RunStore.get_usage_limits() == %{}
      refute Map.has_key?(state.retry_attempts, held.id)
      assert Pauses.get(:symphony) == {:ok, nil}
      assert log =~ "Reserve changed provider=anthropic reserve=0.95; deciding its holds again"
      assert log =~ "Usage limit resumed provider=anthropic scope=all"
      assert_receive {:notification_event, %Notifications.Event{event: "usage_limit_resumed"}}, 1_000
      assert Orchestrator.should_dispatch_issue_for_test(issue("issue-reserve-new", "MT-NEW"), state)

      # A reload that leaves the reserve as it is decides nothing again.
      assert reload!(pid).reserves == %{"anthropic" => 0.95}
    end

    test "a reserve still under the usage last read keeps the hold, and its text names the reserve in force", ctx do
      {pid, _held} = held_on_reserve!(ctx, :KeptOrchestrator, %{utilization: 0.91})
      assert reason_text() =~ "Anthropic at its 90% reserve: new runs wait until"

      # The window read since is at 93%: the remembered read decides, not the hold's own.
      :sys.replace_state(pid, &%{&1 | usage_windows: %{{"anthropic", "five_hour"} => %{resets_at: DateTime.add(ctx.now, 3600), utilization: 0.93}}})
      write_headroom_workflow!(ctx, execution_providers: %{anthropic: %{reserve: 0.92}})

      log = capture_log(fn -> reload!(pid) end)
      state = :sys.get_state(pid)

      assert %{phase: :headroom, reserve: 0.92, utilization: 0.93} = state.usage_limits[@anthropic]
      assert %{@anthropic => %{reserve: 0.92}} = RunStore.get_usage_limits()
      assert reason_text() =~ "Anthropic at its 92% reserve: new runs wait until"
      assert log =~ "Reserve hold kept provider=anthropic utilization=0.93 reserve=0.92 window=five_hour"
      refute Orchestrator.should_dispatch_issue_for_test(issue("issue-reserve-new", "MT-NEW"), state)
    end

    test "removing the reserve clears the hold; lowering it below the usage last read places one", ctx do
      {pid, _held} = held_on_reserve!(ctx, :RemovedOrchestrator)
      write_headroom_workflow!(ctx, execution_providers: nil)
      state = reload!(pid)
      assert state.usage_limits == %{}
      assert state.reserves == %{}

      :sys.replace_state(pid, &%{&1 | usage_windows: %{{"anthropic", "five_hour"} => %{resets_at: DateTime.add(ctx.now, 3600), utilization: 0.85}}})
      write_headroom_workflow!(ctx, execution_providers: %{anthropic: %{reserve: 0.8}})
      state = reload!(pid)

      assert %{phase: :headroom, reserve: 0.8, utilization: 0.85, window: "five_hour"} = state.usage_limits[@anthropic]
      assert reason_text() =~ "Anthropic at its 80% reserve"
    end

    test "a person lifts a reserve hold: it clears at once, its runs go, and the window's next read does not place it again", ctx do
      {pid, held} = held_on_reserve!(ctx, :LiftOrchestrator)
      resets_at = DateTime.add(ctx.now, 3600)

      log =
        capture_log(fn ->
          assert {:ok, %{usage_limit: nil, lifted_by: "person"}} = Orchestrator.try_usage_limit_now(pid, @condition)
        end)

      state = :sys.get_state(pid)
      assert state.usage_limits == %{}
      refute Map.has_key?(state.retry_attempts, held.id)
      assert Pauses.get(:symphony) == {:ok, nil}
      assert log =~ "Reserve hold lifted by a person condition=#{@condition} provider=anthropic reserve=0.9 window=five_hour"
      assert %{@anthropic => %{window: "five_hour", resets_at: ^resets_at}} = RunStore.get_headroom_lifts()

      # The next usage read of the same window, still over the reserve, places nothing.
      running = issue("issue-reserve-running", "MT-RUNNING")
      start_run!(pid, running)
      send(pid, {:codex_worker_update, running.id, warning_update(0.95, resets_at)})
      assert :sys.get_state(pid).usage_limits == %{}

      # The lift outlives a restart, as the holds do.
      GenServer.stop(pid)
      pid = start_orchestrator(ctx, :LiftRestartedOrchestrator)
      assert %{@anthropic => %{resets_at: ^resets_at}} = :sys.get_state(pid).headroom_lifts

      # Once the window reset, its next window at the reserve holds again.
      set_clock(ctx, DateTime.add(resets_at, 60))
      start_run!(pid, running)
      next_reset = DateTime.add(resets_at, 5 * 3600)
      send(pid, {:codex_worker_update, running.id, warning_update(0.95, next_reset)})
      state = :sys.get_state(pid)
      assert %{phase: :headroom, resets_at: ^next_reset} = state.usage_limits[@anthropic]
      assert state.headroom_lifts == %{}
      assert RunStore.get_headroom_lifts() == %{}
    end

    test "a lifted reserve hold comes back when the reserve changes or the provider refuses a run", ctx do
      {pid, _held} = held_on_reserve!(ctx, :LiftEndsOrchestrator)
      resets_at = DateTime.add(ctx.now, 3600)
      windows = %{{"anthropic", "five_hour"} => %{resets_at: resets_at, utilization: 0.93}}

      # The reserve changed: the lift ends, and the window last read decides at the new reserve.
      assert {:ok, %{lifted_by: "person"}} = Orchestrator.try_usage_limit_now(pid, @condition)
      :sys.replace_state(pid, &%{&1 | usage_windows: windows})
      write_headroom_workflow!(ctx, execution_providers: %{anthropic: %{reserve: 0.92}})
      state = reload!(pid)
      assert %{phase: :headroom, reserve: 0.92} = state.usage_limits[@anthropic]
      assert state.headroom_lifts == %{}

      # The provider refused a run after a lift: the refusal holds, and the lift is gone.
      assert {:ok, %{lifted_by: "person"}} = Orchestrator.try_usage_limit_now(pid, @condition)
      assert Map.has_key?(:sys.get_state(pid).headroom_lifts, @anthropic)
      info = %{provider: "anthropic", window: "five_hour", scope: :all, resets_at: resets_at, utilization: 1.0, source: :rate_limit_event}
      assert {:ok, %{phase: :paused}} = Orchestrator.hold_for_usage_limit(pid, info, "MT-REFUSED")
      assert :sys.get_state(pid).headroom_lifts == %{}

      # An outage on a lifted key keeps the lift: it says nothing of the reserve.
      lift = %{window: "five_hour", resets_at: resets_at}
      :sys.replace_state(pid, &%{&1 | usage_limits: %{}, headroom_lifts: %{@anthropic => lift}})
      outage = %{provider: "anthropic", scope: :all, source: :api_unreachable, error: "connect refused"}
      assert {:ok, _entry} = Orchestrator.hold_for_usage_limit(pid, outage, "MT-OUTAGE")
      assert Map.has_key?(:sys.get_state(pid).headroom_lifts, @anthropic)
    end

    # The 2026-11-25 case end to end: the hold at 70% held a ticket; the reserve raised in Settings
    # starts it, with the poll ten minutes away.
    test "a ticket held on the reserve starts as soon as the raised reserve is saved, with no poll due", ctx do
      settings = [tracker_active_states: ["Todo"], poll_interval_ms: 600_000]
      write_headroom_workflow!(ctx, settings ++ [execution_providers: %{anthropic: %{reserve: 0.7}}])
      hold = headroom_hold(ctx, %{window: "seven_day", reserve: 0.7, utilization: 0.72})
      :ok = RunStore.put_usage_limits(%{@anthropic => hold})
      queued = issue("issue-reserve-queued", "MT-QUEUED", %{state: "Todo"})
      tracked!([queued])
      runs_for = fn issue_id -> Enum.filter(RunStore.list_runs(:all), &(&1.issue_id == issue_id)) end

      capture_log(fn ->
        pid = start_orchestrator(ctx, :SettingsSaveOrchestrator)
        assert runs_for.(queued.id) == []
        assert reason_text() =~ "Anthropic at its 70% reserve: new runs wait until"

        write_headroom_workflow!(ctx, settings ++ [execution_providers: %{anthropic: %{reserve: 0.8}}])
        reload!(pid)

        assert :sys.get_state(pid).usage_limits == %{}
        wait_until(fn -> runs_for.(queued.id) != [] end)
      end)
    end

    test "the run store keeps the lifts beside the holds, and an empty map clears them", ctx do
      write_headroom_workflow!(ctx)
      :ok = RunStore.put_headroom_lifts(%{@anthropic => %{window: "five_hour", resets_at: DateTime.add(ctx.now, 3600)}})
      assert %{@anthropic => _lift} = RunStore.get_headroom_lifts()
      assert RunStore.put_headroom_lifts(%{}) == :ok
      assert RunStore.get_headroom_lifts() == %{}
    end
  end

  # A usage reader of the test's own (`SymphonyElixir.ProviderUsage`), reading with `reader`.
  defp start_reader!(reader) do
    name = Module.concat(__MODULE__, "Reader#{System.unique_integer([:positive])}")
    start_supervised!({SymphonyElixir.ProviderUsage, name: name, reader: reader}, id: name)
    name
  end

  # The tickets Linear returns, each filed in Symphony's record, which dispatch and a retry read.
  defp tracked!(issues) do
    Application.put_env(:symphony_elixir, :memory_tracker_issues, issues)
    file_tickets!(issues)
  end
end
