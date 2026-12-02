defmodule SymphonyElixir.StaticChecks do
  @moduledoc """
  Formats the changed files of a repository's workspace and runs its fast static checks on them,
  with the tools their projects declare: for the `run_checks` agent tool
  (`SymphonyElixir.AgentTools.RunChecks`) and for the step list's own command
  (`SymphonyElixir.Config.Schema.Phases.static_checks_command/0`, `SymphonyElixir.PhaseSteps`), so
  both use one definition.

  `group_by_project/3` finds each file's project (`SymphonyElixir.ProjectFiles`) among the
  repository's adapters (`adapters/1`, `SymphonyElixir.StaticChecks.Adapter`) and asks each adapter
  for the project's fixers and checks for those files. A project with neither is left out, and so
  is a file under no project: nothing runs that the project does not declare.

  `fix_and_check/3` runs, per project, the fixers in write mode and then the checks, and says which
  files a fixer changed: the given files whose contents differ afterwards, and any other file
  `git status --porcelain` lists only afterwards (a formatter that follows the project's own inputs
  may rewrite a file outside the change). `check/3` changes nothing: it
  runs each fixer's check variant, then the checks. Both run one command after the other in the
  project's directory, all within one timeout (`timeout_ms/0` unless `:timeout_ms` says otherwise),
  and return each tool's findings as `file:line: message` lines with the file relative to the
  workspace, parsed from what the tool printed, or its last #{30} lines when nothing parses. A
  tool the host does not have (exit status 127, or a package manager that finds no such command)
  is `:unavailable`, never a finding.
  """

  alias SymphonyElixir.{ProjectFiles, TestRunner, Workspace}
  alias SymphonyElixir.StaticChecks.{Adapter, GoModule, Gradle, MixProject, NodePackage, SwiftPackage}

  @timeout_ms 300_000
  @fallback_lines 30
  @adapters [MixProject, Gradle, SwiftPackage, GoModule, NodePackage]
  @ansi ~r/\e\[[0-9;]*[A-Za-z]/
  @not_found ~r/command not found|Command "[^"]+" not found|could not determine executable to run/

  @typedoc """
  The files of one project with what runs on them: its adapter, its directory relative to the
  workspace (`.` at the root), its files relative to the workspace, and the adapter's fixers and
  checks for them.
  """
  @type group :: %{adapter: module(), project_dir: String.t(), files: [String.t()], fixers: [Adapter.fixer()], checks: [Adapter.check()]}

  @typedoc """
  How one tool ended in one project: `:ok`, `:findings` (it failed: its findings as lines),
  `:unavailable` (the host does not have it) or `:timeout` (the time ran out before it ended).
  """
  @type result :: %{
          name: String.t(),
          project_dir: String.t(),
          status: :ok | :findings | :unavailable | :timeout,
          findings: [String.t()]
        }

  @typedoc "What a run says: the files a fixer changed (relative to the workspace) and each tool's result, in the order they ran."
  @type outcome :: %{formatted: [String.t()], results: [result()]}

  @doc "How long one `fix_and_check/3` or `check/3` may take, in milliseconds."
  @spec timeout_ms() :: pos_integer()
  def timeout_ms, do: @timeout_ms

  @doc "The adapters the repository `repo_key` may use: every adapter Symphony knows, found by each project's marker."
  @spec adapters(String.t() | nil) :: [module()]
  def adapters(_repo_key), do: @adapters

  @doc """
  Groups `files` (relative to `workspace`) by the adapter and the project that format and check
  them, each with its fixers and checks. Only the groups with something to run: an empty list says
  nothing applies to `files`.
  """
  @spec group_by_project(String.t() | nil, Path.t(), [String.t()]) :: [group()]
  def group_by_project(repo_key, workspace, files) do
    adapters = adapters(repo_key)

    files
    |> Enum.flat_map(&projects(&1, workspace, adapters))
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
    |> Enum.sort_by(fn {{dir, adapter}, _files} -> {dir, Enum.find_index(adapters, &(&1 == adapter))} end)
    |> Enum.map(fn {{dir, adapter}, files} -> group(adapter, dir, files, workspace) end)
    |> Enum.reject(&(&1.fixers == [] and &1.checks == []))
  end

  # A file with each adapter that knows its project: none for a file under no known project.
  defp projects(file, workspace, adapters) do
    case ProjectFiles.nearest(file, workspace, adapters) do
      {dir, known} -> Enum.map(known, &{{dir, &1}, file})
      nil -> []
    end
  end

  defp group(adapter, dir, files, workspace) do
    setup = %{workspace: workspace, project_dir: workspace |> Path.join(dir) |> Path.expand()}
    in_project = Enum.map(files, &ProjectFiles.relative(&1, dir))

    %{adapter: adapter, project_dir: dir, files: files, fixers: adapter.fixers(in_project, setup), checks: adapter.checks(in_project, setup)}
  end

  @doc """
  Runs each group's fixers in write mode, then its checks (see the moduledoc). A fixer that did its
  work has no result of its own: the files it changed are the outcome's `formatted`. `opts`:
  `:command_runner` (`t:SymphonyElixir.TestRunner.command_runner/0`, default the workspace's step
  command runner) and `:timeout_ms`.
  """
  @spec fix_and_check(Path.t(), [group()], keyword()) :: outcome()
  def fix_and_check(workspace, groups, opts \\ []) do
    run = run(workspace, opts)
    files = groups |> Enum.flat_map(& &1.files) |> Enum.uniq()
    before = Map.new(files, &{&1, digest(workspace, &1)})
    fixing? = Enum.any?(groups, &(&1.fixers != []))
    dirty = if fixing?, do: dirty_files(run), else: []

    results =
      Enum.flat_map(groups, fn group ->
        fixed = group.fixers |> Enum.map(&run_tool(&1, &1.command, false, group, run)) |> Enum.reject(&(&1.status == :ok))
        fixed ++ Enum.map(group.checks, &run_tool(&1, &1.command, false, group, run))
      end)

    rewritten = Enum.filter(files, &(digest(workspace, &1) != Map.fetch!(before, &1)))
    newly_dirty = if fixing?, do: dirty_files(run) -- dirty, else: []

    %{formatted: Enum.uniq(rewritten ++ newly_dirty), results: results}
  end

  # The files `git status --porcelain` lists in the workspace, none when git can't say.
  defp dirty_files(run) do
    remaining_ms = max(run.deadline - System.monotonic_time(:millisecond), 1)

    case run.runner.("git status --porcelain", run.workspace, %{}, remaining_ms) do
      {:ok, {output, 0}} -> for line <- String.split(output, "\n", trim: true), do: line |> String.slice(3..-1//1) |> String.split(" -> ") |> List.last()
      _unreadable -> []
    end
  end

  @doc "Runs each group's fixers in their check variant, then its checks, changing no file (see the moduledoc). `opts` as `fix_and_check/3`."
  @spec check(Path.t(), [group()], keyword()) :: outcome()
  def check(workspace, groups, opts \\ []) do
    run = run(workspace, opts)

    results =
      Enum.flat_map(groups, fn group ->
        variants = for %{check: check} = fixer <- group.fixers, do: run_tool(fixer, check, Map.get(fixer, :check_lists, false), group, run)
        variants ++ Enum.map(group.checks, &run_tool(&1, &1.command, false, group, run))
      end)

    %{formatted: [], results: results}
  end

  @doc "How many findings `outcome` holds, over every tool that failed or ran out of time."
  @spec findings_count(outcome()) :: non_neg_integer()
  def findings_count(%{results: results}), do: results |> Enum.map(&length(&1.findings)) |> Enum.sum()

  @doc "Whether a tool of `outcome` ran out of time before it ended."
  @spec timed_out?(outcome()) :: boolean()
  def timed_out?(%{results: results}), do: Enum.any?(results, &(&1.status == :timeout))

  @doc """
  `outcome` as the text a machine step keeps: a line for each tool with how it ended, its findings
  under it, and a last line with the count.
  """
  @spec report(outcome()) :: String.t()
  def report(%{results: results} = outcome) do
    lines = Enum.flat_map(results, fn result -> ["#{result.name} (#{result.project_dir}): #{status_text(result.status)}" | Enum.map(result.findings, &("  " <> &1))] end)

    last =
      case findings_count(outcome) do
        0 -> "No findings."
        1 -> "1 finding."
        count -> "#{count} findings."
      end

    Enum.join(lines ++ [last], "\n") <> "\n"
  end

  defp status_text(:ok), do: "ok"
  defp status_text(:unavailable), do: "unavailable on this host"
  defp status_text(:timeout), do: "no result"
  defp status_text(:findings), do: "failed"

  defp run(workspace, opts) do
    timeout_ms = Keyword.get(opts, :timeout_ms, @timeout_ms)

    %{
      workspace: workspace,
      timeout_ms: timeout_ms,
      deadline: System.monotonic_time(:millisecond) + timeout_ms,
      runner: Keyword.get(opts, :command_runner) || (&Workspace.run_step_command(&1, &2, nil, &3, &4))
    }
  end

  defp run_tool(tool, argv, lists?, group, run) do
    project_dir = run.workspace |> Path.join(group.project_dir) |> Path.expand()
    remaining_ms = max(run.deadline - System.monotonic_time(:millisecond), 1)

    dirs = {group.project_dir, project_dir}

    {status, findings} =
      case run.runner.(ProjectFiles.command_line(argv), project_dir, %{}, remaining_ms) do
        {:ok, {output, status}} -> ended(String.replace(output, @ansi, ""), status, lists?, tool, dirs)
        {:timeout, _output} -> {:timeout, ["stopped: no result within #{ceil(run.timeout_ms / 1000)} s"]}
        {:error, reason} -> {:findings, ["could not run: #{inspect(reason)}"]}
      end

    %{name: tool.name, project_dir: group.project_dir, status: status, findings: findings}
  end

  defp ended(output, status, lists?, tool, dirs) do
    cond do
      status == 127 or (status != 0 and Regex.match?(@not_found, output)) -> {:unavailable, []}
      status == 0 and not (lists? and String.trim(output) != "") -> {:ok, []}
      true -> {:findings, findings(tool.parse.(output), unparsed(output, tool), dirs)}
    end
  end

  # The output a tool's own parser found nothing in, without the lines the tool prints while it
  # works (its `progress`), so the last lines kept are the ones that say what failed.
  defp unparsed(output, %{progress: progress}), do: output |> String.split(["\r\n", "\n"]) |> Enum.reject(&Regex.match?(progress, String.trim(&1))) |> Enum.join("\n")
  defp unparsed(output, _tool), do: output

  defp findings([], output, _dirs), do: output |> TestRunner.error_lines() |> Enum.take(-@fallback_lines)
  defp findings(parsed, _output, dirs), do: parsed |> Enum.map(&line(&1, dirs)) |> Enum.uniq()

  defp line(%{file: file, line: nil, message: message}, dirs), do: "#{in_workspace(file, dirs)}: #{message}"
  defp line(%{file: file, line: line, message: message}, dirs), do: "#{in_workspace(file, dirs)}:#{line}: #{message}"

  # A tool names a file from its project's directory, or by its absolute path.
  defp in_workspace(file, {dir, project_dir}) do
    case file |> Path.relative_to(project_dir) |> String.replace_prefix("./", "") do
      "/" <> _outside = absolute -> absolute
      relative when dir == "." -> relative
      relative -> Path.join(dir, relative)
    end
  end

  defp digest(workspace, file) do
    case File.read(Path.join(workspace, file)) do
      {:ok, contents} -> :erlang.md5(contents)
      {:error, reason} -> reason
    end
  end
end
