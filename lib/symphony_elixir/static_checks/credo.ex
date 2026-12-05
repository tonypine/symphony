defmodule SymphonyElixir.StaticChecks.Credo do
  @moduledoc """
  The `SymphonyElixir.StaticChecks.OutputAdapter` of credo (`tool: credo`), run with `--format
  oneline`: each `[R] ↗ lib/a.ex:12:3 message` line is a finding.
  """

  @behaviour SymphonyElixir.StaticChecks.OutputAdapter

  alias SymphonyElixir.StaticChecks.OutputAdapter

  @issue ~r/^\[\w\] \S+ (\S+?):(\d+)(?::\d+)? (.+)$/

  @impl true
  def name, do: "credo"

  @impl true
  def report_arguments, do: ["--format", "oneline"]

  @impl true
  def read(output, _exit_status), do: OutputAdapter.located(output, @issue)
end
