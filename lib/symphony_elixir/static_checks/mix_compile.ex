defmodule SymphonyElixir.StaticChecks.MixCompile do
  @moduledoc """
  The `SymphonyElixir.StaticChecks.OutputAdapter` of `mix compile` (`tool: mix-compile`): each
  `warning:` or `error:` line with the `file:line` the compiler prints under it
  (`└─ lib/a.ex:3:9`). When none is located (a crash), the finding is the failure itself, with the
  lines that say what failed (`OutputAdapter.unread/2`), without the ones the build prints while it works.
  """

  @behaviour SymphonyElixir.StaticChecks.OutputAdapter

  alias SymphonyElixir.StaticChecks.OutputAdapter
  alias SymphonyElixir.TestRunner

  @diagnostic ~r/^\s*(?:warning|error): (.+)$/
  # The compiler draws the location with box characters, and writes them as `\x{2514}\x{2500}` when
  # its output is not UTF-8.
  @diagnostic_location ~r/(?:└─|\\x\{2514\}\\x\{2500\}) (\S+?):(\d+)/
  # What the build prints while it works, which says nothing of a failure.
  @progress ~r/^(?:==> \S+|Compiling \d+ files? \(\.\w+\)|Generated \S+ app)$/
  @fallback_lines 30

  @impl true
  def name, do: "mix-compile"

  @impl true
  def read(output, exit_status) do
    {found, _message} = output |> String.split(["\r\n", "\n"]) |> Enum.reduce({[], nil}, &diagnostic_line/2)

    case Enum.reverse(found) do
      [] -> unlocated(output, exit_status)
      diagnostics -> diagnostics
    end
  end

  defp diagnostic_line(line, {found, message}) do
    case {Regex.run(@diagnostic, line, capture: :all_but_first), message && Regex.run(@diagnostic_location, line, capture: :all_but_first)} do
      {[said], _location} -> {found, String.trim(said)}
      {nil, [file, number]} -> {[%{file: file, line: String.to_integer(number), message: message} | found], nil}
      {nil, _no_location} -> {found, message}
    end
  end

  defp unlocated(output, exit_status) do
    output
    |> TestRunner.last_error_lines()
    |> Enum.reject(&Regex.match?(@progress, String.trim(&1)))
    |> Enum.take(-@fallback_lines)
    |> OutputAdapter.unread(exit_status)
  end
end
