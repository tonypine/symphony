defmodule SymphonyElixir.StaticChecks.Prettier do
  @moduledoc """
  The `SymphonyElixir.StaticChecks.OutputAdapter` of Prettier (`tool: prettier`): what `--check`
  says, the files it would rewrite (`[warn] <file>`) and the ones it cannot read (`[error] <file>:
  <why> (line:column)`).
  """

  @behaviour SymphonyElixir.StaticChecks.OutputAdapter

  alias SymphonyElixir.StaticChecks.OutputAdapter

  @unformatted ~r/^\[warn\] (\S+)$/
  @unreadable ~r/^\[error\] (\S+): (.+?) \((\d+):\d+\)$/

  @impl true
  def name, do: "prettier"

  @impl true
  def read(output, _exit_status) do
    unreadable =
      for line <- String.split(output, ["\r\n", "\n"]),
          [file, why, number] <- [Regex.run(@unreadable, line, capture: :all_but_first)],
          do: %{file: file, line: String.to_integer(number), message: why, unreadable: true}

    OutputAdapter.unformatted(output, @unformatted) ++ unreadable
  end
end
