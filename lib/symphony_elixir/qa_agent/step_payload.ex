defmodule SymphonyElixir.QaAgent.StepPayload do
  @moduledoc """
  What a stepped QA pass puts on a step's own `step.completed` event instead of a `note`
  (`SymphonyElixir.QaAgent.Steps`): the answer of the step, structured, so the Director reads
  fields and never a wall of text. Every text is bounded and cut, never refused
  (`SymphonyElixir.TicketEvents.Types`):

    * `result/1`: `%{status, expected, actual}` of a check step (walk, design check,
      recheck), and its `measures` when it gave any: the one shape a QA step's answer has
      (`SymphonyElixir.TicketEvents.Types.step_answer_spec/0`), each measured value
      `%{name, value, unit}` with an optional `expected` number (at most 20; one that is not in that
      shape is left out);
    * `results/1`: one `%{step, status, expected, actual}` per walkthrough step of a walk or recheck
      step that judged several in one session;
    * `plan/2`: `%{checks, skips, summary}` of the plan step: a check per walkthrough brief and per
      screen of the app the plan names for the design check, and the steps the plan leaves unrun;
    * `recheck/1`: the briefs the review asks to walk again, each `%{title, do, expect}` and an
      optional `design`; whole trailing briefs are dropped before the list passes its size, then
      the strings are trimmed;
    * `verdict_summary/1`: the review's own summary in plain words;
    * `reason/1`: why a step whose answer Symphony could not take ended `failed`, or what befell the app
      it ran on, in `reason`, and whole in `reason_detail` when that is longer than `reason` takes;
    * `failed_command/1`: the same of a machine step's error, when it has several lines: what failed, as its first
      line says, with the end of what follows it, which is a failing command's own output.
  """

  alias SymphonyElixir.PhaseSteps.StepAnswer
  alias SymphonyElixir.Runner.SecretRedaction

  @result_text 1_500
  @why 300
  @reason_detail 4_000
  @reason 300
  # Of a failed command's reason: the most its output takes from what says what failed, and of its detail, the
  # most that line takes.
  @printed 140
  @failed_line 1_000
  @title 120
  @check_expect 400
  @instruction 400
  @design 600
  @summary 600
  @recheck_bytes 6_000
  @max_instructions 12
  @max_checks 40
  @max_results 20
  @max_measures 20
  @measure_name 200
  @measure_unit 40
  @missing "not given"

  @doc "`%{status, expected, actual}` of a check step's `answer`, with the `why` of one that is not a pass, or nil when it names no status."
  @spec result(map()) :: map() | nil
  def result(%{"status" => status} = answer) when is_binary(status) do
    result = %{status: status, expected: text(answer["expected"], @result_text), actual: text(answer["actual"], @result_text)}
    result = if said?(answer["why"]), do: Map.put(result, :why, text(answer["why"], @why)), else: result

    case measures(answer["measures"]) do
      [] -> result
      measures -> Map.put(result, :measures, measures)
    end
  end

  def result(_answer), do: nil

  defp said?(text), do: is_binary(text) and String.trim(text) != ""

  @doc """
  One `%{step, status, expected, actual}` per walkthrough step a grouped walk judged (its checked
  `results`, each with its `step` number and a status Symphony takes), at most #{20}.
  """
  @spec results([map()]) :: [map()]
  def results(results) do
    for %{"step" => step} = answer <- Enum.take(results, @max_results), do: Map.put(result(answer), :step, step)
  end

  @doc "The plan `answer` as `%{checks, skips, summary}`; `skips` are the `%{title, why}` Symphony leaves unrun because of it."
  @spec plan(map(), [%{title: String.t(), why: String.t()}]) :: map()
  def plan(answer, skips) do
    walk =
      for brief <- list(answer["walk"]), is_map(brief) do
        %{title: check_title(brief), expect: text(brief["expect"], @check_expect)}
      end

    screens =
      for screen <- list(answer["screens"]) do
        {name, detail} = if is_map(screen), do: {screen["screen"], screen["why"] || screen["where"]}, else: {screen, nil}
        %{title: cut("Design: #{display(name)}", @title), expect: text(display_list(detail), @check_expect)}
      end

    %{
      checks: Enum.take(walk ++ screens, @max_checks),
      skips: for(skip <- skips, do: %{title: text(skip.title, @title), why: text(skip.why, @check_expect)}),
      summary: summary_text(answer)
    }
  end

  @doc "The recheck `briefs` as a list of `%{title, do, expect}` (and `design`), within a size the event keeps."
  @spec recheck([term()]) :: [map()]
  def recheck(briefs) do
    briefs
    |> Enum.filter(&is_map/1)
    |> Enum.map(&recheck_brief/1)
    |> fit()
  end

  @doc "The review's plain-words summary, cut, or nil when it gave none."
  @spec verdict_summary(term()) :: String.t() | nil
  def verdict_summary(summary) when is_binary(summary) do
    case String.trim(summary) do
      "" -> nil
      trimmed -> cut(trimmed, @summary)
    end
  end

  def verdict_summary(_summary), do: nil

  @doc "`%{reason}`, cut to what the event takes, with the whole text in `reason_detail` when it was cut: a host's long paths would push the cause out."
  @spec reason(String.t()) :: %{required(:reason) => String.t(), optional(:reason_detail) => String.t()}
  def reason(why) do
    whole = String.trim(why)
    reason = StepAnswer.reason(whole)

    if whole in ["", reason],
      do: %{reason: reason},
      else: %{reason: reason, reason_detail: cut(whole, @reason_detail)}
  end

  @doc """
  `%{reason, reason_detail}` of a failed machine step's `output` of several lines, `%{}` for one line, which is the
  step's reason as it is. The first line says what failed, and a command's own words end what follows: `reason` has
  both, each cut to its share when they do not fit, and `reason_detail` the first line and the end of the rest.
  """
  @spec failed_command(String.t()) :: %{optional(:reason) => String.t(), optional(:reason_detail) => String.t()}
  def failed_command(output) do
    case output |> String.split("\n") |> Enum.map(&String.trim/1) |> Enum.reject(&(&1 == "")) do
      [failed, _next | _others] = lines ->
        printed = lines |> tl() |> Enum.join(" ")
        said = "#{cut_middle(failed, @reason - min(String.length(printed), @printed) - 1)} "

        %{
          reason: said <> cut_start(printed, @reason - String.length(said)),
          reason_detail: cut_middle(failed, @failed_line) <> "\n" <> cut_start(lines |> tl() |> Enum.join("\n"), @reason_detail - @failed_line - 1)
        }

      _one_line ->
        %{}
    end
  end

  # The start of a line says what failed and its end how (a command's exit status): the middle gives way.
  defp cut_middle(text, most) do
    if String.length(text) <= most do
      text
    else
      half = div(most - 3, 2)
      SecretRedaction.first_characters(text, half) <> "..." <> SecretRedaction.last_characters(text, half)
    end
  end

  defp cut_start(text, most), do: if(String.length(text) <= most, do: text, else: "..." <> SecretRedaction.last_characters(text, most - 3))

  # The measured values a step gave in their one shape, bounded: one in another shape is left out.
  defp measures(values) when is_list(values) do
    values |> Enum.flat_map(&measure/1) |> Enum.take(@max_measures)
  end

  defp measures(_values), do: []

  defp measure(%{"name" => name, "value" => value, "unit" => unit} = given) when is_binary(name) and is_number(value) and is_binary(unit) do
    with name when name != "" <- String.trim(name),
         unit when unit != "" <- String.trim(unit) do
      measure = %{name: cut(name, @measure_name), value: value, unit: cut(unit, @measure_unit)}
      if is_number(given["expected"]), do: [Map.put(measure, :expected, given["expected"])], else: [measure]
    else
      _blank -> []
    end
  end

  defp measure(_value), do: []

  defp recheck_brief(brief) do
    base = %{title: check_title(brief), do: instructions(brief["do"]), expect: text(brief["expect"], @result_text)}

    case brief["design"] do
      design when is_binary(design) -> put_design(base, design)
      _none -> base
    end
  end

  defp put_design(base, design) do
    case String.trim(design) do
      "" -> base
      trimmed -> Map.put(base, :design, cut(trimmed, @design))
    end
  end

  # Whole trailing briefs go first, then what is left is trimmed until it fits.
  defp fit(items) do
    cond do
      size(items) <= @recheck_bytes -> items
      length(items) > 1 -> items |> Enum.drop(-1) |> fit()
      true -> Enum.map(items, &trim/1)
    end
  end

  defp trim(item) do
    trimmed = %{item | do: item.do |> Enum.take(3) |> Enum.map(&cut(&1, 100)), expect: cut(item.expect, 600)}
    if Map.has_key?(trimmed, :design), do: Map.update!(trimmed, :design, &cut(&1, 200)), else: trimmed
  end

  defp size(items), do: items |> Jason.encode!() |> byte_size()

  defp instructions(value) when is_list(value), do: value |> Enum.flat_map(&instructions/1) |> Enum.take(@max_instructions)

  defp instructions(value) when is_binary(value) do
    lines =
      for line <- String.split(value, "\n"),
          line = line |> String.trim() |> String.replace(~r/\A(?:[-*]|\d+[.)])\s+/, ""),
          line != "",
          do: cut(line, @instruction)

    Enum.take(lines, @max_instructions)
  end

  defp instructions(_other), do: []

  defp check_title(brief) do
    number = display(brief["step"])
    where = display(brief["where"])

    title =
      cond do
        number != "" and where != "" -> "Step #{number}: #{where}"
        number != "" -> "Step #{number}"
        where != "" -> where
        true -> "Check"
      end

    cut(title, @title)
  end

  defp summary_text(answer) do
    walk = for brief <- list(answer["walk"]), is_map(brief), do: "- Step #{brief["step"]}: #{brief["where"]}; #{brief["do"]}; expect #{brief["expect"]}"
    screens = for screen <- list(answer["screens"]), do: "- #{if is_map(screen), do: screen["screen"], else: screen}"

    [
      "QA plan. Needs the app: #{if answer["needs_app"], do: "yes", else: "no"}.",
      if(walk == [], do: "Walk: nothing.", else: Enum.join(["Walk:" | walk], "\n")),
      if(screens == [], do: "Screens: none.", else: Enum.join(["Screens:" | screens], "\n"))
    ]
    |> Enum.join("\n")
    |> cut(@summary)
  end

  defp list(value), do: List.wrap(value)

  defp display(nil), do: ""
  defp display(value) when is_binary(value), do: String.trim(value)
  defp display(value) when is_number(value) or is_atom(value), do: to_string(value)
  defp display(value), do: Jason.encode!(value)

  defp display_list(values) when is_list(values), do: Enum.map_join(values, ", ", &display/1)
  defp display_list(value), do: value

  # A text the event takes: trimmed, cut to `max`, and never blank.
  defp text(value, max) do
    case display(value) do
      "" -> @missing
      text -> cut(text, max)
    end
  end

  defp cut(text, max), do: if(String.length(text) > max, do: SecretRedaction.first_characters(text, max - 1) <> "…", else: text)
end
