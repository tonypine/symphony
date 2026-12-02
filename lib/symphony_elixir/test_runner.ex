defmodule SymphonyElixir.TestRunner do
  @moduledoc """
  Runs some test files of a repository's workspace with the frameworks their projects use, for the
  `run_tests` agent tool (`SymphonyElixir.AgentTools.RunTests`).

  A repository may hold several projects (Symphony: Elixir at the root, a Swift package in
  `macos/`). `group_by_project/3` finds each file's project, the nearest directory at or above it,
  up to the workspace, whose marker one of the repository's adapters (`adapters/1`,
  `SymphonyElixir.TestRunner.Adapter`) knows (`SymphonyElixir.ProjectFiles`), and groups the files
  by adapter and project. `run/3`
  runs each group's one command in its project directory and merges what the groups' results say.

  The adapters are found by detection only. `adapters/1` takes the repository, the seam where a
  later per-repository setting would name them.
  """

  alias SymphonyElixir.ProjectFiles
  alias SymphonyElixir.TestRunner.{Adapter, ExUnit, GoTest, Gradle, Jest, SwiftPackage, Vitest}
  alias SymphonyElixir.Workspace

  @timeout_ms 600_000
  @error_line_limit 40
  @named_failures 5
  # In a directory holding more than one marker, the first adapter here wins: a package that lists
  # both runners is a Vitest one.
  @adapters [ExUnit, Gradle, SwiftPackage, GoTest, Vitest, Jest]
  @ansi ~r/\e\[[0-9;]*[A-Za-z]/

  @typedoc "The files of one project: its adapter, its directory relative to the workspace (`.` at the root), and its files relative to the workspace."
  @type group :: %{adapter: module(), project_dir: String.t(), files: [String.t()]}

  @typedoc "A group that reached no results: its project, why, and the last lines its command printed."
  @type group_error :: %{project_dir: String.t(), reason: String.t(), lines: [String.t()]}

  @typedoc """
  What a run says, merged over its groups: the counts (nil when no group reached results), the
  failures, the duration in milliseconds, the files of the groups that reached results (`ran`), and
  the groups that did not or whose command failed with no failing test (`errors`).
  """
  @type outcome :: %{
          counts: Adapter.counts() | nil,
          failures: [Adapter.failure()],
          duration_ms: non_neg_integer(),
          ran: [String.t()],
          errors: [group_error()]
        }

  @typedoc "A file no adapter takes: under no project the repository's adapters know, or not a test file of its project."
  @type refusal :: {:no_project, String.t()} | {:not_a_test_file, String.t(), String.t(), String.t()}

  @typedoc "Runs a shell command in a directory with an environment and a timeout, as `SymphonyElixir.Workspace.run_step_command/5`."
  @type command_runner :: (String.t(), Path.t(), map(), pos_integer() -> command_result())

  @type command_result :: {:ok, {String.t(), integer()}} | {:timeout, String.t()} | {:error, term()}

  @doc "How long one `run/3` may take, in milliseconds."
  @spec timeout_ms() :: pos_integer()
  def timeout_ms, do: @timeout_ms

  @doc "The adapters the repository `repo_key` may use: every adapter Symphony knows, found by each project's marker."
  @spec adapters(String.t()) :: [module()]
  def adapters(_repo_key), do: @adapters

  @doc """
  Groups `files` (relative to `workspace`) by the adapter and the project that run them, or refuses
  the first file under no project the adapters of `repo_key` know, or that is not one of its
  project's test files.
  """
  @spec group_by_project(String.t(), Path.t(), [String.t()]) :: {:ok, [group()]} | {:error, refusal()}
  def group_by_project(repo_key, workspace, files) do
    adapters = adapters(repo_key)

    files
    |> Enum.reduce_while([], fn file, located ->
      case locate(file, workspace, adapters) do
        {:ok, adapter, project_dir} -> {:cont, [{file, adapter, project_dir} | located]}
        {:error, refusal} -> {:halt, {:error, refusal}}
      end
    end)
    |> case do
      {:error, refusal} -> {:error, refusal}
      located -> {:ok, groups(Enum.reverse(located))}
    end
  end

  defp locate(file, workspace, adapters) do
    case ProjectFiles.nearest(file, workspace, adapters) do
      nil -> {:error, {:no_project, file}}
      {dir, [adapter | _rest]} -> test_file(file, adapter, dir)
    end
  end

  defp test_file(file, adapter, dir) do
    if adapter.test_file?(ProjectFiles.relative(file, dir)), do: {:ok, adapter, dir}, else: {:error, {:not_a_test_file, file, adapter.name(), dir}}
  end

  defp groups(located) do
    located
    |> Enum.group_by(fn {_file, adapter, dir} -> {adapter, dir} end, &elem(&1, 0))
    |> Enum.map(fn {{adapter, dir}, files} -> %{adapter: adapter, project_dir: dir, files: files} end)
    |> Enum.sort_by(& &1.project_dir)
  end

  @doc """
  Runs each of `groups` in `workspace`, one after the other, all within `timeout_ms/0`, and merges
  what they say. `opts`: `:command_runner` (`t:command_runner/0`, default the workspace's step
  command runner) and `:report_dir`, where report files are written and removed (default the
  system's temporary directory).
  """
  @spec run(Path.t(), [group()], keyword()) :: outcome()
  def run(workspace, groups, opts \\ []) do
    deadline = System.monotonic_time(:millisecond) + @timeout_ms

    groups
    |> Enum.map(&run_group(&1, workspace, deadline, opts))
    |> merge()
  end

  defp run_group(group, workspace, deadline, opts) do
    project_dir = workspace |> Path.join(group.project_dir) |> Path.expand()
    files = Enum.map(group.files, &ProjectFiles.relative(&1, group.project_dir))
    report_path = Path.join(Keyword.get(opts, :report_dir) || System.tmp_dir!(), "symphony-run-tests-#{System.unique_integer([:positive])}.xml")
    setup = %{workspace: workspace, project_dir: project_dir, report_path: report_path}
    command = files |> group.adapter.command(setup) |> ProjectFiles.command_line()
    started_at = System.os_time(:second)
    started_ms = System.monotonic_time(:millisecond)
    runner = Keyword.get(opts, :command_runner, &Workspace.run_step_command(&1, &2, nil, &3, &4))

    result = runner.(command, project_dir, %{}, max(deadline - started_ms, 1))
    elapsed_ms = System.monotonic_time(:millisecond) - started_ms

    outcome = group_outcome(result, group, Map.merge(setup, %{files: files, started_at: started_at}), elapsed_ms)
    report_path |> Path.rootname() |> Kernel.<>("*") |> Path.wildcard() |> Enum.each(&File.rm/1)
    outcome
  end

  defp group_outcome({:ok, {output, status}}, group, finished, elapsed_ms) do
    case group.adapter.read_results(Map.put(finished, :output, output)) do
      {:ok, {counts, failures, duration_ms}} ->
        error = if status != 0 and counts.failed == 0, do: [group_error(group, "the command ended with exit status #{status} and no failing test", output)], else: []
        %{results: {counts, failures, duration_ms || elapsed_ms}, ran: group.files, errors: error}

      :none ->
        %{results: nil, ran: [], errors: [group_error(group, "the tests did not run (exit status #{status})", output)]}
    end
  end

  defp group_outcome({:timeout, output}, group, _finished, _elapsed_ms),
    do: %{results: nil, ran: [], errors: [group_error(group, "stopped after #{div(@timeout_ms, 1000)} s with no result", output)]}

  defp group_outcome({:error, reason}, group, _finished, _elapsed_ms),
    do: %{results: nil, ran: [], errors: [group_error(group, "could not run: #{inspect(reason)}", "")]}

  defp group_error(group, reason, output), do: %{project_dir: group.project_dir, reason: reason, lines: error_lines(output)}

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
  The failed tests the output of a command names, as the adapters of `repo_key` read their own
  framework's output (`c:SymphonyElixir.TestRunner.Adapter.failures_in_output/1`), each once, in
  order. For a command Symphony did not build, which leaves no report: a machine step's. `[]` when
  no adapter reads a failure in it.
  """
  @spec failures_in_output(String.t(), String.t()) :: [Adapter.failure()]
  def failures_in_output(repo_key, output) when is_binary(output) do
    plain = String.replace(output, @ansi, "")

    repo_key
    |> adapters()
    |> Enum.filter(&(Code.ensure_loaded?(&1) and function_exported?(&1, :failures_in_output, 1)))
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
