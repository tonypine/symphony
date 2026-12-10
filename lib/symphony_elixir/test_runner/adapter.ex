defmodule SymphonyElixir.TestRunner.Adapter do
  @moduledoc """
  Reads a test framework's results, for `SymphonyElixir.TestRunner`. The repository's manifest names
  each test runner's command and its `tool`; Symphony knows only how to read the tool's results.
  `SymphonyElixir.TestRunner.adapter/1` picks the adapter whose `c:name/0` is the manifest's
  `tool`, and `SymphonyElixir.TestRunner.ExitStatus` reads any other by its exit status.

  An adapter whose reader needs a report the tool does not write by default names the arguments
  that ask for it (`c:report_arguments/1`): Symphony adds them to the manifest's command. One that
  can name a test file's tests the way its framework filters them (a JUnit class, a Swift suite)
  gives the manifest's `{test_names}` placeholder its value (`c:test_names/2`).

  The adapters are siblings: `SymphonyElixir.TestRunner.ExUnit`, `SymphonyElixir.TestRunner.Gradle`,
  `SymphonyElixir.TestRunner.SwiftPackage`, `SymphonyElixir.TestRunner.GoTest`,
  `SymphonyElixir.TestRunner.Vitest`, `SymphonyElixir.TestRunner.Jest` and
  `SymphonyElixir.TestRunner.ExitStatus`. Gradle, Swift and Vitest write a JUnit XML report
  (`SymphonyElixir.TestRunner.JUnitReport`); ExUnit's text, `go test -json` and Jest's JSON have
  readers of their own.
  """

  @typedoc "How many tests passed, failed (an error counts as a failure), were skipped, and were excluded by a filter."
  @type counts :: %{
          passed: non_neg_integer(),
          failed: non_neg_integer(),
          skipped: non_neg_integer(),
          excluded: non_neg_integer()
        }

  @typedoc "One failed test: its name, its `file:line` (nil when the results name none), the lines that say why, and `unsteady` when its command still passed."
  @type failure :: %{
          required(:test) => String.t(),
          required(:location) => String.t() | nil,
          required(:lines) => [String.t()],
          optional(:unsteady) => true
        }

  @typedoc "What a run's results say: the counts, every failure in order, and how long the tests took in milliseconds (nil when they don't say)."
  @type results :: {counts(), [failure()], non_neg_integer() | nil}

  @typedoc """
  Where a command runs: the `workspace` and the `project_dir` it runs in (both absolute), and the
  `report_path` a framework that writes a report file writes it to.
  """
  @type setup :: %{workspace: Path.t(), project_dir: Path.t(), report_path: Path.t()}

  @typedoc """
  One finished command, for `c:read_results/1`: its `setup/0`, the manifest's name of its runner
  (`runner`), the `files` it ran (relative to the project directory), what it printed (`output`),
  its `exit_status` and when it started (`started_at`, POSIX seconds).
  """
  @type finished_command :: %{
          workspace: Path.t(),
          project_dir: Path.t(),
          report_path: Path.t(),
          runner: String.t(),
          files: [String.t()],
          output: String.t(),
          exit_status: integer(),
          started_at: integer()
        }

  @doc "The framework's name as a manifest's `tool` names it (`exunit`, `vitest`, `swift`)."
  @callback name() :: String.t()

  @doc "The arguments added to the manifest's command so the framework writes what `c:read_results/1` reads."
  @callback report_arguments(setup()) :: [String.t()]

  @doc "The names the framework filters `files` (relative to `project_dir`) by: the manifest's `{test_names}`."
  @callback test_names(files :: [String.t()], project_dir :: Path.t()) :: [String.t()]

  @doc "The results the finished command left, or `:none` when it reached none (a build error, a crash)."
  @callback read_results(finished_command()) :: {:ok, results()} | :none

  @doc """
  The failed tests the framework's own output names, in order: what a run of the framework prints as
  it goes, read when there is no report to read (a machine step's command, which Symphony did not
  build). `[]` when the output names none, or is not this framework's.
  """
  @callback failures_in_output(output :: String.t()) :: [failure()]

  @optional_callbacks report_arguments: 1, test_names: 2, failures_in_output: 1
end
