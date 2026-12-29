defmodule SymphonyElixir.TestRunner do
  @moduledoc """
  Runs a tier of a repository's tests with the test runners its manifest's toolchain names
  (`tests` and `wider`, `SymphonyElixir.RepoManifest`), and reads their results with the reader of
  each runner's `tool` (`SymphonyElixir.TestRunner.Adapter`, `adapter/1`). The manifest names the
  commands; Symphony keeps only the readers.

  `run/4` plans the tier's commands, then runs them one after the other, all within
  `timeout_ms/0` (unless `:timeout_ms` says otherwise), and merges what they say:

  - `:changed`: each runner on a host its `hosts` allow (default every host) with the changed files
    that are its `test_files` and under its `dir`; a runner with none of them does not run, even
    when its `when` matched: a whole suite runs only in `:wider`;
  - `:last_failures`: the same with the test files the last run failed (`:last_failures`). A file whose
    failed tests are all named (`:failed_tests`) and can run alone runs only those, in a command of its
    own (`run_picked/3`), and whole when that command finds none of them;
  - `:related`: each runner's `related` command on the changed files that are no runner's test
    files, no end-to-end suite's files (`:e2e_test_files`, the globs of `scenarios[].test_files`),
    not ignored and under its `dir`, and on its own test files that are helpers (below);
  - `:wider`: each of the toolchain's `wider` runs whose `when` matched a changed file, after its `before` steps.

  Of the test files a tier picks, the ones that are gone from the workspace are left out, and so are
  the ones this machine does not build (`not_built_here/4`). For a command that picks its tests by
  name (`{test_names}`), the names are read from the files before it runs
  (`c:SymphonyElixir.TestRunner.Adapter.tests_in/2`), so a file's tests never go unrun because they
  are not named after it. A file that holds no test (a helper) is one of the `related` run's
  sources instead. One whose tests cannot all be read, or a helper of a runner with no `related`,
  has the command run without its names: every test of it.

  A file whose tests are behind a build condition Symphony cannot tell (a Go build tag) is run so
  too, and is never one that ran (`maybe_not_built`).

  A tier with nothing to run is `{:empty, tier}`. A runner's command runs in its `dir` (default the
  workspace) with the toolchain's and its own `env`, after its services started and its `before` steps
  ran, each in the step's own `dir` (default the workspace). The variables of those services
  (`:start_services`) are in the environment of the `before` steps and the command, under the
  manifest's own. A service that could not start is an error naming it, and nothing of the runner runs. Its placeholders
  are bound (`SymphonyElixir.RepoManifest.Command`): `{files}` its test files, `{sources}` the
  source files, both relative to its `dir`, and `{test_names}` the names its reader gives the tests of
  those test files (`:none` to run without them). The reader's report arguments are added after it. A command that did
  not run is an error, never a failed test: the host lacks its tool (exit status 127, or a package
  manager that finds no such command), it timed out or could not start, or the time was up before
  it started (it is not reached). Its files got no result (`files_without_result`).

  A command that failed with no failing test (a build error, a crash, a `before` step that failed, an
  exit status the results do not explain), one with a shell operator, which is not started
  (`SymphonyElixir.RepoManifest.ShellOperators`), or that passed and ran none of the tests picked for it,
  counts as one failed test, whatever its results say, and fails every file it was given: none of them
  reads as passed. One that failed some tests passes another file only when its results show it ran that
  file's tests, or how it ended says it ran everything (`c:SymphonyElixir.TestRunner.Adapter.reached/2`):
  a runner may crash after the failure. The other files are not reached: they got no result
  (`files_without_result`), and an error names them. With no test picked, one that passed and ran none passed (`t:note/0`). A runner whose
  `coverage` is on is told apart when its output names a coverage gap: its tests passed, and its coverage
  check failed (`coverage_gap`).
  """

  alias SymphonyElixir.CommandOutput
  alias SymphonyElixir.FailureCause
  alias SymphonyElixir.MachinePlatform
  alias SymphonyElixir.ProjectFiles
  alias SymphonyElixir.QaAgent.Selection
  alias SymphonyElixir.RepoManifest.{ShellOperators, Toolchain}
  alias SymphonyElixir.Runner.{MemoryKills, SecretRedaction}
  alias SymphonyElixir.TestRunner.{Adapter, ExitStatus, ExUnit, GoTest, Gradle, Jest}
  alias SymphonyElixir.TestRunner.{Playwright, PythonUnittest, SwiftPackage, Vitest}
  alias SymphonyElixir.Workspace

  # A product's whole gallery walked in a browser takes 7 minutes and more, after its build.
  @timeout_ms 1_200_000
  @error_line_limit 40
  @named_failures 5
  # What a ticket's event keeps of the tests that did not run (`SymphonyElixir.TicketEvents.Types`).
  @named_not_run 100
  @name_max 500
  # Each file whose failed tests run alone is a command of its own, with its runner's `before` steps: past this
  # many files, one command that runs them all whole is the shorter way.
  @files_run_in_part 5
  @adapters [ExUnit, Gradle, SwiftPackage, GoTest, Vitest, Jest, Playwright, PythonUnittest, ExitStatus]
  @tiers [:last_failures, :changed, :related, :wider]
  @no_tests %{passed: 0, failed: 0, skipped: 0, excluded: 0}
  @ansi ~r/\e\[[0-9;]*[A-Za-z]/

  @typedoc "Which tests a run runs (see the moduledoc)."
  @type tier :: :last_failures | :changed | :related | :wider

  @typedoc """
  A command that reached no results: its runner's name, why, the last lines it printed, and how it
  ended (`ended`): `:failed` when the code may be at fault (a `before` step or the command exited
  non-zero with no failing test read), `:no_result` when it is not (the command timed out, its tool
  is missing, it could not run or start). A runner whose `coverage` is on that exited non-zero with
  every test passed and named a gap failed its coverage check of what changed: its error says so (`coverage_gap`).
  `exit_status` is the command's, when it ended with one. One with `stopped_for_memory` failed as the system killed a
  process of it (`SymphonyElixir.Runner.MemoryKills`): its reason says so.
  """
  @type runner_error :: %{
          required(:runner) => String.t(),
          required(:reason) => String.t(),
          required(:lines) => [String.t()],
          required(:ended) => :failed | :no_result,
          optional(:exit_status) => integer(),
          optional(:coverage_gap) => true,
          optional(:stopped_for_memory) => true
        }

  @typedoc "Why a command that passed has no counts: it had no test to run, or its results could not be read."
  @type note :: :no_tests | :no_results

  @typedoc """
  What a run says, merged over its commands: the counts (nil when none reached results), the
  failures, the duration in milliseconds, the test files the commands that ended were given, and any other a
  failure is in (`ran`),
  the ones among them that failed (`failed_files`: a failure's own file, or every file of its command
  when the results do not say which) and the ones whose command failed as a whole (`broken`, all in
  `failed_files`), the files of the commands that gave no result and the ones a command that did not pass is
  not known to have reached (`files_without_result`), the single tests of `run_picked/3` it is not known to
  have reached (`tests_without_result`, each with its file), the names of
  the tests that ran as the framework says them, when its reader lists them (`tests_run`), the commands that did not or that failed with no failing test (`errors`), the
  `notes` of those that passed with no counts, the picked files this machine does not build
  (`not_built_here`), the files given to a command that may have left them out of its build
  (`maybe_not_built`, a build condition Symphony cannot tell: never among `ran`), and the tests that
  did not run, skipped or excluded (`not_run`, their files relative to the workspace; nil when some
  did not and their command does not name them), the tests that failed and passed when their runner itself ran
  them again (`flaky`, counted as passed), and all that each command printed (`outputs`, never cut: too long
  for a prompt or an event), with whether it had a failure or an error (`failed?`).
  """
  @type outcome :: %{
          counts: Adapter.counts() | nil,
          failures: [Adapter.failure()],
          duration_ms: non_neg_integer(),
          ran: [String.t()],
          failed_files: [String.t()],
          broken: [String.t()],
          files_without_result: [String.t()],
          tests_without_result: [{String.t(), Adapter.test()}],
          tests_run: [String.t()],
          errors: [runner_error()],
          notes: [note()],
          not_built_here: [String.t()],
          maybe_not_built: [String.t()],
          not_run: [Adapter.test_not_run()] | nil,
          flaky: [Adapter.failure()],
          outputs: [command_output()]
        }

  @typedoc "A command as it ran, the whole of what it printed, and whether it had a failure or an error."
  @type command_output :: %{command: String.t(), output: String.t(), failed?: boolean()}

  @typedoc "Runs a shell command in a directory with an environment and a timeout, as `SymphonyElixir.Workspace.run_step_command/5`."
  @type command_runner :: (String.t(), Path.t(), map(), pos_integer() -> command_result())

  @typedoc """
  Starts the services a runner (its entry of `tests` or `wider`) needs for the `files` it is given
  (relative to the workspace, none for a run of everything), those that do not run yet, within the time given,
  and answers the variables its commands reach them with, or why one did not start
  (`SymphonyElixir.Runner.RunServices.start_for_tests/6`).
  """
  @type service_starter :: (runner :: map(), files :: [String.t()], timeout_ms :: pos_integer() ->
                              {:ok, %{String.t() => String.t()}} | {:error, String.t()})

  @type command_result :: {:ok, {String.t(), integer()}} | {:timeout, String.t()} | {:error, term()}

  @doc "How long one `run/4` may take, in milliseconds."
  @spec timeout_ms() :: pos_integer()
  def timeout_ms, do: @timeout_ms

  @doc "The results reader of the manifest's `tool`: the one whose `name/0` it is, else `SymphonyElixir.TestRunner.ExitStatus`."
  @spec adapter(String.t() | nil) :: module()
  def adapter(tool), do: Enum.find(@adapters, ExitStatus, &(&1.name() == tool))

  @doc """
  Whether `file` (relative to the workspace) is a test file of one of the toolchain's runners on
  `host` (`:linux` or `:macos`; `:any` for every runner).
  """
  @spec test_file?(Toolchain.t(), String.t(), MachinePlatform.t() | :any) :: boolean()
  def test_file?(%Toolchain{} = toolchain, file, host) do
    toolchain.tests
    |> Enum.filter(&(host == :any or on_host?(&1, host)))
    |> Enum.any?(&matches?(file, &1["test_files"]))
  end

  defp on_host?(entry, host), do: Atom.to_string(host) in Map.get(entry, "hosts", [Atom.to_string(host)])

  defp matches?(file, globs), do: Enum.any?(globs || [], &Selection.glob_match?(file, &1))

  @doc """
  Runs `tier` for `files` (relative to the workspace), see the moduledoc. `opts`: `:workspace`
  (required), `:host` (required: the platform of the machine the commands run on,
  `SymphonyElixir.MachinePlatform`), `:last_failures` (the test files the last run
  failed, for `:last_failures`), `:failed_tests` (the failed tests of those files, `failed_tests/3`), `:timeout_ms` (for all the commands, default `timeout_ms/0`), `:command_runner` (`t:command_runner/0`, default the workspace's
  step command runner), `:start_services` (`t:service_starter/0`; without it no service is started:
  the commands have what the machine has), `:report_dir`, where report files are written and removed (default the
  system's temporary directory), `:machine` (`t:SymphonyElixir.TestRunner.Adapter.machine/0`,
  default this one), and `:secrets`, which reads the value of a secret the toolchain or
  a runner names, bound into its command's environment (a name with no value leaves the runner
  unrun; none by default, `SymphonyElixir.ProjectFiles.secrets_env/2`).
  """
  @spec run(Toolchain.t(), tier(), [String.t()], keyword()) :: {:ok, outcome()} | {:empty, tier()}
  def run(%Toolchain{} = toolchain, tier, files, opts) when tier in @tiers do
    case planned(toolchain, tier, files, opts) do
      [] ->
        {:empty, tier}

      commands ->
        workspace = Path.expand(Keyword.fetch!(opts, :workspace))
        deadline = System.monotonic_time(:millisecond) + Keyword.get(opts, :timeout_ms, @timeout_ms)
        outcome = commands |> Enum.map(&run_planned(&1, toolchain, workspace, deadline, opts)) |> merge()
        maybe_not_built = commands |> Enum.flat_map(& &1.maybe_not_built) |> Enum.uniq()
        {:ok, Map.merge(outcome, %{not_built_here: not_built_here(toolchain, tier, files, opts), maybe_not_built: maybe_not_built})}
    end
  end

  # A failed test that is gone (renamed, or its story removed) leaves its command nothing to run: its file runs whole.
  defp run_planned(%{picked: [_ | _]} = command, toolchain, workspace, deadline, opts) do
    case run_picked_command(command, toolchain, workspace, deadline, opts) do
      %{broken: [_ | _]} -> run_command(command.whole, toolchain, workspace, deadline, opts)
      outcome -> outcome
    end
  end

  defp run_planned(command, toolchain, workspace, deadline, opts), do: run_command(command, toolchain, workspace, deadline, opts)

  @doc "The test files `tier` picks of `files` that this machine does not build (`c:SymphonyElixir.TestRunner.Adapter.built_source/3`), so it cannot run. `opts` as `run/4`'s."
  @spec not_built_here(Toolchain.t(), tier(), [String.t()], keyword()) :: [String.t()]
  def not_built_here(%Toolchain{} = toolchain, tier, files, opts) when tier in @tiers do
    files = if tier == :last_failures, do: Keyword.get(opts, :last_failures, []), else: files

    for runner <- runners(toolchain, opts),
        tier in [:changed, :last_failures],
        file <- picked(runner, files, opts),
        not built_here?(runner, file, opts),
        uniq: true,
        do: file
  end

  @doc """
  The tests the test file `file` (relative to the workspace) declares, read with the reader of the
  runner it is a test file of, on any host: `:unknown` when that reader could not read the file,
  `:whole_file` when its runner has no tests by name (a script's exit status is its one result),
  `:not_a_test_file` when it is no runner's.
  """
  @spec tests_in(Toolchain.t(), String.t(), Path.t()) ::
          {:ok, Adapter.tests()} | :unknown | :whole_file | :not_a_test_file | {:error, File.posix()}
  def tests_in(%Toolchain{} = toolchain, file, workspace) do
    case runner_of(toolchain, file) do
      nil ->
        :not_a_test_file

      runner ->
        with {:ok, source} <- File.read(Path.join(workspace, file)),
             true <- exports?(adapter(runner["tool"]), :tests_in, 2) || :whole_file,
             do: read_tests(runner, file, source)
    end
  end

  defp runner_of(toolchain, file), do: Enum.find(toolchain.tests, &matches?(file, &1["test_files"]))

  @doc "The entry of the toolchain's `tests` whose `test_files` take `file` (the first), on any host; nil when none."
  @spec entry_of(Toolchain.t(), String.t()) :: map() | nil
  def entry_of(%Toolchain{} = toolchain, file), do: runner_of(toolchain, file)

  @doc """
  Runs only some tests of some files: `picked` is each file (relative to the workspace) with those of
  its tests (`t:SymphonyElixir.TestRunner.Adapter.test/0`, as `tests_in/3` gives them) to run, one command a
  file (`c:SymphonyElixir.TestRunner.Adapter.pick/3`), after its runner's `before` steps. `opts` as `run/4`'s.
  The outcome's counts are of the picked tests alone: none is `excluded`, and one with no result is `skipped`.
  `{:error, file, why}` for the first `pick_fault/3`.
  """
  @spec run_picked(Toolchain.t(), [{String.t(), [Adapter.test()]}], keyword()) :: {:ok, outcome()} | {:error, String.t(), String.t()}
  def run_picked(%Toolchain{} = toolchain, picked, opts) do
    workspace = Path.expand(Keyword.fetch!(opts, :workspace))

    with {:ok, commands} <- picked_commands(toolchain, picked, workspace, opts) do
      deadline = System.monotonic_time(:millisecond) + Keyword.get(opts, :timeout_ms, @timeout_ms)

      outcomes = Enum.map(commands, &run_picked_command(&1, toolchain, workspace, deadline, opts))
      {:ok, Map.merge(merge(outcomes), %{not_built_here: [], maybe_not_built: []})}
    end
  end

  defp run_picked_command(command, toolchain, workspace, deadline, opts) do
    outcome = run_command(command, toolchain, workspace, deadline, opts)
    counted_of(outcome, length(command.picked) - length(outcome.tests_without_result))
  end

  @doc """
  Whether a run of the whole test file `file` would be among the files that ran (`ran`): not when it is
  gone, is no runner's on this host, holds no test or may not be built here. It runs nothing. `opts` as
  `run/4`'s.
  """
  @spec counts_as_run?(Toolchain.t(), String.t(), keyword()) :: boolean()
  def counts_as_run?(%Toolchain{} = toolchain, file, opts),
    do: toolchain |> planned(:changed, [file], opts) |> Enum.any?(&(file in &1.tests and file not in &1.maybe_not_built))

  @doc "The first file of `picked` (`run_picked/3`) whose runner cannot run some of its tests alone, or does not run on this host, with why; nil when all can. It runs nothing."
  @spec pick_fault(Toolchain.t(), [{String.t(), [Adapter.test()]}], keyword()) :: {String.t(), String.t()} | nil
  def pick_fault(%Toolchain{} = toolchain, picked, opts) do
    case picked_commands(toolchain, picked, Path.expand(Keyword.fetch!(opts, :workspace)), opts) do
      {:ok, _commands} -> nil
      {:error, file, why} -> {file, why}
    end
  end

  defp picked_commands(toolchain, picked, workspace, opts) do
    Enum.reduce_while(picked, {:ok, []}, fn {file, tests}, {:ok, commands} ->
      case picked_command(toolchain, file, tests, workspace, opts) do
        {:ok, command} -> {:cont, {:ok, commands ++ [command]}}
        {:error, why} -> {:halt, {:error, file, why}}
      end
    end)
  end

  defp picked_command(toolchain, file, tests, workspace, opts) do
    runner = toolchain |> runners(opts) |> Enum.find(&matches?(file, &1["test_files"]))

    with %{} <- runner || {:error, "its runner does not run on a #{Keyword.fetch!(opts, :host)} host"},
         true <- built_here?(runner, file, opts) || {:error, "this host does not build it"},
         adapter = adapter(runner["tool"]),
         path when path != nil <- path_in_dir(runner, file) || {:error, "it is not under its runner's `dir`"},
         {:ok, read} <- tests_in(toolchain, file, workspace),
         {:ok, pick} <- adapter.pick(runner, path, %{read | tests: tests}) do
      {:ok, runner |> command(pick.template, [file], []) |> Map.merge(%{names: pick.names, files: pick.files, arguments: pick.arguments, picked: tests})}
    end
  end

  # A framework counts the tests its filter left out as excluded or skipped, or not at all.
  defp counted_of(%{results: {counts, failures, duration_ms}} = outcome, picked) do
    counts = %{counts | skipped: max(picked - counts.passed - counts.failed, 0), excluded: 0}
    %{outcome | results: {counts, failures, duration_ms}, not_run: []}
  end

  defp counted_of(outcome, _picked), do: outcome

  @doc """
  The test of `files` (relative to the workspace) that `failure` is, with its file, by the name
  `tests_in/3` gives it, or the closer one its results do (`c:SymphonyElixir.TestRunner.Adapter.reported_name/1`);
  nil when the results do not say for certain (`c:SymphonyElixir.TestRunner.Adapter.failed_test/3`).
  """
  @spec failed_test(Toolchain.t(), Adapter.failure(), [String.t()], Path.t()) :: {String.t(), Adapter.test()} | nil
  def failed_test(%Toolchain{} = toolchain, failure, files, workspace) do
    found =
      for file <- files_of_failure(failure, files, toolchain, workspace),
          adapter = adapter(runner_of(toolchain, file)["tool"]),
          exports?(adapter, :failed_test, 3),
          test = adapter.failed_test(failure, file, read_for_failures(toolchain, file, workspace).tests),
          do: {file, by_reported_name(test, failure, adapter)}

    case found do
      [only] -> only
      _none_or_unsure -> nil
    end
  end

  defp by_reported_name(test, failure, adapter),
    do: if(exports?(adapter, :reported_name, 1), do: %{name: adapter.reported_name(failure), line: test.line}, else: test)

  @doc """
  The test of `file` (relative to the workspace) that `name` names, of its `tests` (`tests_in/3`): one of them, or
  one its runner's results named closer (`c:SymphonyElixir.TestRunner.Adapter.named_test/2`); nil when it names none.
  """
  @spec named_test(Toolchain.t(), String.t(), String.t(), [Adapter.test()]) :: Adapter.test() | nil
  def named_test(%Toolchain{} = toolchain, file, name, tests) do
    adapter = adapter(runner_of(toolchain, file)["tool"])
    if exports?(adapter, :named_test, 2), do: adapter.named_test(name, tests), else: Enum.find(tests, &(&1.name == name))
  end

  @doc """
  As `named_test/4`, or the test of the file in `workspace` whose name its runner makes as the tests run
  (`c:SymphonyElixir.TestRunner.Adapter.declared_test/2`); nil when the file declares neither.
  """
  @spec declared_test(Toolchain.t(), String.t(), String.t(), [Adapter.test()], Path.t()) :: Adapter.test() | nil
  def declared_test(%Toolchain{} = toolchain, file, name, tests, workspace) do
    adapter = adapter(runner_of(toolchain, file)["tool"])
    named_test(toolchain, file, name, tests) || (exports?(adapter, :declared_test, 2) && adapter.declared_test(name, File.read!(Path.join(workspace, file)))) || nil
  end

  @doc """
  The failed tests of `outcome`, each its file (relative to the workspace) and its name, for a later run of
  `:last_failures`: only when its results name every one of them for certain, else none. A file whose command
  failed as a whole has none.
  """
  @spec failed_tests(Toolchain.t(), outcome(), Path.t()) :: [{String.t(), String.t()}]
  def failed_tests(%Toolchain{} = toolchain, outcome, workspace) do
    named = Enum.map(outcome.failures, &failed_test(toolchain, &1, outcome.ran, workspace))
    if nil in named, do: [], else: for({file, test} <- named, file not in outcome.broken, uniq: true, do: {file, test.name})
  end

  defp read_for_failures(toolchain, file, workspace) do
    case tests_in(toolchain, file, workspace) do
      {:ok, read} -> read
      _unread -> %{select: :unknown, tests: []}
    end
  end

  # The ones of `files` a failed test is of: the file its results say, else every one its name says. Never by where
  # it failed, which may be a helper in another test file. `[]` when neither tells.
  defp files_of_failure(failure, files, toolchain, workspace) do
    case said_files(failure[:file], files, toolchain) do
      [] -> Enum.filter(files, &test_of?(failure, &1, toolchain, workspace))
      said -> said
    end
  end

  defp said_files(nil, _files, _toolchain), do: []

  defp said_files(said, files, toolchain) do
    case Enum.filter(files, &(path_in_dir(runner_of(toolchain, &1), &1) == said)) do
      [] -> Enum.filter(files, &(String.ends_with?(&1, "/" <> said) or String.ends_with?(said, "/" <> &1)))
      exact -> exact
    end
  end

  defp test_of?(failure, file, toolchain, workspace) do
    adapter = adapter(runner_of(toolchain, file)["tool"])
    read = read_for_failures(toolchain, file, workspace)

    if exports?(adapter, :test_of?, 3),
      do: adapter.test_of?(failure, file, read),
      else: exports?(adapter, :failed_test, 3) and adapter.failed_test(failure, file, read.tests) != nil
  end

  # The files the failures of `command` are of: the ones among those it was given, and the others. A command may
  # run more than it is asked to (`mix cover.changed` runs the tests of every change, `unittest discover` every
  # file): a failure is another test file's only when it is told to be, and of none of the given ones. One that
  # cannot be told may be any of the given files': they all failed, but those whose tests are all known to have passed.
  defp failed_files([], _command, _finished, _toolchain), do: {[], []}

  defp failed_files(failures, %{tests: given} = command, finished, toolchain) do
    failed_names = MapSet.new(failures, & &1.test)
    unsure = Enum.reject(given, &all_passed?(&1, failed_names, command, finished, toolchain))

    found =
      Enum.flat_map(failures, fn failure ->
        with [] <- said_files(failure[:file], given, toolchain),
             [] <- other_file(failure, command, finished, toolchain),
             [] <- files_of_failure(failure, unsure, toolchain, finished.workspace),
             do: unsure
      end)

    {Enum.filter(given, &(&1 in found)), Enum.uniq(found -- given) -- given}
  end

  # Whether the results name every test of the file, and none of those as failed.
  defp all_passed?(file, failed_names, command, finished, toolchain) do
    case reached(command, finished, file) do
      %{tests: [_ | _] = names} -> toolchain |> tests_in(file, finished.workspace) |> all_named?(Enum.reject(names, &(&1 in failed_names)), file, command)
      _not_by_name -> false
    end
  end

  defp other_file(_failure, %{tests: []}, _finished, _toolchain), do: []

  defp other_file(failure, command, %{workspace: workspace} = finished, toolchain) do
    told? = failure[:file] != nil
    path = failure[:file] || (failure.location || "") |> String.split(":") |> hd()
    file = path |> Path.expand(finished.project_dir) |> Path.relative_to(workspace)

    if matches?(file, command.entry["test_files"]) and File.regular?(Path.join(workspace, file)) and
         (told? or test_of?(failure, file, toolchain, workspace)),
       do: [file],
       else: []
  end

  @doc """
  The tests `outcome` did not run of the files it was given, as an event keeps them: nil when they
  are not all named (`t:outcome/0`), or are more than an event holds.
  """
  @spec not_run_of_picked(outcome()) :: [Adapter.test_not_run()] | nil
  def not_run_of_picked(%{counts: nil}), do: nil
  def not_run_of_picked(%{counts: %{skipped: 0, excluded: 0}}), do: nil
  def not_run_of_picked(%{not_run: nil}), do: nil

  def not_run_of_picked(%{not_run: not_run, ran: ran}) do
    picked = for test <- not_run, test.file in ran, do: if(test[:name], do: %{test | name: String.slice(test.name, 0, @name_max)}, else: test)
    if length(picked) <= @named_not_run, do: picked
  end

  @doc """
  The commands `run/4` would run for `tier` and `files`, as the manifest writes them (placeholders
  unbound), in order; none when the tier is empty. `opts` as `run/4`'s (`:workspace`, `:host`,
  `:last_failures`, `:machine`, `:e2e_test_files`); without a workspace no file is read.
  """
  @spec planned_commands(Toolchain.t(), tier(), [String.t()], keyword()) :: [String.t()]
  def planned_commands(%Toolchain{} = toolchain, tier, files, opts) when tier in @tiers,
    do: toolchain |> planned(tier, files, opts) |> Enum.map(& &1.template)

  defp planned(toolchain, tier, files, opts), do: plan(tier, toolchain, runners(toolchain, opts), files, opts)

  defp runners(toolchain, opts) do
    host = Keyword.fetch!(opts, :host)
    Enum.filter(toolchain.tests, &on_host?(&1, host))
  end

  # Each command of a tier: its runner's entry, its name, its template, its reader, the test files
  # and source files it is given, and the names of those files' tests (`:none` to run without them).
  defp plan(:changed, _toolchain, runners, files, opts), do: given_tests(runners, files, opts)

  defp plan(:last_failures, toolchain, runners, _files, opts) do
    failed_files = Keyword.get(opts, :last_failures, [])
    in_part = failed_tests_commands(toolchain, runners, failed_files, opts)
    given_tests(runners, failed_files -- Enum.flat_map(in_part, & &1.tests), opts) ++ in_part
  end

  defp plan(:related, toolchain, runners, files, opts) do
    not_sources = toolchain.ignore ++ Keyword.get(opts, :e2e_test_files, [])
    sources = Enum.reject(files, &(test_file?(toolchain, &1, :any) or matches?(&1, not_sources)))

    for %{"related" => related} = runner <- runners,
        {:ok, dir} <- [ProjectFiles.command_dir(runner)],
        given = Enum.filter(sources, &under_dir?(&1, dir)) ++ helpers(runner, files, opts),
        given != [],
        do: command(runner, related, [], given)
  end

  defp plan(:wider, toolchain, _runners, files, _opts) do
    for wider <- toolchain.wider, matches_when?(wider, files), do: command(wider, wider["run"], [], [])
  end

  # The commands that run only the failed tests of `failed_files`, one for each file whose tests are named and still
  # declared, whose one runner can run them alone. Each keeps the command that runs its file whole (`whole`).
  defp failed_tests_commands(toolchain, runners, failed_files, opts) do
    named = opts |> Keyword.get(:failed_tests, []) |> Enum.group_by(&elem(&1, 0), &elem(&1, 1)) |> Map.take(failed_files)

    if map_size(named) <= @files_run_in_part do
      for {file, names} <- named,
          workspace = Path.expand(Keyword.fetch!(opts, :workspace)),
          {:ok, %{tests: declared}} <- [tests_in(toolchain, file, workspace)],
          tests = Enum.map(names, &named_test(toolchain, file, &1, declared)),
          nil not in tests,
          [whole] <- [given_tests(runners, [file], opts)],
          {:ok, command} <- [picked_command(toolchain, file, tests, workspace, opts)],
          do: %{command | whole: whole}
    else
      []
    end
  end

  # Each runner with some of `files` among its test files and under its dir; a dir it can't read
  # keeps the runner, whose run says why.
  defp given_tests(runners, files, opts) do
    for runner <- runners,
        tests = runner |> picked(files, opts) |> Enum.filter(&built_here?(runner, &1, opts)),
        read = selected(runner, tests, opts),
        {tests, names} = pick(runner, read),
        tests != [],
        do: runner |> command(runner["run"], tests, []) |> Map.merge(%{names: names, maybe_not_built: Enum.filter(tests, &(built_source(runner, &1, opts) == :unknown))})
  end

  # The test files of `files` a runner may run: under its dir, and still in the workspace.
  defp picked(runner, files, opts) do
    workspace = Keyword.get(opts, :workspace)

    for file <- files,
        matches?(file, runner["test_files"]) and in_its_dir?(runner, file),
        workspace == nil or File.regular?(Path.join(workspace, file)),
        do: file
  end

  defp in_its_dir?(runner, file) do
    case ProjectFiles.command_dir(runner) do
      {:ok, dir} -> under_dir?(file, dir)
      {:error, _why} -> true
    end
  end

  defp under_dir?(file, dir), do: ProjectFiles.under_dir([file], dir) != []

  defp built_here?(runner, file, opts), do: not match?({:ok, nil}, built_source(runner, file, opts))

  # The text of a picked test file as this machine builds it, `:unknown` when that cannot be told;
  # `:error` when it is not read.
  defp built_source(runner, file, opts) do
    adapter = adapter(runner["tool"])

    machine = Keyword.get_lazy(opts, :machine, &machine/0)

    with {:ok, workspace} <- Keyword.fetch(opts, :workspace),
         {:ok, source} <- File.read(Path.join(workspace, file)),
         true <- exports?(adapter, :built_source, 3) || {:ok, source},
         built when built != :unknown <- adapter.built_source(path_in_dir(runner, file) || file, source, machine),
         do: {:ok, built}
  end

  defp path_in_dir(runner, file) do
    with {:ok, dir} <- ProjectFiles.command_dir(runner),
         [path] <- ProjectFiles.under_dir([file], dir) do
      path
    else
      _elsewhere -> nil
    end
  end

  defp machine do
    {_family, system} = :os.type()
    [architecture | _rest] = :system_architecture |> :erlang.system_info() |> to_string() |> String.split("-")
    %{os: to_string(system), architecture: Map.get(%{"aarch64" => "arm64", "x86_64" => "amd64"}, architecture, architecture)}
  end

  # What each file's tests are run by, for a runner that picks them by name: their names, `[]` for a
  # helper, `:unknown` when they cannot all be read. A runner that picks by path reads nothing.
  defp selected(runner, files, opts) do
    for file <- files do
      with true <- ProjectFiles.uses?(runner["run"], :test_names),
           {:ok, source} <- built_source(runner, file, opts),
           {:ok, %{select: select} = read} when is_list(select) and (select != [] or read.tests == []) <- read_tests(runner, file, source) do
        {file, select}
      else
        _unread -> {file, :unknown}
      end
    end
  end

  defp pick(runner, read) do
    with_tests = Enum.reject(read, fn {_file, names} -> names == [] end)
    helpers? = length(with_tests) < length(read)
    all = Enum.map(read, &elem(&1, 0))

    cond do
      helpers? and runner["related"] == nil -> {all, :none}
      Enum.any?(with_tests, fn {_file, names} -> names == :unknown end) -> {Enum.map(with_tests, &elem(&1, 0)), :none}
      true -> {Enum.map(with_tests, &elem(&1, 0)), with_tests |> Enum.flat_map(&elem(&1, 1)) |> Enum.uniq()}
    end
  end

  defp helpers(runner, files, opts) do
    tests = runner |> picked(files, opts) |> Enum.filter(&built_here?(runner, &1, opts))
    for {file, []} <- selected(runner, tests, opts), do: file
  end

  defp read_tests(runner, file, source) do
    adapter = adapter(runner["tool"])

    with true <- exports?(adapter, :tests_in, 2) and String.valid?(source),
         path when path != nil <- path_in_dir(runner, file) do
      adapter.tests_in(path, source)
    else
      _unread -> :unknown
    end
  end

  defp matches_when?(entry, files), do: Enum.any?(files, &matches?(&1, entry["when"]))

  defp command(entry, template, tests, sources) do
    adapter = adapter(entry["tool"])
    name = entry["name"] || template

    %{
      entry: entry,
      name: name,
      template: template,
      adapter: adapter,
      tests: tests,
      sources: sources,
      names: :none,
      # What `{files}` is bound to in place of the test files, and what follows the command, for a run of some tests.
      files: nil,
      arguments: [],
      # The tests of its one file it runs, for a run of some tests.
      picked: nil,
      # The command that runs that file whole, for a run of the tests that failed last.
      whole: nil,
      maybe_not_built: []
    }
  end

  defp run_command(command, toolchain, workspace, deadline, opts) do
    report_path = Path.join(Keyword.get(opts, :report_dir) || System.tmp_dir!(), "symphony-run-tests-#{System.unique_integer([:positive])}.xml")
    runner = Keyword.get(opts, :command_runner) || (&Workspace.run_step_command(&1, &2, nil, &3, &4))

    outcome =
      with :ok <- refuse_shell_operator(command),
           {:ok, secrets} <- ProjectFiles.secrets_env(toolchain.secrets ++ Map.get(command.entry, "secrets", []), Keyword.get(opts, :secrets)),
           env = toolchain.env |> Map.merge(Map.get(command.entry, "env", %{})) |> Map.merge(secrets),
           {:ok, dir} <- ProjectFiles.command_dir(command.entry),
           project_dir = workspace |> Path.join(dir) |> Path.expand(),
           tests = ProjectFiles.under_dir(command.tests, dir),
           setup = %{workspace: workspace, project_dir: project_dir, files: tests, report_path: report_path},
           {:ok, argv} <- ProjectFiles.expand(command.template, bindings(command, tests, dir)),
           :ok <- reached(deadline),
           {:ok, service_env} <- start_services(command, deadline, Keyword.get(opts, :start_services)),
           env = Map.merge(service_env, env),
           :ok <- reached(deadline),
           :ok <- run_before(command.entry, workspace, env, runner, deadline),
           :ok <- reached(deadline) do
        started_at = System.os_time(:second)
        started_ms = System.monotonic_time(:millisecond)
        command_line = ProjectFiles.command_line(argv ++ command.arguments ++ report_arguments(command.adapter, setup))
        result = runner.(command_line, project_dir, Map.merge(env, report_environment(command.adapter, setup)), deadline - started_ms)
        elapsed_ms = System.monotonic_time(:millisecond) - started_ms
        finished = Map.merge(setup, %{runner: command.name, command: command_line, started_at: started_at})
        outcome = command_outcome(result, command, finished, elapsed_ms, Keyword.get(opts, :timeout_ms, @timeout_ms))
        finished = finished_with(finished, result)
        {failed, others} = outcome |> outcome_failures() |> failed_files(command, finished, toolchain)

        outcome = %{
          outcome
          | ran: outcome.ran ++ others,
            failed_files: failed ++ others ++ outcome.broken,
            tests_run: tests_run(outcome, command.adapter, finished),
            flaky: flaky_tests(outcome, command.adapter, finished)
        }

        outcome
        |> not_reached(result, command, finished, toolchain)
        |> say_stopped_for_memory(result, command)
        |> keep_output(command_line, printed(result))
      else
        {:error, reason} ->
          unrun(command, reason, "")

        {:not_started, reason} ->
          not_started(command, reason)

        {:failed_before, before, reason, output, :no_result} ->
          command |> unrun(reason, output) |> keep_output(before, output)

        {:failed_before, before, reason, output, status} ->
          command |> failed_command(reason, {output, status}) |> keep_output(before, output)
      end

    report_path |> Path.rootname() |> Kernel.<>("*") |> Path.wildcard() |> Enum.each(&File.rm/1)
    outcome
  end

  defp refuse_shell_operator(%{template: template, entry: entry}) do
    field = if template == entry["related"], do: "related", else: "run"
    problem = ShellOperators.explain(template, field, takes_before?: true)
    if problem, do: {:not_started, problem}, else: :ok
  end

  defp keep_output(outcome, command_line, output) do
    failed? = outcome.errors != [] or outcome_failures(outcome) != []
    printed = %{command: command_line, output: String.replace_invalid(output), failed?: failed?}
    if output == "", do: outcome, else: %{outcome | outputs: [printed]}
  end

  defp printed({:ok, {output, _status}}), do: output
  defp printed({:timeout, output}), do: output
  defp printed({:error, _reason}), do: ""

  defp finished_with(finished, {:ok, {output, status}}), do: Map.merge(finished, %{output: output, exit_status: status})
  defp finished_with(finished, _no_end), do: finished

  # A process killed for memory is why a command failed: its error says so, beside its failed tests when it has some.
  defp say_stopped_for_memory(outcome, {:ok, {output, status}}, command) do
    case MemoryKills.split(output) do
      {_output, nil} ->
        outcome

      {_output, memory} ->
        error = command |> runner_error("stopped for memory: #{memory}", output, :failed) |> Map.merge(%{exit_status: status, stopped_for_memory: true})
        %{outcome | errors: [error | Enum.reject(outcome.errors, &(&1.ended == :failed))]}
    end
  end

  defp say_stopped_for_memory(outcome, _no_end, _command), do: outcome

  # Takes what a command that did not pass is not known to have reached out of what passed.
  defp not_reached(%{results: {_counts, _failures, _duration_ms}} = outcome, {:ok, {output, status}}, command, finished, toolchain) when status != 0 do
    {files, tests} = if command.picked, do: {[], tests_not_reached(outcome, command, finished)}, else: {files_not_reached(outcome, command, finished, toolchain), []}

    case files ++ Enum.map(tests, fn {file, test} -> "#{file}: #{test.name}" end) do
      [] ->
        outcome

      named ->
        reason = "the command ended with exit status #{status}, and its results do not show that it reached #{Enum.join(named, ", ")}"
        error = command |> runner_error(reason, output, :no_result) |> Map.put(:exit_status, status)
        %{outcome | ran: outcome.ran -- files, files_without_result: files, tests_without_result: tests, errors: outcome.errors ++ [error]}
    end
  end

  defp not_reached(outcome, _result, _command, _finished, _toolchain), do: outcome

  defp files_not_reached(outcome, command, finished, toolchain) do
    Enum.reject(outcome.ran -- outcome.failed_files, fn file ->
      case reached(command, finished, file) do
        :all -> true
        %{file?: true} -> true
        %{tests: names} -> all_named?(tests_in(toolchain, file, finished.workspace), names, file, command)
      end
    end)
  end

  # Every test of the file the runner runs is one its results name: none can be told when some are left out.
  defp all_named?({:ok, %{tests: [_ | _] = tests} = read}, names, file, command) when not is_map_key(read, :left_out) do
    runs = Enum.filter(tests, &match?({:ok, _pick}, command.adapter.pick(command.entry, file, %{read | tests: [&1]})))
    runs -- named_tests(names, file, tests, command.adapter) == []
  end

  defp all_named?(_unsure, _names, _file, _command), do: false

  defp tests_not_reached(%{broken: [_ | _]}, _command, _finished), do: []

  defp tests_not_reached(outcome, %{tests: [file], picked: picked, adapter: adapter} = command, finished) do
    failed = Enum.map(outcome_failures(outcome), &failed_by(&1, file, picked, adapter))

    # A failure that is none of them for certain may be any of them: they all failed.
    case if(nil in failed, do: :all, else: reached(command, finished, file)) do
      :all -> []
      %{tests: names} -> for test <- picked -- (failed ++ named_tests(names, file, picked, adapter)), do: {file, test}
    end
  end

  defp failed_by(_failure, _file, [only], _adapter), do: only
  defp failed_by(failure, file, picked, adapter), do: if(exports?(adapter, :failed_test, 3), do: adapter.failed_test(failure, file, picked))

  # A reader names a test that passed as it names one that failed.
  defp named_tests(names, file, tests, adapter),
    do: for(name <- names, test = adapter.failed_test(%{test: name, location: nil, lines: []}, file, tests), do: test)

  defp reached(%{adapter: adapter} = command, finished, file) do
    if exports?(adapter, :reached, 2), do: adapter.reached(finished, path_in_dir(command.entry, file)), else: %{file?: false, tests: []}
  end

  defp outcome_failures(%{results: {_counts, failures, _duration_ms}}), do: failures
  defp outcome_failures(_no_results), do: []

  defp tests_run(%{results: {_counts, _failures, _duration_ms}}, adapter, finished), do: if(exports?(adapter, :tests_run, 1), do: adapter.tests_run(finished), else: [])
  defp tests_run(_no_results, _adapter, _finished), do: []

  defp flaky_tests(%{results: {_counts, _failures, _duration_ms}}, adapter, finished), do: if(exports?(adapter, :flaky_tests, 1), do: adapter.flaky_tests(finished), else: [])
  defp flaky_tests(_no_results, _adapter, _finished), do: []

  defp reached(deadline) do
    if System.monotonic_time(:millisecond) < deadline,
      do: :ok,
      else: {:error, "not reached: the time for the tests ran out before it started"}
  end

  defp bindings(command, tests, dir) do
    bindings = %{files: command.files || tests, sources: ProjectFiles.under_dir(command.sources, dir)}
    if exports?(command.adapter, :tests_in, 2), do: Map.put(bindings, :test_names, command.names), else: bindings
  end

  defp report_arguments(adapter, setup), do: if(exports?(adapter, :report_arguments, 1), do: adapter.report_arguments(setup), else: [])

  defp report_environment(adapter, setup), do: if(exports?(adapter, :report_environment, 1), do: adapter.report_environment(setup), else: %{})

  defp exports?(adapter, function, arity), do: Code.ensure_loaded?(adapter) and function_exported?(adapter, function, arity)

  defp start_services(_command, _deadline, nil), do: {:ok, %{}}

  defp start_services(command, deadline, start_services),
    do: start_services.(command.entry, command.tests ++ command.sources, max(deadline - System.monotonic_time(:millisecond), 1))

  # A runner's `before` steps, in order, each from its own `dir` (default the workspace, never the
  # runner's), with the runner's `env` and the step's own.
  defp run_before(entry, workspace, env, runner, deadline) do
    Enum.reduce_while(Map.get(entry, "before", []), :ok, fn step, :ok ->
      case run_before_step(step, workspace, env, runner, deadline) do
        :ok -> {:cont, :ok}
        not_run -> {:halt, not_run}
      end
    end)
  end

  defp run_before_step(step, workspace, env, runner, deadline) do
    with {:ok, dir} <- ProjectFiles.command_dir(step) do
      step_dir = workspace |> Path.join(dir) |> Path.expand()

      case runner.(step["run"], step_dir, Map.merge(env, Map.get(step, "env", %{})), max(deadline - System.monotonic_time(:millisecond), 1)) do
        {:ok, {_output, 0}} -> :ok
        {:ok, {output, status}} -> {:failed_before, step["run"], "`#{step["run"]}` #{failed_before(output, status)}", output, status}
        {:timeout, output} -> {:failed_before, step["run"], "`#{step["run"]}` stopped before the tests with no result", output, :no_result}
        {:error, reason} -> {:failed_before, step["run"], "`#{step["run"]}` could not run: #{FailureCause.describe(reason)}", "", :no_result}
      end
    end
  end

  defp failed_before(output, status) do
    case MemoryKills.split(output) do
      {_output, nil} -> "failed before the tests (exit status #{status})"
      {_output, memory} -> "was stopped for memory before the tests: #{memory}"
    end
  end

  # Exit status 127 is the shell's own "no such program". Otherwise the results a framework's reader
  # parsed win: a failing test whose output says "command not found" is still a failing test. Only
  # without them (no reader, or nothing read) does a package manager's "no such command" mean the
  # tests did not run.
  defp command_outcome({:ok, {_output, 127} = ended}, command, _finished, _elapsed_ms, _timeout_ms), do: missing_tool(ended, command)

  defp command_outcome({:ok, {output, status} = ended}, command, finished, elapsed_ms, _timeout_ms) do
    read = command.adapter.read_results(Map.merge(finished, %{output: output, exit_status: status}))

    cond do
      command.adapter != ExitStatus and match?({:ok, _results}, read) ->
        read_outcome(read, ended, command, finished, elapsed_ms)

      ProjectFiles.tool_missing?(output, status) ->
        missing_tool(ended, command)

      true ->
        read_outcome(read, ended, command, finished, elapsed_ms)
    end
  end

  defp command_outcome({:timeout, output}, command, _finished, _elapsed_ms, timeout_ms),
    do: unrun(command, "stopped after #{ceil(timeout_ms / 1000)} s with no result", output)

  defp command_outcome({:error, reason}, command, _finished, _elapsed_ms, _timeout_ms), do: unrun(command, "could not run: #{FailureCause.describe(reason)}", "")

  defp missing_tool({output, status}, command), do: unrun(command, "not installed on this host (exit status #{status})", output)

  defp read_outcome(read, {output, status}, command, finished, elapsed_ms) do
    case read do
      _read when status == 0 and (read == :none or elem(elem(read, 1), 0) == @no_tests) ->
        passed_with_no_test(read, output, command, finished)

      {:ok, {counts, failures, duration_ms}} ->
        outcome = results_outcome(command, {counts, failures, duration_ms || elapsed_ms}, {output, status})
        %{outcome | not_run: not_run(counts, output, command.adapter, finished)}

      :none ->
        failed_command(command, "the tests did not run (exit status #{status})", {output, status}, @no_tests, elapsed_ms)
    end
  end

  defp results_outcome(command, {%{failed: 0} = counts, _failures, duration_ms}, {output, status}) when status != 0 do
    if coverage_gap?(command, output, status) do
      %{ended(command, {counts, [], duration_ms}) | errors: [coverage_gap_error(command, status, output)]}
    else
      reason = "the command ended with exit status #{status} and no failing test"
      failed_command(command, reason, {output, status}, counts, duration_ms)
    end
  end

  defp results_outcome(command, {counts, failures, duration_ms}, {_output, status}),
    do: ended(command, {counts, unsteady(failures, status), duration_ms})

  # What a coverage check prints of a gap: `mix cover.changed`, `mix test --cover`, Vitest, Jest and their like.
  @names_coverage_gap ~r/\bcoverage\b.*\b(?:below|under|less than|threshold|not met|not meet)\b|\bthreshold\b.*\bcoverage\b|\d%, uncovered:/i

  # A runner whose `coverage` is on fails on a gap only when it says so and ended by itself: its exit status
  # alone may be a crash's. A run of some tests of a file checks no coverage.
  defp coverage_gap?(%{picked: nil, entry: %{"coverage" => true}}, output, status), do: status < 128 and Regex.match?(@names_coverage_gap, String.replace(output, @ansi, ""))
  defp coverage_gap?(_command, _output, _status), do: false

  # Given test files, a command that passed ran some of their tests: one that ran none went wrong,
  # unless none of those files is sure to have a test the command runs (a Go file of benchmarks, one
  # behind a build condition).
  defp passed_with_no_test(read, output, command, finished) do
    note = if read == :none, do: :no_results, else: :no_tests

    if Enum.all?(command.tests -- command.maybe_not_built, &nothing_to_run?(command.entry, &1, finished.workspace)),
      do: %{ended(command, nil) | ran: [], notes: [note]},
      else: failed_command(command, "the command passed and ran no test of the test files it was given", {output, 0})
  end

  defp nothing_to_run?(runner, file, workspace) do
    match?({:ok, %{select: []}}, with({:ok, source} <- File.read(Path.join(workspace, file)), do: read_tests(runner, file, source)))
  end

  defp not_run(%{skipped: 0, excluded: 0}, _output, _adapter, _finished), do: []

  defp not_run(_counts, output, adapter, finished) do
    tests =
      cond do
        exports?(adapter, :tests_not_run, 2) -> adapter.tests_not_run(output, finished.project_dir)
        exports?(adapter, :tests_not_run, 1) -> adapter.tests_not_run(output)
        true -> []
      end

    if tests != [], do: Enum.map(tests, &%{&1 | file: finished.project_dir |> Path.join(&1.file) |> Path.relative_to(finished.workspace)})
  end

  # A failure read from a command that still passed: the runner ran it again, alone, and it passed then
  # (`mix cover.changed`). It stays a failure; it is marked `unsteady`, so its step says so.
  defp unsteady(failures, 0), do: Enum.map(failures, &Map.put(&1, :unsteady, true))
  defp unsteady(failures, _status), do: failures

  # With every test passed, a coverage gap is why such a command failed (`t:runner_error/0`).
  defp coverage_gap_error(command, status, output) do
    command
    |> runner_error("every test passed, and the runner's coverage check of what changed failed (exit status #{status})", output, :failed)
    |> Map.merge(%{coverage_gap: true, exit_status: status, lines: last_error_lines(output)})
  end

  @doc """
  The last lines the runners whose coverage check of what changed failed printed (`coverage_gap`
  on their error, `t:runner_error/0`), at most `limit` as an event keeps them, in order: what names the modules below
  100% and their uncovered lines. `[]` when no coverage check failed.
  """
  @spec coverage_gap_lines(outcome(), pos_integer()) :: [String.t()]
  def coverage_gap_lines(%{errors: errors}, limit) do
    errors |> Enum.filter(&Map.get(&1, :coverage_gap, false)) |> Enum.flat_map(& &1.lines) |> Enum.take(-limit) |> Enum.map(&SecretRedaction.first_characters(&1, @name_max))
  end

  # What a command that ended with `results` says, before what is particular to how it ended.
  defp ended(command, results) do
    nothing = Map.new([:failed_files, :broken, :files_without_result, :tests_without_result, :tests_run, :errors, :notes, :not_run, :flaky, :outputs], &{&1, []})
    Map.merge(nothing, %{results: results, ran: command.tests -- command.maybe_not_built})
  end

  defp unrun(command, reason, output) do
    without_result = command.tests -- command.maybe_not_built
    error = runner_error(command, reason, output, :no_result)
    %{ended(command, nil) | ran: [], files_without_result: without_result, errors: [error]}
  end

  # The manifest's command is at fault, not the host: one failed test, as a command that failed as a whole.
  defp not_started(command, reason) do
    error = runner_error(command, reason, "", :failed)
    %{ended(command, {%{@no_tests | failed: 1}, [], 0}) | broken: command.tests, errors: [error]}
  end

  # A command that failed as a whole is one failed test, beside the `counts` it reached.
  defp failed_command(command, reason, {output, status}, counts \\ @no_tests, duration_ms \\ 0) do
    error = command |> runner_error(reason, output, :failed) |> Map.put(:exit_status, status)
    %{ended(command, {%{counts | failed: counts.failed + 1}, [], duration_ms}) | broken: command.tests, errors: [error]}
  end

  defp runner_error(command, reason, output, ended), do: %{runner: command.name, reason: reason, lines: error_lines(output), ended: ended}

  defp merge(outcomes) do
    {counts, failures, duration_ms} =
      case outcomes |> Enum.map(& &1.results) |> Enum.reject(&is_nil/1) |> merge_results() do
        {:ok, results} -> results
        :none -> {nil, [], 0}
      end

    %{
      counts: counts,
      failures: failures,
      duration_ms: duration_ms,
      ran: Enum.flat_map(outcomes, & &1.ran),
      failed_files: Enum.flat_map(outcomes, & &1.failed_files),
      broken: Enum.flat_map(outcomes, & &1.broken),
      files_without_result: Enum.flat_map(outcomes, & &1.files_without_result),
      tests_without_result: Enum.flat_map(outcomes, & &1.tests_without_result),
      tests_run: Enum.flat_map(outcomes, & &1.tests_run),
      errors: Enum.flat_map(outcomes, & &1.errors),
      notes: Enum.flat_map(outcomes, & &1.notes),
      not_run: merge_not_run(Enum.map(outcomes, & &1.not_run)),
      flaky: Enum.flat_map(outcomes, & &1.flaky),
      outputs: Enum.flat_map(outcomes, & &1.outputs)
    }
  end

  defp merge_not_run(not_run), do: if(nil in not_run, do: nil, else: Enum.concat(not_run))

  @doc "`results`, merged: the counts and the durations summed (nil when none says one), the failures in order; `:none` when there are none."
  @spec merge_results([Adapter.results()]) :: {:ok, Adapter.results()} | :none
  def merge_results([]), do: :none

  def merge_results(results) do
    counts = results |> Enum.map(&elem(&1, 0)) |> Enum.reduce(&Map.merge(&1, &2, fn _key, left, right -> left + right end))
    durations = results |> Enum.map(&elem(&1, 2)) |> Enum.reject(&is_nil/1)
    {:ok, {counts, Enum.flat_map(results, &elem(&1, 1)), if(durations == [], do: nil, else: Enum.sum(durations))}}
  end

  @doc """
  The failed tests the output of a command names, as the adapters read their own framework's
  output (`c:SymphonyElixir.TestRunner.Adapter.failures_in_output/1`), each once, in order. For a
  command Symphony did not build, which leaves no report: a machine step's. `[]` when no adapter
  reads a failure in it.
  """
  @spec failures_in_output(String.t()) :: [Adapter.failure()]
  def failures_in_output(output) when is_binary(output) do
    plain = String.replace(output, @ansi, "")

    @adapters
    |> Enum.filter(&exports?(&1, :failures_in_output, 1))
    |> Enum.flat_map(& &1.failures_in_output(plain))
    |> Enum.uniq_by(& &1.test)
  end

  @doc """
  The lines that name `failures` at the end of a command's output: each failed test with where and
  why, then one line that counts and names them, so the last line says what failed. Empty when
  there are none.
  """
  @spec failures_block([Adapter.failure()]) :: String.t()
  def failures_block([]), do: ""

  def failures_block(failures) do
    listed =
      Enum.map_join(failures, "", fn failure ->
        where = if failure.location, do: " (#{failure.location})", else: ""
        "- #{failure.test}#{where}\n" <> Enum.map_join(failure.lines, "", &"    #{&1}\n")
      end)

    names = failures |> Enum.take(@named_failures) |> Enum.map_join(", ", & &1.test)
    more = if length(failures) > @named_failures, do: " and #{length(failures) - @named_failures} more", else: ""
    "\nFailed tests, read from the command's output:\n#{listed}#{length(failures)} test(s) failed: #{names}#{more}\n"
  end

  @doc "All that the commands of `outcome` with a failure or an error printed, each after its `$ <command>` line; nil when they printed nothing."
  @spec whole_failed_output(outcome()) :: String.t() | nil
  def whole_failed_output(%{outputs: outputs}), do: outputs |> Enum.filter(& &1.failed?) |> join_outputs()

  @doc "All that the commands of `outcome` printed, passed or failed, as `whole_failed_output/1` gives it."
  @spec whole_output(outcome()) :: String.t() | nil
  def whole_output(%{outputs: outputs}), do: join_outputs(outputs)

  defp join_outputs([]), do: nil
  defp join_outputs(outputs), do: Enum.map_join(outputs, "\n", &"$ #{&1.command}\n#{&1.output}\n")

  @doc """
  The lines of `output` that say something, colours and blank lines left out: at most #{@error_line_limit}, its first
  and its last with a line between them that says how many were left out (`SymphonyElixir.CommandOutput`).
  """
  @spec error_lines(String.t()) :: [String.t()]
  def error_lines(output), do: output |> printed_lines() |> CommandOutput.keep_head_and_tail_lines(@error_line_limit)

  @doc "The last #{@error_line_limit} lines of `output` that say something, for a tool known to end with why it failed."
  @spec last_error_lines(String.t()) :: [String.t()]
  def last_error_lines(output), do: output |> printed_lines() |> Enum.take(-@error_line_limit)

  @doc "The lines of `output` that say something: colours and blank lines left out."
  @spec printed_lines(String.t()) :: [String.t()]
  def printed_lines(output) do
    output
    |> String.replace(@ansi, "")
    |> String.split(["\r\n", "\n"])
    |> Enum.map(&String.trim_trailing/1)
    |> Enum.reject(&(String.trim(&1) == ""))
  end
end
