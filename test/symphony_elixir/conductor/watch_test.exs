defmodule SymphonyElixir.Conductor.WatchTest do
  use SymphonyElixir.TestSupport

  alias SymphonyElixir.{Artifacts, Questions, TicketEvents, UsageLimit, WaiverRequests}
  alias SymphonyElixir.Conductor.{Facts, Steer, Watch}
  alias SymphonyElixir.Config.Schema
  alias SymphonyElixir.TicketEvents.Event

  @watch %Schema.Conductor.Watch{
    enabled: true,
    min_interval_minutes: 10,
    max_turns_per_run: 2,
    run_minutes: 30,
    run_tokens: 1_000
  }

  setup do
    n = System.unique_integer([:positive])
    issue_id = "issue-watch-#{n}"
    :ok = RunStore.put_ticket_state(%{repo_key: "default", issue_id: issue_id, issue_identifier: "WATCH-#{n}", phase: "In Progress"})
    profile = %{kind: :implementation, model: "m", harness: "claude"}
    run = %{issue_id: issue_id, run_id: "run-watch-#{n}", started_at: DateTime.utc_now(), total_tokens: 10, run_profile: profile}
    %{issue_id: issue_id, run: run}
  end

  defp watch_on!(limits \\ []) do
    path = Workflow.symphony_file_path()
    limits = Enum.map_join(Keyword.merge([min_interval_minutes: 0, max_turns_per_run: 2], limits), &"    #{elem(&1, 0)}: #{elem(&1, 1)}\n")
    File.write!(path, File.read!(path) <> "conductor:\n  enabled: true\n  watch:\n    enabled: true\n" <> limits)
    Cache.clear()
  end

  defp step(id, step_id, outcome, mode \\ "machine"), do: %Event{id: id, type: "step.completed", payload: %{step_id: step_id, outcome: outcome, mode: mode}}

  defp start_watch!(opts) do
    name = :"watch_#{System.unique_integer([:positive])}"
    test = self()

    defaults = [
      name: name,
      subscribe: false,
      tick_ms: 3_600_000,
      start_turn: fn run, trigger, watch -> send(test, {:turn, run.run_id, trigger, watch}) end
    ]

    pid = start_supervised!({Watch, Keyword.merge(defaults, opts)}, id: name)
    %{pid: pid, name: name}
  end

  # A failed step as a coding run's walk records it: with the step it goes on at.
  defp sent_back(id, step_id, returns_to \\ "code"), do: put_in(step(id, step_id, "failed").payload[:returns_to], returns_to)

  defp qa_run(run), do: put_in(run.run_profile.kind, :qa)

  defp record_step!(ctx, step_id, outcome, fields \\ %{}) do
    payload = Map.merge(%{step_id: step_id, title: step_id, mode: "machine", outcome: outcome}, fields)
    {:ok, event} = TicketEvents.record("default", ctx.issue_id, "step.completed", payload, run_id: ctx.run.run_id)
    event
  end

  describe "reasons/4" do
    test "a failed step nobody handles, the same step failed twice and a QA step's answer each count once", %{run: run} do
      reasons = &Watch.reasons(&1, qa_run(run), @watch, MapSet.new(&2))
      assert reasons.([step("e1", "build", "failed")], []) == [{"step_failed", "build"}]
      assert reasons.([step("e1", "build", "failed")], ["e1"]) == []

      again = [step("e1", "build", "failed"), step("c1", "code", "passed", "delegated"), step("e2", "build", "failed")]
      assert reasons.(again, ["e1"]) == [{"step_failed_twice", "build"}]
      assert reasons.([step("e1", "build", "failed"), step("e3", "tests", "failed")], ["e1"]) == [{"step_failed", "tests"}]
      assert reasons.([step("e4", "build", "passed")], []) == []

      answer = fn id, status ->
        result = %{status: status, expected: "a list", actual: "nothing"}
        %Event{id: id, type: "step.completed", actor: %{kind: :machine}, payload: %{step_id: "walk_2", outcome: "passed", result: result}}
      end

      # A QA step's answer that could not be judged counts, and is no failed step.
      stored = %{answer.("n5", "blocked") | payload: %{step_id: "walk_2", outcome: "passed", result: %{"status" => "blocked"}}}

      for answered <- [answer.("n1", "plan_mismatch"), answer.("n4", "blocked"), stored] do
        assert reasons.([answered], []) == [{"qa_step_answer", "walk_2"}]
        assert reasons.([answered], [answered.id]) == []
      end

      # An agent's step.completed that carries a result is not the pass's answer.
      agent_answer = %{answer.("n3", "blocked") | actor: %{kind: :agent, run_kind: "qa", run_id: "r"}}

      for quiet <- [answer.("n2", "pass"), answer.("n6", "fail"), %Event{id: "n7", type: "note", payload: %{text: "A plain note."}}, agent_answer] do
        assert reasons.([quiet], []) == []
      end
    end

    test "a coding run's first failure is no reason while its walk goes on from it, and the second one is", %{run: run} do
      reasons = fn events, run -> Watch.reasons(events, run, @watch, MapSet.new()) end
      turn = step("c1", "code", "passed", "delegated")

      # Sent back to the agent, or run again by Symphony itself: decided either way.
      assert reasons.([sent_back("e1", "tests")], run) == []
      assert reasons.([sent_back("e1", "tests", "tests")], run) == []
      assert reasons.([sent_back("e1", "tests"), turn, sent_back("e2", "build")], run) == []
      assert reasons.([sent_back("e1", "tests"), turn, sent_back("e2", "tests")], run) == [{"step_failed_twice", "tests"}]
      # A run stored with its kind as text reads the same.
      assert reasons.([sent_back("e1", "tests")], put_in(run.run_profile.kind, "rework")) == []

      # A failure that ends the run, one that names no step and a QA pass's, which only goes on to its next step.
      assert reasons.([sent_back("e1", "tests", "end")], run) == [{"step_failed", "tests"}]
      assert reasons.([step("e1", "tests", "failed")], run) == [{"step_failed", "tests"}]
      assert reasons.([sent_back("e1", "walk_1", "walk_2")], qa_run(run)) == [{"step_failed", "walk_1"}]
    end

    test "a failure its step passed since is over", %{run: run} do
      twice = [sent_back("e1", "tests"), step("c1", "code", "passed", "delegated"), sent_back("e2", "tests")]
      assert Watch.reasons(twice ++ [step("e3", "build", "passed")], run, @watch, MapSet.new()) == [{"step_failed_twice", "tests"}]
      assert Watch.reasons(twice ++ [step("e3", "tests", "passed")], run, @watch, MapSet.new()) == []
    end

    test "a step failed twice only when an agent's turn ended between its two failures", %{run: run} do
      reason = fn events -> events |> Watch.reasons(qa_run(run), @watch, MapSet.new(["e1"])) |> hd() |> elem(0) end
      failed = &step(&1, "tests", "failed")

      # Symphony ran the step again by itself: nobody had tried to fix it.
      assert reason.([failed.("e1"), failed.("e2")]) == "step_failed"
      assert reason.([failed.("e1"), step("m1", "build", "passed"), failed.("e2")]) == "step_failed"
      # A turn before the first failure, one after the second, and one that waits on a question are no try either.
      turn = &step(&1, "code", &2, "delegated")
      assert reason.([turn.("c0", "passed"), failed.("e1"), failed.("e2"), turn.("c1", "passed")]) == "step_failed"
      assert reason.([failed.("e1"), turn.("c1", "paused"), failed.("e2")]) == "step_failed"

      assert reason.([failed.("e1"), turn.("c1", "passed"), step("m1", "build", "passed"), failed.("e2")]) == "step_failed_twice"
      # An agent step that fails again ended a turn itself.
      assert reason.([turn.("e1", "failed"), turn.("e2", "failed")]) == "step_failed_twice"
      # Another step's failure is none of this one's.
      assert reason.([step("e1", "build", "failed"), turn.("c1", "passed"), failed.("e2")]) == "step_failed"
    end

    test "a run past its minutes or its tokens counts, anew each time they doubled, unless it waits on a person", %{run: run} do
      reasons = &Watch.reasons([], &1, @watch, MapSet.new())
      started = &%{run | started_at: DateTime.add(DateTime.utc_now(), -&1 * 60, :second)}

      for {minutes, reason} <- [{29, []}, {31, [{"run_minutes", 0}]}, {59, [{"run_minutes", 0}]}, {61, [{"run_minutes", 1}]}, {121, [{"run_minutes", 2}]}],
          do: assert(reasons.(started.(minutes)) == reason)

      for {tokens, reason} <- [{999, []}, {1_000, [{"run_tokens", 0}]}, {1_999, [{"run_tokens", 0}]}, {2_000, [{"run_tokens", 1}]}],
          do: assert(reasons.(%{run | total_tokens: tokens}) == reason)

      assert reasons.(%{started.(31) | total_tokens: 1_000}) == [{"run_minutes", 0}, {"run_tokens", 0}]
      # A run that waits on a person's answer: its time and tokens are no reason to look.
      assert reasons.(Map.put(%{started.(31) | total_tokens: 1_000}, :step, %{id: "code", waiting: "answer", question_id: "q1"})) == []
      assert reasons.(Map.delete(run, :started_at)) == []
    end
  end

  test "the running runs come from the orchestrator's snapshot, none while it can't answer" do
    assert Watch.running_in(%{running: [%{run_id: "r"}]}) == [%{run_id: "r"}]
    assert Watch.running_in(:unavailable) == []
    assert Watch.running_in(:timeout) == []
  end

  test "a reason is due while the run has turns left, and again only once the interval passed since its last look" do
    failed = {"step_failed_twice", "tests"}
    fresh = %{turns: 0, looked_ms: %{}, seen: MapSet.new(), busy: false}
    assert Watch.due?(failed, fresh, @watch, 0)
    refute Watch.due?(failed, %{fresh | turns: 2}, @watch, 0)

    looked = %{fresh | turns: 1, looked_ms: %{failed => 0, {"run_minutes", 0} => 0}}
    refute Watch.due?(failed, looked, @watch, 60_000)
    assert Watch.due?(failed, looked, @watch, 600_000)
    # Another reason waits for nothing.
    assert Watch.due?({"step_failed_twice", "build"}, looked, @watch, 1)
    # A limit is looked at once for each doubling, whatever time passed.
    refute Watch.due?({"run_minutes", 0}, looked, @watch, 6_000_000)
    assert Watch.due?({"run_minutes", 1}, looked, @watch, 1)
  end

  test "the live state names the run's steps, the step it is on, its newest lines, minutes and tokens", %{run: run} do
    events = [
      %Event{id: "s1", type: "step.started", payload: %{step_id: "code", title: "Write the code", mode: "delegated"}},
      step("c1", "code", "passed"),
      %Event{id: "w1", type: "step.completed", payload: %{step_id: "walk_1", outcome: "passed", result: %{"status" => "fail"}}},
      %Event{id: "s2", type: "step.started", payload: %{step_id: "build", title: "Build", mode: "machine"}}
    ]

    run = Map.put(run, :transcript_buffer, ["compiling", %{message: "error: undefined"}, {:raw, 1}])
    live = Watch.live(run, events)

    assert %{kind: "implementation", model: "m", harness: "claude", tokens: 10, elapsed_minutes: 0} = live
    assert live.steps == [%{event_id: "c1", step_id: "code", outcome: "passed"}, %{event_id: "w1", step_id: "walk_1", outcome: "failed"}]
    assert live.current_step == %{step_id: "build", title: "Build", mode: "machine"}
    assert live.newest_lines == ["compiling", "error: undefined", "{:raw, 1}"]
    assert Watch.live(%{run | run_profile: nil}, []).current_step == nil
  end

  describe "the failed step's output" do
    defp kept(ctx, kind, name, text) do
      path = Path.join(System.tmp_dir!(), "#{name}-#{System.unique_integer([:positive])}")
      File.write!(path, text)
      on_exit(fn -> File.rm(path) end)
      meta = %{repo_key: "default", issue_id: ctx.issue_id, run_id: ctx.run.run_id, kind: kind, label: name}
      {:ok, %{id: id}} = Artifacts.ingest(path, meta)
      id
    end

    defp failed(id, artifacts), do: %Event{id: id, type: "step.completed", payload: %{step_id: "build", title: "Build", outcome: "failed"}, artifacts: artifacts}

    test "the newest failed step carries the start and the end of its output", ctx do
      old = kept(ctx, "step_output", "old", "an old failure")
      output = kept(ctx, "step_output", "new", Enum.map_join(1..600, "\n", &"line #{&1}"))

      live = Watch.live(ctx.run, [failed("f1", [old]), step("c1", "code", "passed"), failed("f2", [output])])

      assert %{step_id: "build", title: "Build", output: text} = live.failed_step
      assert String.starts_with?(text, "line 1\n")
      assert text =~ "lines left out"
      assert String.ends_with?(text, "line 600")
      assert String.length(text) <= 3_000

      # A test step's own report says it shorter than all its tests printed.
      reported = put_in(failed("f3", [output]).payload[:reason_detail], "1 failed: Rule: color-contrast")
      assert %{failed_step: %{output: "1 failed: Rule: color-contrast"}} = Watch.live(ctx.run, [reported])
    end

    test "an output of one line over 3000 characters keeps its end", ctx do
      id = kept(ctx, "step_output", "long", String.duplicate("x", 5_000) <> "\nthe real error")
      %{failed_step: %{output: text}} = Watch.live(ctx.run, [failed("f1", [id])])
      assert String.length(text) <= 3_000
      assert String.ends_with?(text, "the real error")
    end

    test "a failed step with no readable output has none, and no failure has no failed step", ctx do
      log = kept(ctx, "log", "log", "not step output")
      assert %{failed_step: %{output: nil}} = Watch.live(ctx.run, [failed("f1", [])])
      assert %{failed_step: %{output: nil}} = Watch.live(ctx.run, [failed("f2", [log, "missing"])])
      assert Watch.live(ctx.run, [step("c1", "code", "passed")]).failed_step == nil
    end
  end

  describe "the watch" do
    test "does nothing while it is off", %{run: run} do
      %{pid: pid} = start_watch!(running: fn -> [run] end)
      send(pid, :tick)
      refute_receive {:turn, _run_id, _trigger, _watch}, 100
    end

    test "looks at a run that needs it, one turn at a time and no more than its limit", %{run: run, issue_id: issue_id} do
      watch_on!()
      # The run's minutes come from the test: past the limit, still under twice it, then doubled again and again.
      {:ok, minutes} = Agent.start_link(fn -> 31 end)
      running = fn -> [%{run | started_at: DateTime.add(DateTime.utc_now(), -Agent.get(minutes, & &1) * 60, :second)}, %{issue_id: issue_id, run_id: nil}] end
      %{pid: pid} = start_watch!(running: running)

      send(pid, :tick)
      assert_receive {:turn, run_id, "run_minutes", ^pid}
      assert run_id == run.run_id
      Agent.update(minutes, fn _ -> 61 end)
      send(pid, :tick)
      refute_receive {:turn, _run_id, _trigger, _watch}, 100
      Agent.update(minutes, fn _ -> 45 end)

      # A limit looked at and left is not looked at again until the run doubled it.
      send(pid, {:watch_done, run_id})
      send(pid, {:watch_done, "another-run"})
      send(pid, {:turn_not_run, "another-run"})
      send(pid, :tick)
      assert %{runs: %{^run_id => %{turns: 1, busy: false}}} = :sys.get_state(pid)
      refute_received {:turn, _run_id, _trigger, _watch}

      Agent.update(minutes, fn _ -> 61 end)
      send(pid, {:ticket_event, %{type: "step.completed", issue_id: issue_id}})
      assert_receive {:turn, ^run_id, "run_minutes", ^pid}

      Agent.update(minutes, fn _ -> 121 end)
      send(pid, {:watch_done, run_id})
      send(pid, :tick)
      refute_receive {:turn, _run_id, _trigger, _watch}, 100, "two turns is the run's limit"
      send(pid, :unrelated)
      assert Process.alive?(pid)
    end

    test "leaves a first failure to the run and looks at the second as it is recorded, however recent another look", %{run: run} = ctx do
      watch_on!(min_interval_minutes: 10, max_turns_per_run: 3)
      over = %{run | total_tokens: 30_000_000}
      %{pid: pid} = start_watch!(subscribe: true, running: fn -> [over] end, now_ms: fn -> 0 end)
      send(pid, :tick)
      assert_receive {:turn, run_id, "run_tokens", ^pid}
      send(pid, {:watch_done, run_id})

      record_step!(ctx, "tests", "failed", %{returns_to: "code"})
      record_step!(ctx, "code", "passed", %{mode: "delegated"})
      assert %{runs: %{^run_id => %{turns: 1, busy: false}}} = :sys.get_state(pid)
      refute_received {:turn, _run_id, _trigger, _watch}

      record_step!(ctx, "tests", "failed", %{returns_to: "code"})
      assert_receive {:turn, ^run_id, "step_failed_twice", ^pid}

      # What failed twice while that turn ran is taken up as it ends.
      for outcome <- [{"build", "failed"}, {"code", "passed"}, {"build", "failed"}], do: failed_or_turned!(ctx, outcome)
      :sys.get_state(pid)
      refute_received {:turn, _run_id, _trigger, _watch}
      send(pid, {:watch_done, run_id})
      assert_receive {:turn, ^run_id, "step_failed_twice", ^pid}
    end

    test "the same step that fails on is looked at again after the interval, and not once it passed", %{run: run} = ctx do
      watch_on!(min_interval_minutes: 10, max_turns_per_run: 5)
      {:ok, now_ms} = Agent.start_link(fn -> 0 end)
      %{pid: pid} = start_watch!(running: fn -> [run] end, now_ms: fn -> Agent.get(now_ms, & &1) end)
      run_id = run.run_id
      look = fn -> send(pid, :tick) && :sys.get_state(pid) end
      for outcome <- [{"tests", "failed"}, {"code", "passed"}, {"tests", "failed"}], do: failed_or_turned!(ctx, outcome)
      look.()
      assert_receive {:turn, ^run_id, "step_failed_twice", ^pid}
      send(pid, {:watch_done, run_id})

      for outcome <- [{"code", "passed"}, {"tests", "failed"}], do: failed_or_turned!(ctx, outcome)
      look.()
      refute_received {:turn, _run_id, _trigger, _watch}
      Agent.update(now_ms, fn _ -> 600_000 end)
      look.()
      assert_receive {:turn, ^run_id, "step_failed_twice", ^pid}
      send(pid, {:watch_done, run_id})

      for outcome <- [{"code", "passed"}, {"tests", "failed"}, {"tests", "passed"}], do: failed_or_turned!(ctx, outcome)
      Agent.update(now_ms, fn _ -> 6_000_000 end)
      look.()
      refute_received {:turn, _run_id, _trigger, _watch}
    end

    test "a turn no provider took spends nothing, and the timer looks for the same reason again", %{run: run} do
      watch_on!()
      over = %{run | total_tokens: 30_000_000}
      %{pid: pid} = start_watch!(running: fn -> [over] end)
      run_id = run.run_id

      for _held <- 1..3 do
        send(pid, :tick)
        assert_receive {:turn, ^run_id, "run_tokens", ^pid}
        send(pid, {:turn_not_run, run_id})
        assert %{runs: %{^run_id => %{turns: 0, busy: false}}} = :sys.get_state(pid)
        refute_received {:turn, _run_id, _trigger, _watch}
      end
    end

    defp failed_or_turned!(ctx, {step_id, "failed"}), do: record_step!(ctx, step_id, "failed", %{returns_to: "code"})
    defp failed_or_turned!(ctx, {"code", "passed"}), do: record_step!(ctx, "code", "passed", %{mode: "delegated"})
    defp failed_or_turned!(ctx, {step_id, "passed"}), do: record_step!(ctx, step_id, "passed")

    defp ask_waiver!(%{issue_id: issue_id, run: run}, check_id \\ "c1") do
      {:ok, event} = TicketEvents.record("default", issue_id, "check.waiver_requested", %{check_id: check_id, reason: "Only CI shows it."}, actor: {:agent, run.run_id, "implementation"})
      event
    end

    defp planned!(issue_id) do
      plan = %{shape: "single", layers: ["engine"], summary: "s", text: "t", size: %{tokens: 1, runs: 1}, reason: "Grooming", by: "grooming"}
      checks = for id <- ["c1", "c2"], do: %{id: id, kind: "outcome", statement: "#{id} holds.", proof: "test"}
      {:ok, _plan} = SymphonyElixir.TicketPlan.write("default", issue_id, Map.put(plan, :checks, checks))
    end

    defp unanswered!(ctx, cause), do: WaiverRequests.record_unanswered(ctx.issue_id, ctx.run.run_id, WaiverRequests.waiting(Facts.events(ctx.issue_id), ctx.run.run_id), cause)

    test "a request to waive a check is looked at past the run's limits, and one that came during a turn as it ends", %{run: run, issue_id: issue_id} = ctx do
      watch_on!()
      planned!(issue_id)
      {:ok, minutes} = Agent.start_link(fn -> 0 end)
      %{pid: pid} = start_watch!(running: fn -> [%{run | started_at: DateTime.add(DateTime.utc_now(), -Agent.get(minutes, & &1) * 60, :second)}] end, now_ms: fn -> 0 end)
      asked = fn -> send(pid, {:ticket_event, %{type: "check.waiver_requested", issue_id: issue_id}}) end

      # The run's two turns are spent.
      for spent <- [31, 61] do
        Agent.update(minutes, fn _ -> spent end)
        send(pid, :tick)
        assert_receive {:turn, _run_id, "run_minutes", ^pid}
        send(pid, {:watch_done, run.run_id})
      end

      # A failed step read by the turn on the request is no reason to look again.
      {:ok, _failed} =
        TicketEvents.record("default", issue_id, "step.completed", %{step_id: "plan_checks", title: "Checks", mode: "machine", outcome: "failed", returns_to: "code"}, run_id: run.run_id)

      ask_waiver!(ctx)
      asked.()
      assert_receive {:turn, run_id, "waiver_requested", ^pid}
      assert run_id == run.run_id
      assert %{runs: %{^run_id => %{turns: 2, busy: true, seen: seen}}} = :sys.get_state(pid)
      assert MapSet.size(seen) == 1

      # One turn at a time: the second request waits for the first's turn to end.
      ask_waiver!(ctx, "c2")
      asked.()
      refute_receive {:turn, _run_id, _trigger, _watch}, 50
      send(pid, {:watch_done, run_id})
      assert_receive {:turn, ^run_id, "waiver_requested", ^pid}

      # A turn that left them as they were (the gate refused it) is taken again at the timer alone.
      send(pid, {:watch_done, run_id})
      asked.()
      refute_receive {:turn, _run_id, _trigger, _watch}, 50
      send(pid, :tick)
      assert_receive {:turn, ^run_id, "waiver_requested", ^pid}

      # One that failed is taken again as it ends, until the request gets no answer.
      unanswered!(ctx, "turn_failed")
      send(pid, {:watch_done, run_id})
      assert_receive {:turn, ^run_id, "waiver_requested", ^pid}
      unanswered!(ctx, "turn_failed")
      send(pid, {:watch_done, run_id})
      send(pid, :tick)
      refute_receive {:turn, _run_id, _trigger, _watch}, 50
    end

    test "a request waits while the Conductor's question on the ticket is open, and is looked at once it is answered", %{run: run, issue_id: issue_id} = ctx do
      watch_on!()
      planned!(issue_id)
      ask_waiver!(ctx)
      ticket = {:ticket, "default", issue_id}

      question = %{
        title: "Waive the outcome?",
        question: "Should c1 be waived?",
        why: "Nothing can test it.",
        if_unanswered: "The run waits.",
        recommendation_reason: "It works in the app.",
        options: [%{label: "Waive it", effect: "It is waived.", recommended: true}, %{label: "Keep it", effect: "The run tests it.", recommended: false}]
      }

      {:ok, %{id: question_id}} = Questions.ask(ticket, question, asked_by: %{kind: :run, name: "Conductor"})
      %{pid: pid} = start_watch!(subscribe: true, running: fn -> [run] end)
      send(pid, :tick)
      refute_receive {:turn, _run_id, _trigger, _watch}, 50

      {:ok, _answered} = Questions.answer(ticket, question_id, "Keep it")
      assert_receive {:turn, _run_id, "waiver_requested", ^pid}
    end

    test "found off, it leaves the requests that wait without an answer, once", %{run: run, issue_id: issue_id} = ctx do
      planned!(issue_id)
      ask_waiver!(ctx)
      %{pid: pid} = start_watch!(running: fn -> [run, %{run_id: nil, issue_id: issue_id}] end)
      send(pid, :tick)
      refute :sys.get_state(pid).on
      assert [%{payload: %{check_id: "c1", cause: "watch_off"}}] = issue_id |> Facts.events() |> Enum.filter(&(&1.type == "check.waiver_unanswered"))

      ask_waiver!(ctx, "c2")
      send(pid, :tick)
      :sys.get_state(pid)
      assert [%{check_id: "c2"}] = WaiverRequests.waiting(Facts.events(issue_id), run.run_id)
      refute_received {:turn, _run_id, _trigger, _watch}
    end

    test "listens to the ticket events only while it is on" do
      %{pid: pid} = start_watch!(subscribe: true, running: fn -> [] end)
      send(pid, :tick)
      refute :sys.get_state(pid).subscribed

      path = Workflow.symphony_file_path()
      original = File.read!(path)
      watch_on!()
      send(pid, :tick)
      assert :sys.get_state(pid).subscribed
      send(pid, :tick)
      assert :sys.get_state(pid).subscribed

      File.write!(path, original)
      Cache.clear()
      send(pid, :tick)
      refute :sys.get_state(pid).subscribed
    end

    test "drops what still waited for a run that ended", %{run: run, issue_id: issue_id} do
      watch_on!()
      test = self()
      Agent.start_link(fn -> [%{run | started_at: DateTime.add(DateTime.utc_now(), -31 * 60, :second)}] end, name: :watch_test_running)
      %{pid: pid} = start_watch!(running: fn -> Agent.get(:watch_test_running, & &1) end, start_turn: fn run, _trigger, _watch -> send(test, {:turn, run.run_id}) end)

      send(pid, :tick)
      assert_receive {:turn, _run_id}
      Steer.queue(run.run_id, %{text: "Never reached.", when: "next_turn", trigger: "run_minutes", repo_key: "default", issue_id: issue_id})
      Agent.update(:watch_test_running, fn _runs -> [] end)
      send(pid, :tick)
      :sys.get_state(pid)

      assert [%{type: "conductor.steer", payload: %{text: "Never reached."}}] =
               issue_id |> Facts.events() |> Enum.filter(&(&1.type == "conductor.steer"))
    end

    test "reads the orchestrator's running runs, none while it is down, and starts a turn on its own that always reports back" do
      watch_on!()
      %{pid: pid} = start_watch!([])
      send(pid, :tick)
      assert :sys.get_state(pid).runs == %{}

      # A turn on a repository Symphony doesn't know fails at once; the watch still hears it is done.
      run = %{issue_id: "issue-none", run_id: "run-none", repo_key: "no-such-repo", started_at: DateTime.add(DateTime.utc_now(), -3_600, :second)}

      capture_log(fn ->
        %{pid: watch} = start_watch!(running: fn -> [run] end, start_turn: nil)
        send(watch, :tick)
        eventually(fn -> match?(%{"run-none" => %{turns: 1, busy: false}}, :sys.get_state(watch).runs) end)
      end)

      # With every provider at its limit no turn runs, and none is counted.
      on_exit(fn -> RunStore.put_usage_limits(%{}) end)
      now = DateTime.utc_now()
      limit = [now: now, config: Config.settings!().execution.usage_limit]

      held =
        for %{provider: provider} <- Config.runs(Config.settings!(), :conductor),
            into: %{},
            do: {{provider, :all}, UsageLimit.put(nil, %{provider: provider, scope: nil, resets_at: DateTime.add(now, 3600)}, limit)}

      :ok = RunStore.put_usage_limits(held)

      log =
        capture_log([level: :info], fn ->
          %{pid: watch} = start_watch!(running: fn -> [%{run | repo_key: "default"}] end, start_turn: nil)
          send(watch, :tick)
          eventually(fn -> match?(%{"run-none" => %{turns: 0, busy: false}}, :sys.get_state(watch).runs) end)
        end)

      assert log =~ "Conductor watch waits"
    end
  end
end
