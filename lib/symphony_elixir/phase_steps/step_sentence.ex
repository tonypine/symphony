defmodule SymphonyElixir.PhaseSteps.StepSentence do
  @moduledoc """
  Why a machine step of the tests or the checks failed, in one sentence a person reads at a glance,
  from what the runners read (`SymphonyElixir.TestRunner` and `SymphonyElixir.StaticChecks`
  outcomes), never from the last line a command printed:

    * failing tests: "1 test failed: test/a_test.exs:416", "3 tests failed: test/a_test.exs:4 and 2
      more"; a failure whose command still passed (the runner ran it again, alone, and it passed)
      adds ", passed when run alone"; one whose place other tests share (made in a loop) is named by its title;
    * a coverage gap of what changed: "MainWorkflows is below 100% coverage (99.58%)";
    * a runner that failed with no failing test: its name and what it says;
    * static checks, by box: "3 files not formatted", "2 credo issues in lib/x.ex", "4 type
      warnings", "1 generated file out of date"; a check that did not run says so.

  A test tier that passed and ran no test, or not all it was given, says so ("Passed, no tests to
  run", `tests_passed/1`), and one names the tests that passed only when their runner ran them again. Nil when the outcome says no failure. The step's raw output stays its artifact, and its report
  rides on the step as `reason_detail`, which the app shows when the step unfolds.
  """

  alias SymphonyElixir.PhaseSteps.StepAnswer

  @coverage_line ~r/cover\.changed: (\S+) ([\d.]+)%, uncovered/

  @doc "The sentence for a test tier's `outcome` (`t:SymphonyElixir.TestRunner.outcome/0`)."
  @spec tests(map()) :: String.t() | nil
  def tests(%{failures: [_ | _] = failures}) do
    places = failures |> Enum.map(&place/1) |> Enum.uniq()
    alone = if Enum.all?(failures, &Map.get(&1, :unsteady, false)), do: ", passed when run alone", else: ""
    sentence("#{counted(length(failures), "test")} failed: #{hd(places)}#{more(places)}#{alone}")
  end

  def tests(%{errors: errors}) do
    case Enum.find(errors, &(&1.ended == :failed)) || List.first(errors) do
      nil -> nil
      error -> coverage(error) || StepAnswer.reason("#{error.runner}: #{error.reason}")
    end
  end

  defp place(%{place_shared: true, test: test}), do: test
  defp place(failure), do: failure.location || failure.test

  @doc "What a passed test tier's `outcome` did not run, and its flaky tests, in a sentence; nil when it ran what it was given and none was."
  @spec tests_passed(map()) :: String.t() | nil
  def tests_passed(outcome) do
    case Enum.reject([ran_none(outcome), not_built_here(outcome), maybe_not_built(outcome), flaky(outcome)], &is_nil/1) do
      [] -> nil
      said -> said |> Enum.join(". ") |> StepAnswer.reason()
    end
  end

  defp ran_none(%{counts: nil, notes: notes}), do: if(:no_results in notes, do: "No test results read", else: "Passed, no tests to run")
  defp ran_none(%{counts: %{passed: 0}}), do: "Passed, every test was skipped"
  defp ran_none(_outcome), do: nil

  defp not_built_here(%{not_built_here: []}), do: nil
  defp not_built_here(%{not_built_here: files}), do: "Not run on this host: #{Enum.join(files, ", ")}"

  defp maybe_not_built(%{maybe_not_built: []}), do: nil
  defp maybe_not_built(%{maybe_not_built: files}), do: "Not counted as run, behind a build condition: #{Enum.join(files, ", ")}"

  defp flaky(%{flaky: [_ | _] = flaky}) do
    tests = flaky |> Enum.map(& &1.test) |> Enum.uniq()
    "#{counted(length(tests), "flaky test")} failed, then passed when the runner ran it again: #{hd(tests)}#{more(tests)}"
  end

  defp flaky(_none), do: nil

  # A coverage gap names its modules as `mix cover.changed` prints them.
  defp coverage(error) do
    case for(line <- error.lines, [_line, module, percent] <- [Regex.run(@coverage_line, line)], do: {module, percent}) do
      [] -> nil
      [{module, percent}] -> sentence("#{short(module)} is below 100% coverage (#{percent}%)")
      [{module, _percent} | rest] -> sentence("#{short(module)} and #{counted(length(rest), "more module")} are below 100% coverage")
    end
  end

  defp short(module), do: module |> String.split(".") |> List.last()

  @doc "The sentence for a checks step's `outcomes` (`t:SymphonyElixir.StaticChecks.outcome/0`), box by box."
  @spec checks([map()]) :: String.t() | nil
  def checks(outcomes) do
    case Enum.flat_map(outcomes, &box_sentence/1) do
      [] -> outcomes |> Enum.flat_map(& &1.unrun) |> unrun()
      said -> said |> Enum.join("; ") |> sentence()
    end
  end

  defp unrun([]), do: nil
  defp unrun([%{check: check, reason: reason} | _rest]), do: StepAnswer.reason("#{check} did not run: #{reason}")

  # A command that failed and printed nothing is told in its own words, not counted as what its box finds.
  defp box_sentence(%{findings: findings} = outcome) do
    {silent, found} = Enum.split_with(findings, &Map.get(&1, :silent, false))
    found_sentence(%{outcome | findings: found}) ++ Enum.map(silent, & &1.message)
  end

  defp found_sentence(%{findings: []}), do: []
  defp found_sentence(%{box: :format, findings: findings}), do: ["#{counted(files(findings), "file")} not formatted"]
  defp found_sentence(%{box: :generated, findings: findings}), do: ["#{counted(files(findings), "generated file")} out of date"]
  defp found_sentence(%{box: :types, findings: findings}), do: ["#{counted(length(findings), "type warning")}#{in_file(findings)}"]

  defp found_sentence(%{findings: findings}) do
    for {check, found} <- Enum.group_by(findings, &(Map.get(&1, :check) || "lint")), do: "#{counted(length(found), "#{check} issue")}#{in_file(found)}"
  end

  defp files(findings), do: findings |> Enum.map(&(&1.file || &1.message)) |> Enum.uniq() |> length()

  defp in_file(findings) do
    case findings |> Enum.map(& &1.file) |> Enum.uniq() do
      [file] when is_binary(file) -> " in #{file}"
      _many -> ""
    end
  end

  defp more([_one]), do: ""
  defp more([_first | rest]), do: " and #{length(rest)} more"

  defp counted(1, noun), do: "1 #{noun}"
  defp counted(count, noun), do: "#{count} #{noun}s"

  defp sentence(<<first::utf8, rest::binary>>), do: StepAnswer.reason(String.upcase(<<first::utf8>>) <> rest)
end
