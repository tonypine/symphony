defmodule SymphonyElixir.TestRunner.GoTest do
  @moduledoc """
  The `SymphonyElixir.TestRunner.Adapter` of a Go module (`go.mod`): its test files end in
  `_test.go`. A file runs as its package directory (`./internal/foo`) with `-run` naming the test
  functions the file declares (`func TestX(t *testing.T)`), so only those run. One `go test -json`
  runs every package of the group, and `parse/1` reads its event stream.

  A test counts once, as its top-level `pass`, `fail` or `skip` event (a subtest is part of its
  test). A failure's lines are the test's own output and its subtests', without the `=== RUN` and
  `--- FAIL` markers, at most #{20}. A package that failed with no test of its own (it did not
  build) is a failure named after the package.
  """

  @behaviour SymphonyElixir.TestRunner.Adapter

  @failure_line_limit 20
  @test_function ~r/^func\s+(Test\w*)\s*\(\s*\w+\s+\*testing\.T\s*\)/m
  @marker ~r/^\s*(?:=== (?:RUN|PAUSE|CONT|NAME)|--- (?:FAIL|PASS|SKIP)|FAIL|PASS|ok\s)/
  @location ~r/(\S+_test\.go:\d+)/

  @impl true
  def name, do: "Go"

  @impl true
  def project?(dir), do: File.regular?(Path.join(dir, "go.mod"))

  @impl true
  def test_file?(path), do: String.ends_with?(path, "_test.go")

  @impl true
  def command(files, %{project_dir: project_dir}) do
    packages = files |> Enum.map(&package_dir/1) |> Enum.uniq()
    tests = files |> Enum.flat_map(&test_functions(project_dir, &1)) |> Enum.uniq()

    ["go", "test", "-json" | packages] ++ ["-run", "^(" <> Enum.join(tests, "|") <> ")$"]
  end

  @doc "The package directory `go test` names for the test file `path`: `./internal/foo`, or `.` at the module's root."
  @spec package_dir(String.t()) :: String.t()
  def package_dir(path) do
    case Path.dirname(path) do
      "." -> "."
      dir -> "./" <> dir
    end
  end

  @doc "The test functions the Go test file at `path` (relative to `project_dir`) declares."
  @spec test_functions(Path.t(), String.t()) :: [String.t()]
  def test_functions(project_dir, path) do
    case File.read(Path.join(project_dir, path)) do
      {:ok, source} -> @test_function |> Regex.scan(source, capture: :all_but_first) |> List.flatten()
      {:error, _reason} -> []
    end
  end

  @impl true
  def read_results(%{output: output}) do
    case parse(output) do
      nil -> :none
      results -> {:ok, results}
    end
  end

  @doc "What `go test -json`'s `output` says, or nil when it holds no test or package result (a build error printed as text)."
  @spec parse(String.t()) :: SymphonyElixir.TestRunner.Adapter.results() | nil
  def parse(output) when is_binary(output) do
    events = output |> String.split("\n") |> Enum.flat_map(&decode/1)
    tests = Enum.filter(events, &(&1["Action"] in ["pass", "fail", "skip"] and top_level_test?(&1["Test"])))
    tested = MapSet.new(tests, & &1["Package"])
    broken = Enum.filter(events, &(package_end?(&1) and &1["Action"] == "fail" and not MapSet.member?(tested, &1["Package"])))

    if tests == [] and broken == [] do
      nil
    else
      outcomes = Enum.frequencies_by(tests, & &1["Action"])
      counts = %{passed: Map.get(outcomes, "pass", 0), failed: Map.get(outcomes, "fail", 0) + length(broken), skipped: Map.get(outcomes, "skip", 0), excluded: 0}
      failures = for(%{"Action" => "fail"} = test <- tests, do: test_failure(test, events)) ++ Enum.map(broken, &package_failure(&1, events))
      {counts, failures, duration_ms(events)}
    end
  end

  defp decode(line) do
    case Jason.decode(line) do
      {:ok, %{"Action" => _action} = event} -> [event]
      _not_an_event -> []
    end
  end

  # A subtest (`TestA/case`) is part of its test.
  defp top_level_test?(test), do: is_binary(test) and not String.contains?(test, "/")

  # A package's own end, with no test: `pass` or `fail` and its elapsed time.
  defp package_end?(event), do: event["Action"] in ["pass", "fail"] and not Map.has_key?(event, "Test")

  defp test_failure(%{"Package" => package, "Test" => test}, events) do
    lines = output_lines(events, &(&1["Package"] == package and test_or_subtest?(&1["Test"], test)))
    %{test: package <> "." <> test, location: Enum.find_value(lines, &location/1), lines: lines}
  end

  defp test_or_subtest?(name, test) when is_binary(name), do: name == test or String.starts_with?(name, test <> "/")
  defp test_or_subtest?(_name, _test), do: false

  defp package_failure(%{"Package" => package}, events) do
    lines = output_lines(events, &(package_output?(&1, package) and not Map.has_key?(&1, "Test")))
    %{test: package <> " (did not build)", location: Enum.find_value(lines, &location/1), lines: lines}
  end

  # A build error comes as `build-output` of the package's test binary (`ImportPath`: `pkg [pkg.test]`).
  defp package_output?(event, package), do: event["Package"] == package or String.starts_with?(event["ImportPath"] || "", package)

  defp output_lines(events, belongs?) do
    events
    |> Enum.filter(&(&1["Action"] in ["output", "build-output"] and belongs?.(&1)))
    |> Enum.map(&String.trim_trailing(&1["Output"] || ""))
    |> Enum.reject(&(String.trim(&1) == "" or Regex.match?(@marker, &1)))
    |> Enum.map(&String.trim_leading/1)
    |> Enum.take(@failure_line_limit)
  end

  defp location(line) do
    case Regex.run(@location, line, capture: :all_but_first) do
      [location] -> location
      nil -> nil
    end
  end

  # The packages' own elapsed times, in seconds.
  defp duration_ms(events) do
    case for(%{"Elapsed" => elapsed} = event <- events, package_end?(event), do: elapsed) do
      [] -> nil
      elapsed -> round(Enum.sum(elapsed) * 1000)
    end
  end
end
