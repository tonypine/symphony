defmodule SymphonyElixir.StaticChecks.Tsc do
  @moduledoc """
  The `SymphonyElixir.StaticChecks.OutputAdapter` of the TypeScript compiler (`tool: tsc`), run
  with `--pretty false`: each `file(line,column): error TSnnnn: message` line is a finding.
  """

  @behaviour SymphonyElixir.StaticChecks.OutputAdapter

  alias SymphonyElixir.StaticChecks.OutputAdapter

  @error ~r/^(.+?)\((\d+),\d+\): error (TS\d+: .+)$/

  @impl true
  def name, do: "tsc"

  @impl true
  def report_arguments, do: ["--pretty", "false"]

  @impl true
  def read(output, _exit_status), do: OutputAdapter.located(output, @error)
end
