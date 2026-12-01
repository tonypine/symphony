defmodule SymphonyElixir.TestRunner.Jest do
  @moduledoc """
  The `SymphonyElixir.TestRunner.Adapter` of a JavaScript or TypeScript package that tests with Jest
  (`SymphonyElixir.TestRunner.NodePackage`): `jest <files> --json` writing Jest's own JSON report to
  the report path (a JUnit reporter is an extra package the project may lack), read by `parse/2`.
  """

  @behaviour SymphonyElixir.TestRunner.Adapter

  alias SymphonyElixir.TestRunner.{JUnitReport, NodePackage}

  @impl true
  def name, do: "Jest"

  @impl true
  def project?(dir), do: NodePackage.lists_runner?(dir, "jest")

  @impl true
  def test_file?(path), do: NodePackage.test_file?(path)

  @impl true
  def command(files, %{workspace: workspace, project_dir: project_dir, report_path: report_path}),
    do: NodePackage.exec_prefix(project_dir, workspace) ++ ["jest" | files] ++ ["--json", "--outputFile=" <> report_path]

  @impl true
  def read_results(%{report_path: report_path, project_dir: project_dir}) do
    with {:ok, text} <- File.read(report_path),
         {:ok, %{} = report} <- Jason.decode(text) do
      {:ok, parse(report, project_dir)}
    else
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
      [%{test: path, location: nil, lines: JUnitReport.failure_lines(Map.get(file, "message", ""))}]
    else
      for %{"status" => "failed"} = test <- Map.get(file, "assertionResults", []) do
        lines = test |> Map.get("failureMessages", []) |> Enum.join("\n") |> JUnitReport.failure_lines()
        %{test: Map.get(test, "fullName"), location: location(path, Map.get(test, "location")) || JUnitReport.source_location(lines), lines: lines}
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
