defmodule SymphonyElixir.TestRunner.Adapter do
  @moduledoc """
  Reads a test framework's results, for `SymphonyElixir.TestRunner`. The repository's manifest names
  each test runner's command and its `tool`; Symphony knows only how to read the tool's results.
  `SymphonyElixir.TestRunner.adapter/1` picks the adapter whose `c:name/0` is the manifest's
  `tool`, and `SymphonyElixir.TestRunner.ExitStatus` reads any other by its exit status.

  An adapter whose reader needs a report the tool does not write by default names the arguments
  that ask for it (`c:report_arguments/1`), and the variables (`c:report_environment/1`): Symphony adds
  them to the manifest's command. One that
  can list the tests a test file declares (`c:tests_in/2`) gives the `list_tests` tool its answer
  and the manifest's `{test_names}` placeholder its value; one that can also run some of them
  (`c:pick/3`) says which of them a failure is (`c:failed_test/3`), for `run_tests`' `tests`.

  The adapters are siblings: `SymphonyElixir.TestRunner.ExUnit`, `SymphonyElixir.TestRunner.Gradle`,
  `SymphonyElixir.TestRunner.SwiftPackage`, `SymphonyElixir.TestRunner.GoTest`,
  `SymphonyElixir.TestRunner.Vitest`, `SymphonyElixir.TestRunner.Jest`, `SymphonyElixir.TestRunner.Playwright`,
  `SymphonyElixir.TestRunner.PythonUnittest` and `SymphonyElixir.TestRunner.ExitStatus`. Gradle, Swift and Vitest write a JUnit XML report
  (`SymphonyElixir.TestRunner.JUnitReport`); ExUnit's text, `go test -json`, and Jest's and Playwright's JSON
  have readers of their own.
  """

  alias SymphonyElixir.ProjectFiles

  @typedoc "How many tests passed, failed (an error counts as a failure), were skipped, and were excluded by a filter."
  @type counts :: %{
          passed: non_neg_integer(),
          failed: non_neg_integer(),
          skipped: non_neg_integer(),
          excluded: non_neg_integer()
        }

  @typedoc """
  One failed test: its name, its `file:line` (nil when the results name none; it may be a helper's, in another
  file), the lines that say why, `unsteady` when its command still passed, `file`, the test file it is of
  (relative to the project directory), when the results say it for certain, and `place_shared` when other tests
  may fail at the same `file:line`, as tests made in a loop do: only its name tells it from them.
  """
  @type failure :: %{
          required(:test) => String.t(),
          required(:location) => String.t() | nil,
          required(:lines) => [String.t()],
          optional(:unsteady) => true,
          optional(:place_shared) => true,
          optional(:file) => String.t()
        }

  @typedoc "What a run's results say: the counts, every failure in order, and how long the tests took in milliseconds (nil when they don't say)."
  @type results :: {counts(), [failure()], non_neg_integer() | nil}

  @typedoc "One test a file declares: its name as the framework says it and its line; `computed` when the name is made as the tests run, and is given as the file writes it."
  @type test :: %{required(:name) => String.t(), required(:line) => pos_integer(), optional(:computed) => true}

  @typedoc """
  The tests of a file: the ones that can be told for certain, in order (`tests`), and what the
  framework runs the file by (`select`): its path, or the names it filters by, one anchored filter for
  each (a Swift suite, a Go test function, a JUnit class), or `:unknown` when no filter is sure to
  name all of its tests. Both empty for a helper, a file of the tests' that holds none. `left_out`
  says, in words, which tests of the file are not among `tests`: never there when all of them are.
  """
  @type tests :: %{
          required(:select) => [String.t()] | :unknown,
          required(:tests) => [test()],
          optional(:left_out) => [String.t()]
        }

  @typedoc """
  The command that runs some tests of one file: its `template`, what `{files}` and `{test_names}` are
  bound to (`SymphonyElixir.RepoManifest.Command`), and the `arguments` added after it.
  """
  @type pick :: %{template: String.t(), files: [String.t()], names: [String.t()] | :none, arguments: [String.t()]}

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
  (`runner`), the `files` it ran (relative to the project directory), the `command` line itself, what it printed (`output`),
  its `exit_status` and when it started (`started_at`, POSIX seconds).
  """
  @type finished_command :: %{
          workspace: Path.t(),
          project_dir: Path.t(),
          report_path: Path.t(),
          runner: String.t(),
          files: [String.t()],
          command: String.t(),
          output: String.t(),
          exit_status: integer(),
          started_at: integer()
        }

  @typedoc """
  What a command that did not pass shows it reached of a test file (`c:reached/2`): `:all` when how it
  ended says it ran everything it was given; else the names its results give the tests of that file
  (`tests`), and whether a framework that reports file by file reports this one (`file?`).
  """
  @type reached :: :all | %{file?: boolean(), tests: [String.t()]}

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

  @doc "The variables the manifest's command runs with beside `c:report_arguments/1`, for a framework that takes the report's path only from its environment."
  @callback report_environment(setup()) :: %{String.t() => String.t()}

  @doc """
  The tests the test file `file` (relative to the project directory) declares, read from its
  `source` with no test run; `:unknown` when the file could not be read at all (it does not parse).
  A reader that cannot list all of them lists the certain ones and says what it left out.
  """
  @callback tests_in(file :: String.t(), source :: String.t()) :: {:ok, tests()} | :unknown

  @doc """
  How the runner `entry` of the manifest runs only some tests of the test file `file` (relative to
  the project directory), or why it cannot: `picked` is the file's `t:tests/0` with only those tests.
  An adapter without it runs whole files only.
  """
  @callback pick(entry :: map(), file :: String.t(), picked :: tests()) :: {:ok, pick()} | {:error, String.t()}

  @doc "The one of the `tests` of `file` (relative to the workspace) that `failure` is, or nil when the results do not say for certain."
  @callback failed_test(failure(), file :: String.t(), [test()]) :: test() | nil

  @doc """
  The name to run the `failure`'s test alone by, for a framework whose results name a test closer than its
  file does: the project it ran in, or a title made as the tests run. Without it, a failed test is run by
  the name `c:failed_test/3` finds.
  """
  @callback reported_name(failure()) :: String.t()

  @doc """
  The test that `name` names, of the ones its file declares (`tests`), when a framework's results give names the
  file does not write out (`c:reported_name/1`, a title after the describes it is in); nil when none of them can have it. Without it, a name is one of
  the file's own.
  """
  @callback named_test(name :: String.t(), [test()]) :: test() | nil

  @doc """
  The test of the test file `source` that `name` names when none of its tests has that name as the file writes it: a title
  made as the tests run, or one its reports join to its describes in a way `c:named_test/2` does not read. It is
  named so that `c:pick/3` runs it alone; nil when the file declares none.
  """
  @callback declared_test(name :: String.t(), source :: String.t()) :: test() | nil

  @doc """
  The tests that failed and then passed when the framework itself ran them again in the same command, each with
  why it failed. They count as passed (`c:read_results/1`).
  """
  @callback flaky_tests(finished_command()) :: [failure()]

  @doc """
  Whether the `failure`'s name says it is of the test file `file` (relative to the workspace), whose tests are
  `read`: asked when its results give no `file`. Without it, a failure is of the files that declare its test
  (`c:failed_test/3`).
  """
  @callback test_of?(failure(), file :: String.t(), read :: tests()) :: boolean()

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

  @doc """
  As `c:tests_not_run/1`, for a framework whose output names a test's package or module and not
  its file's path: `project_dir` (absolute) is where the manifest runs it, which says how a package
  maps to a folder.
  """
  @callback tests_not_run(output :: String.t(), project_dir :: String.t()) :: [test_not_run()]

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

  @doc """
  The names of the tests the finished command ran, skipped ones aside, as the framework says them: for
  one whose filter may run more than the tests it was given (`c:pick/3`), so `run_tests` can say so.
  """
  @callback tests_run(finished_command()) :: [String.t()]

  @doc """
  What the finished command, which did not pass, shows it reached of the test file `file` (relative to the
  project directory). A runner may crash, or stop, after one file's failure: what its results do not show
  counts as not reached, never as passed, so an adapter says only what it is sure of.
  """
  @callback reached(finished_command(), file :: String.t()) :: reached()

  @optional_callbacks test_commands: 0, pick: 3, failed_test: 3, test_of?: 3, tests_run: 1, reached: 2
  @optional_callbacks report_environment: 1, reported_name: 1, named_test: 2, declared_test: 2, flaky_tests: 1
  @optional_callbacks report_arguments: 1,
                      tests_in: 2,
                      built_source: 3,
                      tests_not_run: 1,
                      tests_not_run: 2,
                      failures_in_output: 1

  @doc "`failure` with the test file its results say it is of; as it is when they say none (nil)."
  @spec in_file(failure(), String.t() | nil) :: failure()
  def in_file(failure, nil), do: failure
  def in_file(failure, file), do: Map.put(failure, :file, file)

  @doc """
  How a runner that filters by name runs the tests `filters` name: in place of its `{test_names}`,
  else as `arguments` after its command.
  """
  @spec pick_by_filter(map(), String.t(), [String.t()], [String.t()]) :: pick()
  def pick_by_filter(%{"run" => run}, file, filters, arguments) do
    if ProjectFiles.uses?(run, :test_names),
      do: %{template: run, files: [file], names: filters, arguments: []},
      else: %{template: run, files: [file], names: :none, arguments: arguments}
  end
end
