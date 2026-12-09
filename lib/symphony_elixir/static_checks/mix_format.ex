defmodule SymphonyElixir.StaticChecks.MixFormat do
  @moduledoc """
  The `SymphonyElixir.StaticChecks.OutputAdapter` of `mix format` (`tool: mix-format`): with
  `--check-formatted` it lists the files it would rewrite, one a line, each a finding.
  """

  @behaviour SymphonyElixir.StaticChecks.OutputAdapter

  alias SymphonyElixir.StaticChecks.OutputAdapter

  @unformatted ~r/^\s*(?:\* )?(\S+\.(?:exs?|heex))\s*$/

  @impl true
  def name, do: "mix-format"

  @impl true
  def read(output, _exit_status), do: OutputAdapter.unformatted(output, @unformatted)
end
