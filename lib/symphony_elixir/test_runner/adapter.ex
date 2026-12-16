defmodule SymphonyElixir.TestRunner.Adapter do
  @moduledoc """
  Reads a test framework's results, for `SymphonyElixir.TestRunner`. The repository's manifest names
  each test runner's command and its `tool`; Symphony knows only how to read the tool's results.
  `SymphonyElixir.TestRunner.adapter/1` picks the adapter whose `c:name/0` is the manifest's
  `tool`, and `SymphonyElixir.TestRunner.ExitStatus` reads any other by its exit status.

  An adapter whose reader needs a report the tool does not write by default names the arguments
  that ask for it (`c:report_arguments/1`): Symphony adds them to the manifest's command. One that
  can list the tests a test file declares (`c:tests_in/2`) gives the `list_tests` tool its answer
  and the manifest's `{test_names}` placeholder its value.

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

  @typedoc "One test a file declares: its name as the framework says it and its line; `computed` when the name is made as the tests run, and is given as the file writes it."
  @type test :: %{required(:name) => String.t(), required(:line) => pos_integer(), optional(:computed) => true}

  @typedoc """
  The tests of a file: all of them in order (`tests`), and what the framework runs the file by
  (`select`): its path, or the names it filters by, one anchored filter for each (a Swift suite, a
  Go test function, a JUnit class). Both empty for a helper, a file of the tests' that holds none.
  """
  @type tests :: %{select: [String.t()], tests: [test()]}

  @typedoc "The machine the tests run on, its system and architecture as Go names them (`darwin`, `arm64`)."
  @type machine :: %{os: String.t(), architecture: String.t()}

  @typedoc """
  Where a command runs: the `workspace` and the `project_dir` it runs in (both absolute), the test
  `files` it is given (relative to the project directory) and the `report_path` a framework that
  writes a report file writes it to.
  """
  @type setup :: %{workspace: Path.t(), project_dir: Path.t(), files: [String.t()], report_path: Path.t()}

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

  @typedoc "A test that did not run, or a whole file of them (see `c:tests_not_run/1`)."
  @type test_not_run :: %{
          required(:file) => String.t(),
          optional(:line) => pos_integer(),
          optional(:name) => String.t()
        }

  @doc "The framework's name as a manifest's `tool` names it (`exunit`, `vitest`, `swift`)."
  @callback name() :: String.t()

  @doc "The arguments added to the manifest's command so the framework writes what `c:read_results/1` reads."
  @callback report_arguments(setup()) :: [String.t()]

  @doc """
  The tests the test file `file` (relative to the project directory) declares, read from its
  `source` with no test run; `:unknown` when the reader cannot be sure to list all of them.
  """
  @callback tests_in(file :: String.t(), source :: String.t()) :: {:ok, tests()} | :unknown

  @doc """
  The `source` of the test file `file` (relative to the project directory) as `machine` builds it, its lines kept: without what a
  condition on the system leaves out; nil when that is all of it, `:unknown` when tests of it are
  behind a condition Symphony cannot tell (a build tag, `canImport(X)`).
  """
  @callback built_source(file :: String.t(), source :: String.t(), machine()) :: String.t() | nil | :unknown

  @doc """
  The tests a finished command's `output` names as not run (skipped, or excluded by a filter):
  each its `file` (relative to the project directory), with its `line` and `name`, or the file alone when none of its
  tests ran. `[]` when the output names none.
  """
  @callback tests_not_run(output :: String.t()) :: [test_not_run()]

  @doc "The results the finished command left, or `:none` when it reached none (a build error, a crash)."
  @callback read_results(finished_command()) :: {:ok, results()} | :none

  @doc """
  The failed tests the framework's own output names, in order: what a run of the framework prints as
  it goes, read when there is no report to read (a machine step's command, which Symphony did not
  build). `[]` when the output names none, or is not this framework's.
  """
  @callback failures_in_output(output :: String.t()) :: [failure()]

  @doc """
  The commands that run the framework's tests whatever a manifest names
  (`SymphonyElixir.TestRunner.TestCommands`), as a manifest would write them: an agent's shell
  refuses them in a repository with an entry of this `tool`.
  """
  @callback test_commands() :: [String.t()]

  @optional_callbacks test_commands: 0
  @optional_callbacks report_arguments: 1, tests_in: 2, built_source: 3, tests_not_run: 1, failures_in_output: 1
end
