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
  - `:last_failures`: the same with the test files the last run failed (`:last_failures`);
  - `:related`: each runner's `related` command on the changed files that are no runner's test
    files, not ignored and under its `dir`;
  - `:wider`: each of the toolchain's `wider` runs whose `when` matched a changed file.

  A tier with nothing to run is `{:empty, tier}`. A runner's command runs in its `dir` (default the
  workspace) with the toolchain's and its own `env`, after its `before` steps. Its placeholders
  are bound (`SymphonyElixir.RepoManifest.Command`): `{files}` its test files, `{sources}` the
  source files, both relative to its `dir`, and `{test_names}` the names its reader gives those test
  files, when it gives any. The reader's report arguments are added after it. A command that did
  not run is an error, never a failed test: the host lacks its tool (exit status 127, or a package
  manager that finds no such command), it timed out or could not start, or the time was up before
  it started (it is not reached).
  """

  alias SymphonyElixir.ProjectFiles
  alias SymphonyElixir.QaAgent.Selection
  alias SymphonyElixir.RepoManifest.Toolchain
  alias SymphonyElixir.TestRunner.{Adapter, ExitStatus, ExUnit, GoTest, Gradle, Jest, SwiftPackage, Vitest}
  alias SymphonyElixir.Workspace

  @timeout_ms 600_000
  @error_line_limit 40
  @named_failures 5
  @adapters [ExUnit, Gradle, SwiftPackage, GoTest, Vitest, Jest, ExitStatus]
  @tiers [:last_failures, :changed, :related, :wider]
  @ansi ~r/\e\[[0-9;]*[A-Za-z]/

  @typedoc "Which tests a run runs (see the moduledoc)."
  @type tier :: :last_failures | :changed | :related | :wider

  @typedoc """
  A command that reached no results: its runner's name, why, the last lines it printed, and how it
  ended (`ended`): `:failed` when the code may be at fault (a `before` step or the command exited
  non-zero with no failing test read), `:no_result` when it is not (the command timed out, its tool
  is missing, it could not run or start).
  """
  @type runner_error :: %{runner: String.t(), reason: String.t(), lines: [String.t()], ended: :failed | :no_result}

  @typedoc """
  What a run says, merged over its commands: the counts (nil when none reached results), the
  failures, the duration in milliseconds, the files the commands that reached results were given
  (`ran`), and the commands that did not or that failed with no failing test (`errors`).
  """
  @type outcome :: %{
          counts: Adapter.counts() | nil,
          failures: [Adapter.failure()],
          duration_ms: non_neg_integer(),
          ran: [String.t()],
          errors: [runner_error()]
        }

  @typedoc "Runs a shell command in a directory with an environment and a timeout, as `SymphonyElixir.Workspace.run_step_command/5`."
  @type command_runner :: (String.t(), Path.t(), map(), pos_integer() -> command_result())

  @type command_result :: {:ok, {String.t(), integer()}} | {:timeout, String.t()} | {:error, term()}

  @doc "How long one `run/4` may take, in milliseconds."
  @spec timeout_ms() :: pos_integer()
  def timeout_ms, do: @timeout_ms

  @doc "The results reader of the manifest's `tool`: the one whose `name/0` it is, else `SymphonyElixir.TestRunner.ExitStatus`."
  @spec adapter(String.t() | nil) :: module()
  def adapter(tool), do: Enum.find(@adapters, ExitStatus, &(&1.name() == tool))

  @doc """
  Whether `file` (relative to the workspace) is a test file of one of the toolchain's runners on
  `host` (`:linux` or `:macos`, default the toolchain's; `:any` for every runner).
  """
  @spec test_file?(Toolchain.t(), String.t(), :linux | :macos | :any | nil) :: boolean()
  def test_file?(%Toolchain{} = toolchain, file, host \\ nil) do
    toolchain.tests
    |> Enum.filter(&(host == :any or on_host?(&1, host || toolchain.host)))
    |> Enum.any?(&matches?(file, &1["test_files"]))
  end

  defp on_host?(entry, host), do: Atom.to_string(host) in Map.get(entry, "hosts", [Atom.to_string(host)])

  defp matches?(file, globs), do: Enum.any?(globs || [], &Selection.glob_match?(file, &1))

  @doc """
  Runs `tier` for `files` (relative to the workspace), see the moduledoc. `opts`: `:workspace`
  (required), `:host` (default the toolchain's), `:last_failures` (the test files the last run
  failed, for `:last_failures`), `:timeout_ms` (for all the commands, default `timeout_ms/0`), `:command_runner` (`t:command_runner/0`, default the workspace's
  step command runner), `:report_dir`, where report files are written and removed (default the
  system's temporary directory), and `:secrets`, which reads the value of a secret the toolchain or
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
        {:ok, commands |> Enum.map(&run_command(&1, toolchain, workspace, deadline, opts)) |> merge()}
    end
  end

  @doc """
  The files of `outcome` that ran with a failure of their own: a failure's `file:line` names its
  file (relative to the runner's directory, or to the workspace); the failures of a run given one
  file are that file's.
  """
  @spec failed_files(outcome()) :: [String.t()]
  def failed_files(%{ran: [only], failures: [_ | _]}), do: [only]
  def failed_files(%{ran: ran, failures: failures}), do: Enum.filter(ran, fn file -> Enum.any?(failures, &names_file?(&1.location, file)) end)

  defp names_file?(nil, _file), do: false

  defp names_file?(location, file) do
    path = location |> String.split(":") |> hd()
    path != "" and (String.ends_with?(file, "/" <> path) or String.ends_with?(path, "/" <> file) or path == file)
  end

  @doc """
  The commands `run/4` would run for `tier` and `files`, as the manifest writes them (placeholders
  unbound), in order; none when the tier is empty. `opts` as `run/4`'s (`:host`, `:last_failures`).
  """
  @spec planned_commands(Toolchain.t(), tier(), [String.t()], keyword()) :: [String.t()]
  def planned_commands(%Toolchain{} = toolchain, tier, files, opts) when tier in @tiers,
    do: toolchain |> planned(tier, files, opts) |> Enum.map(& &1.template)

  defp planned(toolchain, tier, files, opts) do
    host = Keyword.get(opts, :host) || toolchain.host
    plan(tier, toolchain, Enum.filter(toolchain.tests, &on_host?(&1, host)), files, opts)
  end

  # Each command of a tier: its runner's entry, its name, its template, its reader, and the test
  # files and source files it is given.
  defp plan(:changed, _toolchain, runners, files, _opts), do: given_tests(runners, files)
  defp plan(:last_failures, _toolchain, runners, _files, opts), do: given_tests(runners, Keyword.get(opts, :last_failures, []))

  defp plan(:related, toolchain, runners, files, _opts) do
    sources = Enum.reject(files, &(test_file?(toolchain, &1, :any) or matches?(&1, toolchain.ignore)))

    for %{"related" => related} = runner <- runners,
        {:ok, dir} <- [ProjectFiles.command_dir(runner)],
        under_dir = Enum.filter(sources, &(dir == "." or String.starts_with?(&1, dir <> "/"))),
        under_dir != [],
        do: command(runner, related, [], under_dir)
  end

  defp plan(:wider, toolchain, _runners, files, _opts) do
    for wider <- toolchain.wider, matches_when?(wider, files), do: command(wider, wider["run"], [], [])
  end

  # Each runner with some of `files` among its test files and under its dir; a dir it can't read
  # keeps the runner, whose run says why.
  defp given_tests(runners, files) do
    for runner <- runners,
        tests = Enum.filter(files, &matches?(&1, runner["test_files"])),
        tests != [] and under_its_dir?(runner, tests),
        do: command(runner, runner["run"], tests, [])
  end

  defp under_its_dir?(runner, tests) do
    case ProjectFiles.command_dir(runner) do
      {:ok, dir} -> ProjectFiles.under_dir(tests, dir) != []
      {:error, _why} -> true
    end
  end

  defp matches_when?(entry, files), do: Enum.any?(files, &matches?(&1, entry["when"]))

  defp command(entry, template, tests, sources) do
    adapter = adapter(entry["tool"])
    %{entry: entry, name: entry["name"] || template, template: template, adapter: adapter, tests: tests, sources: sources}
  end

  defp run_command(command, toolchain, workspace, deadline, opts) do
    report_path = Path.join(Keyword.get(opts, :report_dir) || System.tmp_dir!(), "symphony-run-tests-#{System.unique_integer([:positive])}.xml")
    runner = Keyword.get(opts, :command_runner) || (&Workspace.run_step_command(&1, &2, nil, &3, &4))

    outcome =
      with {:ok, secrets} <- ProjectFiles.secrets_env(toolchain.secrets ++ Map.get(command.entry, "secrets", []), Keyword.get(opts, :secrets)),
           env = toolchain.env |> Map.merge(Map.get(command.entry, "env", %{})) |> Map.merge(secrets),
           {:ok, dir} <- ProjectFiles.command_dir(command.entry),
           project_dir = workspace |> Path.join(dir) |> Path.expand(),
           setup = %{workspace: workspace, project_dir: project_dir, report_path: report_path},
           tests = ProjectFiles.under_dir(command.tests, dir),
           {:ok, argv} <- ProjectFiles.expand(command.template, bindings(command, tests, dir, project_dir)),
           :ok <- reached(deadline),
           :ok <- run_before(command.entry, project_dir, env, runner, deadline),
           :ok <- reached(deadline) do
        started_at = System.os_time(:second)
        started_ms = System.monotonic_time(:millisecond)
        command_line = ProjectFiles.command_line(argv ++ report_arguments(command.adapter, setup))
        result = runner.(command_line, project_dir, env, deadline - started_ms)
        elapsed_ms = System.monotonic_time(:millisecond) - started_ms
        finished = Map.merge(setup, %{runner: command.name, files: tests, started_at: started_at})
        command_outcome(result, command, finished, elapsed_ms, Keyword.get(opts, :timeout_ms, @timeout_ms))
      else
        {:error, reason} -> unrun(command, reason, "")
        {:failed_before, reason, output, ended} -> unrun(command, reason, output, ended)
      end

    report_path |> Path.rootname() |> Kernel.<>("*") |> Path.wildcard() |> Enum.each(&File.rm/1)
    outcome
  end

  defp reached(deadline) do
    if System.monotonic_time(:millisecond) < deadline,
      do: :ok,
      else: {:error, "not reached: the time for the tests ran out before it started"}
  end

  defp bindings(command, tests, dir, project_dir) do
    bindings = %{files: tests, sources: ProjectFiles.under_dir(command.sources, dir)}

    if exports?(command.adapter, :test_names, 2),
      do: Map.put(bindings, :test_names, command.adapter.test_names(tests, project_dir)),
      else: bindings
  end

  defp report_arguments(adapter, setup), do: if(exports?(adapter, :report_arguments, 1), do: adapter.report_arguments(setup), else: [])

  defp exports?(adapter, function, arity), do: Code.ensure_loaded?(adapter) and function_exported?(adapter, function, arity)

  # A runner's `before` steps, in order, from its directory, with its `env` and the step's own.
  defp run_before(entry, project_dir, env, runner, deadline) do
    Enum.reduce_while(Map.get(entry, "before", []), :ok, fn step, :ok ->
      step_env = Map.merge(env, Map.get(step, "env", %{}))

      case runner.(step["run"], project_dir, step_env, max(deadline - System.monotonic_time(:millisecond), 1)) do
        {:ok, {_output, 0}} -> {:cont, :ok}
        {:ok, {output, status}} -> {:halt, {:failed_before, "`#{step["run"]}` failed before the tests (exit status #{status})", output, :failed}}
        {:timeout, output} -> {:halt, {:failed_before, "`#{step["run"]}` stopped before the tests with no result", output, :no_result}}
        {:error, reason} -> {:halt, {:failed_before, "`#{step["run"]}` could not run: #{inspect(reason)}", "", :no_result}}
      end
    end)
  end

  # Exit status 127 is the shell's own "no such program". Otherwise the results a framework's reader
  # parsed win: a failing test whose output says "command not found" is still a failing test. Only
  # without them (no reader, or nothing read) does a package manager's "no such command" mean the
  # tests did not run.
  defp command_outcome({:ok, {_output, 127} = ended}, command, _finished, _elapsed_ms, _timeout_ms), do: missing_tool(ended, command)

  defp command_outcome({:ok, {output, status} = ended}, command, finished, elapsed_ms, _timeout_ms) do
    read = command.adapter.read_results(Map.merge(finished, %{output: output, exit_status: status}))

    cond do
      command.adapter != ExitStatus and match?({:ok, _results}, read) -> read_outcome(read, ended, command, elapsed_ms)
      ProjectFiles.tool_missing?(output, status) -> missing_tool(ended, command)
      true -> read_outcome(read, ended, command, elapsed_ms)
    end
  end

  defp command_outcome({:timeout, output}, command, _finished, _elapsed_ms, timeout_ms),
    do: unrun(command, "stopped after #{ceil(timeout_ms / 1000)} s with no result", output)

  defp command_outcome({:error, reason}, command, _finished, _elapsed_ms, _timeout_ms), do: unrun(command, "could not run: #{inspect(reason)}", "")

  defp missing_tool({output, status}, command), do: unrun(command, "not installed on this host (exit status #{status})", output)

  defp read_outcome(read, {output, status}, command, elapsed_ms) do
    case read do
      {:ok, {counts, failures, duration_ms}} ->
        error =
          if status != 0 and counts.failed == 0,
            do: [runner_error(command, no_failing_test_reason(command, status), output, :failed)],
            else: []

        %{results: {counts, unsteady(failures, status), duration_ms || elapsed_ms}, ran: command.tests ++ command.sources, errors: error}

      :none ->
        unrun(command, "the tests did not run (exit status #{status})", output, :failed)
    end
  end

  # A failure read from a command that still passed: the runner ran it again, alone, and it passed then
  # (`mix cover.changed`). It stays a failure; it is marked `unsteady`, so its step says so.
  defp unsteady(failures, 0), do: Enum.map(failures, &Map.put(&1, :unsteady, true))
  defp unsteady(failures, _status), do: failures

  # A runner whose `coverage` is on also fails on a coverage gap of what changed: with every test
  # passed, that is what its exit status says.
  defp no_failing_test_reason(%{entry: %{"coverage" => true}}, status),
    do: "every test passed, and the runner's coverage check of what changed failed (exit status #{status})"

  defp no_failing_test_reason(_command, status), do: "the command ended with exit status #{status} and no failing test"

  defp unrun(command, reason, output, ended \\ :no_result), do: %{results: nil, ran: [], errors: [runner_error(command, reason, output, ended)]}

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
      errors: Enum.flat_map(outcomes, & &1.errors)
    }
  end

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
    "\nFailed tests, read from the output above:\n#{listed}#{length(failures)} test(s) failed: #{names}#{more}\n"
  end

  @doc "The last #{@error_line_limit} lines of `output` that say something: colours and blank lines left out."
  @spec error_lines(String.t()) :: [String.t()]
  def error_lines(output) do
    output
    |> String.replace(@ansi, "")
    |> String.split(["\r\n", "\n"])
    |> Enum.map(&String.trim_trailing/1)
    |> Enum.reject(&(String.trim(&1) == ""))
    |> Enum.take(-@error_line_limit)
  end
end
