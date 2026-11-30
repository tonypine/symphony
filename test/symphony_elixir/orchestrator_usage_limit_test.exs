defmodule SymphonyElixir.OrchestratorUsageLimitTest do
  use SymphonyElixir.TestSupport

  alias SymphonyElixir.{Notifications, Pauses, Questions, Situation, UsageLimit}

  @anthropic {"anthropic", :all}
  @openai {"openai", :all}

  setup do
    test_root = Path.join(System.tmp_dir!(), "symphony-usage-limit-#{System.unique_integer([:positive])}")
    fake_claude = Path.join(test_root, "fake-claude")
    File.mkdir_p!(test_root)

    File.write!(fake_claude, """
    #!/bin/sh
    cat > /dev/null
    printf '%s\\n' '{"type":"system","subtype":"init","session_id":"sess-usage","cwd":"/tmp","tools":[],"mcp_servers":[{"name":"symphony","status":"connected"}],"model":"claude-opus-5-5","permissionMode":"default","apiKeySource":"env"}'
    printf '%s\\n' '{"type":"result","subtype":"success","duration_ms":5,"duration_api_ms":4,"is_error":false,"num_turns":1,"result":"Done.","session_id":"sess-usage","total_cost_usd":0.0,"usage":{"input_tokens":1,"output_tokens":1,"cache_creation_input_tokens":0,"cache_read_input_tokens":0}}'
    exit 0
    """)

    File.chmod!(fake_claude, 0o755)

    # A fixed instant, so a reset an hour ahead stays on the same day whatever the wall clock says.
    now = ~U[2026-10-03 12:00:00Z]
    {:ok, clock} = Agent.start_link(fn -> now end)

    on_exit(fn ->
      Application.delete_env(:symphony_elixir, :memory_tracker_issues)
      Pauses.clear(:symphony)
      File.rm_rf(test_root)
    end)

    %{test_root: test_root, fake_claude: fake_claude, now: now, clock: clock}
  end

  defp write_usage_workflow!(ctx, overrides \\ []) do
    write_workflow_file!(
      Workflow.workflow_file_path(),
      Keyword.merge(
        [
          workspace_root: Path.join(ctx.test_root, "workspaces"),
          agent_kind: "claude",
          agent_command: ctx.fake_claude,
          max_turns: 1,
          tracker_active_states: ["Todo", "In Progress", "Rework", "Merging"]
        ],
        overrides
      )
    )
  end

  defp start_orchestrator(ctx, name) do
    clock = ctx.clock
    {:ok, pid} = Orchestrator.start_link(name: Module.concat(__MODULE__, name), clock: fn -> Agent.get(clock, & &1) end)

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

  # Handles `message` inside the orchestrator and returns its state right after, before a poll
  # the message schedules can run against the memory tracker and change it.
  # A retry reads its issue again in a task; the state is read once its answer is handled.
  defp deliver(pid, message) do
    :sys.replace_state(pid, fn state ->
      {:noreply, state} = Orchestrator.handle_info(message, state)
      state
    end)

    wait_until(fn ->
      state = :sys.get_state(pid)
      state.tracker_tasks == %{} and state
    end)
  end

  defp issue(id, identifier, attrs \\ %{}) do
    struct!(
      %Issue{
        id: id,
        identifier: identifier,
        title: "Usage limit #{identifier}",
        description: "Hold on the usage limit",
        state: "In Progress",
        team: %{key: "Test"},
        labels: [],
        url: "https://example.org/issues/#{identifier}"
      },
      attrs
    )
  end

  defp usage_info(ctx, attrs \\ %{}) do
    Map.merge(
      %{
        provider: "anthropic",
        window: "five_hour",
        scope: :all,
        resets_at: DateTime.add(ctx.now, 3600),
        utilization: 1.0,
        overage: nil,
        source: :rate_limit_event
      },
      attrs
    )
  end

  defp unknown_reset_info(ctx), do: usage_info(ctx, %{resets_at: nil, window: nil, source: :result_text})

  defp hold(ctx, attrs \\ %{}) do
    Map.merge(
      %{
        provider: "anthropic",
        scope: :all,
        reason: "claude_usage_limit",
        window: "five_hour",
        since: ctx.now,
        resets_at: DateTime.add(ctx.now, 3600),
        resume_at: DateTime.add(ctx.now, 3720),
        source: :rate_limit_event,
        phase: :paused,
        issue_identifier: "MT-HELD"
      },
      attrs
    )
  end

  defp running_entry(%Issue{} = issue, worker_pid, worker_ref, run_id, attrs) do
    Map.merge(
      %{
        pid: worker_pid,
        ref: worker_ref,
        run_id: run_id,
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
        retry_attempt: 3,
        repo_key: Config.repo_key!(),
        started_at: DateTime.utc_now()
      },
      attrs
    )
  end

  defp start_run!(pid, %Issue{} = issue, attrs \\ %{}) do
    worker_pid = spawn(fn -> receive do: (:finish -> :ok) end)
    worker_ref = Process.monitor(worker_pid)
    run_id = "run-#{issue.id}"

    :ok =
      RunStore.put_run(%{
        run_id: run_id,
        issue_id: issue.id,
        issue_identifier: issue.identifier,
        title: issue.title,
        state: issue.state,
        status: "running",
        repo_key: Config.repo_key!(),
        attempt: 3,
        started_at: DateTime.utc_now()
      })

    entry = running_entry(issue, worker_pid, worker_ref, run_id, attrs)

    :sys.replace_state(pid, fn state ->
      %{state | running: Map.put(state.running, issue.id, entry), claimed: MapSet.put(state.claimed, issue.id)}
    end)

    on_exit(fn -> send(worker_pid, :finish) end)
    {worker_pid, worker_ref, run_id}
  end

  defp run_record(run_id), do: Enum.find(RunStore.list_runs(:all), &(&1.run_id == run_id))

  defp wait_until(fun, timeout_ms \\ 10_000) do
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

  test "a usage-limited exit holds the retry with the same attempt, no backoff and no run_failed", ctx do
    write_usage_workflow!(ctx)
    pid = start_orchestrator(ctx, :PauseOrchestrator)
    issue = issue("issue-usage-pause", "MT-PAUSE")
    {worker_pid, worker_ref, run_id} = start_run!(pid, issue)
    :ok = Notifications.subscribe()

    log =
      capture_log(fn ->
        send(pid, {:DOWN, worker_ref, :process, worker_pid, {:usage_limited, usage_info(ctx)}})
        state = :sys.get_state(pid)
        send(self(), {:state, state})
      end)

    assert_received {:state, state}

    assert log =~
             "Usage limit pause provider=anthropic scope=all window=five_hour resets_at=#{DateTime.to_iso8601(DateTime.add(ctx.now, 3600))} " <>
               "resume_at=#{DateTime.to_iso8601(DateTime.add(ctx.now, 3720))} source=rate_limit_event issue_identifier=MT-PAUSE"

    assert %{attempt: 3, delay_type: :usage_limit, usage_limit_key: @anthropic, due_at_ms: due_at_ms, error: error} =
             state.retry_attempts[issue.id]

    assert error =~ "usage limit reached (provider=anthropic scope=all)"
    # The delay is the time left until resume_at (3720s), not an exponential backoff.
    delay_ms = due_at_ms - System.monotonic_time(:millisecond)
    assert delay_ms > 3_700_000 and delay_ms <= 3_720_000

    assert %{resume_at: resume_at, phase: :paused, reason: "claude_usage_limit"} = state.usage_limits[@anthropic]
    assert resume_at == DateTime.add(ctx.now, 3720)
    assert is_reference(state.usage_limit_timers[@anthropic])
    assert %{@anthropic => %{resume_at: ^resume_at}} = RunStore.get_usage_limits()
    assert MapSet.member?(state.claimed, issue.id)

    assert %{status: "usage_limited"} = run_record(run_id)
    assert [%{attempt: 3, delay_type: :usage_limit, workspace_path: "/tmp/workspaces/MT-PAUSE"}] = RunStore.list_retries(:all)
    refute_receive {:notification_event, %Notifications.Event{event: "run_failed"}}, 100
  end

  test "a first-run usage-limited exit holds attempt 1, and a refresh keeps the later resume time", ctx do
    write_usage_workflow!(ctx)
    pid = start_orchestrator(ctx, :RefreshOrchestrator)
    first = issue("issue-usage-first", "MT-FIRST")
    second = issue("issue-usage-second", "MT-SECOND")
    {first_pid, first_ref, _run_id} = start_run!(pid, first, %{retry_attempt: 0})
    {second_pid, second_ref, _run_id} = start_run!(pid, second)

    send(pid, {:DOWN, first_ref, :process, first_pid, {:usage_limited, usage_info(ctx)}})
    :sys.get_state(pid)
    # An in-flight run of the same provider hitting the limit without a reset time refreshes the hold.
    log =
      capture_log(fn ->
        send(pid, {:DOWN, second_ref, :process, second_pid, {:usage_limited, unknown_reset_info(ctx)}})
        :sys.get_state(pid)
      end)

    refute log =~ "Usage limit pause"
    state = :sys.get_state(pid)
    assert %{attempt: 1} = state.retry_attempts[first.id]
    assert %{attempt: 3} = state.retry_attempts[second.id]
    assert map_size(state.usage_limits) == 1
    assert state.usage_limits[@anthropic].resume_at == DateTime.add(ctx.now, 3720)
  end

  test "auto_pause false keeps today's failure handling", ctx do
    write_usage_workflow!(ctx, agent_usage_limit: %{auto_pause: false})
    pid = start_orchestrator(ctx, :AutoPauseOffOrchestrator)
    issue = issue("issue-usage-off", "MT-OFF")
    {worker_pid, worker_ref, run_id} = start_run!(pid, issue)
    :ok = Notifications.subscribe()

    send(pid, {:DOWN, worker_ref, :process, worker_pid, {:usage_limited, usage_info(ctx)}})
    state = :sys.get_state(pid)

    assert state.usage_limits == %{}
    assert %{attempt: 4, delay_type: nil} = state.retry_attempts[issue.id]
    assert %{status: "failure"} = run_record(run_id)
    assert_receive {:notification_event, %Notifications.Event{event: "run_failed"}}, 1_000
    assert RunStore.get_usage_limits() == %{}
  end

  test "an OpenRouter run that sees the Claude limit holds Claude runs but retries itself with backoff", ctx do
    write_usage_workflow!(ctx, agent_run_profiles: %{"implementation" => %{"provider" => "openrouter", "model" => "openai/gpt-5"}})
    pid = start_orchestrator(ctx, :OpenRouterLimitOrchestrator)
    issue = issue("issue-or-limit", "MT-OR")
    {worker_pid, worker_ref, run_id} = start_run!(pid, issue)

    log =
      capture_log(fn ->
        send(pid, {:DOWN, worker_ref, :process, worker_pid, {:usage_limited, usage_info(ctx)}})
        state = :sys.get_state(pid)
        send(self(), {:state, state})
      end)

    assert_received {:state, state}

    assert log =~ "does not hold this run's provider=openrouter"
    # The Claude limit is still recorded, so Claude runs pause.
    assert %{provider: "anthropic", reason: "claude_usage_limit"} = state.usage_limits[@anthropic]
    # The OpenRouter run is not held until the Claude reset: it backs off and retries.
    assert %{attempt: 4, delay_type: nil} = state.retry_attempts[issue.id]
    assert %{status: "failure"} = run_record(run_id)
  end

  describe "a fallback provider at its own usage limit (TP-1617)" do
    @opencode_go {"opencode-go", :all}
    @go_run %{provider: "opencode-go", model: "deepseek-v4.1-flash", fallback: 0, kind: :implementation}

    defp fallback_workflow!(ctx, fallbacks) do
      write_usage_workflow!(ctx, agent_run_profiles: %{"implementation" => %{"fallbacks" => fallbacks}})
    end

    # Anthropic at its reserve, as on 2026-11-22: the run had taken its fallback.
    defp hold_anthropic_at_reserve(pid, ctx) do
      reserve = hold(ctx, %{phase: :headroom, reserve: 0.9, resets_at: DateTime.add(ctx.now, 3720)})
      :sys.replace_state(pid, &%{&1 | usage_limits: %{@anthropic => reserve}})
    end

    # What the Claude harness reports for the run on OpenCode Go (`EventStream` names the run's provider).
    defp go_refusal(ctx), do: usage_info(ctx, %{provider: "opencode-go", window: "seven_day", resets_at: DateTime.add(ctx.now, 15 * 3600 + 11 * 60), utilization: nil, source: :result_text})

    test "holds the fallback under its own name and starts the run on the next free provider, with no backoff", ctx do
      fallback_workflow!(ctx, [%{"provider" => "opencode-go", "model" => "deepseek-v4.1-flash"}, %{"provider" => "openrouter", "model" => "openai/gpt-5"}])
      pid = start_orchestrator(ctx, :FallbackLimitNextOrchestrator)
      hold_anthropic_at_reserve(pid, ctx)
      issue = issue("issue-go-next", "MT-GO-NEXT")
      {worker_pid, worker_ref, run_id} = start_run!(pid, issue, %{run_profile: @go_run})

      down = {:DOWN, worker_ref, :process, worker_pid, {:usage_limited, go_refusal(ctx)}}
      log = capture_log(fn -> send(self(), {:state, deliver(pid, down)}) end)
      assert_received {:state, state}

      assert %{provider: "opencode-go", reason: "provider_usage_limit", window: "seven_day", resume_at: resume_at} = state.usage_limits[@opencode_go]
      assert resume_at == DateTime.add(ctx.now, 15 * 3600 + 11 * 60 + 120)
      assert %{phase: :headroom} = state.usage_limits[@anthropic]
      refute Map.has_key?(state.retry_attempts, issue.id)
      assert %{attempt: 3} = state.slot_waiting[issue.id]
      assert %{provider: "openrouter", fallback: 1} = Orchestrator.run_profile_for_test(state, issue, false)
      assert log =~ "provider=opencode-go is held until #{DateTime.to_iso8601(resume_at)}, the next run starts on provider=openrouter"
      assert %{status: "usage_limited"} = run_record(run_id)
    end

    test "with every provider of the list held, the retry waits for the reset on one line naming them all", ctx do
      fallback_workflow!(ctx, [%{"provider" => "opencode-go", "model" => "deepseek-v4.1-flash"}])
      pid = start_orchestrator(ctx, :FallbackLimitAllHeldOrchestrator)
      hold_anthropic_at_reserve(pid, ctx)
      issue = issue("issue-go-all", "MT-GO-ALL")
      {worker_pid, worker_ref, _run_id} = start_run!(pid, issue, %{run_profile: @go_run})

      state = deliver(pid, {:DOWN, worker_ref, :process, worker_pid, {:usage_limited, go_refusal(ctx)}})

      assert %{attempt: 3, delay_type: :usage_limit, usage_limit_key: @opencode_go, due_at_ms: due_at_ms, error: error} = state.retry_attempts[issue.id]
      earliest = UsageLimit.local_time(DateTime.add(ctx.now, 3720), ctx.now, [])
      assert error == "Claude and OpenCode Go are at their usage limits; the earliest reset is #{earliest} #{UsageLimit.zone_label(DateTime.add(ctx.now, 3720), [])}"
      # No backoff: the retry waits until OpenCode Go's own reset, more than 15 hours away.
      assert due_at_ms - System.monotonic_time(:millisecond) > 15 * 3_600_000

      # A new run of the ticket is held too, on the same line.
      dispatched = Orchestrator.dispatch_chosen_issues_for_test([issue("issue-go-new", "MT-GO-NEW")], state)
      assert %{reason: ^error, rule: :usage_limit} = dispatched.dispatch_skipped["issue-go-new"]
      refute Orchestrator.should_dispatch_issue_for_test(issue("issue-go-new", "MT-GO-NEW"), state)
    end

    test "a QA run on the fallback is held the same way, not retried with backoff", ctx do
      write_usage_workflow!(ctx, agent_run_profiles: %{"qa" => %{"fallbacks" => [%{"provider" => "opencode-go", "model" => "deepseek-v4.1-flash"}]}})
      pid = start_orchestrator(ctx, :FallbackLimitQaOrchestrator)
      hold_anthropic_at_reserve(pid, ctx)
      issue = issue("issue-go-qa", "MT-GO-QA", %{state: "QA"})
      {worker_pid, worker_ref, _run_id} = start_run!(pid, issue, %{run_profile: %{@go_run | kind: :qa}})

      state = deliver(pid, {:DOWN, worker_ref, :process, worker_pid, {:usage_limited, go_refusal(ctx)}})

      assert %{provider: "opencode-go"} = state.usage_limits[@opencode_go]
      assert %{delay_type: :usage_limit, usage_limit_key: @opencode_go} = state.retry_attempts[issue.id]
    end

    test "a limit a Conductor turn ran into holds its provider, unless auto_pause is off", ctx do
      write_usage_workflow!(ctx)
      pid = start_orchestrator(ctx, :FallbackLimitConductorOrchestrator)

      log =
        capture_log(fn ->
          assert Orchestrator.usage_limit_seen(pid, go_refusal(ctx), "MT-GO-COND") == :ok
          :sys.get_state(pid)
        end)

      assert %{provider: "opencode-go", issue_identifier: "MT-GO-COND"} = :sys.get_state(pid).usage_limits[@opencode_go]
      assert log =~ "Usage limit seen outside a run provider=opencode-go scope=all issue_identifier=MT-GO-COND"
      assert Orchestrator.usage_limit_seen(:no_such_orchestrator, go_refusal(ctx), "MT-GO-COND") == :unavailable

      write_usage_workflow!(ctx, agent_usage_limit: %{auto_pause: false})
      :sys.replace_state(pid, &%{&1 | usage_limits: %{}})
      :ok = Orchestrator.usage_limit_seen(pid, go_refusal(ctx), "MT-GO-COND")
      assert :sys.get_state(pid).usage_limits == %{}
    end
  end

  test "runs that find the same outage share one hold, logged once, and a PR run is not retried", ctx do
    write_usage_workflow!(ctx)
    pid = start_orchestrator(ctx, :SharedOutageOrchestrator)
    first = issue("issue-outage-first", "MT-OUTAGE-1")
    second = issue("issue-outage-second", "MT-OUTAGE-2")
    pr = issue("pr:default:9", "PR-9")
    {first_pid, first_ref, _run_id} = start_run!(pid, first)
    {second_pid, second_ref, _run_id} = start_run!(pid, second)
    {pr_pid, pr_ref, pr_run_id} = start_run!(pid, pr, %{run_kind: :pr})
    info = usage_info(ctx, %{window: nil, resets_at: nil, utilization: nil, source: :api_unreachable, error: "ENOTFOUND"})

    log =
      capture_log(fn ->
        send(pid, {:DOWN, first_ref, :process, first_pid, {:model_api_unreachable, info}})
        send(pid, {:DOWN, second_ref, :process, second_pid, {:model_api_unreachable, %{info | error: "ECONNREFUSED"}}})
        send(pid, {:DOWN, pr_ref, :process, pr_pid, {:model_api_unreachable, info}})
        :sys.get_state(pid)
      end)

    state = :sys.get_state(pid)
    assert %{issue_identifier: "MT-OUTAGE-1", error: "ENOTFOUND", resume_at: resume_at} = state.usage_limits[@anthropic]
    assert resume_at == DateTime.add(ctx.now, 60)
    assert %{attempt: 3, usage_limit_key: @anthropic} = state.retry_attempts[first.id]
    assert %{attempt: 3, usage_limit_key: @anthropic} = state.retry_attempts[second.id]
    refute Map.has_key?(state.retry_attempts, pr.id)
    assert %{status: "model_api_unreachable", error: "agent exited: model API unreachable (ENOTFOUND)"} = run_record(pr_run_id)
    assert length(Regex.scan(~r/Model API unreachable/, log)) == 1
    assert log =~ "Agent task could not reach the model API for issue_id=issue-outage-first"
    assert log =~ "PR agent task could not reach the model API for issue_id=pr:default:9"
  end

  test "a PR run that hits the usage limit creates the hold and is not retried", ctx do
    write_usage_workflow!(ctx)
    pid = start_orchestrator(ctx, :PrRunOrchestrator)
    issue = issue("pr:default:7", "PR-7")
    {worker_pid, worker_ref, _run_id} = start_run!(pid, issue, %{run_kind: :pr})

    send(pid, {:DOWN, worker_ref, :process, worker_pid, {:usage_limited, usage_info(ctx)}})
    state = :sys.get_state(pid)

    assert Map.has_key?(state.usage_limits, @anthropic)
    refute Map.has_key?(state.retry_attempts, issue.id)
  end

  test "an anthropic hold skips Claude candidates while an openrouter profile still dispatches", ctx do
    write_usage_workflow!(ctx, agent_run_profiles: %{"rework" => %{"provider" => "openrouter", "model" => "openai/gpt-5"}})
    state = %{orchestrator_state() | usage_limits: %{@anthropic => hold(ctx)}}

    log =
      capture_log([level: :debug], fn ->
        refute Orchestrator.should_dispatch_issue_for_test(issue("i-claude", "MT-CLAUDE"), state)
      end)

    assert log =~ "Skipping dispatch; usage limit holds provider=anthropic scope=all"
    assert Orchestrator.should_dispatch_issue_for_test(issue("i-or", "MT-OR", %{state: "Rework"}), state)
    assert Orchestrator.should_dispatch_issue_for_test(issue("i-claude", "MT-CLAUDE"), orchestrator_state())
  end

  test "a run whose provider is held starts on its first free fallback, and waits when every one is held", ctx do
    fallbacks = [%{"provider" => "openrouter", "model" => "openai/gpt-5"}]
    write_usage_workflow!(ctx, agent_run_profiles: %{"implementation" => %{"fallbacks" => fallbacks}})
    held = %{orchestrator_state() | usage_limits: %{@anthropic => hold(ctx)}}

    assert Orchestrator.should_dispatch_issue_for_test(issue("i-fallback", "MT-FALLBACK"), held)
    refute Orchestrator.should_dispatch_issue_for_test(issue("i-rework", "MT-REWORK", %{state: "Rework"}), held)

    openrouter = hold(ctx, %{provider: "openrouter"})
    all_held = %{held | usage_limits: Map.put(held.usage_limits, {"openrouter", :all}, openrouter)}

    log =
      capture_log([level: :debug], fn ->
        refute Orchestrator.should_dispatch_issue_for_test(issue("i-fallback", "MT-FALLBACK"), all_held)
      end)

    assert log =~ "Skipping dispatch; usage limit holds provider=anthropic scope=all"
  end

  test "a continuation stays on its own choice while a new run takes the fallback", ctx do
    fallbacks = [%{"provider" => "openrouter", "model" => "openai/gpt-5"}]
    write_usage_workflow!(ctx, agent_run_profiles: %{"implementation" => %{"fallbacks" => fallbacks}})
    held = %{orchestrator_state() | usage_limits: %{@anthropic => hold(ctx)}}
    issue = issue("i-continue", "MT-CONTINUE")

    assert %{provider: "openrouter", fallback: 0} = Orchestrator.run_profile_for_test(held, issue, false)
    assert %{provider: "anthropic", fallback: nil} = Orchestrator.run_profile_for_test(held, issue, true)
  end

  test "a Codex hold skips Codex candidates while Claude candidates still dispatch, and the reverse", ctx do
    openai_hold = hold(ctx, %{provider: "openai", reason: "codex_usage_limit", window: "primary"})
    codex_hold = %{orchestrator_state() | usage_limits: %{@openai => openai_hold}}
    claude_hold = %{orchestrator_state() | usage_limits: %{@anthropic => hold(ctx)}}
    candidate = issue("i-run", "MT-RUN")

    write_usage_workflow!(ctx, agent_kind: "codex", agent_command: "codex app-server")

    log =
      capture_log([level: :debug], fn ->
        refute Orchestrator.should_dispatch_issue_for_test(candidate, codex_hold)
      end)

    assert log =~ "Skipping dispatch; usage limit holds provider=openai scope=all"
    assert Orchestrator.should_dispatch_issue_for_test(candidate, claude_hold)

    write_usage_workflow!(ctx)

    refute Orchestrator.should_dispatch_issue_for_test(candidate, claude_hold)
    assert Orchestrator.should_dispatch_issue_for_test(candidate, codex_hold)
  end

  test "a Codex usage-limited exit holds only the openai provider", ctx do
    write_usage_workflow!(ctx, agent_kind: "codex", agent_command: "codex app-server")
    pid = start_orchestrator(ctx, :CodexPauseOrchestrator)
    issue = issue("issue-codex-pause", "MT-CODEX")
    {worker_pid, worker_ref, _run_id} = start_run!(pid, issue)
    info = usage_info(ctx, %{provider: "openai", window: "primary", utilization: 1.0, source: :codex_error})

    send(pid, {:DOWN, worker_ref, :process, worker_pid, {:usage_limited, info}})
    state = :sys.get_state(pid)

    assert %{attempt: 3, delay_type: :usage_limit, usage_limit_key: @openai} = state.retry_attempts[issue.id]
    assert Map.keys(state.usage_limits) == [@openai]
    assert %{reason: "codex_usage_limit", window: "primary", resume_at: resume_at} = state.usage_limits[@openai]
    assert resume_at == DateTime.add(ctx.now, 3720)
    assert %{@openai => %{provider: "openai"}} = RunStore.get_usage_limits()
  end

  test "a seven_day_opus hold skips only Opus runs", ctx do
    write_usage_workflow!(ctx,
      agent_model: "claude-sonnet-5-5",
      agent_run_profiles: %{"landing" => %{"model" => "claude-opus-5-5"}}
    )

    state = %{orchestrator_state() | usage_limits: %{{"anthropic", "opus"} => hold(ctx, %{scope: "opus", window: "seven_day_opus"})}}

    refute Orchestrator.should_dispatch_issue_for_test(issue("i-land", "MT-LAND", %{state: "Merging"}), state)
    assert Orchestrator.should_dispatch_issue_for_test(issue("i-land", "MT-LAND", %{state: "Merging"}), orchestrator_state())
    assert Orchestrator.should_dispatch_issue_for_test(issue("i-impl", "MT-IMPL"), state)
  end

  test "a retry that comes due while the provider is held is held again with its attempt", ctx do
    write_usage_workflow!(ctx)
    pid = start_orchestrator(ctx, :RetryHoldOrchestrator)
    issue = issue("issue-usage-retry", "MT-RETRY")
    Application.put_env(:symphony_elixir, :memory_tracker_issues, [issue])
    state = %{:sys.get_state(pid) | usage_limits: %{@anthropic => hold(ctx)}}

    assert {:noreply, state} =
             Orchestrator.handle_retry_issue_for_test(state, issue.id, 2, %{identifier: issue.identifier}, fn _ids -> {:ok, [issue]} end)

    assert %{attempt: 2, delay_type: :usage_limit, usage_limit_key: @anthropic, due_at_ms: due_at_ms} = state.retry_attempts[issue.id]
    assert due_at_ms - System.monotonic_time(:millisecond) > 3_700_000
    Process.cancel_timer(state.retry_attempts[issue.id].timer_ref)
  end

  test "a retry deferred behind a dispatch readiness task during the hold keeps its attempt through the dispatch pass", ctx do
    write_usage_workflow!(ctx)
    pid = start_orchestrator(ctx, :DeferredRetryHoldOrchestrator)
    issue = issue("issue-usage-deferred", "MT-DEFERRED")
    Application.put_env(:symphony_elixir, :memory_tracker_issues, [issue])
    token = make_ref()

    :sys.replace_state(pid, fn state ->
      %{
        state
        | usage_limits: %{@anthropic => hold(ctx)},
          dispatch_readiness_tasks: %{make_ref() => %{kind: :poll, issues: []}},
          retry_attempts: %{issue.id => %{attempt: 2, retry_token: token, identifier: issue.identifier, repo_key: Config.repo_key!()}},
          claimed: MapSet.new([issue.id])
      }
    end)

    state = deliver(pid, {:retry_issue, issue.id, token})
    assert %{attempt: 2, reason: "dispatch readiness task already in flight"} = state.slot_waiting[issue.id]

    # The readiness result's dispatch pass finds the hold: the retry is held again, not dropped.
    state = Orchestrator.dispatch_chosen_issues_for_test([issue], %{state | dispatch_readiness_tasks: %{}})

    assert %{attempt: 2, delay_type: :usage_limit, usage_limit_key: @anthropic} = state.retry_attempts[issue.id]
    assert MapSet.member?(state.claimed, issue.id)
    refute Map.has_key?(state.slot_waiting, issue.id)
    refute Map.has_key?(state.running, issue.id)

    # At resume_at it goes out as the canary with the same attempt.
    set_clock(ctx, DateTime.add(ctx.now, 3720))
    state = Orchestrator.start_usage_limit_canary_for_test(state, @anthropic, fn _ids -> {:ok, [issue]} end)
    assert %{phase: :canary, canary_issue_id: "issue-usage-deferred"} = state.usage_limits[@anthropic]

    state = Orchestrator.dispatch_chosen_issues_for_test([issue], state)
    assert %{retry_attempt: 2} = state.running[issue.id]
  end

  test "a slot waiter with no attempt that the hold skips is dropped from the pass as before", ctx do
    write_usage_workflow!(ctx)
    issue = issue("issue-usage-fresh-wait", "MT-FRESH-WAIT")
    waiting = %{identifier: issue.identifier, title: issue.title, state: issue.state, reason: "work slots full", since: DateTime.utc_now()}
    state = %{orchestrator_state() | usage_limits: %{@anthropic => hold(ctx)}, slot_waiting: %{issue.id => waiting}}

    state = Orchestrator.dispatch_chosen_issues_for_test([issue], state)

    assert state.slot_waiting == %{}
    assert state.retry_attempts == %{}
  end

  test "the resume timer dispatches the held issue as the canary with the same attempt, and its clean exit clears the hold", ctx do
    write_usage_workflow!(ctx)
    pid = start_orchestrator(ctx, :ResumeOrchestrator)
    issue = issue("issue-usage-resume", "MT-RESUME")
    {worker_pid, worker_ref, _run_id} = start_run!(pid, issue)
    send(pid, {:DOWN, worker_ref, :process, worker_pid, {:usage_limited, usage_info(ctx)}})
    assert %{attempt: 3} = :sys.get_state(pid).retry_attempts[issue.id]

    # A timer that fires early (the hold was refreshed) changes nothing.
    send(pid, {:usage_limit_resume, @anthropic})
    assert Map.has_key?(:sys.get_state(pid).usage_limits, @anthropic)

    Application.put_env(:symphony_elixir, :memory_tracker_issues, [issue])
    # A forced poll reads the new list even when a poll that read the old one is still in flight;
    # resetting the due times would let that poll's result put the repo out of reach again.
    :ok = Orchestrator.request_refresh(pid, Config.repo_key!(), due: :now)
    set_clock(ctx, DateTime.add(ctx.now, 3720))

    log =
      capture_log(fn ->
        send(pid, {:usage_limit_resume, @anthropic})
        wait_until(fn -> Enum.find(RunStore.list_runs(:all), &(&1.issue_id == issue.id and &1.status != "usage_limited")) end)
        wait_until(fn -> :sys.get_state(pid).usage_limits == %{} end)
      end)

    assert log =~ "Usage limit canary provider=anthropic scope=all issue_identifier=MT-RESUME"
    assert log =~ "Usage limit resumed provider=anthropic scope=all paused_for_s=3720"
    assert %{attempt: 3} = Enum.find(RunStore.list_runs(:all), &(&1.issue_id == issue.id and &1.status != "usage_limited"))
    assert RunStore.get_usage_limits() == %{}
    refute Map.has_key?(:sys.get_state(pid).usage_limits, @anthropic)

    # A resume for a hold that is already gone is ignored.
    send(pid, {:usage_limit_resume, @anthropic})
    assert :sys.get_state(pid).usage_limits == %{}
  end

  test "the snapshot lists the hold and its blocker, and one event goes out per transition", ctx do
    write_usage_workflow!(ctx)
    pid = start_orchestrator(ctx, :SnapshotOrchestrator)
    first = issue("issue-usage-snap-1", "MT-SNAP-1")
    second = issue("issue-usage-snap-2", "MT-SNAP-2")
    {first_pid, first_ref, _run_id} = start_run!(pid, first)
    {second_pid, second_ref, _run_id} = start_run!(pid, second)
    :ok = Notifications.subscribe()

    assert %{usage_limits: [], dispatch_state: %{active?: true, blockers: []}} = GenServer.call(pid, :snapshot)

    send(pid, {:codex_worker_update, first.id, %{event: :notification, timestamp: DateTime.utc_now(), usage_windows: %{"five_hour" => %{resets_at: DateTime.add(ctx.now, 3600), utilization: 0.97}}}})
    # Both runs hit the same limit: one hold, one "paused" event.
    send(pid, {:DOWN, first_ref, :process, first_pid, {:usage_limited, usage_info(ctx)}})
    send(pid, {:DOWN, second_ref, :process, second_pid, {:usage_limited, usage_info(ctx)}})
    snapshot = GenServer.call(pid, :snapshot)

    resume_at = DateTime.add(ctx.now, 3720)
    resets_at = DateTime.add(ctx.now, 3600)

    assert [
             %{
               provider: "anthropic",
               scope: :all,
               reason: "claude_usage_limit",
               window: "five_hour",
               phase: :paused,
               since: since,
               resets_at: ^resets_at,
               resume_at: ^resume_at,
               source: :rate_limit_event,
               utilization: 0.97,
               issue_identifier: "MT-SNAP-2"
             }
           ] = snapshot.usage_limits

    assert since == ctx.now

    # Every run profile is Claude, so dispatch is paused.
    assert %{active?: false, blockers: [blocker]} = snapshot.dispatch_state

    assert %{text: "Claude's 5-hour limit until " <> time} = blocker
    assert time =~ ~r/\A\d{2}:\d{2} UTC([+-]\d{1,2}(:\d{2})?)?\z/

    assert Map.delete(blocker, :text) == %{
             kind: :usage_limit,
             provider: "anthropic",
             scope: :all,
             reason: "claude_usage_limit",
             window: "five_hour",
             resets_at: resets_at,
             resume_at: resume_at,
             phase: :paused
           }

    # The hold is a reason of Symphony's pause that does not pause all dispatch.
    text = blocker.text

    assert %{paused: false, reasons: [%{kind: :environment, text: ^text, waits_on: %{condition: "usage_limit:anthropic:all"}}]} =
             snapshot.pause

    assert_receive {:notification_event, %Notifications.Event{event: "usage_limit_paused"} = paused}, 1_000
    assert paused.issue_identifier == "MT-SNAP-1"
    assert paused.reason == "Claude 5-hour limit; resumes at #{DateTime.to_iso8601(resume_at)}"
    assert %{provider: "anthropic", scope: "all", window: "five_hour", resume_at: ^resume_at} = paused.metadata
    refute_receive {:notification_event, %Notifications.Event{event: "usage_limit_paused"}}, 100

    set_clock(ctx, resume_at)

    # Starting the canary is not a resume: the hold stays, shown in the canary phase.
    # The memory tracker lists neither run, so a poll would find the canary gone and pick the
    # other, then clear the hold with nothing left: keep the pick from polling at once.
    :sys.replace_state(pid, &%{&1 | next_poll_due_at_ms: System.monotonic_time(:millisecond)})
    capture_log(fn -> deliver(pid, {:usage_limit_resume, @anthropic}) end)

    assert %{usage_limits: [%{phase: :canary}], dispatch_state: %{blockers: [%{phase: :canary}]}} = GenServer.call(pid, :snapshot)
    refute_receive {:notification_event, %Notifications.Event{event: "usage_limit_resumed"}}, 100
  end

  # The ticket walkthrough end to end: a fake `claude` rejects the five-hour window once.
  test "a rejected five_hour window pauses, shows in the state API and banner, then resumes", ctx do
    # The limit resets an hour from the injected clock; the test moves the clock there.
    resume_at = DateTime.add(ctx.now, 3600)
    rejected_once = Path.join(ctx.test_root, "rejected-once")
    fake_claude = Path.join(ctx.test_root, "fake-claude-limited")

    File.write!(fake_claude, """
    #!/bin/sh
    cat > /dev/null
    if [ ! -f #{rejected_once} ]; then
      touch #{rejected_once}
      printf '%s\\n' '{"type":"system","subtype":"init","session_id":"sess-limit","cwd":"/tmp","tools":[],"mcp_servers":[{"name":"symphony","status":"connected"}],"model":"claude-opus-5-5","permissionMode":"default","apiKeySource":"env"}'
      printf '{"type":"rate_limit_event","rate_limit_info":{"status":"rejected","resetsAt":%s,"rateLimitType":"five_hour","utilization":1.0},"session_id":"sess-limit"}\\n' #{DateTime.to_unix(resume_at)}
      exit 1
    fi
    exec #{ctx.fake_claude}
    """)

    File.chmod!(fake_claude, 0o755)

    write_usage_workflow!(%{ctx | fake_claude: fake_claude},
      agent_usage_limit: %{resume_margin_seconds: 0},
      tracker_active_states: ["Todo"]
    )

    issue = issue("issue-usage-walk", "MT-WALK", %{state: "Todo"})
    Application.put_env(:symphony_elixir, :memory_tracker_issues, [issue])
    :ok = Notifications.subscribe()

    name = Module.concat(__MODULE__, :WalkthroughOrchestrator)

    capture_log(fn ->
      pid = start_orchestrator(ctx, :WalkthroughOrchestrator)

      # 1. The run ends usage_limited.
      wait_until(fn -> Enum.find(RunStore.list_runs(:all), &(&1.issue_id == issue.id and &1.status == "usage_limited")) end)

      # 2. and 3. The state API lists the hold and its blocker; the banner reads from it. The API
      # reads the last published snapshot, so wait for one taken after the pause.
      payload =
        wait_until(fn ->
          payload = SymphonyElixirWeb.Presenter.state_payload(name, 1_000)
          payload.usage_limits != [] and payload
        end)

      expected_resume_at = DateTime.to_iso8601(resume_at)
      assert [%{provider: "anthropic", window: "five_hour", resume_at: ^expected_resume_at} = hold] = payload.usage_limits
      assert [%{kind: :usage_limit, provider: "anthropic", window: "five_hour"}] = payload.dispatch_state.blockers
      assert payload.dispatch_state.active? == false
      assert UsageLimit.banner(hold, ctx.now, to_local: & &1) == "Paused: Claude 5-hour limit, resumes ~13:00"

      # 4. Past resume_at the hold clears and the issue runs again.
      set_clock(ctx, resume_at)
      send(pid, {:usage_limit_resume, @anthropic})
      wait_until(fn -> SymphonyElixirWeb.Presenter.state_payload(name, 1_000).usage_limits == [] end)
      assert SymphonyElixirWeb.Presenter.state_payload(name, 1_000).dispatch_state.blockers == []
      # The hold's reason left Symphony's pause with it.
      assert Pauses.get(:symphony) == {:ok, nil}
      wait_until(fn -> Enum.find(RunStore.list_runs(:all), &(&1.issue_id == issue.id and &1.status != "usage_limited")) end)
    end)

    assert_receive {:notification_event, %Notifications.Event{event: "usage_limit_paused", issue_identifier: "MT-WALK"}}, 1_000
    assert_receive {:notification_event, %Notifications.Event{event: "usage_limit_resumed"}}, 1_000
    refute_receive {:notification_event, %Notifications.Event{event: "usage_limit_" <> _}}, 200
  end

  # TP-555: during a network outage Claude ends each turn on `API Error: Can't reach the API
  # server … (ENOTFOUND)` with nothing used. A fake `claude` does that for its first two runs.
  test "a turn that can't reach the model API holds the provider, probes with backoff and never parks the issue", ctx do
    runs = Path.join(ctx.test_root, "outage-runs")
    fake_claude = Path.join(ctx.test_root, "fake-claude-outage")
    # Quoted for the single-quoted shell strings below.
    api_error = String.replace("API Error: Can't reach the API server — check your internet or DNS (ENOTFOUND)", "'", ~S('"'"'))

    File.write!(fake_claude, """
    #!/bin/sh
    cat > /dev/null
    echo run >> #{runs}
    if [ "$(wc -l < #{runs})" -le 2 ]; then
      printf '%s\\n' '{"type":"system","subtype":"init","session_id":"sess-outage","cwd":"/tmp","tools":[],"mcp_servers":[{"name":"symphony","status":"connected"}],"model":"claude-opus-5-5","permissionMode":"default","apiKeySource":"env"}'
      printf '%s\\n' '{"type":"system","subtype":"api_error","level":"error","error":{"cause":{"code":"ENOTFOUND"}},"retryInMs":500,"retryAttempt":10,"maxRetries":10,"session_id":"sess-outage"}'
      printf '%s\\n' '{"type":"assistant","message":{"id":"msg-outage","type":"message","role":"assistant","model":"<synthetic>","content":[{"type":"text","text":"#{api_error}"}],"usage":{"input_tokens":0,"output_tokens":0}},"session_id":"sess-outage"}'
      printf '%s\\n' '{"type":"result","subtype":"success","is_error":true,"duration_ms":180000,"num_turns":1,"result":"#{api_error}","session_id":"sess-outage","total_cost_usd":0,"usage":{"input_tokens":0,"output_tokens":0,"cache_creation_input_tokens":0,"cache_read_input_tokens":0}}'
      exit 1
    fi
    exec #{ctx.fake_claude}
    """)

    File.chmod!(fake_claude, 0o755)

    # `auto_pause` is about usage limits: an unreachable API is held either way.
    write_usage_workflow!(%{ctx | fake_claude: fake_claude},
      agent_usage_limit: %{auto_pause: false},
      tracker_active_states: ["Todo"]
    )

    issue = issue("issue-outage", "MT-OUTAGE", %{state: "Todo"})
    Application.put_env(:symphony_elixir, :memory_tracker_issues, [issue])
    Application.put_env(:symphony_elixir, :memory_tracker_recipient, self())
    on_exit(fn -> Application.delete_env(:symphony_elixir, :memory_tracker_recipient) end)
    :ok = Notifications.subscribe()
    name = Module.concat(__MODULE__, :OutageOrchestrator)
    outage_runs = fn -> Enum.filter(RunStore.list_runs(:all), &(&1.issue_id == issue.id and &1.status == "model_api_unreachable")) end

    log =
      capture_log(fn ->
        pid = start_orchestrator(ctx, :OutageOrchestrator)

        # 1. The run ends on the outage, not as a completed turn: its retry is held on the
        # provider hold with its attempt, and the first probe is a minute away.
        wait_until(fn -> length(outage_runs.()) == 1 end)
        state = wait_until(fn -> (state = :sys.get_state(pid)) && state.usage_limits[@anthropic] && state end)
        first_probe = DateTime.add(ctx.now, 60)

        assert %{reason: "model_api_unreachable", source: :api_unreachable, error: "ENOTFOUND", retry_seconds: 60, resume_at: ^first_probe} =
                 state.usage_limits[@anthropic]

        assert %{attempt: attempt, delay_type: :usage_limit, usage_limit_key: @anthropic, error: error} = state.retry_attempts[issue.id]
        assert error == "model API unreachable (provider=anthropic error=ENOTFOUND); probing again at #{DateTime.to_iso8601(first_probe)}"

        # 2. The state API shows the hold while it lasts.
        payload =
          wait_until(fn ->
            payload = SymphonyElixirWeb.Presenter.state_payload(name, 1_000)
            payload.usage_limits != [] and payload
          end)

        assert [%{reason: "model_api_unreachable", source: "api_unreachable", error: "ENOTFOUND", banner: _banner} = hold] = payload.usage_limits
        assert [%{kind: :usage_limit, reason: "model_api_unreachable"}] = payload.dispatch_state.blockers
        assert payload.dispatch_state.active? == false
        assert UsageLimit.banner(hold, ctx.now, to_local: & &1) == "Paused: Claude API unreachable (ENOTFOUND), retries ~12:01"

        # 3. The probe still can't reach the API: the wait doubles, the attempt stays.
        set_clock(ctx, first_probe)
        send(pid, {:usage_limit_resume, @anthropic})
        wait_until(fn -> length(outage_runs.()) == 2 end)
        second_probe = DateTime.add(first_probe, 120)

        wait_until(fn ->
          match?(%{phase: :paused, retry_seconds: 120}, :sys.get_state(pid).usage_limits[@anthropic])
        end)

        state = :sys.get_state(pid)
        assert %{resume_at: ^second_probe, since: since} = state.usage_limits[@anthropic]
        assert since == ctx.now
        assert %{attempt: ^attempt, delay_type: :usage_limit} = state.retry_attempts[issue.id]

        # 4. The API is back: the next probe runs normally and the hold clears.
        set_clock(ctx, second_probe)
        send(pid, {:usage_limit_resume, @anthropic})
        wait_until(fn -> Enum.find(RunStore.list_runs(:all), &(&1.issue_id == issue.id and &1.status == "success")) end)
        wait_until(fn -> SymphonyElixirWeb.Presenter.state_payload(name, 1_000).usage_limits == [] end)
      end)

    assert length(Regex.scan(~r/Model API unreachable \(ENOTFOUND\); holding dispatch provider=anthropic/, log)) == 1
    assert log =~ "Model API still unreachable (ENOTFOUND) provider=anthropic next_probe_at=#{DateTime.to_iso8601(DateTime.add(ctx.now, 180))}"
    refute log =~ "Parking"
    refute_received {:memory_tracker_state_update, "issue-outage", "Backlog"}
    refute_received {:notification_event, %Notifications.Event{event: "run_failed"}}
    assert_received {:notification_event, %Notifications.Event{event: "usage_limit_paused", reason: "Claude API unreachable; resumes at " <> _}}
  end

  # TP-1515: when the provider refuses the agent's sign-in, Claude prints the refusal as its result
  # and exits at once. A fake `claude` does that for its first two runs.
  test "an agent that can't sign in holds the provider, counts no attempt, asks once in time and starts by itself", ctx do
    runs = Path.join(ctx.test_root, "sign-in-runs")
    fake_claude = Path.join(ctx.test_root, "fake-claude-sign-in")
    message = "Failed to authenticate. API Error: 403 Attention Required! | Cloudflare"

    File.write!(fake_claude, """
    #!/bin/sh
    cat > /dev/null
    echo run >> #{runs}
    if [ "$(wc -l < #{runs})" -le 2 ]; then
      printf '%s\\n' '{"type":"system","subtype":"init","session_id":"sess-sign-in","cwd":"/tmp","tools":[],"mcp_servers":[{"name":"symphony","status":"connected"}],"model":"claude-opus-5-5","permissionMode":"default","apiKeySource":"none"}'
      printf '%s\\n' '{"type":"result","subtype":"success","is_error":true,"duration_ms":1500,"num_turns":1,"result":"#{message}","session_id":"sess-sign-in","total_cost_usd":0,"usage":{"input_tokens":0,"output_tokens":0}}'
      exit 1
    fi
    exec #{ctx.fake_claude}
    """)

    File.chmod!(fake_claude, 0o755)

    write_usage_workflow!(%{ctx | fake_claude: fake_claude},
      agent_usage_limit: %{auto_pause: false, sign_in_ask_after_seconds: 60},
      tracker_active_states: ["Todo"]
    )

    issue = issue("issue-sign-in", "MT-SIGN-IN", %{state: "Todo"})
    Application.put_env(:symphony_elixir, :memory_tracker_issues, [issue])
    name = Module.concat(__MODULE__, :SignInOrchestrator)
    held_runs = fn -> Enum.filter(RunStore.list_runs(:all), &(&1.issue_id == issue.id and &1.status == "model_api_unreachable")) end
    sign_in_questions = fn -> Enum.filter(Questions.open(:symphony), &match?("sign_in:" <> _, &1.step)) end

    log =
      capture_log(fn ->
        pid = start_orchestrator(ctx, :SignInOrchestrator)

        # 1. The run ends on the refused sign-in, never as the agent's answer: the provider is held,
        # the retry keeps its attempt, and nobody is asked yet.
        wait_until(fn -> length(held_runs.()) == 1 end)
        state = wait_until(fn -> (state = :sys.get_state(pid)) && state.usage_limits[@anthropic] && state end)
        first_probe = DateTime.add(ctx.now, 60)

        assert %{reason: "model_api_sign_in_failed", source: :api_unreachable, error: ^message, since: since, resume_at: ^first_probe} =
                 state.usage_limits[@anthropic]

        assert since == ctx.now
        assert %{attempt: attempt, delay_type: :usage_limit, error: error} = state.retry_attempts[issue.id]
        assert error == "the agent could not sign in to Claude (#{message}); trying again at #{DateTime.to_iso8601(first_probe)}"
        assert [%{error: "agent exited: the agent could not sign in (" <> _}] = held_runs.()
        assert sign_in_questions.() == []

        # 2. The ticket waits for the provider in words, with the message and since when.
        snapshot = Orchestrator.snapshot(name, 1_000)
        assert [%{issue_id: "issue-sign-in", sign_in: sign_in}] = snapshot.retrying
        assert %{provider: "anthropic", cause: :sign_in, error: ^message, sign_in_since: ^since} = sign_in

        assert %{kind: "waiting_for_provider", word: "Waiting: the agent can't sign in to " <> _, cause: cause} =
                 Situation.read(%{repo_key: Config.repo_key!(), issue_id: issue.id, issue_identifier: issue.identifier, phase: "Todo"}, Situation.live_facts(snapshot, ctx.now), [])

        assert cause =~ message
        assert cause =~ "since"

        payload = SymphonyElixirWeb.Presenter.state_payload(name, 1_000)
        assert [%{reason: "model_api_sign_in_failed", error: ^message} = hold] = payload.usage_limits
        assert UsageLimit.banner(hold, ctx.now, to_local: & &1) == "Paused: The agent can't sign in to Claude (#{message}), retries ~12:01"

        # 3. The probe is refused too, a minute after the hold began: the hold keeps its since and
        # attempt, and asks a person once, on Symphony itself.
        set_clock(ctx, first_probe)
        send(pid, {:usage_limit_resume, @anthropic})
        wait_until(fn -> length(held_runs.()) == 2 end)

        wait_until(fn ->
          match?(%{phase: :paused, retry_seconds: 120}, :sys.get_state(pid).usage_limits[@anthropic])
        end)

        assert %{attempt: ^attempt} = :sys.get_state(pid).retry_attempts[issue.id]
        assert [%{title: "Agents can't sign in to Claude", why: why}] = wait_until(sign_in_questions)
        assert why =~ "Failed to authenticate"

        # 4. Sign-in works again: the next probe runs, the hold lifts, and the question is withdrawn.
        set_clock(ctx, DateTime.add(first_probe, 120))
        send(pid, {:usage_limit_resume, @anthropic})
        wait_until(fn -> Enum.find(RunStore.list_runs(:all), &(&1.issue_id == issue.id and &1.status == "success")) end)
        wait_until(fn -> :sys.get_state(pid).usage_limits == %{} end)
        assert sign_in_questions.() == []
      end)

    assert length(Regex.scan(~r/Agents can't sign in; holding dispatch \(Failed to authenticate/, log)) == 1
    assert log =~ "Agents still can't sign in (#{message}) provider=anthropic"
    assert log =~ "Agents can't sign in provider=anthropic since=#{DateTime.to_iso8601(ctx.now)}; asked a person"
    refute log =~ "Parking"
  end

  test "a partial hold is listed but leaves dispatch active for the other provider", ctx do
    write_usage_workflow!(ctx, agent_run_profiles: %{"rework" => %{"provider" => "openrouter", "model" => "openai/gpt-5"}})
    pid = start_orchestrator(ctx, :PartialHoldOrchestrator)
    :sys.replace_state(pid, &%{&1 | usage_limits: %{@anthropic => hold(ctx)}})

    assert %{usage_limits: [%{provider: "anthropic"}], dispatch_state: %{active?: true, blockers: [%{kind: :usage_limit}]}} =
             GenServer.call(pid, :snapshot)
  end

  test "an operator pause set during the hold stays paused after auto-resume", ctx do
    write_usage_workflow!(ctx)
    pid = start_orchestrator(ctx, :OperatorPauseOrchestrator)
    issue = issue("issue-usage-operator", "MT-OPERATOR")
    {worker_pid, worker_ref, _run_id} = start_run!(pid, issue)
    send(pid, {:DOWN, worker_ref, :process, worker_pid, {:usage_limited, usage_info(ctx)}})

    assert {:ok, %{paused: true}} = Orchestrator.pause_dispatch(pid, "maintenance")
    set_clock(ctx, DateTime.add(ctx.now, 3720))
    state = deliver(pid, {:usage_limit_resume, @anthropic})

    assert %{phase: :canary, canary_issue_id: "issue-usage-operator"} = state.usage_limits[@anthropic]
    # Symphony's pause holds both reasons; the hold's canary leaves the Director's in place.
    assert {:ok, %{reasons: [%{kind: :environment}, %{kind: :person, text: "maintenance"}]}} = Pauses.get(:symphony)
    assert %{paused: true, reason: "maintenance"} = Orchestrator.pause_status(pid)
    assert %{attempt: 3, reason: "usage limit resumed"} = state.slot_waiting[issue.id]
    refute Map.has_key?(state.retry_attempts, issue.id)
    refute MapSet.member?(state.claimed, issue.id)
  end

  test "the hold survives a restart and its timer is re-armed", ctx do
    write_usage_workflow!(ctx)
    pid = start_orchestrator(ctx, :RestartOrchestrator)
    issue = issue("issue-usage-restart", "MT-RESTART")
    {worker_pid, worker_ref, _run_id} = start_run!(pid, issue)
    send(pid, {:DOWN, worker_ref, :process, worker_pid, {:usage_limited, usage_info(ctx)}})
    :sys.get_state(pid)
    GenServer.stop(pid)

    restarted = start_orchestrator(ctx, :RestartedOrchestrator)
    state = :sys.get_state(restarted)

    assert %{resume_at: resume_at, issue_identifier: "MT-RESTART"} = state.usage_limits[@anthropic]
    assert resume_at == DateTime.add(ctx.now, 3720)
    assert remaining = Process.read_timer(state.usage_limit_timers[@anthropic])
    assert remaining > 3_700_000
    assert %{attempt: 3, usage_limit_key: @anthropic, delay_type: :usage_limit} = state.retry_attempts[issue.id]

    set_clock(ctx, DateTime.add(ctx.now, 3720))
    assert %{attempt: 3} = deliver(restarted, {:usage_limit_resume, @anthropic}).slot_waiting[issue.id]
  end

  test "an unknown reset uses the remembered window reset time from worker updates", ctx do
    write_usage_workflow!(ctx)
    pid = start_orchestrator(ctx, :WindowsOrchestrator)
    issue = issue("issue-usage-windows", "MT-WINDOWS")
    {worker_pid, worker_ref, _run_id} = start_run!(pid, issue)
    seven_day_reset = DateTime.add(ctx.now, 86_400)

    send(
      pid,
      {:codex_worker_update, issue.id,
       %{
         event: :notification,
         timestamp: DateTime.utc_now(),
         payload: "rate_limit seven_day allowed_warning",
         usage_windows: %{
           "five_hour" => %{status: "allowed", resets_at: DateTime.add(ctx.now, 600), utilization: 0.4},
           "seven_day" => %{status: "allowed_warning", resets_at: seven_day_reset, utilization: 0.97}
         }
       }}
    )

    send(pid, {:DOWN, worker_ref, :process, worker_pid, {:usage_limited, unknown_reset_info(ctx)}})
    state = :sys.get_state(pid)

    assert state.usage_limits[@anthropic].resume_at == DateTime.add(seven_day_reset, 120)
    assert %{{"anthropic", "seven_day"} => %{resets_at: ^seven_day_reset}} = state.usage_windows
  end

  test "an operator PR dispatch is refused while the provider is held", ctx do
    root = Path.join(ctx.test_root, "pr-repo")
    File.mkdir_p!(root)
    {_, 0} = System.cmd("git", ["-C", root, "init", "-b", "main"], stderr_to_stdout: true)
    {_, 0} = System.cmd("git", ["-C", root, "remote", "add", "origin", "git@github.com:example/repo.git"], stderr_to_stdout: true)
    write_usage_workflow!(ctx, workspace_strategy: "worktree", workspace_repo: root)
    pid = start_orchestrator(ctx, :PrDispatchOrchestrator)
    :sys.replace_state(pid, &%{&1 | usage_limits: %{@anthropic => hold(ctx)}})

    pr =
      Jason.encode!(%{
        "number" => 123,
        "state" => "OPEN",
        "title" => "Fix CI",
        "body" => "Build is red",
        "url" => "https://github.com/example/repo/pull/123",
        "headRefName" => "feature/fix-ci",
        "baseRefName" => "main",
        "headRepository" => %{"nameWithOwner" => "example/repo"}
      })

    gh_runner = fn ["pr", "view", "123" | _rest], _opts -> {pr, 0} end
    assert {:error, :usage_limited} = Orchestrator.dispatch_pr(pid, "123", gh_runner: gh_runner)
  end

  # Holds `held` on the usage limit, then makes `canary` (left running) the hold's canary.
  defp start_canary!(ctx, pid, %Issue{} = canary, held) do
    {canary_pid, canary_ref, _run_id} = start_run!(pid, canary)

    for %Issue{} = issue <- held do
      {worker_pid, worker_ref, _run_id} = start_run!(pid, issue)
      send(pid, {:DOWN, worker_ref, :process, worker_pid, {:usage_limited, usage_info(ctx)}})
    end

    :sys.replace_state(pid, fn state ->
      %{state | usage_limits: %{@anthropic => UsageLimit.canary(state.usage_limits[@anthropic], canary.id)}}
    end)

    {canary_pid, canary_ref}
  end

  test "at resume_at only the first held run in dispatch order goes out, and the hold keeps the provider's slots", ctx do
    write_usage_workflow!(ctx)
    pid = start_orchestrator(ctx, :CanaryOrchestrator)
    working = issue("issue-canary-working", "MT-WORKING")
    landing = issue("issue-canary-landing", "MT-LANDING", %{state: "Merging"})

    for %Issue{} = held <- [working, landing] do
      {worker_pid, worker_ref, _run_id} = start_run!(pid, held)
      send(pid, {:DOWN, worker_ref, :process, worker_pid, {:usage_limited, usage_info(ctx)}})
    end

    Application.put_env(:symphony_elixir, :memory_tracker_issues, [working, landing])
    set_clock(ctx, DateTime.add(ctx.now, 3720))

    log =
      capture_log(fn -> send(self(), {:state, deliver(pid, {:usage_limit_resume, @anthropic})}) end)

    assert_received {:state, state}
    assert log =~ "Usage limit canary provider=anthropic scope=all issue_identifier=MT-LANDING"
    assert %{phase: :canary, canary_issue_id: "issue-canary-landing"} = state.usage_limits[@anthropic]
    assert %{phase: :canary} = RunStore.get_usage_limits()[@anthropic]
    assert %{attempt: 3} = state.slot_waiting[landing.id]
    assert %{attempt: 3, usage_limit_key: @anthropic} = state.retry_attempts[working.id]
    refute Map.has_key?(state.usage_limit_timers, @anthropic)

    # Only the canary may take a slot: the other held run and new Claude work stay held.
    assert Orchestrator.should_dispatch_issue_for_test(landing, %{state | claimed: MapSet.new()})
    refute Orchestrator.should_dispatch_issue_for_test(working, %{state | claimed: MapSet.new()})
    refute Orchestrator.should_dispatch_issue_for_test(issue("issue-canary-fresh", "MT-FRESH", %{state: "Todo"}), state)

    # A late resume timer leaves the canary alone, and a held retry that comes due waits the
    # unknown-reset interval rather than spinning.
    assert {:noreply, late} = Orchestrator.handle_info({:usage_limit_resume, @anthropic}, state)
    assert %{phase: :canary, canary_issue_id: "issue-canary-landing"} = late.usage_limits[@anthropic]

    assert {:noreply, retried} =
             Orchestrator.handle_retry_issue_for_test(state, working.id, 3, %{identifier: working.identifier}, fn _ids -> {:ok, [working]} end)

    assert %{attempt: 3, delay_type: :usage_limit, due_at_ms: due_at_ms} = retried.retry_attempts[working.id]
    delay_ms = due_at_ms - System.monotonic_time(:millisecond)
    assert delay_ms > 890_000 and delay_ms <= 900_000
    Process.cancel_timer(retried.retry_attempts[working.id].timer_ref)
  end

  test "the canary falls back to issue id order when the tracker cannot order the held runs", ctx do
    write_usage_workflow!(ctx)
    pid = start_orchestrator(ctx, :CanaryFallbackOrchestrator)

    for %Issue{} = held <- [issue("issue-canary-b", "MT-B"), issue("issue-canary-a", "MT-A")] do
      {worker_pid, worker_ref, _run_id} = start_run!(pid, held)
      send(pid, {:DOWN, worker_ref, :process, worker_pid, {:usage_limited, usage_info(ctx)}})
    end

    state = :sys.get_state(pid)
    on_exit(fn -> Enum.each(state.retry_attempts, fn {_id, retry} -> Process.cancel_timer(retry.timer_ref) end) end)
    set_clock(ctx, DateTime.add(ctx.now, 3720))

    # A read that fails, returns nothing or dies still sends a canary; the other run stays held.
    log =
      capture_log(fn ->
        for fetcher <- [fn _ids -> {:error, :boom} end, fn _ids -> {:ok, []} end, fn _ids -> exit(:boom) end] do
          canary_state = Orchestrator.start_usage_limit_canary_for_test(state, @anthropic, fetcher)
          assert %{phase: :canary, canary_issue_id: "issue-canary-a"} = canary_state.usage_limits[@anthropic]
          assert %{usage_limit_key: @anthropic} = canary_state.retry_attempts["issue-canary-b"]
          assert canary_state.tracker_tasks == %{}
        end
      end)

    assert log =~ "Async Linear task usage_limit_canary exited before replying: :boom"
  end

  test "the canary read runs outside the orchestrator, which answers while it is in flight and keeps every held run held", ctx do
    write_usage_workflow!(ctx)
    pid = start_orchestrator(ctx, :CanaryReadOrchestrator)
    held = [issue("issue-canary-read-b", "MT-READ-B"), issue("issue-canary-read-a", "MT-READ-A")]

    for %Issue{} = issue <- held do
      {worker_pid, worker_ref, _run_id} = start_run!(pid, issue)
      send(pid, {:DOWN, worker_ref, :process, worker_pid, {:usage_limited, usage_info(ctx)}})
    end

    Application.put_env(:symphony_elixir, :memory_tracker_issues, held)
    on_exit(fn -> Application.delete_env(:symphony_elixir, :memory_tracker_fetch_states_sleep_ms) end)
    # Far longer than the test; the read is stopped below.
    Application.put_env(:symphony_elixir, :memory_tracker_fetch_states_sleep_ms, 60_000)
    # Both runs are held before the clock reaches resume_at, so only the message below resumes.
    wait_until(fn -> map_size(:sys.get_state(pid).retry_attempts) == 2 end)
    set_clock(ctx, DateTime.add(ctx.now, 3720))
    tasks_before = Task.Supervisor.children(SymphonyElixir.TaskSupervisor)
    send(pid, {:usage_limit_resume, @anthropic})

    assert %{tracker_tasks: tasks} = state = :sys.get_state(pid)
    assert [%{kind: :usage_limit_canary, key: @anthropic, issue_ids: ["issue-canary-read-a", "issue-canary-read-b"]}] = Map.values(tasks)

    # While Linear has not answered, the orchestrator answers snapshot calls and the hold stays.
    assert %{usage_limits: [%{phase: :paused}], retrying: retrying} = GenServer.call(pid, :snapshot, 1_000)
    assert length(retrying) == 2
    assert %{usage_limits: [%{phase: :paused}]} = Orchestrator.snapshot(pid, 1_000)
    assert state.slot_waiting == %{}

    for %Issue{id: issue_id} = issue <- held do
      assert %{usage_limit_key: @anthropic} = state.retry_attempts[issue_id]
      refute Orchestrator.should_dispatch_issue_for_test(issue, %{state | claimed: MapSet.new()})
    end

    # A late resume timer starts no second read, and a held retry that comes due stays held,
    # waiting the unknown-reset interval, rather than being read again.
    send(pid, {:usage_limit_resume, @anthropic})
    [%Issue{id: due_id} | _] = held
    send(pid, {:retry_issue, due_id, state.retry_attempts[due_id].retry_token})

    state = :sys.get_state(pid)
    assert [%{kind: :usage_limit_canary}] = Map.values(state.tracker_tasks)
    assert %{usage_limit_key: @anthropic, due_at_ms: due_at_ms, timer_ref: timer_ref} = state.retry_attempts[due_id]
    assert is_integer(Process.read_timer(timer_ref))
    delay_ms = due_at_ms - System.monotonic_time(:millisecond)
    assert delay_ms > 890_000 and delay_ms <= 900_000
    assert state.slot_waiting == %{}

    # A read that dies keeps the hold and still sends a canary, in issue id order.
    [task_pid] = Task.Supervisor.children(SymphonyElixir.TaskSupervisor) -- tasks_before

    log =
      capture_log(fn ->
        Process.exit(task_pid, :kill)
        wait_until(fn -> :sys.get_state(pid).tracker_tasks == %{} end)
      end)

    assert log =~ "Async Linear task usage_limit_canary exited before replying: :killed"
    assert log =~ "Usage limit canary provider=anthropic scope=all issue_identifier=MT-READ-A"
    state = :sys.get_state(pid)
    on_exit(fn -> Enum.each(state.retry_attempts, fn {_id, retry} -> Process.cancel_timer(retry.timer_ref) end) end)
    assert %{phase: :canary, canary_issue_id: "issue-canary-read-a"} = state.usage_limits[@anthropic]
    assert %{usage_limit_key: @anthropic} = state.retry_attempts["issue-canary-read-b"]
  end

  test "a canary read whose hold moved on while it was in flight changes nothing", ctx do
    write_usage_workflow!(ctx)
    due = DateTime.add(ctx.now, 3720)
    held = %{"issue-canary-stale" => %{attempt: 3, identifier: "MT-STALE", usage_limit_key: @anthropic, repo_key: Config.repo_key!()}}
    ref = make_ref()

    answer = fn usage_limits, attrs ->
      state =
        struct!(
          orchestrator_state(),
          Map.merge(
            %{
              clock: fn -> due end,
              usage_limits: usage_limits,
              retry_attempts: held,
              tracker_tasks: %{ref => %{kind: :usage_limit_canary, key: @anthropic, issue_ids: Map.keys(held)}}
            },
            attrs
          )
        )

      {:noreply, state} = Orchestrator.handle_info({ref, {:tracker_task_result, {:ok, []}}}, state)
      assert state.tracker_tasks == %{}
      state
    end

    # Cleared, refreshed with time left, turned into a headroom hold, or given a live canary.
    for usage_limits <- [
          %{},
          %{@anthropic => hold(ctx, %{resume_at: DateTime.add(due, 60)})},
          %{@anthropic => hold(ctx, %{phase: :headroom})}
        ] do
      assert answer.(usage_limits, %{}).usage_limits == usage_limits
    end

    canary = %{@anthropic => UsageLimit.canary(hold(ctx), "issue-canary-live")}
    assert answer.(canary, %{claimed: MapSet.new(["issue-canary-live"])}).usage_limits == canary

    # Nothing left held when it answers: the hold clears, or an outage is released for the next run.
    capture_log(fn ->
      assert answer.(%{@anthropic => hold(ctx)}, %{retry_attempts: %{}}).usage_limits == %{}
      outage = hold(ctx, %{reason: "model_api_unreachable", source: :api_unreachable})
      released = answer.(%{@anthropic => outage}, %{retry_attempts: %{}})
      assert %{usage_limits: %{}, api_outages: %{@anthropic => ^outage}} = released
    end)
  end

  test "a QA pass that hits the usage limit holds the provider until resume_at, then the hold clears", ctx do
    write_usage_workflow!(ctx)
    name = Module.concat(__MODULE__, :QaHoldOrchestrator)
    assert Orchestrator.hold_for_usage_limit(name, usage_info(ctx), "MT-QA") == :unavailable

    pid = start_orchestrator(ctx, :QaHoldOrchestrator)

    assert {:ok, %{provider: "anthropic", scope: :all, phase: :paused, issue_identifier: "MT-QA"} = entry} =
             Orchestrator.hold_for_usage_limit(name, usage_info(ctx), "MT-QA")

    assert entry.resume_at == DateTime.add(ctx.now, 3600 + Config.settings!().execution.usage_limit.resume_margin_seconds)
    assert %{@anthropic => ^entry} = RunStore.get_usage_limits()
    assert UsageLimit.persisted_holding(%{provider: "anthropic", model: "claude-opus-5-5"})

    set_clock(ctx, entry.resume_at)
    send(pid, {:usage_limit_resume, @anthropic})

    assert :sys.get_state(pid).usage_limits == %{}
    assert RunStore.get_usage_limits() == %{}
  end

  # TP-555: QA, the acceptance gate and PR runs hold no retry, so an outage hold has no canary.
  test "an outage found again after its hold was released continues it: backoff, one pause and one resume", ctx do
    write_usage_workflow!(ctx)
    name = Module.concat(__MODULE__, :ReleasedOutageOrchestrator)
    pid = start_orchestrator(ctx, :ReleasedOutageOrchestrator)
    :ok = Notifications.subscribe()
    outage = usage_info(ctx, %{window: nil, resets_at: nil, utilization: nil, source: :api_unreachable, error: "ENOTFOUND"})

    log =
      capture_log(fn ->
        assert {:ok, first} = Orchestrator.hold_for_usage_limit(name, outage, "MT-QA")
        assert %{retry_seconds: 60, resume_at: first_probe} = first

        # Nothing is held on it: at resume_at the hold is released for the next run to probe.
        set_clock(ctx, first_probe)
        send(pid, {:usage_limit_resume, @anthropic})
        state = :sys.get_state(pid)
        assert state.usage_limits == %{}
        assert state.api_outages == %{@anthropic => first}

        # The next QA pass finds it again: the wait doubles and `since` stays.
        found_again = DateTime.add(first_probe, 200)
        set_clock(ctx, found_again)
        assert {:ok, %{retry_seconds: 120, since: since} = second} = Orchestrator.hold_for_usage_limit(name, outage, "MT-QA")
        assert since == ctx.now
        assert second.resume_at == DateTime.add(found_again, 120)
        assert :sys.get_state(pid).api_outages == %{}

        # A late timer for the outage it continued does nothing.
        send(pid, {:api_outage_over, @anthropic, since})
        assert :sys.get_state(pid).usage_limits[@anthropic] == second

        set_clock(ctx, second.resume_at)
        send(pid, {:usage_limit_resume, @anthropic})
        assert :sys.get_state(pid).api_outages == %{@anthropic => second}

        # A run that finds the outage while a usage-limit hold is in force keeps it remembered.
        limit = UsageLimit.put(nil, usage_info(ctx), now: second.resume_at, config: Config.settings!().execution.usage_limit)
        :sys.replace_state(pid, &%{&1 | usage_limits: %{@anthropic => limit}})
        assert {:ok, ^limit} = Orchestrator.hold_for_usage_limit(name, outage, "MT-QA")
        assert :sys.get_state(pid).api_outages == %{@anthropic => second}
        :sys.replace_state(pid, &%{&1 | usage_limits: %{}})

        # No run finds it again: the outage ends with one resumed event.
        send(pid, {:api_outage_over, @anthropic, since})
        assert :sys.get_state(pid).api_outages == %{}
      end)

    assert_received {:notification_event, %Notifications.Event{event: "usage_limit_paused", reason: "Claude API unreachable; resumes at " <> _}}
    refute_received {:notification_event, %Notifications.Event{event: "usage_limit_paused"}}
    assert_received {:notification_event, %Notifications.Event{event: "usage_limit_resumed", reason: "Claude API unreachable"}}
    refute_received {:notification_event, %Notifications.Event{event: "usage_limit_resumed"}}
    assert length(Regex.scan(~r/Model API unreachable \(ENOTFOUND\); holding dispatch/, log)) == 1
    assert log =~ "Model API still unreachable (ENOTFOUND) provider=anthropic next_probe_at=#{DateTime.to_iso8601(DateTime.add(ctx.now, 380))}"
    assert length(Regex.scan(~r/Model API hold released provider=anthropic/, log)) == 2
    assert length(Regex.scan(~r/Usage limit resumed provider=anthropic scope=all paused_for_s=380/, log)) == 1
  end

  test "a usage limit from the API ends a released outage before it pauses", ctx do
    write_usage_workflow!(ctx)
    name = Module.concat(__MODULE__, :OutageThenLimitOrchestrator)
    pid = start_orchestrator(ctx, :OutageThenLimitOrchestrator)
    outage = usage_info(ctx, %{window: nil, resets_at: nil, utilization: nil, source: :api_unreachable, error: "ENOTFOUND"})
    assert {:ok, %{resume_at: first_probe}} = Orchestrator.hold_for_usage_limit(name, outage, "MT-QA")
    set_clock(ctx, first_probe)
    send(pid, {:usage_limit_resume, @anthropic})
    :ok = Notifications.subscribe()

    assert {:ok, %{reason: "claude_usage_limit"}} = Orchestrator.hold_for_usage_limit(name, usage_info(ctx), "MT-QA")
    assert :sys.get_state(pid).api_outages == %{}
    assert_received {:notification_event, %Notifications.Event{event: "usage_limit_resumed", reason: "Claude API unreachable"}}
    assert_received {:notification_event, %Notifications.Event{event: "usage_limit_paused", reason: "Claude 5-hour limit; resumes at " <> _}}
  end

  test "with nothing held at resume_at the hold clears without a canary", ctx do
    write_usage_workflow!(ctx)
    pid = start_orchestrator(ctx, :CanaryEmptyOrchestrator)
    :sys.replace_state(pid, &%{&1 | usage_limits: %{@anthropic => hold(ctx)}})
    set_clock(ctx, DateTime.add(ctx.now, 3720))

    log =
      capture_log(fn ->
        send(pid, {:usage_limit_resume, @anthropic})
        :sys.get_state(pid)
      end)

    assert :sys.get_state(pid).usage_limits == %{}
    assert log =~ "Usage limit resumed provider=anthropic scope=all paused_for_s=3720"
    refute log =~ "Usage limit canary"
  end

  test "an allowed rate_limit_event from the canary clears the hold and releases the rest", ctx do
    write_usage_workflow!(ctx)
    pid = start_orchestrator(ctx, :CanaryAllowedOrchestrator)
    canary = issue("issue-canary-allowed", "MT-CANARY")
    held = issue("issue-canary-rest", "MT-REST")
    start_canary!(ctx, pid, canary, [held])
    :ok = Notifications.subscribe()

    # Updates without usage windows say nothing about the limit.
    send(pid, {:codex_worker_update, canary.id, %{event: :notification, timestamp: DateTime.utc_now(), payload: "hi", usage_windows: %{}}})
    assert %{phase: :canary} = :sys.get_state(pid).usage_limits[@anthropic]

    send(
      pid,
      {:codex_worker_update, canary.id,
       %{
         event: :notification,
         timestamp: DateTime.utc_now(),
         payload: "rate_limit five_hour allowed",
         usage_windows: %{"five_hour" => %{status: "allowed", resets_at: DateTime.add(ctx.now, 18_000), utilization: 0.01}}
       }}
    )

    state = :sys.get_state(pid)
    assert state.usage_limits == %{}
    assert RunStore.get_usage_limits() == %{}
    refute Map.has_key?(state.retry_attempts, held.id)
    assert Map.has_key?(state.running, canary.id)

    # The hold clears once, when the canary clears it.
    assert_receive {:notification_event, %Notifications.Event{event: "usage_limit_resumed"} = resumed}, 1_000
    assert resumed.reason == "Claude 5-hour limit"
    assert resumed.issue_identifier == nil
    refute_receive {:notification_event, %Notifications.Event{event: "usage_limit_resumed"}}, 100
  end

  test "a canary that hits the limit again pauses with the new reset, keeps its attempt and logs it once", ctx do
    write_usage_workflow!(ctx)
    pid = start_orchestrator(ctx, :CanaryRepauseOrchestrator)
    canary = issue("issue-canary-limited", "MT-CANARY")
    held = issue("issue-canary-waiting", "MT-WAITING")
    {canary_pid, canary_ref} = start_canary!(ctx, pid, canary, [held])
    :ok = Notifications.subscribe()
    set_clock(ctx, DateTime.add(ctx.now, 3720))
    next_reset = DateTime.add(ctx.now, 7200)

    log =
      capture_log(fn ->
        info = usage_info(ctx, %{resets_at: next_reset})
        send(pid, {:DOWN, canary_ref, :process, canary_pid, {:usage_limited, info}})
        :sys.get_state(pid)
      end)

    state = :sys.get_state(pid)
    assert log =~ "Usage limit still active provider=anthropic scope=all next_resume_at=#{DateTime.to_iso8601(DateTime.add(next_reset, 120))} issue_identifier=MT-CANARY"
    refute log =~ "Usage limit pause"
    refute log =~ "Usage limit resumed"

    assert %{phase: :paused, canary_issue_id: nil, since: since, resume_at: resume_at} = state.usage_limits[@anthropic]
    assert since == ctx.now
    assert resume_at == DateTime.add(next_reset, 120)
    assert is_reference(state.usage_limit_timers[@anthropic])
    assert %{attempt: 3, usage_limit_key: @anthropic} = state.retry_attempts[canary.id]
    assert %{attempt: 3, usage_limit_key: @anthropic} = state.retry_attempts[held.id]

    # Same episode: no second pause and no resume.
    refute_receive {:notification_event, %Notifications.Event{event: "usage_limit_" <> _}}, 100
  end

  test "a canary that fails for another reason clears the hold and retries on the normal path", ctx do
    write_usage_workflow!(ctx)
    pid = start_orchestrator(ctx, :CanaryFailOrchestrator)
    canary = issue("issue-canary-failed", "MT-CANARY")
    held = issue("issue-canary-next", "MT-NEXT")
    {canary_pid, canary_ref} = start_canary!(ctx, pid, canary, [held])

    state = deliver(pid, {:DOWN, canary_ref, :process, canary_pid, :boom})

    assert state.usage_limits == %{}
    assert %{attempt: 4, delay_type: nil} = state.retry_attempts[canary.id]
    refute Map.has_key?(state.retry_attempts, held.id)
  end

  test "a canary that left the active states is replaced by the next held run", ctx do
    write_usage_workflow!(ctx)
    pid = start_orchestrator(ctx, :CanaryGoneOrchestrator)
    held = issue("issue-canary-replacement", "MT-REPLACEMENT")
    {worker_pid, worker_ref, _run_id} = start_run!(pid, held)
    send(pid, {:DOWN, worker_ref, :process, worker_pid, {:usage_limited, usage_info(ctx)}})

    :sys.replace_state(pid, fn state ->
      %{state | usage_limits: %{@anthropic => UsageLimit.canary(state.usage_limits[@anthropic], "issue-canary-gone")}}
    end)

    state = :sys.get_state(pid)
    on_exit(fn -> Enum.each(state.retry_attempts, fn {_id, retry} -> Process.cancel_timer(retry.timer_ref) end) end)

    log = capture_log(fn -> send(self(), {:state, Orchestrator.dispatch_chosen_issues_for_test([], state)}) end)
    assert_received {:state, state}

    assert log =~ "Usage limit canary gone provider=anthropic scope=all issue_id=issue-canary-gone"
    assert %{phase: :canary, canary_issue_id: "issue-canary-replacement"} = state.usage_limits[@anthropic]
    assert %{attempt: 3} = state.slot_waiting[held.id]

    # A canary that was dispatched is left alone.
    claimed = %{state | claimed: MapSet.put(state.claimed, held.id)}
    assert Orchestrator.dispatch_chosen_issues_for_test([], claimed).usage_limits == state.usage_limits
  end

  test "a canary restored after a restart is chosen again at resume_at", ctx do
    write_usage_workflow!(ctx)
    :ok = RunStore.put_usage_limits(%{@anthropic => UsageLimit.canary(hold(ctx), "issue-canary-before-restart")})
    pid = start_orchestrator(ctx, :CanaryRestartOrchestrator)
    state = :sys.get_state(pid)

    assert %{phase: :paused, canary_issue_id: nil} = state.usage_limits[@anthropic]
    assert is_reference(state.usage_limit_timers[@anthropic])
  end

  defp orchestrator_state do
    %Orchestrator.State{
      max_concurrent_agents: 3,
      running: %{},
      claimed: MapSet.new(),
      codex_totals: %{input_tokens: 0, output_tokens: 0, total_tokens: 0, seconds_running: 0},
      retry_attempts: %{}
    }
  end

  test "AgentRunner exits with the usage limit instead of raising", ctx do
    limited_claude = Path.join(ctx.test_root, "limited-claude")

    File.write!(limited_claude, """
    #!/bin/sh
    cat > /dev/null
    printf '%s\\n' '{"type":"system","subtype":"init","session_id":"sess-limited","cwd":"/tmp","tools":[],"mcp_servers":[{"name":"symphony","status":"connected"}],"model":"claude-opus-5-5","permissionMode":"default","apiKeySource":"env"}'
    printf '%s\\n' '{"type":"result","subtype":"success","is_error":true,"duration_ms":5,"num_turns":1,"result":"Claude AI usage limit reached|1790000000","session_id":"sess-limited","usage":{"input_tokens":0,"output_tokens":0}}'
    exit 1
    """)

    File.chmod!(limited_claude, 0o755)
    write_usage_workflow!(ctx, agent_command: limited_claude)
    workspace = Path.join([ctx.test_root, "workspaces", "MT-LIMITED"])
    File.mkdir_p!(workspace)
    run_issue = issue("issue-limited", "MT-LIMITED")

    assert {:usage_limited, %{provider: "anthropic", scope: :all, resets_at: resets_at, source: :result_text}} =
             catch_exit(
               AgentRunner.run(run_issue, nil,
                 workspace_path: workspace,
                 issue_state_fetcher: fn _ids -> {:ok, [run_issue]} end,
                 issue_enricher: fn issue -> {:ok, issue} end
               )
             )

    assert resets_at == DateTime.from_unix!(1_790_000_000)
  end

  defmodule LimitedWalkthrough do
    def run(_issue, _workspace, _opts), do: {:error, {:usage_limited, %{provider: "anthropic", scope: :all, window: "five_hour"}}}
  end

  test "AgentRunner exits with the usage limit an epic review's QA agent hit", ctx do
    write_usage_workflow!(ctx)
    workspace = Path.join([ctx.test_root, "workspaces", "MT-FV"])
    File.mkdir_p!(workspace)
    run_issue = issue("issue-fv", "MT-FV", %{title: "Final verification: Hold on the usage limit"})

    assert {:usage_limited, %{provider: "anthropic", window: "five_hour"}} =
             catch_exit(
               AgentRunner.run(run_issue, nil,
                 workspace_path: workspace,
                 epic_review: LimitedWalkthrough,
                 issue_state_fetcher: fn _ids -> {:ok, [run_issue]} end,
                 issue_enricher: fn issue -> {:ok, issue} end
               )
             )
  end

  defmodule UnreachableWalkthrough do
    def run(_issue, _workspace, _opts), do: {:error, {:usage_limited, %{provider: "anthropic", scope: :all, source: :api_unreachable, error: "ENOTFOUND"}}}
  end

  test "AgentRunner exits on the unreachable model API an epic review's QA agent hit", ctx do
    write_usage_workflow!(ctx)
    workspace = Path.join([ctx.test_root, "workspaces", "MT-FV-OUTAGE"])
    File.mkdir_p!(workspace)
    run_issue = issue("issue-fv-outage", "MT-FV-OUTAGE", %{title: "Final verification: Hold on the outage"})

    assert {:model_api_unreachable, %{source: :api_unreachable, error: "ENOTFOUND"}} =
             catch_exit(
               AgentRunner.run(run_issue, nil,
                 workspace_path: workspace,
                 epic_review: UnreachableWalkthrough,
                 issue_state_fetcher: fn _ids -> {:ok, [run_issue]} end,
                 issue_enricher: fn issue -> {:ok, issue} end
               )
             )
  end

  defmodule CiPendingWalkthrough do
    def run(_issue, _workspace, _opts), do: {:error, {:ci_pending, %{sha: "c0ffee", runs: [%{workflow_name: "macos"}]}}}
  end

  test "AgentRunner exits waiting for CI when an epic review found CI still running", ctx do
    write_usage_workflow!(ctx)
    workspace = Path.join([ctx.test_root, "workspaces", "MT-FV-CI"])
    File.mkdir_p!(workspace)
    run_issue = issue("issue-fv-ci", "MT-FV-CI", %{title: "Final verification: Wait for CI"})

    capture_log(fn ->
      assert {:ci_pending, %{sha: "c0ffee", runs: [%{workflow_name: "macos"}]}} =
               catch_exit(
                 AgentRunner.run(run_issue, nil,
                   workspace_path: workspace,
                   epic_review: CiPendingWalkthrough,
                   issue_state_fetcher: fn _ids -> {:ok, [run_issue]} end,
                   issue_enricher: fn issue -> {:ok, issue} end
                 )
               )
    end)
  end

  test "AgentRunner exits with the Codex usage limit instead of raising", ctx do
    limited_codex = Path.join(ctx.test_root, "limited-codex")

    File.write!(limited_codex, """
    #!/bin/sh
    count=0

    while IFS= read -r _line; do
      count=$((count + 1))

      case "$count" in
        1) printf '%s\\n' '{"id":1,"result":{}}' ;;
        2) printf '%s\\n' '{"id":2,"result":{"thread":{"id":"thr_limited"}}}' ;;
        3)
          printf '%s\\n' '{"id":3,"result":{"turn":{"id":"turn_limited","status":"inProgress","items":[]}}}'
          printf '%s\\n' '{"method":"account/rateLimits/updated","params":{"rateLimits":{"primary":{"usedPercent":100,"windowDurationMins":300,"resetsAt":1790000000}}}}'
          printf '%s\\n' '{"method":"error","params":{"willRetry":false,"error":{"message":"You have hit your usage limit.","codexErrorInfo":"usageLimitExceeded"}}}'
          ;;
        *) sleep 1 ;;
      esac
    done
    """)

    File.chmod!(limited_codex, 0o755)
    write_usage_workflow!(ctx, agent_kind: "codex", agent_command: "#{limited_codex} app-server")
    workspace = Path.join([ctx.test_root, "workspaces", "MT-CODEX-LIMITED"])
    File.mkdir_p!(workspace)
    run_issue = issue("issue-codex-limited", "MT-CODEX-LIMITED")

    assert {:usage_limited, %{provider: "openai", scope: :all, window: "primary", resets_at: resets_at, source: :codex_error}} =
             catch_exit(
               AgentRunner.run(run_issue, nil,
                 workspace_path: workspace,
                 issue_state_fetcher: fn _ids -> {:ok, [run_issue]} end,
                 issue_enricher: fn issue -> {:ok, issue} end
               )
             )

    assert resets_at == DateTime.from_unix!(1_790_000_000)
  end

  test "UsageLimit.remaining_ms never goes negative", ctx do
    assert UsageLimit.remaining_ms(hold(ctx), DateTime.add(ctx.now, 4000)) == 0
  end

  describe "Try Now (TP-1471)" do
    @condition "usage_limit:anthropic:all"

    # A fake `claude` refused on its first `rejections` runs, each refusal with the next reset of
    # `resets`; later runs succeed.
    defp refusing_claude!(ctx, resets) do
      fake_claude = Path.join(ctx.test_root, "fake-claude-refusing")

      refusals =
        resets
        |> Enum.with_index()
        |> Enum.map_join("\n", fn {reset, index} ->
          marker = Path.join(ctx.test_root, "refused-#{index}")

          """
          if [ ! -f #{marker} ]; then
            touch #{marker}
            printf '%s\\n' '{"type":"system","subtype":"init","session_id":"sess-try","cwd":"/tmp","tools":[],"mcp_servers":[{"name":"symphony","status":"connected"}],"model":"claude-opus-5-5","permissionMode":"default","apiKeySource":"env"}'
            printf '{"type":"rate_limit_event","rate_limit_info":{"status":"rejected","resetsAt":%s,"rateLimitType":"five_hour","utilization":1.0},"session_id":"sess-try"}\\n' #{DateTime.to_unix(reset)}
            exit 1
          fi
          """
        end)

      File.write!(fake_claude, "#!/bin/sh\ncat > /dev/null\n#{refusals}\nexec #{ctx.fake_claude}\n")
      File.chmod!(fake_claude, 0o755)

      write_usage_workflow!(%{ctx | fake_claude: fake_claude},
        agent_usage_limit: %{resume_margin_seconds: 0},
        tracker_active_states: ["Todo"]
      )
    end

    defp held_run!(ctx, name, issue) do
      Application.put_env(:symphony_elixir, :memory_tracker_issues, [issue])
      pid = start_orchestrator(ctx, name)
      wait_until(fn -> match?(%{usage_limit_key: @anthropic}, :sys.get_state(pid).retry_attempts[issue.id]) end)
      # The canary goes out on the poll the check schedules.
      :sys.replace_state(pid, &%{&1 | repo_poll_due_at_ms: %{}})
      pid
    end

    test "on a paused hold sends the held run as the canary at once; the provider allows it, so the hold clears", ctx do
      reset = DateTime.add(ctx.now, 5 * 3600)
      refusing_claude!(ctx, [reset])
      issue = issue("issue-try-allowed", "MT-TRY-OK", %{state: "Todo"})

      log =
        capture_log(fn ->
          pid = held_run!(ctx, :TryNowAllowedOrchestrator, issue)
          assert %{phase: :paused, resume_at: ^reset} = :sys.get_state(pid).usage_limits[@anthropic]

          # Hours before the recorded reset, the Director says the limit is back.
          assert {:ok, %{usage_limit: %{phase: :canary}}} = Orchestrator.try_usage_limit_now(pid, @condition)

          wait_until(fn -> :sys.get_state(pid).usage_limits == %{} end)
          wait_until(fn -> Enum.find(RunStore.list_runs(:all), &(&1.issue_id == issue.id and &1.status != "usage_limited")) end)
        end)

      assert log =~ "Usage limit check requested provider=anthropic scope=all resume_at=#{DateTime.to_iso8601(reset)}; starting the canary now"
      assert log =~ "Usage limit canary provider=anthropic scope=all issue_identifier=MT-TRY-OK"
      assert log =~ "Usage limit resumed provider=anthropic scope=all"
      assert RunStore.get_usage_limits() == %{}
      assert Pauses.get(:symphony) == {:ok, nil}
    end

    test "a canary the provider refuses restores the hold with its latest reset, and the reason says the limit is still on", ctx do
      first_reset = DateTime.add(ctx.now, 5 * 3600)
      next_reset = DateTime.add(ctx.now, 2 * 3600)
      refusing_claude!(ctx, [first_reset, next_reset])
      issue = issue("issue-try-refused", "MT-TRY-NO", %{state: "Todo"})

      log =
        capture_log(fn ->
          pid = held_run!(ctx, :TryNowRefusedOrchestrator, issue)
          assert {:ok, %{usage_limit: %{phase: :canary}}} = Orchestrator.try_usage_limit_now(pid, @condition)

          wait_until(fn -> match?(%{phase: :paused, still_on: true}, :sys.get_state(pid).usage_limits[@anthropic]) end)
          state = :sys.get_state(pid)
          assert %{resets_at: ^next_reset, resume_at: ^next_reset, since: since} = state.usage_limits[@anthropic]
          assert since == ctx.now
          assert is_reference(state.usage_limit_timers[@anthropic])
          assert %{attempt: _attempt, usage_limit_key: @anthropic} = state.retry_attempts[issue.id]
        end)

      assert log =~ "Usage limit still active provider=anthropic scope=all next_resume_at=#{DateTime.to_iso8601(next_reset)} issue_identifier=MT-TRY-NO"
      assert %{still_on: true} = RunStore.get_usage_limits()[@anthropic]
      assert {:ok, %{reasons: [%{kind: :environment, text: "Claude's 5-hour limit is still on, until " <> _time}]}} = Pauses.get(:symphony)
    end

    test "with no run held the hold clears and the next run is the check", ctx do
      write_usage_workflow!(ctx)
      pid = start_orchestrator(ctx, :TryNowEmptyOrchestrator)
      :sys.replace_state(pid, &%{&1 | usage_limits: %{@anthropic => hold(ctx)}})

      assert {:ok, %{usage_limit: nil}} = Orchestrator.try_usage_limit_now(pid, @condition)
      assert :sys.get_state(pid).usage_limits == %{}
    end

    # TP-1604, the 2026-11-22 case: a paused hold from the provider's refusal, and the person raises
    # the reserve in Settings. The reload is the trigger: the hold is checked at once as Try Now does.
    test "a reserve change in the settings checks a paused hold at once: the canary goes out and the hold lifts when allowed", ctx do
      reset = DateTime.add(ctx.now, 5 * 3600)
      refusing_claude!(ctx, [reset])
      issue = issue("issue-reserve-paused", "MT-RESERVE-PAUSED", %{state: "Todo"})

      log =
        capture_log(fn ->
          pid = held_run!(ctx, :ReserveChangePausedOrchestrator, issue)
          assert %{phase: :paused, resume_at: ^reset} = :sys.get_state(pid).usage_limits[@anthropic]

          write_usage_workflow!(%{ctx | fake_claude: Path.join(ctx.test_root, "fake-claude-refusing")},
            agent_usage_limit: %{resume_margin_seconds: 0},
            tracker_active_states: ["Todo"],
            execution_providers: %{anthropic: %{reserve: 0.95}}
          )

          send(pid, {:config_reloaded, Workflow.symphony_file_path()})
          assert %{phase: :canary} = :sys.get_state(pid).usage_limits[@anthropic]

          wait_until(fn -> :sys.get_state(pid).usage_limits == %{} end)
          wait_until(fn -> Enum.find(RunStore.list_runs(:all), &(&1.issue_id == issue.id and &1.status != "usage_limited")) end)
        end)

      assert log =~ "Reserve changed provider=anthropic reserve=0.95; deciding its holds again"
      assert log =~ "Usage limit check requested provider=anthropic scope=all"
      assert log =~ "Usage limit canary provider=anthropic scope=all issue_identifier=MT-RESERVE-PAUSED"
      assert log =~ "Usage limit resumed provider=anthropic scope=all"
      assert Pauses.get(:symphony) == {:ok, nil}
    end

    test "a reserve change leaves an outage hold and a hold already checking as they are", ctx do
      write_usage_workflow!(ctx)
      pid = start_orchestrator(ctx, :ReserveChangeLeavesOrchestrator)
      checking = hold(ctx, %{phase: :canary, canary_issue_id: "issue-checking"})
      outage = hold(ctx, %{provider: "opencode-go", reason: "model_api_unreachable", source: :api_unreachable, error: "connect refused"})
      :sys.replace_state(pid, &%{&1 | usage_limits: %{@anthropic => checking, {"opencode-go", :all} => outage}})

      write_usage_workflow!(ctx, execution_providers: %{anthropic: %{reserve: 0.9}, "opencode-go": %{reserve: 0.8}})
      send(pid, {:config_reloaded, Workflow.symphony_file_path()})

      state = :sys.get_state(pid)
      assert state.usage_limits == %{@anthropic => checking, {"opencode-go", :all} => outage}
      assert state.reserves == %{"anthropic" => 0.9, "opencode-go" => 0.8}
    end

    test "a hold already checking answers as it stands; no hold is refused", ctx do
      write_usage_workflow!(ctx)
      pid = start_orchestrator(ctx, :TryNowRefusalsOrchestrator)
      checking = hold(ctx, %{phase: :canary, canary_issue_id: "issue-checking"})
      :sys.replace_state(pid, &%{&1 | usage_limits: %{@anthropic => checking}})

      assert {:ok, %{usage_limit: %{phase: :canary}}} = Orchestrator.try_usage_limit_now(pid, @condition)
      assert :sys.get_state(pid).usage_limits == %{@anthropic => checking}

      assert {:error, {:usage_limit_not_found, "usage_limit:openai:all"}} = Orchestrator.try_usage_limit_now(pid, "usage_limit:openai:all")
      assert Orchestrator.try_usage_limit_now(Module.concat(__MODULE__, :NoSuchOrchestrator), @condition) == :unavailable
    end

    test "Resume with only a usage limit's reason answers that nothing was lifted, and why", ctx do
      write_usage_workflow!(ctx)
      pid = start_orchestrator(ctx, :ResumeNothingOrchestrator)
      {:ok, _pause} = Pauses.set(:symphony, UsageLimit.reason(hold(ctx), ctx.now, []))

      assert {:error, {:nothing_to_resume, [reason]}} = Orchestrator.resume_dispatch(pid)

      assert %{kind: :environment, waits_on: %{condition: @condition}, text: "Claude's 5-hour limit until " <> _time} =
               reason

      assert {:ok, %{reasons: [%{kind: :environment}]}} = Pauses.get(:symphony)

      # With the Director's pause beside it, Resume lifts that one and leaves the limit's.
      assert {:ok, %{paused: true}} = Orchestrator.pause_dispatch(pid, "maintenance")
      assert {:ok, %{paused: false, reasons: [%{kind: :environment}]}} = Orchestrator.resume_dispatch(pid)
    end
  end
end
