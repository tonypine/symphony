defmodule SymphonyElixir.Conductor.WatchTest do
  use SymphonyElixir.TestSupport

  alias SymphonyElixir.{Artifacts, Questions, TicketEvents, WaiverRequests}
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

  defp watch_on! do
    path = Workflow.symphony_file_path()
    File.write!(path, File.read!(path) <> "conductor:\n  enabled: true\n  watch:\n    enabled: true\n    min_interval_minutes: 0\n    max_turns_per_run: 2\n")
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

  describe "trigger/4" do
    test "a failed step, the same step failed twice and a QA step's answer each count once", %{run: run} do
      once = Watch.trigger([step("e1", "build", "failed")], run, @watch, MapSet.new())
      assert {"step_failed", seen} = once
      assert Watch.trigger([step("e1", "build", "failed")], run, @watch, seen) == nil

      again = [step("e1", "build", "failed"), step("c1", "code", "passed", "delegated"), step("e2", "build", "failed")]
      assert {"step_failed_twice", _seen} = Watch.trigger(again, run, @watch, seen)
      assert {"step_failed", _seen} = Watch.trigger([step("e1", "build", "failed"), step("e3", "tests", "failed")], run, @watch, seen)
      assert Watch.trigger([step("e4", "build", "passed")], run, @watch, MapSet.new()) == nil

      answer = fn id, status ->
        result = %{status: status, expected: "a list", actual: "nothing"}
        %Event{id: id, type: "step.completed", actor: %{kind: :machine}, payload: %{step_id: "walk_2", outcome: "passed", result: result}}
      end

      # A QA step's answer that could not be judged counts, and is no failed step.
      assert {"qa_step_answer", _seen} = Watch.trigger([answer.("n1", "plan_mismatch")], run, @watch, MapSet.new())
      assert {"qa_step_answer", _seen} = Watch.trigger([answer.("n4", "blocked")], run, @watch, MapSet.new())
      assert {"qa_step_answer", _seen} = Watch.trigger([%{answer.("n5", "blocked") | payload: %{step_id: "w", outcome: "passed", result: %{"status" => "blocked"}}}], run, @watch, MapSet.new())
      assert Watch.trigger([answer.("n2", "pass")], run, @watch, MapSet.new()) == nil
      assert Watch.trigger([answer.("n6", "fail")], run, @watch, MapSet.new()) == nil
      assert Watch.trigger([%Event{id: "n7", type: "note", payload: %{text: "A plain note."}}], run, @watch, MapSet.new()) == nil
      # An agent's step.completed that carries a result is not the pass's answer.
      agent_answer = %{answer.("n3", "blocked") | actor: %{kind: :agent, run_kind: "qa", run_id: "r"}}
      assert Watch.trigger([agent_answer], run, @watch, MapSet.new()) == nil
    end

    test "a step failed twice only when an agent's turn ended between its two failures", %{run: run} do
      trigger = fn events -> events |> Watch.trigger(run, @watch, MapSet.new(["e1"])) |> elem(0) end
      failed = &step(&1, "tests", "failed")

      # Symphony ran the step again by itself: nobody had tried to fix it.
      assert trigger.([failed.("e1"), failed.("e2")]) == "step_failed"
      assert trigger.([failed.("e1"), step("m1", "build", "passed"), failed.("e2")]) == "step_failed"
      # A turn before the first failure, one after the second, and one that waits on a question are no try either.
      turn = &step(&1, "code", &2, "delegated")
      assert trigger.([turn.("c0", "passed"), failed.("e1"), failed.("e2"), turn.("c1", "passed")]) == "step_failed"
      assert trigger.([failed.("e1"), turn.("c1", "paused"), failed.("e2")]) == "step_failed"

      assert trigger.([failed.("e1"), turn.("c1", "passed"), step("m1", "build", "passed"), failed.("e2")]) == "step_failed_twice"
      # An agent step that fails again ended a turn itself.
      assert trigger.([turn.("e1", "failed"), turn.("e2", "failed")]) == "step_failed_twice"
      # Another step's failure is none of this one's.
      assert trigger.([step("e1", "build", "failed"), turn.("c1", "passed"), failed.("e2")]) == "step_failed"
    end

    test "a run past its minutes or its tokens counts while it stays over and waits on no one", %{run: run} do
      old = %{run | started_at: DateTime.add(DateTime.utc_now(), -31 * 60, :second)}
      assert {"run_minutes", _seen} = Watch.trigger([], old, @watch, MapSet.new())
      assert {"run_tokens", _seen} = Watch.trigger([], %{run | total_tokens: 1_000}, @watch, MapSet.new())
      # A run that waits on a person's answer: its time and tokens are no reason to look.
      waiting = %{step: %{id: "code", waiting: "answer", question_id: "q1"}}
      assert Watch.trigger([], Map.merge(old, waiting), @watch, MapSet.new()) == nil
      assert Watch.trigger([], Map.merge(%{run | total_tokens: 1_000}, waiting), @watch, MapSet.new()) == nil
      assert Watch.trigger([], Map.delete(run, :started_at), @watch, MapSet.new()) == nil
    end
  end

  test "the running runs come from the orchestrator's snapshot, none while it can't answer" do
    assert Watch.running_in(%{running: [%{run_id: "r"}]}) == [%{run_id: "r"}]
    assert Watch.running_in(:unavailable) == []
    assert Watch.running_in(:timeout) == []
  end

  test "a run may be looked at when no turn runs on it, it has turns left and the interval passed" do
    idle = %{turns: 0, last_ms: nil, seen: MapSet.new(), busy: false}
    assert Watch.may_look?(idle, @watch, 0)
    refute Watch.may_look?(%{idle | busy: true}, @watch, 0)
    refute Watch.may_look?(%{idle | turns: 2}, @watch, 0)
    refute Watch.may_look?(%{idle | last_ms: 0}, @watch, 60_000)
    assert Watch.may_look?(%{idle | last_ms: 0}, @watch, 600_000)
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
      old = %{run | started_at: DateTime.add(DateTime.utc_now(), -31 * 60, :second)}
      %{pid: pid} = start_watch!(running: fn -> [old, %{issue_id: issue_id, run_id: nil}] end)

      send(pid, :tick)
      assert_receive {:turn, run_id, "run_minutes", ^pid}
      assert run_id == run.run_id
      send(pid, :tick)
      refute_receive {:turn, _run_id, _trigger, _watch}, 100

      send(pid, {:watch_done, run.run_id})
      send(pid, {:watch_done, "another-run"})
      send(pid, {:ticket_event, %{type: "step.completed", issue_id: issue_id}})
      assert_receive {:turn, ^run_id, "run_minutes", ^pid}

      send(pid, {:watch_done, run.run_id})
      send(pid, :tick)
      refute_receive {:turn, _run_id, _trigger, _watch}, 100, "two turns is the run's limit"
      send(pid, :unrelated)
      assert Process.alive?(pid)
    end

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
      old = %{run | started_at: DateTime.add(DateTime.utc_now(), -31 * 60, :second)}
      %{pid: pid} = start_watch!(running: fn -> [old] end, now_ms: fn -> 0 end)
      asked = fn -> send(pid, {:ticket_event, %{type: "check.waiver_requested", issue_id: issue_id}}) end

      # The run's two turns are spent.
      for _turn <- 1..2 do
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
    end
  end
end
