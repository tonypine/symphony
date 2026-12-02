defmodule SymphonyElixir.TestRunner.Adapter do
  @moduledoc """
  A test framework, as the `run_tests` agent tool (`SymphonyElixir.AgentTools.RunTests`) runs it: the
  marker of its projects, which paths are its test files, the command that runs exactly some of
  them, and how to read their results. The tool never knows a framework: `SymphonyElixir.TestRunner`
  finds each file's project, the nearest directory holding an adapter's marker, and calls that
  adapter.

  The adapters are siblings: `SymphonyElixir.TestRunner.ExUnit`, `SymphonyElixir.TestRunner.Gradle`,
  `SymphonyElixir.TestRunner.SwiftPackage`, `SymphonyElixir.TestRunner.GoTest`,
  `SymphonyElixir.TestRunner.Vitest` and `SymphonyElixir.TestRunner.Jest`. Gradle, Swift and Vitest
  write a JUnit XML report (`SymphonyElixir.TestRunner.JUnitReport`); ExUnit's text, `go test -json`
  and Jest's JSON have readers of their own.
  """

  @typedoc "How many tests passed, failed (an error counts as a failure), were skipped, and were excluded by a filter."
  @type counts :: %{
          passed: non_neg_integer(),
          failed: non_neg_integer(),
          skipped: non_neg_integer(),
          excluded: non_neg_integer()
        }

  @typedoc "One failed test: its name, its `file:line` (nil when the results name none) and the lines that say why."
  @type failure :: %{test: String.t(), location: String.t() | nil, lines: [String.t()]}

  @typedoc "What a run's results say: the counts, every failure in order, and how long the tests took in milliseconds (nil when they don't say)."
  @type results :: {counts(), [failure()], non_neg_integer() | nil}

  @typedoc """
  Where a command runs: the `workspace` and the `project_dir` it runs in (both absolute), and the
  `report_path` a framework that writes a report file writes it to.
  """
  @type setup :: %{workspace: Path.t(), project_dir: Path.t(), report_path: Path.t()}

  @typedoc """
  One finished command, for `c:read_results/1`: its `setup/0`, the `files` it ran (relative to the
  project directory), what it printed (`output`) and when it started (`started_at`, POSIX seconds).
  """
  @type finished_command :: %{
          workspace: Path.t(),
          project_dir: Path.t(),
          report_path: Path.t(),
          files: [String.t()],
          output: String.t(),
          started_at: integer()
        }

  @doc "The framework's name, as a refusal names it."
  @callback name() :: String.t()

  @doc "Whether the directory `dir` is the root of one of the framework's projects (it holds `mix.exs`, `Package.swift`, …)."
  @callback project?(dir :: Path.t()) :: boolean()

  @doc "Whether `path`, relative to the project directory, is one of the framework's test files."
  @callback test_file?(path :: String.t()) :: boolean()

  @doc "The command, as its argv, that runs exactly `files` (relative to the project directory) from the project directory."
  @callback command(files :: [String.t()], setup()) :: [String.t()]

  @doc "The results the finished command left, or `:none` when it reached none (a build error, a crash)."
  @callback read_results(finished_command()) :: {:ok, results()} | :none

  @doc """
  The failed tests the framework's own output names, in order: what a run of the framework prints as
  it goes, read when there is no report to read (a machine step's command, which Symphony did not
  build). `[]` when the output names none, or is not this framework's.
  """
  @callback failures_in_output(output :: String.t()) :: [failure()]

  @optional_callbacks failures_in_output: 1
end
