defmodule SymphonyElixir.TicketJourney do
  @moduledoc """
  What a run reads of a ticket in place of its description: the steps QA walks, the acceptance
  list, the proofs recorded for them, and the text a prompt carries.

  A groomed ticket (`SymphonyElixir.TicketPlan.groomed?/1`) answers from its plan and its checks
  (`SymphonyElixir.TicketChecks`), and no run reads its Linear description:

    * a `qa` check is a step QA walks: its statement, the app state it needs, the action and what
      to expect, under the check's id (`[c2]`). So is a check of any other kind the plan proves by
      QA or against a design (`proof: qa` or `design`), walked from its statement: nothing else
      would ever prove it. A step's number is the check's place in the plan, so one check has one
      number whoever reads it;
    * an `outcome` check is an acceptance criterion;
    * a `check.proved` with `by: test` is the proof of its check, complete once recorded as a
      walkthrough step's recorded proof is (CI runs the test and gates the merge): QA does not walk
      it, and walks every other `qa` check on each head it judges. A waived check is nobody's to prove, so it is no step and no
      criterion;
    * a `qa` check's `setting` (where it is walked: a fixture or the live server, the page, the
      window and the appearance) rides on its step as `:setting`, and decides whether the pass runs
      the live server (`live_checks/1`). A check written before settings has none; the client it
      drives (`part`, `platform`) rides on it too, and routes it to the QA pass of that client
      and platform (`for_pass/2`);
    * the prompt carries `## Ask`, `## Plan` and `## Checks` (`plan_text/1`).

  A ticket that is not groomed answers what the callers computed before plans, from the
  description's `## User walkthrough` (`SymphonyElixir.Walkthrough`) or from the parser the caller
  hands in: nothing changes for it.
  """

  alias SymphonyElixir.{CheckProof, CheckType, PromptSafety, RunStore, TicketChecks, TicketPlan, ToolNames, Walkthrough}
  alias SymphonyElixir.QaAgent.PlanCheck
  alias SymphonyElixir.QaPages
  alias SymphonyElixir.TicketEvents.Event
  alias SymphonyElixir.TicketProjection

  @screen_layers ["screen", "gallery"]
  # The proofs an implementation run owes before it hands the ticket off (`unproved/1`).
  @handoff_proofs ["test", "search"]
  # The proofs QA gives: a test of the PR never stands in for them.
  @qa_proofs ["qa", "design"]
  # What of a check the code step owes a rewrite changes: who proves it, and what it asks.
  # What a coding run does for an open check, by the check's type.
  # Each tool is named by its marker, which `unproved_message/2` fills for the reader's harness.
  @how_proved [
    {"test",
     "A `test` check: write the test in this PR, then record it (`{{tool:linear_record_walkthrough_proofs}}` with the check's id as `step` " <>
       "and every test that proves it in `tests`, by its `file` and its `name` as `{{tool:list_tests}}` gives it); it counts while this checkout holds each of them."},
    {"removed",
     "A `removed` check: Symphony searches the checkout for the check's text at this step and proves the check itself once the " <>
       "text is gone, so remove what the search still finds; you record nothing."}
  ]
  # What a coding run does for an open check nothing can prove the way its type says.
  @ask_waiver "When nothing can prove a check this way, ask the Conductor to waive it: record `check.waiver_requested` with " <>
                "`{{tool:ticket_record}}`, one for each such check (its `check_id`, and why as `reason`), and end the turn. " <>
                "The plan's checks step then waits for the Conductor's answer."
  @code_check_fields [:id, :kind, :statement, :proof, :expect, :search, :path]
  # The runs that write the code a pull request carries.
  @coding_kinds ["implementation", "rework", "review_feedback"]
  # What says whether the code on a pull request is behind its plan: a run that writes it, a plan
  # version, the Conductor's hold (its instructions routed `hold`), a version told to the run (a
  # steer) and one its code was checked against (a step's end with a `plan_version`).
  @outdating_types ["run.started", "plan.written", "conductor.instructions", "conductor.steer", "step.completed"]
  # Room left for the section headings and for what escaping untrusted text adds.
  @plan_text_margin 2_000
  @cut "\n\n[Cut here to fit the prompt. The tool that reads the ticket's plan gives it whole.]"

  @typedoc "A ticket: its issue (a struct or a map with `id` and `description`) or its issue id."
  @type ticket :: map() | String.t() | nil

  @typedoc "A step QA walks or links, as `SymphonyElixir.Walkthrough` gives one; a groomed ticket's names its check."
  @type step :: Walkthrough.step()

  @typedoc "A proof the implementer names for a check: the check's id and what the proof names, its `tests` or a `test` alone, as given."
  @type check_proof :: %{check_id: String.t(), proof: map()}

  @doc "Whether the ticket is groomed: its history holds a plan."
  @spec groomed?(ticket()) :: boolean()
  def groomed?(ticket) do
    case id(ticket) do
      nil -> false
      id -> TicketPlan.groomed?(id)
    end
  end

  @doc """
  The steps of the ticket, in order, each with the proof recorded for it: QA's to walk, or a named
  test's when one was recorded. For a groomed ticket they are its
  `qa` checks and every other check QA proves (`proof: qa` or `design`); else the numbered steps of the description's `## User walkthrough`.
  """
  @spec steps(ticket()) :: [step()]
  def steps(ticket) do
    if groomed?(ticket) do
      numbered = numbered(ticket)
      numbered |> walked() |> proved(numbered)
    else
      walkthrough_steps(ticket)
    end
  end

  @doc """
  The steps a recorded test proves, from the ticket's events alone: what a QA pass hands on as
  proved. For a groomed ticket they are the checks, of any kind, a `check.proved` with `by: test`
  names.
  """
  @spec proof_steps(ticket()) :: [step()]
  def proof_steps(ticket) do
    if groomed?(ticket) do
      numbered = numbered(ticket)
      numbered |> Enum.map(&step/1) |> proved(numbered) |> Enum.filter(&Walkthrough.named_test?/1)
    else
      Walkthrough.proof_steps(Walkthrough.recorded_proofs(id(ticket)))
    end
  end

  @doc """
  Whether the ticket has anything for QA to walk: a check QA walks for a groomed ticket, else what
  `ungroomed` answers for the description (by default, whether it has a `## User walkthrough`).
  """
  @spec walkthrough?(ticket(), (String.t() | nil -> boolean())) :: boolean()
  def walkthrough?(ticket, ungroomed \\ &(Walkthrough.section(&1) != nil)) do
    if groomed?(ticket), do: ticket |> numbered() |> walked() != [], else: ungroomed.(description(ticket))
  end

  @doc """
  The journey a groomed ticket gives QA (`SymphonyElixir.QaVerification.journey/2`): its `qa`
  checks as the steps and as the text. Nil for a ticket that is not groomed, whose journey is read
  from its description.
  """
  @typedoc "What QA verifies: where it comes from, its text and its steps."
  @type journey :: %{source: String.t(), text: String.t(), steps: [step()], groomed: true}

  @spec journey(ticket(), String.t()) :: journey() | nil
  def journey(ticket, label \\ "the ticket") do
    if groomed?(ticket) do
      steps = steps(ticket)
      %{source: "the QA checks of #{label}'s plan", text: journey_text(steps), steps: steps, groomed: true}
    end
  end

  defp journey_text([]), do: "The plan names no QA check: no step is yours to walk."
  defp journey_text(steps), do: Enum.map_join(steps, "\n", &"#{&1.number}. #{&1.text}")

  @doc """
  The journey of one QA pass of a change (`SymphonyElixir.QaVerification`), `pass` the client and
  platform it drives (`part`, `platform`; nil for a pass that drives none, the playbooks no pass
  names): a step whose check names the client it drives (`part` and `platform`) is walked by the
  pass of that client and platform alone, and a step whose check names none (a plan written before
  checks named one) by every pass. A journey that is not a groomed ticket's is every pass's whole.
  """
  @spec for_pass(map(), map() | nil) :: map()
  def for_pass(%{groomed: true, steps: steps} = journey, pass) do
    case Enum.filter(steps, &(is_nil(Map.get(&1, :part)) or drives?(pass, &1))) do
      [] -> %{journey | steps: [], text: "No QA check of the plan drives the client of this pass: no step is yours to walk."}
      walked -> %{journey | steps: walked, text: journey_text(walked)}
    end
  end

  def for_pass(journey, _pass), do: journey

  @doc """
  The steps of a groomed ticket's `journey` that no pass of the change walks: each one a check
  names the client and platform of, when none of `passes` drives that client on that platform (a
  step a recorded test proves is not walked, so it is none of them). Their checks stay open: QA
  does not prove them, and the ticket does not merge while they are.
  """
  @spec not_covered(map(), [map()]) :: [step()]
  def not_covered(%{groomed: true, steps: steps}, passes) do
    for step <- steps, Map.get(step, :part), not Walkthrough.named_test?(step), not Enum.any?(passes, &drives?(&1, step)), do: step
  end

  def not_covered(_journey, _passes), do: []

  defp drives?(%{part: part, platform: platform}, step), do: part == step.part and (platform && to_string(platform)) == Map.get(step, :platform)
  defp drives?(nil, _step), do: false

  @doc """
  The text of the steps QA walks, those no recorded test proves: "" when a test proves every one,
  nil when the ticket has no step. A walkthrough with no numbered step is walked whole.
  """
  @spec walked_text(ticket()) :: String.t() | nil
  def walked_text(ticket) do
    if groomed?(ticket) do
      case steps(ticket) do
        [] -> nil
        steps -> unproved_text(steps)
      end
    else
      section = Walkthrough.section(description(ticket))

      case section && Walkthrough.steps(section) do
        nil -> nil
        [] -> section
        steps -> steps |> recorded(ticket) |> unproved_text()
      end
    end
  end

  @doc """
  The ids of the checks QA still walks (no recorded test proves them, none is waived) whose plan
  sets them on the live server (`setting.source` is `live`), in the plan's order: what makes a QA
  pass live (`SymphonyElixir.QaAgent.Selection.live/1`). None for a ticket that is not groomed, or a
  plan whose QA checks carry no setting.
  """
  @spec live_checks(ticket()) :: [String.t()]
  def live_checks(ticket) do
    for %{setting: %{source: "live"}, check_id: id} = step <- steps(ticket), not Walkthrough.named_test?(step), do: id
  end

  @doc """
  The checks QA still walks (no recorded test proves them, none is waived), in the plan's order, as
  the plan holds them, with their `walked_on` and `setting`: what `SymphonyElixir.QaState` checks the
  head holds before QA. None for a ticket that is not groomed.
  """
  @spec walked_checks(ticket()) :: [TicketChecks.check()]
  def walked_checks(ticket) do
    ids = for %{check_id: id} = step <- steps(ticket), not Walkthrough.named_test?(step), do: id
    for {check, _number} <- numbered(ticket), check.id in ids, do: check
  end

  defp unproved_text(steps), do: steps |> Enum.reject(&Walkthrough.named_test?/1) |> Enum.map_join("\n", & &1.text)

  @doc """
  The acceptance list: a groomed ticket's `outcome` checks, one line each under its id, else what
  `ungroomed` reads from the description.
  """
  @spec acceptance(ticket(), (String.t() | nil -> [String.t()])) :: [String.t()]
  def acceptance(ticket, ungroomed \\ fn _description -> [] end) do
    if groomed?(ticket) do
      for check <- outcomes(ticket), do: "[#{check.id}] #{one_line(check.statement)}"
    else
      ungroomed.(description(ticket))
    end
  end

  @doc "The ids of the checks that are a groomed ticket's acceptance list (`acceptance/2`), in the plan's order."
  @spec acceptance_ids(ticket()) :: [String.t()]
  def acceptance_ids(ticket), do: ticket |> outcomes() |> Enum.map(& &1.id)

  defp outcomes(ticket), do: for({%{kind: "outcome", state: state} = check, _number} <- numbered(ticket), state != :waived, do: check)

  @doc "Whether a groomed ticket's plan says the change shows on screen (its layers hold `screen` or `gallery`)."
  @spec on_screen?(ticket()) :: boolean()
  def on_screen?(ticket) do
    case plan(ticket) do
      %{layers: layers} when is_list(layers) -> Enum.any?(layers, &(&1 in @screen_layers))
      _none -> false
    end
  end

  @doc """
  What a run's prompt carries of a groomed ticket in place of its description: `## Ask` (what is
  asked now, `SymphonyElixir.TicketPlan.labelled_ask/1`, as written, with a line that counts the
  versions a parent's ask replaced), `## Plan` (the plan's text) and `## Checks` (one line per check: its
  id, kind, how it is proved, where it stands and its statement, and under a `qa` check what it
  needs, the action and what to expect), then the plan's `## Limits` when it states any
  (`SymphonyElixir.TicketProjection.limits/1`). Nil for a ticket that is not groomed.

  The text fits the prompt's limit for it (`SymphonyElixir.PromptSafety.ticket_plan_limit/0`) with
  every check whole: when it would not, the ask and then the plan's text are cut, each ending in a
  line that says so, and the `ticket_plan` tool still reads them whole.
  """
  @spec plan_text(ticket()) :: String.t() | nil
  def plan_text(ticket) do
    case plan(ticket) do
      nil ->
        nil

      plan ->
        id = id(ticket)
        checks = check_lines(TicketChecks.list(id))
        {ask, words} = fit(asks(id), plan_words(plan), PromptSafety.ticket_plan_limit() - String.length(checks) - @plan_text_margin)
        "## Ask\n\n#{ask}\n\n## Plan\n\n#{words}\n\n## Checks\n\n#{checks}" <> TicketProjection.limits(plan)
    end
  end

  # The ask and the plan's text in `room` characters: the checks, which come last, are never what a
  # prompt's limit cuts. A long ask leaves the plan's text at least half the room.
  defp fit(ask, words, room) do
    if String.length(ask) + String.length(words) <= room do
      {ask, words}
    else
      ask = cut(ask, max(room - String.length(words), div(room, 2)))
      {ask, cut(words, room - String.length(ask))}
    end
  end

  defp cut(text, room) do
    if String.length(text) <= room, do: text, else: String.slice(text, 0, max(room - String.length(@cut), 0)) <> @cut
  end

  @doc """
  The issue as a run reads it: a groomed ticket's description is its ask, plan and checks
  (`plan_text/1`), so whatever a caller reads from the description is read from the plan. An issue
  that is not groomed comes back as it is.
  """
  @spec planned(issue) :: issue when issue: map()
  def planned(%{} = issue) do
    case plan_text(issue) do
      nil -> issue
      text -> Map.put(issue, :description, text)
    end
  end

  @doc """
  The ticket as a prompt shows it: a groomed ticket's ask, plan and checks, as untrusted text, else
  what `ungroomed` renders from the description.
  """
  @spec body(ticket(), (-> String.t())) :: String.t()
  def body(ticket, ungroomed) when is_function(ungroomed, 0) do
    case plan_text(ticket) do
      nil -> ungroomed.()
      text -> PromptSafety.ticket_plan_body(text)
    end
  end

  @doc """
  Checks the tests an implementer names for checks of the plan of the ticket `issue_id`: `proofs`
  is a non-empty list of `%{"step" => id, "tests" => [%{"file" => file, "name" => name}]}` (or with one
  `"test"` as text), the check's id where a walkthrough's
  proof has its step's number (`"check"` names it too). A check the plan does not hold is
  refused, naming the plan's checks, as is one the plan gives to QA (`proof: qa` or `design`), and a
  `removed` check, which Symphony's own search proves. The tests themselves are judged by
  `SymphonyElixir.AgentTools.TicketLedger.check_proofs/3`.
  """
  @spec check_proofs(String.t(), term()) :: {:ok, [check_proof()]} | {:error, {:invalid_walkthrough_proof, String.t()}}
  def check_proofs(issue_id, [_proof | _rest] = proofs) when is_binary(issue_id) do
    checks = TicketChecks.list(issue_id)

    Enum.reduce_while(proofs, {:ok, []}, fn proof, {:ok, entries} ->
      case check_proof(proof, checks) do
        {:ok, entry} -> {:cont, {:ok, entries ++ [entry]}}
        {:error, _reason} = error -> {:halt, error}
      end
    end)
  end

  def check_proofs(_issue_id, _proofs), do: invalid("`proofs` must be a non-empty list of objects, each with a check's id as `step` and its `tests`")

  defp check_proof(%{} = proof, checks) do
    id = Map.get(proof, "check", Map.get(proof, "step"))
    named = Map.take(proof, ["tests", "test"])
    if is_binary(id) and named != %{}, do: check_proof(String.trim(id), named, checks), else: not_a_check()
  end

  defp check_proof(_proof, _checks), do: not_a_check()

  defp not_a_check, do: invalid("this ticket has a plan: each proof needs the id of the check it proves as `step` (`c1`) and its `tests`, each with a `file` and a `name`")

  defp check_proof(id, named, checks) do
    case Enum.find(checks, &(&1.id == id)) do
      nil ->
        invalid("`#{id}` is not a check of this ticket's plan. Its checks are: #{Enum.map_join(checks, ", ", & &1.id)}")

      %{proof: proof} when proof in @qa_proofs ->
        invalid("check #{id} is proved by QA (a `#{CheckType.of(%{proof: proof})}` check in the plan): leave it for QA")

      %{proof: "search"} ->
        invalid("check #{id} is proved by Symphony's own search (a `removed` check in the plan): leave it out")

      _check ->
        {:ok, %{check_id: id, proof: named}}
    end
  end

  defp invalid(message), do: {:error, {:invalid_walkthrough_proof, message}}

  @doc """
  Records what a QA pass that ended with a pass verdict proved of a groomed ticket's checks: a
  `check.proved` (`by: qa`, or `design` for a check the plan proves against a design) for each
  check QA walked whose verdict steps passed, unless a test already proves that check or it is
  waived. A check's verdict steps are those that name it by its id, or, for a check QA walks (a
  `qa` check, or one the plan proves by QA or against a design), that the pass's own plan gave it:
  its walkthrough step's number, which is the check's place in the plan
  (`SymphonyElixir.QaAgent.PlanCheck.names_step?/2`), so a verdict that names its steps `Step 5:
  ...` proves check 5 whatever its words say. A check is proved when one of its steps passed and
  none failed. `results` are a QA verdict's steps (`name`, `status`, `details`).

  `opts[:design]` is what the pass's Design check judged (`%{status, checks}`): when it passed,
  each `proof: design` check among the ids it judged is proved `by: design`, whatever its words
  name, resting on `opts[:design_evidence]` (the Design check's own event) when given. A Design
  check that failed or did not run proves nothing, and a design check it did not judge stays open.
  The other `opts` are `SymphonyElixir.TicketChecks.prove/4`'s. Nothing is recorded for a ticket
  that is not groomed.
  """
  @spec record_walked(String.t() | nil, ticket(), [map()], keyword()) :: :ok
  def record_walked(repo_key, ticket, results, opts \\ []) when is_list(results) do
    {design, opts} = Keyword.pop(opts, :design)
    {design_evidence, opts} = Keyword.pop(opts, :design_evidence)
    judged = judged_by_design(design)

    for {%{state: state} = check, number} <- numbered(ticket),
        state != :waived and not test_proved?(check),
        proof = proof(check, Enum.filter(results, &names_check?(&1, check, number)), judged, {design, design_evidence}) do
      TicketChecks.prove(repo_key, id(ticket), proof, opts)
    end

    :ok
  end

  # Its walked steps, when the pass's verdict holds some: proved when they all passed, and a step
  # that failed is never outweighed by the Design check. Else the Design check's judgement.
  defp proof(check, [], judged, {design, evidence}), do: design_proof(check, judged, design, evidence)

  defp proof(check, named, _judged, _design) do
    if Enum.all?(named, &passed?/1),
      do: %{check_id: check.id, by: if(check.proof == "design", do: "design", else: "qa"), details: details(hd(named))}
  end

  defp design_proof(%{proof: "design", id: id}, judged, design, evidence) do
    if id in judged do
      %{check_id: id, by: "design", details: details(design), evidence: evidence}
      |> Enum.reject(fn {_key, value} -> is_nil(value) end)
      |> Map.new()
    end
  end

  defp design_proof(_check, _judged, _design, _evidence), do: nil

  defp judged_by_design(%{status: status, checks: ids}) when is_list(ids) do
    if to_string(status) == "pass", do: for(id <- ids, is_binary(id), do: String.trim(id)), else: []
  end

  defp judged_by_design(_design), do: []

  defp test_proved?(%{proved_by: %{by: "test"}}), do: true
  defp test_proved?(_check), do: false

  # A step number is the pass's own plan step, so it names only a check QA walks: a check a test,
  # CI or an attachment proves is never proved through `Step N`.
  defp names_check?(%{name: name}, %{id: check_id} = check, number) when is_binary(name) do
    names_id?(name, check_id) or
      (qa_walks?(check) and PlanCheck.names_step?(name, %{number: number, check_id: check_id}))
  end

  defp names_check?(_result, _check, _number), do: false

  defp names_id?(name, check_id), do: Regex.match?(~r/(?<![\w-])#{Regex.escape(check_id)}(?![\w-])/u, name)

  @doc "Whether a verdict's step `name` stands for `step`: it holds the id of the step's check, or names the step (`PlanCheck.names_step?/2`)."
  @spec names_step?(String.t(), step()) :: boolean()
  def names_step?(name, %{check_id: check_id} = step) when is_binary(check_id), do: names_id?(name, check_id) or PlanCheck.names_step?(name, step)
  def names_step?(name, step), do: PlanCheck.names_step?(name, step)

  defp passed?(%{status: status}), do: to_string(status) == "pass"

  defp details(result) do
    case Map.get(result, :details) do
      text when is_binary(text) and text != "" -> String.slice(text, 0, 2_000)
      _none -> nil
    end
  end

  @doc """
  The checks of a groomed ticket an implementation run still owes before the handoff: the open
  ones a test or Symphony's search proves. None for a ticket that is not groomed.
  """
  @spec unproved(ticket()) :: [TicketChecks.check()]
  def unproved(ticket) do
    case id(ticket) do
      nil -> []
      id -> TicketChecks.open(id, proof: @handoff_proofs)
    end
  end

  @doc """
  Records the `removed` checks `checks` of `repo_key`'s ticket `issue_id` as proved by Symphony's
  search of the run's checkout, which found nothing (`SymphonyElixir.CheckSearch`): a
  `check.proved` with `by: search` for each, once per check and head. `opts` are
  `SymphonyElixir.TicketChecks.prove/4`'s.
  """
  @spec prove_searched(String.t() | nil, String.t(), [map()], keyword()) :: :ok
  def prove_searched(repo_key, issue_id, checks, opts) when is_binary(issue_id) and is_list(checks) do
    for check <- checks do
      details = "Symphony searched #{Map.get(check, :path) || "the repository"} for `#{Map.get(check, :search)}` and found nothing."
      TicketChecks.prove(repo_key, issue_id, %{check_id: check.id, by: "search", details: details}, opts)
    end

    :ok
  end

  @doc """
  The proved checks of a groomed ticket whose proof is a run's claim, by a test or by an attached
  file of the repository, each with what the proof rests on (`rests_on`,
  `SymphonyElixir.CheckProof.claims/2`): what the plan's checks step judges before the handoff
  (`SymphonyElixir.CheckProof.unproved/4`). None for a ticket that is not groomed.
  """
  @spec proof_claims(ticket()) :: [map()]
  def proof_claims(ticket) do
    case id(ticket) do
      nil ->
        []

      id ->
        events = with {:error, _reason} <- RunStore.list_ticket_events(id, []), do: []
        CheckProof.claims(TicketChecks.list(events), events)
    end
  end

  @doc """
  The checks of a groomed ticket's plan a QA pass's Design check judges: every `proof: design`
  check that is not waived and that no test proves, in the plan's order. None for a ticket that is
  not groomed.
  """
  @spec design_checks(ticket()) :: [TicketChecks.check()]
  def design_checks(ticket) do
    for {%{proof: "design", state: state} = check, _number} <- numbered(ticket),
        state != :waived,
        not test_proved?(check),
        do: check
  end

  @doc """
  The checks of a groomed ticket that only a QA pass proves and that are still open (`proof: qa`
  or `design`, of any kind). While there is one, the plan asks for QA, whatever a label or the
  diff says (`SymphonyElixir.QaPolicy`). None for a ticket that is not groomed.
  """
  @spec owed_by_qa(ticket()) :: [TicketChecks.check()]
  def owed_by_qa(ticket) do
    case id(ticket) do
      nil -> []
      id -> TicketChecks.open(id, proof: @qa_proofs)
    end
  end

  @doc """
  Whether a groomed ticket's plan holds a check QA proves (`proof: qa` or `design`), open or
  closed or waived. False for a ticket that is not groomed.
  """
  @spec qa_checks?(ticket()) :: boolean()
  def qa_checks?(ticket) do
    case id(ticket) do
      nil -> false
      id -> Enum.any?(TicketChecks.list(id), &(&1.proof in @qa_proofs))
    end
  end

  @doc """
  The checks of a groomed ticket its merge waits on: every open one of its current plan, whatever
  proves it. While there is one, the ticket does not enter
  `Merging`, its pull request is not merged and it does not reach `Done`
  (`SymphonyElixir.TransitionGuard`, `SymphonyElixir.PrDecision`). None for a ticket that is not groomed.
  """
  @spec owed_before_merge(ticket()) :: [TicketChecks.check()]
  def owed_before_merge(ticket) do
    case id(ticket) do
      nil -> []
      id -> TicketChecks.open(id)
    end
  end

  @doc """
  Whether the code on the ticket's pull request no longer stands for what is asked, so no approval
  of it carries it to the merge: `:held` when the Conductor held its merge (a
  `conductor.instructions` routed `hold`) since the newest implementation or rework run started,
  `:rewritten` when a plan version was written since then (but for one Symphony's QA state check
  wrote, which only corrects where a check is walked, and one a steer delivered to that run, which then
  worked from it: a `conductor.steer` of the run with a `delivered` and a `plan_version` at or after
  the version, or the plan's checks step of the run passed on such a version, `plan_version` on its
  `step.completed`, which has every check the version the run was told has: a pass proves what a version asks, never that
  what it dropped is gone), nil otherwise. A rewrite that leaves the code checks as they were (the checks
  QA alone proves, `owed_by_qa/1`, are not the code's, nor is one handed to QA in the same words)
  outdates nothing. A plan written before any
  coding run started is the one the code was written from; a hold counts with no coding run too.
  Read from the ticket's events, in their order (`seq`).
  """
  @spec outdated(ticket() | [Event.t()]) :: :held | :rewritten | nil
  def outdated(events) when is_list(events) do
    newest = newest_coding_start(events)
    since = if newest, do: newest.seq, else: -1
    covered = covered_version(events, newest)

    cond do
      Enum.any?(events, &(hold?(&1) and later?(&1, since))) -> :held
      since >= 0 and Enum.any?(events, &rewritten_since?(&1, since, covered)) and code_checks_changed?(events, since, covered) -> :rewritten
      true -> nil
    end
  end

  def outdated(ticket) do
    case id(ticket) do
      nil -> nil
      # A store that can't be read holds no event, so it outdates nothing.
      id -> id |> RunStore.list_ticket_events(types: @outdating_types) |> List.wrap() |> Enum.filter(&is_struct(&1, Event)) |> outdated()
    end
  end

  @doc """
  The version of the ticket's plan the coding run `run_id` was told: the newest written before it
  started, or the newest a steer delivered to it, whichever is later. Nil when it was told none.
  """
  @spec told_version(String.t(), String.t()) :: non_neg_integer() | nil
  def told_version(issue_id, run_id) do
    events = issue_id |> RunStore.list_ticket_events(types: @outdating_types) |> List.wrap() |> Enum.filter(&is_struct(&1, Event))
    started = Enum.find(events, &(coding_start?(&1) and &1.run_id == run_id and is_integer(&1.seq)))

    case started && told_plan(events, started.seq, delivered_version(events, run_id)) do
      nil -> nil
      plan -> field(plan.payload, :version)
    end
  end

  defp newest_coding_start(events) do
    events |> Enum.filter(&(coding_start?(&1) and is_integer(&1.seq))) |> Enum.max_by(& &1.seq, fn -> nil end)
  end

  defp coding_start?(%Event{type: "run.started", payload: payload}), do: field(payload, :run_kind) in @coding_kinds
  defp coding_start?(_event), do: false

  # A plan version Symphony's QA state check wrote only corrects where a check is walked
  # (`SymphonyElixir.QaState`): the code was not written from anything it changes.
  defp rewrite?(%Event{type: "plan.written", payload: payload}), do: field(payload, :signal) != "qa_state"
  defp rewrite?(_event), do: false

  # The newest plan version a steer delivered to the run `run_id`: the code was written from it.
  defp delivered_version(events, run_id) when is_binary(run_id) do
    for %Event{type: "conductor.steer", run_id: ^run_id, payload: payload} <- events,
        field(payload, :delivered) != nil and is_integer(field(payload, :plan_version)),
        reduce: -1 do
      newest -> max(newest, field(payload, :plan_version))
    end
  end

  defp delivered_version(_events, _run_id), do: -1

  # The newest plan version the code of the run `started` opens stands for: one a steer delivered to it, or one the
  # plan's checks step passed on.
  defp covered_version(_events, nil), do: -1

  defp covered_version(events, %Event{run_id: run_id, seq: since}) do
    delivered = delivered_version(events, run_id)
    told = told_plan(events, since, delivered)

    for %Event{type: "step.completed", run_id: ^run_id, payload: payload} when is_binary(run_id) <- events,
        field(payload, :outcome) == "passed",
        version = field(payload, :plan_version),
        is_integer(version) and keeps_checks?(events, told, version),
        reduce: delivered do
      newest -> max(newest, version)
    end
  end

  # Whether the plan version `version` still has every code check of the plan the run was told (`told`).
  defp keeps_checks?(_events, nil, _version), do: true

  defp keeps_checks?(events, told, version) do
    passed_on = Enum.find(events, &(&1.type == "plan.written" and field(&1.payload, :version) == version))
    kept = if passed_on, do: for(check <- List.wrap(field(passed_on.payload, :checks)), do: field(check, :id)), else: []
    Enum.all?(code_checks(told), &(&1.id in kept))
  end

  # The plan the run that started at `since` was told: the newest written by then, or delivered to it (`covered`).
  defp told_plan(events, since, covered) do
    events
    |> Enum.filter(&(&1.type == "plan.written" and is_integer(&1.seq) and (not later?(&1, since) or covered?(&1, covered))))
    |> Enum.max_by(& &1.seq, fn -> nil end)
  end

  defp rewritten_since?(event, since, covered), do: rewrite?(event) and later?(event, since) and not covered?(event, covered)

  defp covered?(%Event{payload: payload}, covered), do: is_integer(field(payload, :version)) and field(payload, :version) <= covered

  # Whether the code checks of the newest plan differ from those of the version the code was written
  # from: the newest version at or before the newest coding run's start, or the one it covers
  # (`covered_version/2`), whichever is later (by order, `seq`). A check QA alone proves (`qa`,
  # `design`) is no check the code step owes, so a rewrite of it leaves the code standing, and so
  # does one that hands a check the code owed to QA in the same words. With no version before the
  # run, the code was written from none, and any plan is a change.
  defp code_checks_changed?(events, since, covered) do
    plans = for %Event{type: "plan.written", seq: seq} = event <- events, is_integer(seq), do: event

    case {told_plan(plans, since, covered), Enum.max_by(plans, & &1.seq)} do
      {nil, _newest} -> true
      {base, newest} -> Enum.reject(code_checks(base), &handed_to_qa?(&1, newest)) != code_checks(newest)
    end
  end

  defp code_checks(%Event{payload: payload}) do
    for check <- List.wrap(field(payload, :checks)),
        field(check, :proof) not in @qa_proofs,
        do: Map.new(@code_check_fields, &{&1, field(check, &1)})
  end

  defp handed_to_qa?(%{id: id, statement: statement}, %Event{payload: payload}) do
    Enum.any?(List.wrap(field(payload, :checks)), &(field(&1, :proof) in @qa_proofs and field(&1, :id) == id and field(&1, :statement) == statement))
  end

  defp hold?(%Event{type: "conductor.instructions", payload: payload}), do: field(payload, :route) == "hold"
  defp hold?(_event), do: false

  defp later?(%Event{seq: seq}, since), do: is_integer(seq) and seq > since

  defp field(payload, key), do: Map.get(payload, key, Map.get(payload, Atom.to_string(key)))

  @doc """
  Why a ticket with the `unproved/1` checks `checks` is not handed off, naming each and what proves
  it. A check whose proof Symphony found not to hold (`unproved`, from
  `SymphonyElixir.CheckProof.unproved/4`, or `reopened`) says why. The tools it names read as
  `harness`'s agent calls them (`SymphonyElixir.ToolNames`): the harness of the run that reads it
  in its prompt, nil for a text kept on the ticket, which a person and a run of any harness read.
  """
  @spec unproved_message([TicketChecks.check()], ToolNames.harness()) :: String.t()
  def unproved_message(checks, harness) do
    how = for {type, text} <- @how_proved, Enum.any?(checks, &(CheckType.of(&1) == type)), do: ToolNames.fill_markers!(text, harness)

    """
    The plan has #{length(checks)} open check(s) that the coding work proves, so the ticket is not handed off yet:
    #{Enum.map_join(checks, "\n", &"- [#{&1.id}] #{one_line(&1.statement)} (#{CheckType.of(&1)})#{fault(&1)}")}
    #{Enum.join(["Prove each one the way its type says." | how], " ")}
    #{ToolNames.fill_markers!(@ask_waiver, harness)}\
    """
  end

  defp fault(%{unproved: %{text: text}}), do: ". Its proof does not hold: " <> text
  defp fault(%{reopened: %{text: text}}), do: ". Its proof did not hold: " <> text
  defp fault(%{found: text}), do: ". Not proved yet: " <> text
  defp fault(_check), do: ""

  # -- a groomed ticket's checks as steps --------------------------------------------------

  # The plan's checks, each with its place in the plan (from 1): a check's step number.
  defp numbered(ticket) do
    case id(ticket) do
      nil -> []
      id -> id |> TicketChecks.list() |> Enum.with_index(1)
    end
  end

  # The checks QA walks: a `qa` check, and a check of any kind the plan proves by QA or against a
  # design, which nothing else would ever prove. One with no action is walked from its statement.
  defp walked(numbered), do: for({%{state: state} = check, _number} = entry <- numbered, state != :waived, qa_walks?(check), do: step(entry))

  defp qa_walks?(%{kind: kind, proof: proof}), do: kind == "qa" or proof in @qa_proofs

  defp step({check, number}) do
    step = %{number: number, text: step_text(check), proof: %{by: :qa}, check_id: check.id}
    step = for key <- [:part, :platform], value = field(check, key), into: step, do: {key, value}

    case setting(Map.get(check, :setting)) do
      nil -> step
      setting -> Map.put(step, :setting, setting)
    end
  end

  # A check's setting with atom keys, as the plan validated it; a stored record may have kept strings.
  # Its page is where the walk starts, as data; a plan's free text from before it is read into it,
  # and text that names nowhere Symphony can open stays as written, so the walk's brief still tells
  # the session where to go.
  defp setting(%{} = setting) do
    window = field(setting, :window)

    %{
      source: field(setting, :source),
      fixture: field(setting, :fixture),
      place: start_place(field(setting, :place)),
      page: start_page(field(setting, :page)),
      window: if(is_map(window), do: window(window)),
      appearance: field(setting, :appearance)
    }
    |> Enum.reject(fn {_key, value} -> is_nil(value) end)
    |> Map.new()
  end

  defp setting(_none), do: nil

  defp window(window) do
    size = %{width: field(window, :width), height: field(window, :height)}
    if name = field(window, :name), do: Map.put(size, :name, name), else: size
  end

  defp start_place(%{} = place) do
    params = Map.new(field(place, :params) || %{}, fn {name, value} -> {to_string(name), value} end)
    %{name: field(place, :name), params: params}
  end

  defp start_place(_none), do: nil

  defp start_page(page) do
    case QaPages.start(page) do
      nil when is_binary(page) -> page
      start -> start
    end
  end

  defp step_text(check) do
    parts = for {label, key} <- [{"State", :needs}, {"Action", :action}, {"Expect", :expect}, {"Size", :size}], value = Map.get(check, key), do: "#{label}: #{one_line(value)}"
    Enum.join(["[#{check.id}] #{one_line(check.statement)}" | parts], "\n")
  end

  # The tests recorded for the checks, laid over `steps` as a walkthrough's recorded proofs are.
  defp proved(steps, numbered) do
    tests =
      for {%{proved_by: %{by: "test", test: test}}, number} <- numbered, is_binary(test), do: %{step: number, test: test}

    Walkthrough.with_recorded_proofs(steps, tests)
  end

  defp walkthrough_steps(ticket) do
    case Walkthrough.section(description(ticket)) do
      nil -> []
      text -> text |> Walkthrough.steps() |> recorded(ticket)
    end
  end

  defp recorded(steps, ticket), do: Walkthrough.with_recorded_proofs(steps, Walkthrough.recorded_proofs(id(ticket)))

  # -- the prompt's text -----------------------------------------------------------------

  defp asks(id) do
    asks = TicketPlan.ask(id)
    standing = TicketPlan.labelled_ask(id)

    case for(%{text: text} <- standing, is_binary(text), do: String.trim(text)) do
      [] -> "No ask was recorded."
      texts -> Enum.join(texts, "\n\n") <> replaced_line(length(asks) - length(standing))
    end
  end

  defp replaced_line(0), do: ""
  defp replaced_line(1), do: "\n\n[The parent ticket's ask replaced 1 earlier version of its own. The tool that reads the ticket's plan gives it.]"
  defp replaced_line(count), do: "\n\n[The parent ticket's ask replaced #{count} earlier versions of its own. The tool that reads the ticket's plan gives them.]"

  defp plan_words(plan), do: plan |> Map.get(:text) |> to_string() |> String.trim()

  defp check_lines([]), do: "The plan has no check."
  defp check_lines(checks), do: Enum.map_join(checks, "\n", &check_line/1)

  defp check_line(check) do
    parts = for {label, key} <- [{"State", :needs}, {"Action", :action}, {"Expect", :expect}], value = Map.get(check, key), do: "  #{label}: #{one_line(value)}"
    Enum.join(["- [#{check.id}] #{check.kind}, #{CheckType.of(check)}, #{standing(check)}: #{one_line(check.statement)}#{searched(check)}" | parts], "\n")
  end

  defp searched(%{search: search} = check), do: " (Symphony searches #{Map.get(check, :path) || "the repository"} for `#{search}`)"
  defp searched(_check), do: ""

  defp standing(%{state: :proved, proved_by: %{by: by, test: test}}) when is_binary(test), do: "proved by #{by} (#{one_line(test)})"
  defp standing(%{state: :proved, proved_by: %{by: by}}), do: "proved by #{by}"
  defp standing(%{state: :waived}), do: "waived"
  defp standing(_check), do: "open"

  defp one_line(text), do: text |> to_string() |> String.replace(~r/\s+/u, " ") |> String.trim()

  defp plan(ticket) do
    case id(ticket) do
      nil -> nil
      id -> TicketPlan.current(id)
    end
  end

  defp id(id) when is_binary(id), do: id
  defp id(%{id: id}) when is_binary(id), do: id
  defp id(_ticket), do: nil

  defp description(%{description: description}) when is_binary(description), do: description
  defp description(_ticket), do: nil
end
