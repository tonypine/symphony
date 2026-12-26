defmodule SymphonyElixir.QaAgent.EarlierPasses do
  @moduledoc """
  What a ticket's earlier QA passes decided, for a pass that is not its first: each pass is planned,
  walked and judged by fresh agent sessions, which without it draw the line between a remark and a
  failure anew each time.

  `fact/3` reads it from the ticket's events, once, where the pass's job is built
  (`SymphonyElixir.QaVerification`), and the job carries it (`earlier_passes`) to every prompt of the
  pass, on a host too. It holds:

    * the last verdict that judged something: its outcome, the head it judged, the files changed since
      that head, and every step it named with its status and details, as the review wrote them;
    * the older verdicts' steps that passed or failed, where their details are not said already: a
      difference ruled a remark two passes ago is not in the last verdict when that one failed the step
      for something else. Each comes with the files changed since its own head;
    * the findings the passes recorded, and how each was answered (`SymphonyElixir.TicketEvents.findings/1`).

  The steps a recorded test proves are left out: no pass judges them. A ticket whose change reaches
  several clients has one verdict for all its passes, each step named after its pass: a pass is given
  its own steps (`qa_pass.judged` says which passes there were).

  `approved/4` is the same record as data: what this pass need not judge again when nothing changed it. The plan
  leaves such a step standing (`SymphonyElixir.QaAgent.Steps`), and the design check is given no picture that is
  the one it judged then (`SymphonyElixir.Runner.QaStepDriver`).

  `section/2` is the fact as one of the pass's sessions reads it, with how to use it. Both are nothing
  on a ticket's first pass.
  """

  alias SymphonyElixir.PromptSafety
  alias SymphonyElixir.QaAgent.{Selection, Steps}
  alias SymphonyElixir.TicketEvents
  alias SymphonyElixir.TicketEvents.{Event, VerdictFacts}
  alias SymphonyElixir.TicketJourney
  alias SymphonyElixir.Workspace

  @judged ~w(pass fail)
  # The steps' details: the most one takes, and the most all of them take.
  @details_chars 1_500
  @all_details_chars 16_000
  @finding_chars 500
  @max_findings 12
  @max_files 40
  @fact_chars 40_000

  @typedoc "Who reads the fact: a step of a stepped pass, or the one session of any other (`:pass`)."
  @type reader :: :plan | :walk | :design_check | :review | :pass

  @typedoc """
  What earlier passes approved: `walk`, the head of the last verdict and the numbers of the walked steps it passed,
  and `design`, the last head whose design check judged all it was given, with how it ended. Each is nil without one.
  """
  @type approved :: %{
          walk: %{head: String.t(), numbers: [integer()]} | nil,
          design: %{head: String.t(), status: String.t()} | nil
        }

  @doc """
  What the earlier QA passes in `events` approved, for the pass of `job` named `pass_name`. A step whose check is
  among `open_checks` (the ids of the plan's checks still open) is not approved: its check was rewritten, or a
  finding reopened it. Neither is any step when git cannot compare the head it passed on with this one.
  """
  @spec approved([Event.t()], map(), String.t(), [String.t()]) :: approved()
  def approved(events, job, pass_name, open_checks) do
    recorded = events |> Enum.filter(&qa_verdict?/1) |> Enum.reverse()
    last = recorded |> Enum.map(&verdict(&1, events, job, pass_name)) |> Enum.find(&judged_something?/1)
    design = Enum.find_value(recorded, &judged_design(&1, events, pass_name))
    %{walk: approved_walk(last, job, open_checks), design: design}
  end

  defp approved_walk(%{head: head, steps: steps}, %{sha: sha} = job, open_checks) when is_binary(head) do
    numbers =
      for %{number: number} = target <- job |> Map.get(:journey, %{}) |> Map.get(:steps, []),
          Map.get(target, :check_id) not in open_checks,
          [_ | _] = named <- [Enum.filter(steps, &TicketJourney.names_step?(&1.name, target))],
          Enum.all?(named, &(&1.status == "pass")),
          do: number

    comparable? = head == sha or match?({:ok, _files}, changed_files(head, job))
    if numbers != [] and comparable?, do: %{head: head, numbers: numbers}
  end

  defp approved_walk(_none, _job, _open_checks), do: nil

  # A design check that passed or failed judged every picture and screen it was given; any other left one out.
  defp judged_design(%Event{payload: payload} = verdict, events, pass_name) do
    head = Map.get(payload, :head)
    run_id = pass_run_id(events, head, pass_name) || verdict.run_id

    judged =
      for %Event{type: "step.completed", run_id: ^run_id, payload: %{step_id: id, result: %{status: status}}} <- events,
          id in Steps.design_check_ids(),
          do: status

    status = List.last(judged)
    if is_binary(head) and status in @judged, do: %{head: head, status: status}
  end

  defp pass_run_id(events, head, pass_name) do
    Enum.find_value(events, fn
      %Event{type: "qa_pass.judged", payload: %{head: ^head} = payload} -> if judged_pass_name(payload) == pass_name, do: Map.get(payload, :run_id)
      _other -> nil
    end)
  end

  @doc """
  What the earlier QA passes in `events` (the ticket's, oldest first) decided, for the pass of `job`
  named `pass_name` (`SymphonyElixir.QaAgent.Selection.pass_name/1`); nil when none judged anything.
  """
  @spec fact([Event.t()], map(), String.t()) :: String.t() | nil
  def fact(events, job, pass_name) do
    case events |> Enum.filter(&qa_verdict?/1) |> Enum.reverse() |> Enum.map(&verdict(&1, events, job, pass_name)) |> Enum.filter(&judged_something?/1) do
      [] ->
        nil

      [last | older] ->
        last = %{last | steps: cut_details(last.steps)}
        {older, left_out} = not_said(older, last)

        [
          "The last verdict: " <> verdict_text(last, job),
          Enum.map(older, &("An earlier verdict: " <> verdict_text(&1, job))),
          if(left_out > 0, do: "Older rulings left out for want of room: #{left_out}."),
          findings_text(events)
        ]
        |> List.flatten()
        |> Enum.reject(&is_nil/1)
        |> Enum.join("\n\n")
    end
  end

  defp qa_verdict?(%Event{type: "verdict.recorded", payload: payload}), do: Map.get(payload, :kind) == "qa" and not Map.has_key?(payload, :signal)
  defp qa_verdict?(_event), do: false

  defp verdict(%Event{payload: payload}, events, job, pass_name) do
    head = Map.get(payload, :head)
    steps = payload |> VerdictFacts.qa_steps() |> of_pass(judged_passes(events, head), pass_name)
    %{outcome: Map.get(payload, :outcome), head: head, steps: Enum.reject(steps, &test_proves?(&1, job))}
  end

  defp judged_something?(%{outcome: outcome, steps: steps}), do: outcome == "fail" or Enum.any?(steps, &(&1.status in @judged))

  defp test_proves?(%{name: name}, job), do: job |> Map.get(:proofs, []) |> Enum.any?(&TicketJourney.names_step?(name, &1))

  # The names of the passes the verdict on `head` combined, which open its steps' names.
  defp judged_passes(events, head) do
    for %Event{type: "qa_pass.judged", payload: %{head: ^head} = payload} <- events, uniq: true, do: judged_pass_name(payload)
  end

  defp judged_pass_name(payload), do: Selection.pass_name(if(payload.part != "other", do: %{part: payload.part, platform: Map.get(payload, :platform)}))

  # A pass the verdict did not combine (the ticket's only one, or a client the change reaches since) takes
  # every step as it is named.
  defp of_pass(steps, judged_passes, pass_name) do
    if pass_name in judged_passes do
      own = pass_name <> ": "
      steps |> Enum.filter(&String.starts_with?(&1.name, own)) |> Enum.map(&%{&1 | name: String.replace_prefix(&1.name, own, "")})
    else
      steps
    end
  end

  defp cut_details([]), do: []

  defp cut_details(steps) do
    most = min(@details_chars, div(@all_details_chars, length(steps)))
    Enum.map(steps, &Map.put(&1, :details, cut(Map.get(&1, :details), most)))
  end

  # The older verdicts (newest first) with only the steps that say what no newer one said, while there is
  # room, and how many had none.
  defp not_said(older, last) do
    said = MapSet.new(last.steps, & &1.details)
    room = @all_details_chars - (last.steps |> Enum.map(&String.length(&1.details)) |> Enum.sum())

    {older, {_said, _room, left_out}} =
      Enum.map_reduce(older, {said, room, 0}, fn verdict, taken ->
        {steps, taken} = verdict.steps |> cut_details() |> Enum.flat_map_reduce(taken, &take_step/2)
        {%{verdict | steps: steps}, taken}
      end)

    {Enum.reject(older, &(&1.steps == [])), left_out}
  end

  defp take_step(%{status: status, details: details} = step, {said, room, left_out} = taken) do
    cond do
      status not in @judged or details == "" or MapSet.member?(said, details) -> {[], taken}
      String.length(details) > room -> {[], {said, room, left_out + 1}}
      true -> {[step], {MapSet.put(said, details), room - String.length(details), left_out}}
    end
  end

  defp verdict_text(%{outcome: outcome, head: head, steps: steps}, job) do
    lines = Enum.map(steps, fn step -> "- #{one_line(step.name)}: #{step.status}" <> if(step.details == "", do: "", else: ": #{step.details}") end)
    Enum.join(["#{outcome}, on head #{short(head)}. #{changed_since(head, job)}" | lines], "\n")
  end

  # Read in Symphony's clone, which fetched each head it sent to QA; the clone a host makes may lack one.
  defp changed_since(head, %{sha: head}), do: "This pass is on the same head: nothing changed since."

  defp changed_since(head, job) do
    case changed_files(head, job) do
      {:ok, files} -> files_text(files)
      {:error, output, status} -> "The files changed since are not known: git could not compare that head with this one (exit #{status}: #{cut(output, 200)})."
    end
  end

  defp changed_files(head, %{sha: sha, workspace_path: clone}) do
    case Workspace.safe_git(["-C", clone, "diff", "--name-only", "--no-renames", to_string(head), sha, "--"], stderr_to_stdout: true) do
      {output, 0} -> {:ok, String.split(output, "\n", trim: true)}
      {output, status} -> {:error, output, status}
    end
  end

  defp files_text([]), do: "No file changed since."

  defp files_text(files) do
    {shown, rest} = Enum.split(files, @max_files)
    more = if rest == [], do: "", else: ", and #{length(rest)} more"
    "Files changed since, by a rework or a merge of the base branch (#{length(files)}): #{Enum.join(shown, ", ")}#{more}."
  end

  defp findings_text(events) do
    found = events |> TicketEvents.findings() |> Enum.filter(&match?(%{kind: :agent, run_kind: "qa"}, &1.finding.actor))

    if found != [] do
      shown = Enum.take(found, -@max_findings)
      older = length(found) - length(shown)
      lead = "The findings the passes recorded, and how each was answered#{if older > 0, do: " (#{older} older ones left out)"}:"
      Enum.join([lead | Enum.map(shown, &finding_line/1)], "\n")
    end
  end

  defp finding_line(%{finding: finding, reopened_by: reopened_by} = entry),
    do: "- #{cut((reopened_by || finding).payload.description, @finding_chars)}\n  #{standing(entry)}"

  defp standing(%{state: :open}), do: "Open: no run answered it."
  defp standing(%{state: :reopened, superseded: answer}), do: "Open: found again after it was #{answered(answer)}"
  defp standing(%{state: :resolved, resolution: answer}), do: "It was #{answered(answer)}"
  defp standing(%{state: :confirmed, resolution: answer}), do: "Confirmed fixed by a later pass. It was #{answered(answer)}"

  defp answered(%Event{payload: payload, head_sha: head}), do: "answered on head #{short(Map.get(payload, :head) || head)}: #{cut(payload.how, @finding_chars)}"

  defp short(head) when is_binary(head), do: String.slice(head, 0, 12)
  defp short(nil), do: "not recorded"

  # On one line; a long one keeps its start and its end, where a review writes its remarks.
  defp cut(text, most) do
    text = one_line(text)

    case String.length(text) - most do
      over when over > 0 -> "#{String.slice(text, 0, div(most, 2))} … #{over} characters left out … #{String.slice(text, -div(most, 2), div(most, 2))}"
      _short -> text
    end
  end

  defp one_line(text), do: text |> to_string() |> String.split() |> Enum.join(" ")

  @lead "This ticket had QA passes before this one."
  @decided "What they decided, from Symphony's record:"

  @plan """
  Give the brief of each step they ruled on or a rework changed an `earlier`, in a few sentences: what they
  ruled on that step, with the values they measured, above all each difference they saw and ruled not a
  failure; and each finding on it, with how the rework says it answered it. It is all the walk session knows
  of the earlier passes. Leave it out of any other brief.\
  """

  @judge """
  - Recheck first each finding a rework answered.
  - A difference an earlier verdict saw and ruled not a failure is a remark in `details` when it measures the
    same, never the reason a step fails.
  - What an earlier pass approved and nothing changed since is not judged again. Judge what failed, what no pass
    judged, and what the files changed since touch.\
  """

  @rule """
  - An earlier ruling stands unless this pass measured something different, or the files changed since touch it.
    When you reverse one, say in the step's `details` which of the two it was.
  - Repeat in the step's `details` each earlier ruling that still stands, with its values, so that the next pass
    has it.
  - A difference this pass saw in something an earlier pass approved and nothing changed since is a remark in
    `details`, never a finding, unless it keeps a person from doing what the ticket asks: then raise it, and say
    in the step's `details` that it is new.\
  """

  @recheck "- A recheck's brief carries an `earlier` as your plan's briefs did."

  @doc """
  The fact (`fact/3`) as `reader` is given it, with how to use it; "" without one. A walk reads its
  step's share in the brief (`earlier`), so it is given the rules alone.
  """
  @spec section(String.t() | nil, reader()) :: String.t()
  def section(nil, _reader), do: ""
  def section(_fact, :walk), do: "#{@lead} Your brief's `earlier`, when it has one, says what they ruled on the step and what a rework changed since:\n#{@judge}"
  def section(fact, :plan), do: "#{@lead} #{@plan}\n\n#{decided(fact)}"
  def section(fact, :design_check), do: "#{@lead} Judge with what they decided:\n#{@judge}\n\n#{decided(fact)}"
  def section(fact, :review), do: "#{@lead} Judge with what they decided:\n#{@rule}\n#{@recheck}\n\n#{decided(fact)}"
  def section(fact, :pass), do: "#{@lead} Judge with what they decided:\n#{@judge}\n#{@rule}\n\n#{decided(fact)}"

  defp decided(fact), do: "#{@decided}\n#{PromptSafety.linear_block(fact, "earlier_qa_passes", @fact_chars)}"
end
