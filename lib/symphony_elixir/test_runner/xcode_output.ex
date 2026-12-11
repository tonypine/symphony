defmodule SymphonyElixir.TestRunner.XcodeOutput do
  @moduledoc """
  What `xcodebuild test` prints of the tests it ran, read from its whole output: the closing list of
  the tests that failed, which names the ones that crashed too (`failing_tests/1`), how many ran
  (`counts/1`), and why each one failed (`messages/1`).

  A test is named as the closing list names it: `HomeTests.testDrag()`.
  """

  alias SymphonyElixir.TestRunner.SwiftPackage

  @counts ~r/^\s*Executed (\d+) tests?, with (?:(\d+) tests? skipped and )?\d+ failures?/m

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

  @doc "How many tests the whole run executed and how many of them it skipped, from its last `Executed N tests` line; nil when there is none."
  @spec counts(String.t()) :: %{executed: non_neg_integer(), skipped: non_neg_integer()} | nil
  def counts(output) when is_binary(output) do
    case @counts |> Regex.scan(output, capture: :all_but_first) |> List.last() do
      nil -> nil
      [executed] -> %{executed: String.to_integer(executed), skipped: 0}
      [executed, skipped] -> %{executed: String.to_integer(executed), skipped: String.to_integer(skipped)}
    end
  end

  @doc "Why each failed test failed, by the name the closing list gives it: its first message, with the file and line."
  @spec messages(String.t()) :: %{String.t() => String.t()}
  def messages(output) when is_binary(output) do
    for %{test: test, location: location, lines: [why | _rest]} <- SwiftPackage.failures_in_output(output), into: %{} do
      {listed_name(test), why <> if(location, do: " (#{Path.basename(location)})", else: "")}
    end
  end

  # A failure names its test `SymphonyWindowTests.HomeTests testDrag`.
  defp listed_name(test) do
    case String.split(test, " ") do
      [suite, method] -> "#{suite |> String.split(".") |> List.last()}.#{method}()"
      _other -> test
    end
  end
end
