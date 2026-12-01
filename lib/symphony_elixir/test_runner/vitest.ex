defmodule SymphonyElixir.TestRunner.Vitest do
  @moduledoc """
  The `SymphonyElixir.TestRunner.Adapter` of a JavaScript or TypeScript package that tests with
  Vitest (`SymphonyElixir.TestRunner.NodePackage`): `vitest run <files>` with its `junit` reporter
  writing to the report path, read as JUnit XML (`SymphonyElixir.TestRunner.JUnitReport`).
  """

  @behaviour SymphonyElixir.TestRunner.Adapter

  alias SymphonyElixir.TestRunner.{JUnitReport, NodePackage}

  @impl true
  def name, do: "Vitest"

  @impl true
  def project?(dir), do: NodePackage.lists_runner?(dir, "vitest")

  @impl true
  def test_file?(path), do: NodePackage.test_file?(path)

  @impl true
  def command(files, %{workspace: workspace, project_dir: project_dir, report_path: report_path}),
    do: NodePackage.exec_prefix(project_dir, workspace) ++ ["vitest", "run" | files] ++ ["--reporter=junit", "--outputFile=" <> report_path]

  @impl true
  def read_results(%{report_path: report_path}), do: JUnitReport.read_files([report_path])
end
