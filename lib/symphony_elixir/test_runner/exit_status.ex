defmodule SymphonyElixir.TestRunner.ExitStatus do
  @moduledoc """
  The `SymphonyElixir.TestRunner.Adapter` of any test runner Symphony has no reader for (`tool:
  shell`, `other`, and every tool name it does not know): the command is one test, named after its
  runner, that passed when it ended with exit status 0 and failed otherwise. Symphony cannot tell which
  of its lines say why, so the failure's are the first and the last it printed, with how many were left
  out between (`SymphonyElixir.CommandOutput`).
  """

  @behaviour SymphonyElixir.TestRunner.Adapter

  alias SymphonyElixir.{CommandOutput, TestRunner}

  # With what is put around it, it fits in what a prompt gives a failed step's output (`SymphonyElixir.PhaseSteps`).
  @failure_max_bytes 8_000

  @impl true
  def name, do: "shell"

  @impl true
  def read_results(%{exit_status: 0}), do: {:ok, {%{passed: 1, failed: 0, skipped: 0, excluded: 0}, [], nil}}

  def read_results(%{exit_status: _failed, runner: runner, output: output}) do
    printed = output |> String.replace_invalid() |> TestRunner.printed_lines() |> Enum.join("\n")
    failure = %{test: runner, location: nil, lines: printed |> CommandOutput.keep_head_and_tail(@failure_max_bytes) |> String.split("\n", trim: true)}
    {:ok, {%{passed: 0, failed: 1, skipped: 0, excluded: 0}, [failure], nil}}
  end
end
