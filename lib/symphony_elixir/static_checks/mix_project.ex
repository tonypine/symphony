defmodule SymphonyElixir.StaticChecks.MixProject do
  @moduledoc """
  The `SymphonyElixir.StaticChecks.Adapter` of an Elixir project (`mix.exs`).

  Its fixer is `mix format` with no file argument (`mix format --check-formatted` as its check
  variant), when a `.ex`, `.exs` or `.heex` file changed: the project's own `.formatter.exs` says
  which files it formats, so a file the project leaves out of its inputs is never rewritten or
  reported. Its checks, when one of those files changed: `mix compile
  --warnings-as-errors`; `mix credo --strict` on the changed `.ex` and `.exs` files when `mix.exs`
  names `:credo`, printed one issue a line (`--format oneline`); and `mix specs.check` when the
  project has the task (`lib/mix/tasks/specs.check.ex`) and a `.ex` file changed.
  """

  @behaviour SymphonyElixir.StaticChecks.Adapter

  alias SymphonyElixir.StaticChecks.Adapter

  @formatted [".ex", ".exs", ".heex"]
  @source [".ex", ".exs"]
  @specs_task "lib/mix/tasks/specs.check.ex"
  @unformatted ~r/^\s*(?:\* )?(\S+\.(?:exs?|heex))\s*$/
  @diagnostic ~r/^\s*(?:warning|error): (.+)$/
  # The compiler draws the location with box characters, and writes them as `\x{2514}\x{2500}` when
  # its output is not UTF-8.
  @diagnostic_location ~r/(?:└─|\\x\{2514\}\\x\{2500\}) (\S+?):(\d+)/
  # What the build prints while it works, which says nothing of a failure.
  @progress ~r/^(?:==> \S+|Compiling \d+ files? \(\.\w+\)|Generated \S+ app)$/
  @credo_issue ~r/^\[\w\] \S+ (\S+?):(\d+)(?::\d+)? (.+)$/
  @missing_spec ~r/^(\S+):(\d+) (missing @spec .+)$/

  @impl true
  def name, do: "Elixir"

  @impl true
  def project?(dir), do: File.regular?(Path.join(dir, "mix.exs"))

  @impl true
  def fixers(files, _setup) do
    case Adapter.with_extension(files, @formatted) do
      [] ->
        []

      _formatted ->
        [
          %{
            name: "mix format",
            command: ["mix", "format"],
            check: ["mix", "format", "--check-formatted"],
            parse: &Adapter.unformatted(&1, @unformatted)
          }
        ]
    end
  end

  @impl true
  def checks(files, %{project_dir: project_dir}) do
    source = Adapter.with_extension(files, @source)
    compile = %{name: "mix compile", command: ["mix", "compile", "--warnings-as-errors"], parse: &diagnostics/1, progress: @progress}
    credo_command = ["mix", "credo", "--strict", "--format", "oneline" | source]
    credo = %{name: "credo", command: credo_command, parse: &Adapter.located(&1, @credo_issue)}
    specs = %{name: "specs.check", command: ["mix", "specs.check"], parse: &Adapter.located(&1, @missing_spec)}

    [
      {Adapter.with_extension(files, @formatted) != [], compile},
      {source != [] and names_credo?(project_dir), credo},
      {Adapter.with_extension(files, [".ex"]) != [] and File.regular?(Path.join(project_dir, @specs_task)), specs}
    ]
    |> Enum.filter(&elem(&1, 0))
    |> Enum.map(&elem(&1, 1))
  end

  defp names_credo?(project_dir), do: File.read!(Path.join(project_dir, "mix.exs")) =~ ":credo"

  @doc """
  The compiler's diagnostics in `output`: each `warning:` or `error:` line with the `file:line` the
  compiler prints under it (`└─ lib/a.ex:3:9`).
  """
  @spec diagnostics(String.t()) :: [Adapter.finding()]
  def diagnostics(output) do
    {found, _message} = output |> String.split(["\r\n", "\n"]) |> Enum.reduce({[], nil}, &diagnostic_line/2)
    Enum.reverse(found)
  end

  defp diagnostic_line(line, {found, message}) do
    case {Regex.run(@diagnostic, line, capture: :all_but_first), message && Regex.run(@diagnostic_location, line, capture: :all_but_first)} do
      {[said], _location} -> {found, String.trim(said)}
      {nil, [file, number]} -> {[%{file: file, line: String.to_integer(number), message: message} | found], nil}
      {nil, _no_location} -> {found, message}
    end
  end
end
