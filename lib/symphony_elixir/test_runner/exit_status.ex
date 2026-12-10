defmodule SymphonyElixir.TestRunner.ExitStatus do
  @moduledoc """
  The `SymphonyElixir.TestRunner.Adapter` of any test runner Symphony has no reader for (`tool:
  shell`, `other`, and every tool name it does not know): the command is one test, named after its
  runner, that passed when it ended with exit status 0 and failed otherwise, with the last lines it
  printed as why.
  """

  @behaviour SymphonyElixir.TestRunner.Adapter

  alias SymphonyElixir.TestRunner

  @failure_line_limit 20

  @impl true
  def name, do: "shell"

  @impl true
  def read_results(%{exit_status: 0}), do: {:ok, {%{passed: 1, failed: 0, skipped: 0, excluded: 0}, [], nil}}

  def read_results(%{exit_status: _failed, runner: runner, output: output}) do
    failure = %{test: runner, location: nil, lines: output |> TestRunner.error_lines() |> Enum.take(-@failure_line_limit)}
    {:ok, {%{passed: 0, failed: 1, skipped: 0, excluded: 0}, [failure], nil}}
  end
end
