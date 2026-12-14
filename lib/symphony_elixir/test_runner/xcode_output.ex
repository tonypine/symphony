defmodule SymphonyElixir.TestRunner.XcodeOutput do
  @moduledoc """
  What `xcodebuild test` prints of the tests it ran, read from its whole output: the closing list of
  the tests that failed, which names the ones that crashed too (`failing_tests/1`), how every test ended
  (`results/1`), and why each one failed (`messages/1`).

  A test is named as the closing list names it: `HomeTests.testDrag()`.
  """

  alias SymphonyElixir.TestRunner.SwiftPackage

  # `Test Case '-[SymphonyE2ETests.HomeTests testDrag]' passed`; tests run in parallel print
  # `Test case 'HomeTests.testDrag()' passed`.
  @ended ~r/Test [Cc]ase '(?|-\[([^\]]+)\]|([^']+))' (passed|failed|skipped)/
  @test_line ~r/Test [Cc]ase '/
  @counted ~r/^\s*Executed \d+ tests?, with /m

  @doc "The tests the last closing list (`Failing tests:`) names, each once; nil when there is none."
  @spec failing_tests(String.t()) :: [String.t(), ...] | nil
  def failing_tests(output) when is_binary(output) do
    reversed = output |> String.split(["\r\n", "\n"]) |> Enum.map(&String.trim/1) |> Enum.reverse()

    case Enum.split_while(reversed, &(&1 != "Failing tests:")) do
      {_lines, []} -> nil
      {after_it, _before} -> after_it |> Enum.reverse() |> Enum.take_while(&test?/1) |> listed()
    end
  end

  defp test?(line), do: line != "" and not String.starts_with?(line, "**")

  defp listed([]), do: nil
  defp listed(tests), do: Enum.uniq(tests)

  @typedoc "The tests a whole run ran, each once by the closing list's name; a test is in one list alone."
  @type results :: %{passed: [String.t()], failed: [String.t()], skipped: [String.t()]}

  @doc """
  How each test of the whole run ended, read from the line each prints as it ends and, for the ones
  that crashed, from the closing list. Never from the `Executed N tests` lines: each test bundle
  prints its own, and so does each launch after a crash.
  """
  @spec results(String.t()) :: results()
  def results(output) when is_binary(output) do
    ended = for [test, result] <- Regex.scan(@ended, output, capture: :all_but_first), do: {listed_name(test), result}
    of = fn result -> for {test, ^result} <- ended, uniq: true, do: test end
    failed = Enum.uniq(of.("failed") ++ (failing_tests(output) || []))
    passed = of.("passed") -- failed
    %{passed: passed, failed: failed, skipped: of.("skipped") -- (failed ++ passed)}
  end

  @doc "Whether every test that ran failed: none passed and at least one failed, in output that prints each test."
  @spec all_failed?(String.t()) :: boolean()
  def all_failed?(output) when is_binary(output) do
    %{passed: passed, failed: failed} = results(output)
    passed == [] and failed != [] and output =~ @test_line
  end

  @doc "Whether the run says it ran no test: it counts its tests (`Executed N tests`) and none passed or failed."
  @spec ran_none?(String.t()) :: boolean()
  def ran_none?(output) when is_binary(output) do
    %{passed: passed, failed: failed} = results(output)
    output =~ @counted and passed == [] and failed == []
  end

  @doc "Why each failed test failed, by the name the closing list gives it: its first message, with the file and line."
  @spec messages(String.t()) :: %{String.t() => String.t()}
  def messages(output) when is_binary(output) do
    for %{test: test, location: location, lines: [why | _rest]} <- SwiftPackage.failures_in_output(output), into: %{} do
      {listed_name(test), why <> if(location, do: " (#{Path.basename(location)})", else: "")}
    end
  end

  @doc """
  The test target of each failed test, by the name the closing list gives it: the target its
  `Test Case '-[<Target>.<Class> <test>]' failed` line names. A test whose line names no target is
  left out.
  """
  @spec failed_targets(String.t()) :: %{String.t() => String.t()}
  def failed_targets(output) when is_binary(output) do
    for [test, "failed"] <- Regex.scan(@ended, output, capture: :all_but_first),
        [target, _class] <- [String.split(test |> String.split(" ") |> hd(), ".", parts: 2)],
        String.contains?(test, " "),
        into: %{},
        do: {listed_name(test), target}
  end

  # A failure names its test `SymphonyE2ETests.HomeTests testDrag`.
  defp listed_name(test) do
    case String.split(test, " ") do
      [suite, method] -> "#{suite |> String.split(".") |> List.last()}.#{method}()"
      _other -> test
    end
  end
end
