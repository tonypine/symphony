defmodule SymphonyElixir.StaticChecks.PlainLines do
  @moduledoc """
  The `SymphonyElixir.StaticChecks.OutputAdapter` of any tool Symphony has no reader of its own for
  (`tool: other`, and every tool name it does not know): each line `path:line: message`, with or
  without a column and the colon after it, is a finding. Compilers and most linters print that
  (`go vet`, `swift build`, SwiftLint, ktlint, golangci-lint, `mix specs.check`).
  """

  @behaviour SymphonyElixir.StaticChecks.OutputAdapter

  alias SymphonyElixir.StaticChecks.OutputAdapter

  @located ~r/^(?:\.\/)?([^\s:][^\s:]*):(\d+)(?::\d+)?:?\s+(\S.*)$/

  @impl true
  def name, do: "other"

  @impl true
  def read(output, _exit_status), do: OutputAdapter.located(output, @located)
end
