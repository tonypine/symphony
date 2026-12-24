defmodule SymphonyElixir.StaticChecks.Dialyzer do
  @moduledoc """
  The `SymphonyElixir.StaticChecks.OutputAdapter` of Dialyzer run by Dialyxir (`tool: dialyzer`):
  each `path:line:column:warning_name message` line of its `short` format, which the manifest's
  command asks for (`--format short`), is a finding.

  The first run in a sandbox also builds the types of Erlang's own applications, and Erlang prints
  `xmerl_ucs.erl:58: Warning: missing specification for function …` while it does: those lines are
  no findings, whether Dialyzer passes or fails.
  """

  @behaviour SymphonyElixir.StaticChecks.OutputAdapter

  alias SymphonyElixir.StaticChecks.OutputAdapter

  @located ~r/^([^\s:][^\s:]*):(\d+)(?::\d+)?:([a-z][a-z_]* \S.*)$/

  @impl true
  def name, do: "dialyzer"

  @impl true
  def read(output, _exit_status), do: OutputAdapter.located(output, @located)
end
