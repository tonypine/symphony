defmodule SymphonyElixir.Conductor.WatchTest do
  use SymphonyElixir.TestSupport

  alias SymphonyElixir.{Artifacts, Conductor, Questions, TicketEvents, UsageLimit, WaiverRequests}
  alias SymphonyElixir.Conductor.{Facts, Steer, Watch}
  alias SymphonyElixir.Config.Schema
  alias SymphonyElixir.MainWorkflows.RunNote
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

  # The limits `watch_on!/1` set, with these in their place.
  defp watch_on_again!(limits) do
    path = Workflow.symphony_file_path()
    [before, _watch] = path |> File.read!() |> String.split("conductor:\n  enabled: true\n", parts: 2)
    File.write!(path, before)
    watch_on!(limits)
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

  # What the turn the watch started does: the Conductor's own, with the model's answer given, reported to the watch
  # as its task reports it.
  defp take_turn!(pid, run, trigger, answer \\ {:ok, [~s({"instructions": null, "update": "It goes on."})], 5}) do
    ran = Conductor.watch(run, trigger, turn: fn _plan, _issue, _run_id, _prompt -> answer end, usage_limit_seen: fn _info, _identifier -> :ok end)
    send(pid, {if(ran == :ok, do: :watch_done, else: :turn_not_run), run.run_id})
    ran
  end

  defp looked(run), do: run.issue_id |> Facts.events() |> Watch.looked(run.run_id)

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

      # A failure that ends the run leaves no turn to steer, the second one too.
      assert reasons.([sent_back("e1", "tests", "end")], run) == []
      assert reasons.([sent_back("e1", "tests"), turn, sent_back("e2", "tests", "end")], run) == []
      # One that names no step, and a QA pass's, which only goes on to its next step.
      assert reasons.([sent_back("e1", "walk_1", "end")], qa_run(run)) == [{"step_failed", "walk_1"}]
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

  test "a failure is due while the run has counted looks left, and again only once the interval passed since its last look" do
    failed = {"step_failed_twice", "tests"}
    now = ~U[2026-12-24 10:00:00Z]
    fresh = %{looks: 0, counted: 0, reasons: %{}, seen: MapSet.new()}
    assert Watch.due?(failed, fresh, @watch, now)
    refute Watch.due?(failed, %{fresh | counted: 2}, @watch, now)

    looked = %{fresh | counted: 1, reasons: %{failed => now, {"run_minutes", 0} => now}}
    refute Watch.due?(failed, looked, @watch, DateTime.add(now, 1, :minute))
    assert Watch.due?(failed, looked, @watch, DateTime.add(now, 10, :minute))
    # Another reason waits for nothing.
    assert Watch.due?({"step_failed_twice", "build"}, looked, @watch, now)
    # A limit is looked at once for each doubling, whatever time passed and however many looks the run had.
    refute Watch.due?({"run_minutes", 0}, looked, @watch, DateTime.add(now, 100, :minute))
    assert Watch.due?({"run_minutes", 1}, %{looked | counted: 2}, @watch, now)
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

    test "looks at a run past its limits once for each doubling, one turn at a time, however many looks that is", %{run: run, issue_id: issue_id} = ctx do
      watch_on!(max_turns_per_run: 1)
      # The run's minutes come from the test: past the limit, still under twice it, then doubled again and again.
      {:ok, minutes} = Agent.start_link(fn -> 31 end)
      now = fn -> %{run | started_at: DateTime.add(DateTime.utc_now(), -Agent.get(minutes, & &1) * 60, :second)} end
      %{pid: pid} = start_watch!(running: fn -> [now.(), %{issue_id: issue_id, run_id: nil}] end)

      send(pid, :tick)
      assert_receive {:turn, run_id, "run_minutes", ^pid}
      assert run_id == run.run_id
      Agent.update(minutes, fn _ -> 61 end)
      send(pid, :tick)
      refute_receive {:turn, _run_id, _trigger, _watch}, 100
      Agent.update(minutes, fn _ -> 45 end)

      # A limit looked at and left is not looked at again until the run doubled it.
      assert take_turn!(pid, now.(), "run_minutes") == :ok
      send(pid, {:watch_done, "another-run"})
      send(pid, {:turn_not_run, "another-run"})
      send(pid, :tick)
      assert %{runs: %{^run_id => %{busy: false}}} = :sys.get_state(pid)
      refute_received {:turn, _run_id, _trigger, _watch}

      for {spent, looks} <- [{61, 2}, {121, 3}] do
        Agent.update(minutes, fn _ -> spent end)
        send(pid, {:ticket_event, %{type: "step.completed", issue_id: issue_id}})
        assert_receive {:turn, ^run_id, "run_minutes", ^pid}
        take_turn!(pid, now.(), "run_minutes")
        assert %{looks: ^looks, counted: 0} = looked(run)
      end

      # Those looks left the run its one look at a failure.
      for outcome <- [{"tests", "failed"}, {"code", "passed"}, {"tests", "failed"}], do: failed_or_turned!(ctx, outcome)
      send(pid, :tick)
      assert_receive {:turn, ^run_id, "step_failed_twice", ^pid}
      take_turn!(pid, now.(), "step_failed_twice")
      for outcome <- [{"build", "failed"}, {"code", "passed"}, {"build", "failed"}], do: failed_or_turned!(ctx, outcome)
      send(pid, :tick)
      send(pid, :unrelated)
      :sys.get_state(pid)
      refute_received {:turn, _run_id, _trigger, _watch}, "one look at a failure is the run's limit"
    end

    test "leaves a first failure to the run and looks at the second as it is recorded, however recent another look", %{run: run} = ctx do
      watch_on!(min_interval_minutes: 10, max_turns_per_run: 3)
      over = %{run | total_tokens: 30_000_000}
      %{pid: pid} = start_watch!(subscribe: true, running: fn -> [over] end)
      send(pid, :tick)
      assert_receive {:turn, run_id, "run_tokens", ^pid}
      take_turn!(pid, over, "run_tokens")

      record_step!(ctx, "tests", "failed", %{returns_to: "code"})
      record_step!(ctx, "code", "passed", %{mode: "delegated"})
      assert %{runs: %{^run_id => %{busy: false}}} = :sys.get_state(pid)
      refute_received {:turn, _run_id, _trigger, _watch}

      record_step!(ctx, "tests", "failed", %{returns_to: "code"})
      assert_receive {:turn, ^run_id, "step_failed_twice", ^pid}

      # What failed twice after that turn read the run is taken up as it ends.
      Conductor.watch(over, "step_failed_twice", turn: fn _plan, _issue, _run_id, _prompt -> {:ok, [~s({"instructions": null})], 5} end)
      for outcome <- [{"build", "failed"}, {"code", "passed"}, {"build", "failed"}], do: failed_or_turned!(ctx, outcome)
      :sys.get_state(pid)
      refute_received {:turn, _run_id, _trigger, _watch}
      send(pid, {:watch_done, run_id})
      assert_receive {:turn, ^run_id, "step_failed_twice", ^pid}
    end

    # MA-166: main failed in two more test files while the run fixed the first, and nobody read the note.
    test "looks at once, and once, when the workflow the ticket fixes failed again on main after its plan was written", %{run: run, issue_id: issue_id} = ctx do
      watch_on!(min_interval_minutes: 10, max_turns_per_run: 1)
      issue = %{id: issue_id, repo_key: "default", identifier: "WATCH"}
      fails_on_main! = fn id -> :ok = RunNote.record(issue, %{sha: "abc", run_id: id}, :failed, "It failed again on main: #{id}.") end

      fails_on_main!.("1")
      planned!(issue_id)
      %{pid: pid} = start_watch!(subscribe: true, running: fn -> [run] end)
      send(pid, :tick)
      :ok = RunNote.record(issue, %{sha: "abc", run_id: "2"}, :passed, "It passed.")
      :sys.get_state(pid)
      refute_received {:turn, _run_id, _trigger, _watch}, "the plan was written with the first failure, and a pass is none"

      fails_on_main!.("3")
      run_id = run.run_id
      assert_receive {:turn, ^run_id, "main_failed_again", ^pid}
      test = self()

      turn = fn _plan, _issue, _run_id, prompt ->
        send(test, {:prompt, prompt})
        {:ok, [~s({"instructions": null, "update": "It goes on."})], 5}
      end

      assert Conductor.watch(run, "main_failed_again", turn: turn) == :ok
      assert_receive {:prompt, prompt}
      assert prompt =~ "It failed again on main: 3."
      assert %{looks: 1, counted: 0, reasons: reasons} = looked(run)
      assert [{"main_failed_again", _note}] = Map.keys(reasons)

      # Neither this run nor the ticket's next one looks at the same failure again.
      send(pid, {:watch_done, run_id})
      send(pid, :tick)
      record_step!(ctx, "tests", "passed")
      next = %{run | run_id: run_id <> "-next"}
      %{pid: next_pid} = start_watch!(running: fn -> [next] end)
      send(next_pid, :tick)
      for watch <- [pid, next_pid], do: :sys.get_state(watch)
      refute_received {:turn, _run_id, _trigger, _watch}
    end

    test "on a ticket with no plan, a failure on main counts from the run's start", %{run: run, issue_id: issue_id} do
      watch_on!()
      :ok = RunNote.record(%{id: issue_id, repo_key: "default", identifier: "WATCH"}, %{sha: "abc", run_id: "1"}, :failed, "Again.")
      run_id = run.run_id

      for not_since <- [%{run | started_at: DateTime.add(DateTime.utc_now(), 60)}, Map.delete(run, :started_at)] do
        %{pid: pid} = start_watch!(running: fn -> [not_since] end)
        send(pid, :tick)
        :sys.get_state(pid)
        refute_received {:turn, _run_id, _trigger, _watch}
      end

      %{pid: pid} = start_watch!(running: fn -> [%{run | started_at: DateTime.add(DateTime.utc_now(), -60)}] end)
      send(pid, :tick)
      assert_receive {:turn, ^run_id, "main_failed_again", ^pid}
    end

    test "the same step that fails on is looked at again after the interval, over a restart of Symphony too, and not once it passed", %{run: run} = ctx do
      watch_on!(min_interval_minutes: 10, max_turns_per_run: 2)
      {:ok, minutes_later} = Agent.start_link(fn -> 0 end)
      run_id = run.run_id
      # A watch started anew holds nothing of the looks before it, as after a restart.
      watch! = fn -> start_watch!(running: fn -> [run] end, now: fn -> DateTime.add(DateTime.utc_now(), Agent.get(minutes_later, & &1), :minute) end).pid end
      look = fn pid -> send(pid, :tick) && :sys.get_state(pid) end

      for outcome <- [{"tests", "failed"}, {"code", "passed"}, {"tests", "failed"}], do: failed_or_turned!(ctx, outcome)
      pid = watch!.()
      look.(pid)
      assert_receive {:turn, ^run_id, "step_failed_twice", ^pid}
      take_turn!(pid, run, "step_failed_twice")

      restarted = watch!.()
      for watch <- [pid, restarted], do: look.(watch)
      refute_received {:turn, _run_id, _trigger, _watch}, "the failure was looked at"

      for outcome <- [{"code", "passed"}, {"tests", "failed"}], do: failed_or_turned!(ctx, outcome)
      for watch <- [pid, restarted], do: look.(watch)
      refute_received {:turn, _run_id, _trigger, _watch}, "the interval holds the same step"
      Agent.update(minutes_later, fn _ -> 11 end)
      look.(restarted)
      assert_receive {:turn, ^run_id, "step_failed_twice", ^restarted}
      take_turn!(restarted, run, "step_failed_twice")

      # The run's two looks are spent, for a watch that starts now too.
      for outcome <- [{"build", "failed"}, {"code", "passed"}, {"build", "failed"}], do: failed_or_turned!(ctx, outcome)
      for watch <- [restarted, watch!.()], do: look.(watch)
      refute_received {:turn, _run_id, _trigger, _watch}

      # With looks left, a step that passed since is no reason.
      watch_on_again!(max_turns_per_run: 5)
      for step_id <- ["build", "tests"], do: failed_or_turned!(ctx, {step_id, "passed"})
      Agent.update(minutes_later, fn _ -> 100 end)
      look.(watch!.())
      refute_received {:turn, _run_id, _trigger, _watch}
    end

    test "a turn its provider's usage limit cut looked at nothing, and the timer looks for the same reason again", %{run: run} do
      watch_on!()
      over = %{run | total_tokens: 30_000_000}
      %{pid: pid} = start_watch!(running: fn -> [over] end)
      run_id = run.run_id
      cut = {:error, {:usage_limited, %{provider: "anthropic"}}, 900}

      for _held <- 1..3 do
        send(pid, :tick)
        assert_receive {:turn, ^run_id, "run_tokens", ^pid}
        assert take_turn!(pid, over, "run_tokens", cut) == :not_run
        assert %{runs: %{^run_id => %{busy: false}}} = :sys.get_state(pid)
        refute_received {:turn, _run_id, _trigger, _watch}
      end

      assert %{looks: 0} = looked(run)
      # One that failed of itself, or crashed, looked at the run.
      assert take_turn!(pid, over, "run_tokens", {:error, :boom, 5}) == :ok
      capture_log(fn -> assert Conductor.watch(over, "run_tokens", turn: fn _plan, _issue, _run_id, _prompt -> raise "boom" end) == :ok end)
      assert %{looks: 2} = looked(run)
    end

    test "a turn Symphony stopped in the middle of looked at nothing", %{run: run, issue_id: issue_id} do
      look = %{run_id: run.run_id, trigger: "run_minutes", reasons: [%{trigger: "run_minutes", about: 0}], read_to: nil}
      started = %{run_id: "conductor-1", run_kind: "conductor", junction: "during_run", signal_details: %{watch: look}}
      {:ok, _started} = TicketEvents.record("default", issue_id, "run.started", started, run_id: "conductor-1")
      assert %{looks: 0, reasons: reasons} = looked(run)
      assert reasons == %{}

      {:ok, _ended} = TicketEvents.record("default", issue_id, "run.ended", %{run_id: "conductor-1", exit: "answered"}, run_id: "conductor-1")
      assert %{looks: 1, counted: 0, reasons: %{{"run_minutes", 0} => %DateTime{}}} = looked(run)
      assert %{looks: 0} = issue_id |> Facts.events() |> Watch.looked("another-run")

      # A turn on a request to waive a check is a look, and spends none of the run's.
      waiver = put_in(started.signal_details.watch.trigger, "waiver_requested")
      {:ok, _started} = TicketEvents.record("default", issue_id, "run.started", %{waiver | run_id: "conductor-2"}, run_id: "conductor-2")
      {:ok, _ended} = TicketEvents.record("default", issue_id, "run.ended", %{run_id: "conductor-2", exit: "answered"}, run_id: "conductor-2")
      assert %{looks: 2, counted: 0} = looked(run)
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

    test "a turn whose task is killed ends on the record with the cause, looked at nothing, and the timer looks again", %{run: run, issue_id: issue_id} = ctx do
      watch_on!()
      test = self()

      # The turn as its task takes it, stopped by nobody but the test.
      start_turn = fn run, trigger, watch ->
        Task.Supervisor.start_child(SymphonyElixir.TaskSupervisor, fn ->
          task = self()

          turn = fn %{report_usage: report}, _issue, run_id, _prompt ->
            report.(%{new_input_tokens: 3, cached_input_tokens: 40, output_tokens: 2})
            send(test, {:turn, trigger, run_id, task})
            Process.sleep(:infinity)
          end

          Conductor.watch(run, trigger, turn: turn, usage_told: &send(watch, {:turn_usage, run.run_id, &1, &2}))
        end)
      end

      %{pid: pid} = start_watch!(running: fn -> [qa_run(run)] end, start_turn: start_turn)
      record_step!(ctx, "tests", "failed", %{returns_to: "tests"})
      send(pid, :tick)
      assert_receive {:turn, "step_failed", turn_id, task}, 5_000

      log =
        capture_log(fn ->
          Process.exit(task, :kill)
          eventually(fn -> match?(%{busy: false}, :sys.get_state(pid).runs[run.run_id]) end)
        end)

      assert log =~ "Conductor watch turn ended without an answer issue_id=#{issue_id} run_id=#{run.run_id}: its task was stopped: killed"
      assert [%Event{payload: ended}] = for(%Event{type: "run.ended", run_id: ^turn_id} = ended <- Facts.events(issue_id), do: ended)
      assert ended.exit == "its task was stopped: killed"
      # With what the turn had used until then.
      used = %{new_input_tokens: 3, cached_input_tokens: 40, output_tokens: 2}
      assert ended.signal_details == %{not_taken: "task_stopped", usage: used}
      assert ended.tokens == 45
      assert %{status: "failed", error: "its task was stopped: killed", run_kind: "conductor"} = Enum.find(RunStore.list_runs(), &(&1.run_id == turn_id))
      assert looked(run).looks == 0

      send(pid, :tick)
      assert_receive {:turn, "step_failed", again_id, again}, 5_000
      assert again_id != turn_id

      # A run that ended meanwhile is forgotten, and its killed turn still ends on the record.
      :sys.replace_state(pid, &%{&1 | runs: %{}})

      capture_log(fn ->
        Process.exit(again, :kill)
        eventually(fn -> :sys.get_state(pid).tasks == %{} end)
      end)

      assert Enum.any?(Facts.events(issue_id), &(&1.type == "run.ended" and &1.run_id == again_id))
      assert :sys.get_state(pid).runs == %{}
    end

    test "a request to waive a check is looked at past the run's limits, and one that came during a turn as it ends", %{run: run, issue_id: issue_id} = ctx do
      watch_on!(max_turns_per_run: 1)
      planned!(issue_id)
      %{pid: pid} = start_watch!(running: fn -> [run] end)
      asked = fn -> send(pid, {:ticket_event, %{type: "check.waiver_requested", issue_id: issue_id}}) end

      # The run's one look at a failure is spent.
      for outcome <- [{"tests", "failed"}, {"code", "passed"}, {"tests", "failed"}], do: failed_or_turned!(ctx, outcome)
      send(pid, :tick)
      assert_receive {:turn, _run_id, "step_failed_twice", ^pid}
      take_turn!(pid, run, "step_failed_twice")

      ask_waiver!(ctx)
      asked.()
      assert_receive {:turn, run_id, "waiver_requested", ^pid}
      assert run_id == run.run_id
      assert %{runs: %{^run_id => %{busy: true}}} = :sys.get_state(pid)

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

      # A turn on a repository Symphony doesn't know fails before it starts; the watch still hears it is over.
      run = %{issue_id: "issue-none", run_id: "run-none", repo_key: "no-such-repo", started_at: DateTime.add(DateTime.utc_now(), -3_600, :second)}

      capture_log(fn ->
        %{pid: watch} = start_watch!(running: fn -> [run] end, start_turn: nil)
        send(watch, :tick)
        eventually(fn -> match?(%{"run-none" => %{busy: false}}, :sys.get_state(watch).runs) end)
      end)

      # With every provider at its limit no turn runs.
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
          eventually(fn -> match?(%{"run-none" => %{busy: false}}, :sys.get_state(watch).runs) end)
        end)

      assert log =~ "Conductor watch waits"
    end
  end
end
