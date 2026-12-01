defmodule SymphonyElixir.TestRunner.SwiftPackage do
  @moduledoc """
  The `SymphonyElixir.TestRunner.Adapter` of a Swift package (`Package.swift`): its test files are
  `Tests/<Target>/…/<Suite>.swift`, and each runs as the filter `<Target>.<Suite>`, the suite named
  after its file. `swift test` writes an xUnit report (JUnit XML,
  `SymphonyElixir.TestRunner.JUnitReport`) to the report path, and the Swift Testing one beside it
  (`<report>-swift-testing.xml`).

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
end
