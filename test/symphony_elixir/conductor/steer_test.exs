defmodule SymphonyElixir.Conductor.SteerTest do
  use SymphonyElixir.TestSupport

  alias SymphonyElixir.Conductor.{Facts, Steer}
  alias SymphonyElixir.{PromptBuilder, TicketPlan}

  setup do
    n = System.unique_integer([:positive])
    issue_id = "issue-steer-#{n}"
    :ok = RunStore.put_ticket_state(%{repo_key: "default", issue_id: issue_id, issue_identifier: "STEER-#{n}", phase: "In Progress"})
    Steer.create_table()
    run_id = "run-steer-#{n}"
    steer = %{text: "Read the build error before you change the code again.", when: "next_turn", trigger: "step_failed", repo_key: "default", issue_id: issue_id}
    %{issue_id: issue_id, run_id: run_id, steer: steer}
  end

  defp watch_on! do
    path = Workflow.symphony_file_path()
    File.write!(path, File.read!(path) <> "conductor:\n  enabled: true\n  watch:\n    enabled: true\n")
    Cache.clear()
  end

  defp steers(issue_id), do: issue_id |> Facts.events() |> Enum.filter(&(&1.type == "conductor.steer"))

  test "with the watch off, a turn's prompt is its own and nothing is taken", ctx do
    Steer.queue(ctx.run_id, ctx.steer)
    refute Steer.enabled?()
    assert Steer.turn_prompt(ctx.run_id, false, fn -> "the step's prompt" end) == "the step's prompt"
    assert Steer.during_turn(ctx.run_id, fn -> :turned end) == :turned
    assert Steer.interrupt(ctx.run_id) == :no_turn
  end

  test "a queued steer opens the run's next turn and is recorded as delivered there", ctx do
    watch_on!()
    assert Steer.enabled?()
    Steer.queue(ctx.run_id, ctx.steer)
    Steer.queue(ctx.run_id, %{ctx.steer | text: "Then run only the failing test."})

    # The shared part goes out as the system prompt, which a resumed session does not take again.
    shared_and_own = PromptBuilder.two_parts("what every ticket shares", "the step's prompt")
    assert {"what every ticket shares", prompt} = ctx.run_id |> Steer.turn_prompt(false, fn -> shared_and_own end) |> PromptBuilder.split()
    assert prompt =~ ~r/\AGuidance from the Conductor/
    assert prompt =~ "<conductor_guidance>\nRead the build error before you change the code again.\n\nThen run only the failing test.\n</conductor_guidance>"
    assert String.ends_with?(prompt, "\n\nthe step's prompt")

    assert [%{run_id: run_id, payload: %{when: "next_turn", trigger: "step_failed", delivered: %{how: "next_turn", at: _at}}}, _second] =
             steers(ctx.issue_id)

    assert run_id == ctx.run_id
    assert Steer.turn_prompt(ctx.run_id, false, fn -> "again" end) == "again"
    assert Steer.turn_prompt(nil, false, fn -> "no run" end) == "no run"
  end

  test "a tool's answer takes what waits for the run, once, and is recorded so; what an interrupt brings stays for the turn after it", ctx do
    Steer.queue(ctx.run_id, ctx.steer)
    assert Steer.take_guidance(ctx.run_id) == ""
    watch_on!()
    assert Steer.take_guidance(nil) == ""
    # Longer than the taker can show: it waits for one that can.
    assert Steer.take_guidance(ctx.run_id, 50) == ""

    assert Steer.take_guidance(ctx.run_id) =~ "<conductor_guidance>\nRead the build error before you change the code again.\n</conductor_guidance>"
    assert [%{payload: %{delivered: %{how: "tool_answer", at: _at}}}] = steers(ctx.issue_id)
    assert Steer.take_guidance(ctx.run_id) == ""

    review = %{run_id: ctx.run_id, run_profile: %{kind: :code_review, harness: "claude"}}
    assert Steer.deliver(review, %{ctx.steer | when: "now"}) == :ok
    assert Steer.take_guidance(ctx.run_id) == ""
    assert Steer.turn_prompt(ctx.run_id, true, fn -> flunk("the resumed turn carries the steer alone") end) =~ "Read the build error"
  end

  test "a turn resumed after an interrupt is the steer alone, recorded as delivered now", ctx do
    watch_on!()
    Steer.queue(ctx.run_id, %{ctx.steer | when: "now"})
    prompt = Steer.turn_prompt(ctx.run_id, true, fn -> flunk("the resumed turn carries the steer alone") end)
    assert prompt =~ "Guidance from the Conductor"
    assert [%{payload: %{when: "now", delivered: %{how: "now"}}}] = steers(ctx.issue_id)
  end

  test "an interrupt reaches the run's live agent turn only while it runs", ctx do
    watch_on!()
    test = self()

    assert Steer.during_turn(ctx.run_id, fn ->
             assert Steer.interrupt(ctx.run_id) == :sent
             assert_received {:conductor_interrupt, run_id, sent_ms}
             send(test, {:fresh, run_id, Steer.fresh?(sent_ms), Steer.fresh?(sent_ms - 60_000)})
             :turned
           end) == :turned

    assert_received {:fresh, run_id, true, false}
    assert run_id == ctx.run_id
    assert Steer.interrupt(ctx.run_id) == :no_turn
  end

  test "a steer the run never reached is recorded with no delivery when the run ends", ctx do
    Steer.queue(ctx.run_id, ctx.steer)
    assert Steer.drop(ctx.run_id) == :ok
    assert [%{payload: payload}] = steers(ctx.issue_id)
    refute Map.has_key?(payload, :delivered)
    assert Steer.drop(ctx.run_id) == :ok

    log = capture_log(fn -> Steer.record(%{ctx.steer | trigger: "whenever"}, ctx.run_id, nil) end)
    assert log =~ "Conductor could not record its steer"
  end

  test "a QA run is steered on its host once Symphony dispatched it there, and queued here before", ctx do
    qa_run = %{run_id: ctx.run_id, run_profile: %{kind: :qa, harness: "codex"}}

    assert Steer.deliver(qa_run, ctx.steer) == :ok
    # Queued here: the run's end drops it, recorded with no delivery.
    assert Steer.drop(ctx.run_id) == :ok
    assert [_queued] = steers(ctx.issue_id)

    :ok = RunStore.put_run_spec(ctx.run_id, %{run_id: ctx.run_id, kind: "qa", host_id: nil})
    assert Steer.deliver(qa_run, ctx.steer) == {:refused, "run #{ctx.run_id} is on no host yet"}
    assert Steer.deliver(%{qa_run | run_profile: %{kind: :implementation}}, ctx.steer) == {:refused, "run #{ctx.run_id} is on no host yet"}
  end

  # The steer that tells a coding run of the ticket a plan with these `attrs`, which it was not told before.
  defp plan_steer(ctx, message, attrs) do
    checks = [%{id: "c1", kind: "outcome", statement: "The filter is kept.", proof: "test"}]
    size = %{tokens: 1, runs: 1}
    plan = %{shape: "single", layers: ["logic"], summary: "Keep the filter.", text: "t", checks: checks, size: size, reason: "Grooming", by: "grooming"}
    {:ok, _plan} = TicketPlan.write("default", ctx.issue_id, Map.merge(plan, attrs))
    run = %{run_id: ctx.run_id, run_profile: %{kind: :implementation, harness: "claude"}}
    ticket = %{trigger: "message", repo_key: "default", issue_id: ctx.issue_id}
    Steer.with_plan(%{message: message, when: "next_turn"}, nil, run, ticket)
  end

  test "with_plan/4 carries a plan's text whole up to 5,500 characters in all, and one character over leaves it to ticket_plan", ctx do
    outline = "Go on.\n\nPlan version 1: Keep the filter.\n\nChecks:\n- [c1] The filter is kept.\n\n"
    fits = String.duplicate("a", 5_500 - String.length(outline))
    assert %{text: text, plan_version: 1} = plan_steer(ctx, "Go on.", %{text: fits})
    assert text == outline <> fits

    outline = String.replace(outline, "version 1", "version 2")
    assert %{text: text, plan_version: 2} = plan_steer(ctx, "Go on.", %{text: fits <> "a"})

    assert text ==
             outline <>
               "The plan's text is not in this message: it is too long. Before you go on, read the whole plan with " <>
               "`mcp__symphony__ticket_plan`: version 2, or a newer one if it changed again."
  end

  test "the longest plan's summary and checks reach the run and the ticket's record uncut, whatever the escaping adds", ctx do
    checks = for n <- 1..30, do: %{id: "c#{n}", kind: "outcome", statement: String.pad_trailing("Check #{n} ", 600, "&"), proof: "test"}
    longest = %{summary: String.duplicate("s", 600), text: String.duplicate("t", 20_000), checks: checks}
    steer = plan_steer(ctx, String.duplicate("m", 1_500), longest)

    for %{id: id, statement: statement} <- checks, do: assert(steer.text =~ "- [#{id}] #{statement}\n")
    prompt = Steer.guidance([steer])
    refute prompt =~ "truncated by Symphony"
    assert prompt =~ "or a newer one if it changed again.\n</conductor_guidance>"

    :ok = Steer.record(steer, ctx.run_id, %{how: "next_turn", at: "2026-12-24T00:00:00Z"})
    text = steer.text
    assert [%{payload: %{text: ^text, plan_version: 1}}] = steers(ctx.issue_id)
  end
end
