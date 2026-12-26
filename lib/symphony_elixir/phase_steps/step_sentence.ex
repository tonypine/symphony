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
    * static checks, by box, with the first files named: "1 file not formatted: a.ts", "2 credo issues in
      lib/x.ex", "4 type warnings in a.ts, b.ts, c.ts and 1 more", "1 generated file out of date: a.json", "the
      formatter could not read a.ts:3: Expected a semicolon"; a command whose output named no finding and a
      check that did not run say so;
    * a command the system killed a process of for memory: "`typecheck` was stopped for memory: this host ran
      out of memory for its runs: this one, alone there, used 7,884 MB and is guaranteed 3,072 MB", beside the failed tests when there are some.

  A test tier that passed and ran no test, or not all it was given, says so ("Passed, no tests to
  run", `tests_passed/1`), and one names the tests that passed only when their runner ran them again. Nil when the outcome says no failure. The step's raw output stays its artifact, and its report
  rides on the step as `reason_detail`, which the app shows when the step unfolds.
  """

  alias SymphonyElixir.PhaseSteps.StepAnswer
  alias SymphonyElixir.StaticChecks

  # The files a sentence names; the rest are counted.
  @files_named 3
  # The characters of a runner's name a sentence keeps, so why it failed is not cut off.
  @runner_max 80
  # The marks of a finding that is a command's failure, not something it found.
  @named_none [:silent, :unread, :stopped_for_memory, :not_started]
  @coverage_line ~r/cover\.changed: (\S+) ([\d.]+)%, uncovered/

  @doc "The sentence for a test tier's `outcome` (`t:SymphonyElixir.TestRunner.outcome/0`)."
  @spec tests(map()) :: String.t() | nil
  def tests(%{failures: [_ | _] = failures, errors: errors}) do
    places = failures |> Enum.map(&place/1) |> Enum.uniq()
    alone = if Enum.all?(failures, &Map.get(&1, :unsteady, false)), do: ", passed when run alone", else: ""
    sentence("#{counted(length(failures), "test")} failed: #{hd(places)}#{more(places)}#{alone}#{stopped_for_memory(errors)}")
  end

  def tests(%{errors: errors}) do
    case Enum.find(errors, &(&1.ended == :failed)) || List.first(errors) do
      nil -> nil
      error -> coverage(error) || StepAnswer.reason("#{shortened(error.runner)}: #{error.reason}")
    end
  end

  # Tests that failed beside a process killed for memory may have failed for it.
  defp stopped_for_memory(errors) do
    case Enum.find(errors, &is_map_key(&1, :stopped_for_memory)) do
      nil -> ""
      error -> "; #{shortened(error.runner)}: #{error.reason}"
    end
  end

  # A runner with no name goes by its whole command, which may be longer than the sentence the event takes.
  defp shortened(runner), do: if(String.length(runner) > @runner_max, do: String.slice(runner, 0, @runner_max - 1) <> "…", else: runner)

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

  @doc """
  What a checks step's fixes did, by the files they rewrote and Symphony `committed`, and the ones `left` uncommitted since
  they had changes of the agent's not committed yet; nil for none.
  """
  @spec fixed([String.t()], [String.t()]) :: String.t() | nil
  def fixed([], []), do: nil
  def fixed(committed, []), do: StepAnswer.reason("Applied the repository's fixes to #{counted(length(committed), "file")} and committed: #{named(committed)}")
  def fixed([], left), do: StepAnswer.reason("Applied the repository's fixes to #{counted(length(left), "file")} not committed yet, left to commit: #{named(left)}")

  def fixed(committed, left) do
    StepAnswer.reason(
      "Applied the repository's fixes to #{counted(length(committed), "file")} and committed: #{named(committed)}; and to #{counted(length(left), "file")} not committed yet, left to commit: #{named(left)}"
    )
  end

  @doc "What a checks step's fixes rewrote, `files`, as it is recorded before Symphony commits them."
  @spec fixes_written([String.t()]) :: String.t()
  def fixes_written(files), do: StepAnswer.reason("Applied the repository's fixes to #{counted(length(files), "file")}, which Symphony commits next: #{named(files)}")

  @doc "What a checks step says when its fixes rewrote `files` and git did not take the commit."
  @spec fixes_not_committed([String.t()]) :: String.t()
  def fixes_not_committed(files), do: StepAnswer.reason("Applied the repository's fixes to #{counted(length(files), "file")}, and could not commit: #{named(files)}")

  defp unrun([]), do: nil
  defp unrun([%{check: check, reason: reason} | _rest]), do: StepAnswer.reason("#{check} did not run: #{reason}")

  # A command that failed and named nothing is told in its own words, not counted as what its box finds.
  defp box_sentence(%{box: box, findings: findings} = outcome) do
    counts_files? = box in [:format, :generated]
    named_none? = fn finding -> Enum.any?(@named_none, &is_map_key(finding, &1)) end
    names_no_file? = &(counts_files? and &1.file == nil and not is_map_key(&1, :not_printed))
    {failed, found} = Enum.split_with(findings, &(named_none?.(&1) or names_no_file?.(&1)))
    found_sentence(%{outcome | findings: found}) ++ Enum.map(failed, &failed_command/1)
  end

  defp failed_command(%{stopped_for_memory: memory, check: check}), do: "`#{check}` was stopped for memory: #{memory}"
  defp failed_command(%{silent: true, message: message}), do: message
  defp failed_command(%{unread: status, check: check}), do: "`#{check}` ended with status #{status} and named no finding Symphony can read"
  defp failed_command(%{check: check, message: message}), do: "#{check}: #{message}"

  defp found_sentence(%{findings: []}), do: []

  # A file the formatter cannot read is not one it would only have to rewrite.
  defp found_sentence(%{box: :format, findings: findings}) do
    unreadable = Enum.filter(findings, &is_map_key(&1, :unreadable))
    unformatted = files(findings) -- files(unreadable)
    unformatted(unformatted, not_printed(findings), findings) ++ could_not_read(unreadable)
  end

  defp found_sentence(%{box: :generated, findings: findings}) do
    files = files(findings)
    ["#{counted(length(files), "generated file")} out of date: #{named(files)}"]
  end

  defp found_sentence(%{box: :types, findings: findings}), do: ["#{counted(StaticChecks.count(findings), "type warning")}#{in_file(findings)}"]

  defp found_sentence(%{findings: findings}) do
    for {check, found} <- Enum.group_by(findings, &(Map.get(&1, :check) || "lint")), do: "#{counted(StaticChecks.count(found), "#{check} issue")}#{in_file(found)}"
  end

  defp unformatted([], 0, _findings), do: []
  defp unformatted([], not_printed, _findings), do: [more_not_printed(not_printed)]
  defp unformatted(files, 0, _findings), do: ["#{counted(length(files), "file")} not formatted: #{named(files)}"]

  # A finding not printed is one more file while the printed ones are a file each; else it may be another of the same.
  defp unformatted(files, not_printed, findings) do
    if Enum.count(findings, & &1.file) == length(files),
      do: ["#{length(files) + not_printed} files not formatted: #{named(files, not_printed)}"],
      else: ["at least #{counted(length(files), "file")} not formatted: #{named(files)}; #{more_not_printed(not_printed)}"]
  end

  defp more_not_printed(count), do: "#{counted(count, "finding")} counted by the tool and not named"

  defp not_printed(findings), do: findings |> Enum.map(&Map.get(&1, :not_printed, 0)) |> Enum.sum()

  defp could_not_read([]), do: []

  defp could_not_read([first | _rest] = findings) do
    place = if first.line, do: "#{first.file}:#{first.line}", else: first.file
    ["the formatter could not read #{place}: #{first.message}#{more_files(files(findings))}"]
  end

  defp more_files([_one]), do: ""
  defp more_files([_first | rest]), do: " (and #{length(rest)} more #{if length(rest) == 1, do: "file", else: "files"})"

  defp files(findings), do: for(%{file: file} when is_binary(file) <- findings, uniq: true, do: file)

  # Findings the tool did not print are in files nobody knows, so the files are said of the printed ones alone.
  defp in_file(findings) do
    case {files(findings), not_printed(findings)} do
      {[], _count} -> ""
      {files, 0} -> " in #{named(files)}"
      {files, not_printed} -> ", the first #{StaticChecks.count(findings) - not_printed} in #{named(files)}"
    end
  end

  # The first files by name and how many more there are, `not_named` ones nobody named included.
  defp named(files, not_named \\ 0) do
    {first, rest} = Enum.split(files, @files_named)
    more = length(rest) + not_named
    if more == 0, do: Enum.join(first, ", "), else: "#{Enum.join(first, ", ")} and #{more} more"
  end

  defp more([_one]), do: ""
  defp more([_first | rest]), do: " and #{length(rest)} more"

  defp counted(1, noun), do: "1 #{noun}"
  defp counted(count, noun), do: "#{count} #{noun}s"

  defp sentence(<<first::utf8, rest::binary>>), do: StepAnswer.reason(String.upcase(<<first::utf8>>) <> rest)
end
