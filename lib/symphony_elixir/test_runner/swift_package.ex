defmodule SymphonyElixir.TestRunner.SwiftPackage do
  @moduledoc """
  The `SymphonyElixir.TestRunner.Adapter` of a Swift package (`Package.swift`): its test files are
  `Tests/<Target>/…/<Suite>.swift`, and each runs as the filter `<Target>.<Suite>`, the suite named
  after its file. `swift test` writes an xUnit report (JUnit XML,
  `SymphonyElixir.TestRunner.JUnitReport`) to the report path, and the Swift Testing one beside it
  (`<report>-swift-testing.xml`).

  A `swift test` Symphony did not build (a machine step's command) writes no report: its failed
  tests are read from what it prints as it goes (`failures_in_output/1`), XCTest's
  `<file>:<line>: error: -[<Target>.<Suite> <test>] : <why>` and `Test Case '-[…]' failed`, and
  Swift Testing's `Test <name> recorded an issue at <file>:<line>:<column>: <why>`.

  The command keeps the flags a sandboxed build needs (`--disable-sandbox --build-system native`),
  and `--parallel`, without which an older `swift test` writes no xUnit report.
  """

  @behaviour SymphonyElixir.TestRunner.Adapter

  alias SymphonyElixir.TestRunner.JUnitReport

  @impl true
  def name, do: "Swift package"

  @impl true
  def project?(dir), do: File.regular?(Path.join(dir, "Package.swift"))

  @impl true
  def test_file?(path), do: match?(["Tests", _target, _file | _rest], Path.split(path)) and Path.extname(path) == ".swift"

  @impl true
  def command(files, %{report_path: report_path}) do
    filters = Enum.flat_map(files, &["--filter", suite(&1)])
    ["swift", "test", "--disable-sandbox", "--build-system", "native", "--parallel", "--xunit-output", report_path | filters]
  end

  @doc "The test filter of the test file `path`: `Tests/Core/Models/ShiftTests.swift` is `Core.ShiftTests`."
  @spec suite(String.t()) :: String.t()
  def suite(path) do
    ["Tests", target | _rest] = Path.split(path)
    target <> "." <> Path.basename(path, ".swift")
  end

  @impl true
  def read_results(%{report_path: report_path}), do: JUnitReport.read_files([report_path, Path.rootname(report_path) <> "-swift-testing.xml"])

  @xctest_error ~r/^(?<file>[^\s:][^:\n]*):(?<line>\d+): error: -\[(?<test>[^\]]+)\] : (?<why>.*)$/
  @xctest_failed ~r/^Test Case '-\[(?<test>[^\]]+)\]' failed \(/
  @testing_issue ~r/^\S+\s+Test (?<test>.+?) recorded an issue at (?<file>[^:\n]+):(?<line>\d+):\d+: (?<why>.*)$/
  @testing_failed ~r/^\S+\s+Test (?<test>.+?) failed after /
  @why_lines 6

  @impl true
  def failures_in_output(output) when is_binary(output) do
    output
    |> String.split(["\r\n", "\n"])
    |> Enum.reduce([], &read_line/2)
    |> Enum.reverse()
    |> Enum.map(fn failure -> %{failure | lines: failure.lines |> Enum.reverse() |> Enum.take(@why_lines)} end)
  end

  # Each failed test once, in the order it first appears: its first location, and every reason.
  defp read_line(line, failures) do
    line = String.trim_trailing(line)

    cond do
      found = Regex.named_captures(@xctest_error, line) -> add(failures, found["test"], location(found), found["why"])
      found = Regex.named_captures(@testing_issue, line) -> add(failures, found["test"], location(found), found["why"])
      found = Regex.named_captures(@xctest_failed, line) -> add(failures, found["test"], nil, nil)
      found = Regex.named_captures(@testing_failed, line) -> add(failures, found["test"], nil, nil)
      true -> failures
    end
  end

  defp location(%{"file" => file, "line" => line}), do: file <> ":" <> line

  defp add(failures, test, location, why) do
    case Enum.find(failures, &(&1.test == test)) do
      nil ->
        [%{test: test, location: location, lines: List.wrap(why)} | failures]

      known ->
        updated = %{known | location: known.location || location, lines: List.wrap(why) ++ known.lines}
        Enum.map(failures, &if(&1.test == test, do: updated, else: &1))
    end
  end
end
