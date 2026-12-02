defmodule SymphonyElixir.StaticChecks.Adapter do
  @moduledoc """
  A kind of project, as `SymphonyElixir.StaticChecks` formats and checks its changed files: the
  marker of its projects, and two lists for a project and some of its files. Its `fixers` are the
  formatters: their fix is mechanical, so the `run_checks` tool applies it. Its `checks` are fast
  static checks that only report. A fixer or a check is listed only when the project declares the
  tool (a dependency, a configuration file) and one of the files is its kind.

  The adapters are siblings of the test adapters (`SymphonyElixir.TestRunner.Adapter`):
  `SymphonyElixir.StaticChecks.MixProject`, `SymphonyElixir.StaticChecks.NodePackage`,
  `SymphonyElixir.StaticChecks.GoModule`, `SymphonyElixir.StaticChecks.Gradle` and
  `SymphonyElixir.StaticChecks.SwiftPackage`.
  """

  @typedoc "One thing a tool found: the `file` as the tool names it, its `line` (nil when it names none) and what it says."
  @type finding :: %{file: String.t(), line: pos_integer() | nil, message: String.t()}

  @typedoc "Reads the findings out of what a tool printed, colours removed; none when nothing parses."
  @type parser :: (String.t() -> [finding()])

  @typedoc "A static check: its name, its command as an argv run from the project directory, and the reader of what it prints."
  @type check :: %{
          required(:name) => String.t(),
          required(:command) => [String.t()],
          required(:parse) => parser(),
          optional(:progress) => Regex.t()
        }

  @typedoc """
  A formatter: its name, the `command` that rewrites the files, the reader of what it prints and,
  when it has one, its `check` variant, the command that reports the files it would rewrite without
  touching them. `check_lists: true` says the variant fails by printing those files, whatever its
  exit status (`gofmt -l`).
  """
  @type fixer :: %{
          required(:name) => String.t(),
          required(:command) => [String.t()],
          required(:parse) => parser(),
          optional(:check) => [String.t()],
          optional(:check_lists) => boolean()
        }

  @typedoc "Where the commands run: the `workspace` and the `project_dir` (both absolute)."
  @type setup :: %{workspace: Path.t(), project_dir: Path.t()}

  @doc "The kind of project, as a person names it."
  @callback name() :: String.t()

  @doc "Whether the directory `dir` is the root of one of these projects (it holds `mix.exs`, `go.mod`, …)."
  @callback project?(dir :: Path.t()) :: boolean()

  @doc "The formatters the project has for `files` (relative to the project directory)."
  @callback fixers(files :: [String.t()], setup()) :: [fixer()]

  @doc "The static checks the project has for `files` (relative to the project directory)."
  @callback checks(files :: [String.t()], setup()) :: [check()]

  @doc "The findings of the lines of `output` that `pattern` matches: its captures are the file, the line and the message."
  @spec located(String.t(), Regex.t()) :: [finding()]
  def located(output, pattern) do
    for line <- String.split(output, ["\r\n", "\n"]), [file, number, message] <- [Regex.run(pattern, line, capture: :all_but_first)] do
      %{file: file, line: String.to_integer(number), message: String.trim(message)}
    end
  end

  @doc "A finding for each line of `output` that is one file `pattern` matches whole: a file its formatter would rewrite."
  @spec unformatted(String.t(), Regex.t()) :: [finding()]
  def unformatted(output, pattern) do
    for line <- String.split(output, ["\r\n", "\n"]), [file] <- [Regex.run(pattern, line, capture: :all_but_first)] do
      %{file: file, line: nil, message: "not formatted"}
    end
  end

  @doc "The `files` whose extension is one of `extensions`."
  @spec with_extension([String.t()], [String.t()]) :: [String.t()]
  def with_extension(files, extensions), do: Enum.filter(files, &(Path.extname(&1) in extensions))
end
