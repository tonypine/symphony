defmodule SymphonyElixir.TestRunner.Vitest do
  @moduledoc """
  The `SymphonyElixir.TestRunner.Adapter` of Vitest (`tool: vitest`): its `junit` reporter writes
  to the report path, read as JUnit XML (`SymphonyElixir.TestRunner.JUnitReport`). Its `default` one prints what
  the tests print and what broke the run, which the command's output would otherwise not have.
  """

  @behaviour SymphonyElixir.TestRunner.Adapter

  alias SymphonyElixir.TestRunner.{JavaScriptTests, JUnitReport}

  @impl true
  def name, do: "vitest"

  @impl true
  def test_commands, do: ["vitest", "npx vitest", "pnpm vitest", "pnpm exec vitest", "yarn vitest", "bunx vitest"]

  @impl true
  def report_arguments(%{report_path: report_path}), do: ["--reporter=default", "--reporter=junit", "--outputFile=" <> report_path]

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
  def read_results(%{report_path: report_path}), do: JUnitReport.read_files([report_path], class_is_file: true)

  @impl true
  def tests_run(%{report_path: report_path}), do: JUnitReport.tests_run(report_path)

  # Each test's class is its file. One the run stopped before (`--bail`) has only skipped tests, or none.
  @impl true
  def reached(finished, file) do
    tests = finished |> tests_run() |> Enum.filter(&String.starts_with?(&1, file <> "."))
    %{file?: tests != [], tests: tests}
  end
end
