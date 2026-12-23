defmodule SymphonyElixir.ChecksHold do
  @moduledoc """
  The bound on a groomed ticket whose handoff keeps being refused for open checks.

  A groomed ticket is not handed off while a `test` or `removed` check of its plan (the two types
  the coding work proves: `SymphonyElixir.CheckType`) is open (`SymphonyElixir.TicketJourney.unproved/1`): the step list's `symphony:checks` step fails,
  and so does the handoff itself. A check nobody can prove that way would send the ticket around
  for good, unless the Conductor waives it. So each refusal is recorded (`refused/4`, a note under
  `checks_unproved:<run>:…`, which also tells the next run which checks it owes), and when the
  ticket's two newest coding runs were both refused and nothing changed in between (no plan
  version, no waiver), the person is asked (`question/3`): waive the checks and hand the ticket
  off, send it back for them, or cancel it. "Waive them and hand off" carries the waivers on its
  move (`SymphonyElixir.DecisionMove`), so picking it records each `check.waived` and moves the
  ticket.
  """

  alias SymphonyElixir.{CheckType, TicketChecks, TicketEvents, TicketJourney}
  alias SymphonyElixir.Conductor.Facts
  alias SymphonyElixir.TicketEvents.Event

  @key "checks_unproved:"
  @coding_kinds ["implementation", "rework", "review_feedback"]
  @changes ["plan.written", "check.waived"]
  @waived_by %{
    refused_twice: "The person waived it: two runs in a row could not prove it.",
    no_waiver_answer: "The person waived it: the run could not prove it, and the Conductor gave no answer."
  }
  @send_back "Send it back for the checks"
  @waived_on_merge "The person waived it: the pull request merged before it was proved."

  @typedoc "What a refusal is recorded with: the run it was refused in, and that run's head when known."
  @type run :: %{optional(:run_id) => String.t() | nil, optional(:head) => String.t() | nil}

  @doc """
  Records that the handoff of `repo_key`'s ticket `issue_id` was refused for the open `checks` in
  `run`, once per run, head and set of checks, and answers what follows: `:ask` when the ticket's
  two newest coding runs were both refused and no plan version or waiver came in between, so the
  person decides (`question/3`); else `:retry`, and the run goes on to prove them.
  A check of `checks` whose proof Symphony found not to hold (`unproved`,
  `SymphonyElixir.CheckProof.unproved/3`) is recorded as open again first
  (`SymphonyElixir.TicketChecks.reopen/4`), so the ticket's record says what the refusal found.
  """
  @spec refused(String.t() | nil, String.t(), [TicketChecks.check()], run()) :: :retry | :ask
  def refused(repo_key, issue_id, checks, run) when is_binary(issue_id) do
    run_id = Map.get(run, :run_id)
    ids = Enum.map_join(checks, ",", & &1.id)
    for %{unproved: fault} = check <- checks, do: TicketChecks.reopen(repo_key, issue_id, check.id, fault)
    note = %{text: String.slice(TicketJourney.unproved_message(checks, nil), 0, 4_000)}
    _ = TicketEvents.record(repo_key, issue_id, "note", note, run_id: run_id, idempotency: "#{@key}#{run_id}:#{Map.get(run, :head)}:#{ids}")
    if looping?(Facts.events(issue_id)), do: :ask, else: :retry
  end

  @doc """
  Whether the ticket whose `events` these are (oldest first) goes around on its open checks: its
  two newest coding runs were both refused the handoff, and since the first of those refusals no
  plan version was written and no check waived.
  """
  @spec looping?([Event.t()]) :: boolean()
  def looping?(events) when is_list(events) do
    coding = for %Event{type: "run.started", payload: %{run_kind: kind}} = run <- events, kind in @coding_kinds, do: run.run_id
    refusals = Enum.filter(events, &refusal?/1)

    with [earlier, _newest] = last_two <- Enum.take(coding, -2),
         true <- Enum.all?(last_two, fn run_id -> Enum.any?(refusals, &(&1.run_id == run_id)) end),
         %Event{seq: first} <- Enum.find(refusals, &(&1.run_id == earlier)) do
      not Enum.any?(events, &(&1.type in @changes and &1.seq > first))
    else
      _not_twice -> false
    end
  end

  @doc """
  What `refused/4` would answer if run `run_id`, of `run_kind`, were refused now, read from the
  ticket's `events` (oldest first) without recording anything: what a remote run is told at
  dispatch, since its runner has no ledger to read (`SymphonyElixir.RemoteRuns.TicketContext`).
  The run's `run.started` is counted whether or not it is recorded yet.
  """
  @spec refusal_answer([Event.t()], String.t(), String.t()) :: :retry | :ask
  def refusal_answer(events, run_id, run_kind) when is_list(events) and is_binary(run_id) do
    last_seq = events |> Enum.map(&(&1.seq || 0)) |> Enum.max(fn -> 0 end)
    started? = Enum.any?(events, &(&1.type == "run.started" and &1.run_id == run_id))
    start = %Event{type: "run.started", run_id: run_id, seq: last_seq + 1, payload: %{run_kind: run_kind}}
    refusal = %Event{type: "note", run_id: run_id, seq: last_seq + 2, idempotency: @key <> run_id}
    events = if started?, do: events ++ [refusal], else: events ++ [start, refusal]
    if looping?(events), do: :ask, else: :retry
  end

  defp refusal?(%Event{type: "note", idempotency: @key <> _rest}), do: true
  defp refusal?(_event), do: false

  @doc """
  The question to the person about the ticket `name`, held on the open `checks`: waive them and
  move it to `to` (the state a handoff moves to), send it back for the checks, or cancel it. `why` is
  what it is asked for: `:refused_twice` (`refused/4`), or `:no_waiver_answer` when the run asked
  for the checks to be waived and no Conductor could answer (`SymphonyElixir.WaiverRequests`).
  """
  @spec question(String.t(), [TicketChecks.check()], String.t(), :refused_twice | :no_waiver_answer) :: map()
  def question(name, checks, to, why \\ :refused_twice) do
    listed = Enum.map_join(checks, "; ", &"[#{&1.id}] #{one_line(&1.statement)} (#{CheckType.of(&1)})")
    waivers = Enum.map(checks, &%{check_id: &1.id, reason: @waived_by[why]})
    {happened, history} = asked_for(why, name)

    %{
      title: String.slice("#{name}: checks of its plan are still not proved", 0, 120),
      question: "#{happened}: #{Facts.fit(listed, 1_500)}. What should happen?",
      why:
        "A check that a test proves, or that Symphony's own search proves, must be proved or waived before #{name} goes to review. " <>
          history,
      if_unanswered: "#{name} stays paused and nobody works on it.",
      recommendation_reason: "The checks are part of the plan. Waive them only when you know they cannot be proved this way.",
      options: [
        %{label: @send_back, effect: "A run tries once more to prove them.", recommended: true},
        %{label: "Waive them and pass it on", effect: "Symphony records each check as waived and moves #{name} to #{to}.", recommended: false, move: %{to: to, waive: waivers}},
        %{label: "Cancel the ticket", effect: "#{name} is cancelled.", recommended: false, move: %{to: "Canceled"}}
      ]
    }
  end

  defp asked_for(:refused_twice, name),
    do: {"Two runs in a row could not pass #{name} on to review, because these checks of its plan are still not proved", "The runs did not prove these, and nobody waived them."}

  defp asked_for(:no_waiver_answer, name),
    do:
      {"The run on #{name} says nothing can prove these checks of its plan the way the plan says",
       "The run asked the Conductor to waive these, and got no answer: the Conductor is off, or its turn failed twice."}

  @doc "Whether `question/4` asked: its first option sends the run back to the code with the person's answer."
  @spec asked_here?(map()) :: boolean()
  def asked_here?(%{options: options}), do: Enum.any?(options, &(&1.label == @send_back))

  @doc """
  The question to the person about the ticket `name` whose pull request `pr` merged while the
  `checks` of its plan were still open (merged by hand on GitHub; `pr` names it, `PR #12`, or is
  nil): the ticket stays out of `Done` until the person waives them and closes it, or cancels it.
  """
  @spec merged_question(String.t(), String.t() | nil, [TicketChecks.check()]) :: map()
  def merged_question(name, pr, checks) do
    pr = pr || "The pull request"
    listed = Enum.map_join(checks, "; ", &"[#{&1.id}] #{one_line(&1.statement)} (#{CheckType.of(&1)})")
    waivers = Enum.map(checks, &%{check_id: &1.id, reason: @waived_on_merge})

    %{
      title: String.slice("#{name}: merged with checks of its plan still open", 0, 120),
      question: "#{pr} of #{name} merged, but these checks of its plan are still not proved: #{Facts.fit(listed, 1_500)}. Should Symphony close #{name}?",
      why: "A ticket reaches Done only once every check of its plan is proved or waived. #{pr} merged without Symphony, so nothing proved these checks first.",
      if_unanswered: "#{name} stays out of Done and nobody works on it.",
      recommendation_reason: "The change is already merged. Waiving records that the checks were not proved before it.",
      options: [
        %{label: "Waive them and close it", effect: "Symphony records each check as waived and moves #{name} to Done.", recommended: true, move: %{to: "Done", waive: waivers}},
        %{label: "Cancel the ticket", effect: "#{name} is cancelled, and the checks stay open on it.", recommended: false, move: %{to: "Canceled"}}
      ]
    }
  end

  defp one_line(text), do: text |> to_string() |> String.replace(~r/\s+/u, " ") |> String.trim()
end
