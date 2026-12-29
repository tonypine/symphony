defmodule SymphonyElixir.TestRunner.Jest do
  @moduledoc """
  The `SymphonyElixir.TestRunner.Adapter` of Jest (`tool: jest`): `--json` writes Jest's own JSON
  report to the report path (a JUnit reporter is an extra package the project may lack), read by
  `parse/2`. `--runTestsByPath` has Jest take the test files it is given as paths, not as patterns.
  """

  @behaviour SymphonyElixir.TestRunner.Adapter

  alias SymphonyElixir.TestRunner.{JavaScriptTests, JUnitReport}

  @impl true
  def name, do: "jest"

  @impl true
  def test_commands, do: ["jest", "npx jest", "pnpm jest", "pnpm exec jest", "yarn jest", "bunx jest"]

  @impl true
  def report_arguments(%{report_path: report_path, files: files}),
    do: if(files == [], do: [], else: ["--runTestsByPath"]) ++ ["--json", "--outputFile=" <> report_path]

  @impl true
  def tests_in(file, source), do: {:ok, %{select: [file], tests: JavaScriptTests.read(source)}}

  @impl true
  def pick(entry, file, picked), do: JavaScriptTests.pick(entry, file, picked.tests)

  @impl true
  def named_test(name, tests), do: JavaScriptTests.named_test(name, tests)

  @impl true
  def declared_test(name, source), do: JavaScriptTests.declared_test(source, name)

  @impl true
  def failed_test(failure, _file, tests), do: JavaScriptTests.failed_test(failure, tests)

  @impl true
  def read_results(%{report_path: report_path, project_dir: project_dir}),
    do: with({:ok, report} <- read_report(report_path), do: {:ok, parse(report, project_dir)})

  @impl true
  def tests_run(%{report_path: report_path}) do
    case read_report(report_path) do
      {:ok, report} -> report |> Map.get("testResults", []) |> Enum.flat_map(&file_tests_run/1)
      :none -> []
    end
  end

  defp file_tests_run(file), do: for(%{"status" => status, "fullName" => name} <- Map.get(file, "assertionResults", []), status in ~w(passed failed), do: name)

  # The report is by file: one the run stopped before (`--bail`) is not in it.
  @impl true
  def reached(%{report_path: report_path, project_dir: project_dir}, file) do
    {:ok, report} = read_report(report_path)
    path = Path.join(project_dir, file)
    tests = report |> Map.get("testResults", []) |> Enum.filter(&String.ends_with?(Map.get(&1, "name", ""), path)) |> Enum.flat_map(&file_tests_run/1)
    %{file?: tests != [], tests: tests}
  end

  defp read_report(report_path) do
    case with({:ok, text} <- File.read(report_path), do: Jason.decode(text)) do
      {:ok, %{} = report} -> {:ok, report}
      _no_report -> :none
    end
  end

  @doc """
  What Jest's JSON `report` says, its paths made relative to `project_dir`: a failed test with its
  failure messages, and a test file that failed to run (a syntax error) with its message.
  """
  @spec parse(map(), Path.t()) :: SymphonyElixir.TestRunner.Adapter.results()
  def parse(report, project_dir) do
    files = Map.get(report, "testResults", [])
    broken = Enum.filter(files, &(Map.get(&1, "assertionResults", []) == [] and Map.get(&1, "status") == "failed"))

    counts = %{
      passed: Map.get(report, "numPassedTests", 0),
      failed: Map.get(report, "numFailedTests", 0) + length(broken),
      skipped: Map.get(report, "numPendingTests", 0) + Map.get(report, "numTodoTests", 0),
      excluded: 0
    }

    failures =
      for file <- files, failure <- file_failures(file, broken, Path.relative_to(Map.get(file, "name", ""), project_dir)), do: failure

    {counts, failures, duration_ms(files)}
  end

  defp file_failures(file, broken, path) do
    if file in broken do
      [%{test: path, location: nil, file: path, lines: JUnitReport.failure_lines(Map.get(file, "message", ""))}]
    else
      for %{"status" => "failed"} = test <- Map.get(file, "assertionResults", []) do
        text = test |> Map.get("failureMessages", []) |> Enum.join("\n")
        location = location(path, Map.get(test, "location")) || JUnitReport.source_location(text)
        %{test: Map.get(test, "fullName"), location: location, file: path, lines: JUnitReport.failure_lines(text)}
      end
    end
  end

  defp location(path, %{"line" => line}), do: "#{path}:#{line}"
  defp location(_path, _location), do: nil

  defp duration_ms(files) do
    case for(%{"startTime" => started, "endTime" => ended} <- files, do: ended - started) do
      [] -> nil
      durations -> Enum.sum(durations)
    end
  end
end
