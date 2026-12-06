defmodule SymphonyElixir.Runner.Prepare do
  @moduledoc """
  Sets up a remote run's workspace in its sandbox before the walk (`SymphonyElixir.Runner.Walk`):

    1. `clone`: `git clone` of the spec's `repo.git_url`, Symphony's smart-HTTP endpoint
       (`SymphonyElixir.RemoteRuns.GitEndpoint`), or `git fetch` when the sandbox already holds
       the clone (a run of the ticket that was stopped);
    2. `checkout`: the spec's branch, the sandbox's own when it has one (a stopped run's work is
       kept), else origin's, else a new one at `repo.base_commit`;
    3. `runtimes`: `mise install` of the manifest toolchain's `runtimes`;
    4. `install` and `prepare`: the toolchain's commands, each in the workspace with those runtimes
       (`mise exec`), the way a machine step runs a command (`SymphonyElixir.Workspace.run_step_command/5`).

  Then it reports `run.prepared`. Every git command carries the run token as
  `-c http.extraHeader=Authorization: Bearer <token>`: never in the URL, never in `.git/config`,
  and never in what a failure answers.
  """

  alias SymphonyElixir.RepoManifest
  alias SymphonyElixir.RepoManifest.Toolchain
  alias SymphonyElixir.Runner.{Git, ReportBuffer}
  alias SymphonyElixir.Workspace

  @command_timeout_ms 1_800_000

  @typedoc "Why preparing stopped: the step that failed (`clone`, `checkout`, `runtimes`, `install`, `prepare`) and its output."
  @type failure :: {:error, String.t(), String.t()}

  @doc """
  Prepares the workspace for `spec` (the run spec as the runner reads it, string keys). Options:
  `workspace` (the clone's path, `default_workspace/0` by default), `run_token`
  (`SymphonyElixir.Runner.Git.run_token_from_environment/0` by default), `report_buffer` and `command_runner`
  (runs a toolchain command: command, workspace, timeout; for tests).
  """
  @spec run(map(), keyword()) :: :ok | failure()
  def run(spec, options) do
    workspace = Keyword.get(options, :workspace) || default_workspace()
    git = git_runner(Keyword.get_lazy(options, :run_token, &Git.run_token_from_environment/0))
    toolchain = toolchain(spec["manifest"])

    with :ok <- clone_or_fetch(git, spec["repo"], workspace),
         :ok <- check_out(git, spec["repo"], workspace),
         :ok <- install_runtimes(toolchain, workspace),
         :ok <- run_commands("install", toolchain, workspace, options),
         :ok <- run_commands("prepare", toolchain, workspace, options) do
      _seq = ReportBuffer.append("run.prepared", %{run_id: spec["run_id"]}, nil, server: Keyword.get(options, :report_buffer, ReportBuffer))
      :ok
    end
  end

  @doc "Where the clone goes when the caller names no workspace: `workspace` in the sandbox user's home folder."
  @spec default_workspace() :: Path.t()
  def default_workspace, do: Path.join(System.user_home!(), "workspace")

  defp clone_or_fetch(git, repo, workspace) do
    if File.dir?(Path.join(workspace, ".git")) do
      git.(["fetch", "--prune", "origin"], workspace, "clone")
    else
      :ok = File.mkdir_p(Path.dirname(workspace))
      git.(["clone", repo["git_url"], workspace], Path.dirname(workspace), "clone")
    end
  end

  defp check_out(git, %{"branch" => branch} = repo, workspace) do
    cond do
      git.(["rev-parse", "--verify", "--quiet", "refs/heads/#{branch}"], workspace, "checkout") == :ok ->
        git.(["checkout", branch], workspace, "checkout")

      git.(["rev-parse", "--verify", "--quiet", "refs/remotes/origin/#{branch}"], workspace, "checkout") == :ok ->
        git.(["checkout", "-B", branch, "origin/#{branch}"], workspace, "checkout")

      true ->
        git.(["checkout", "-B", branch, repo["base_commit"]], workspace, "checkout")
    end
  end

  defp install_runtimes(%Toolchain{runtimes: runtimes}, workspace) when map_size(runtimes) > 0 do
    case System.cmd("mise", ["install" | tools(runtimes)], cd: workspace, stderr_to_stdout: true) do
      {_output, 0} -> :ok
      {output, _status} -> {:error, "runtimes", output}
    end
  end

  defp install_runtimes(_toolchain, _workspace), do: :ok

  defp run_commands(box, toolchain, workspace, options) do
    runner = Keyword.get(options, :command_runner, &run_command/3)

    toolchain
    |> commands(box)
    |> Enum.reduce_while(:ok, fn command, :ok ->
      case runner.(in_runtimes(command, toolchain), workspace, @command_timeout_ms) do
        {:ok, {_output, 0}} -> {:cont, :ok}
        {:ok, {output, _status}} -> {:halt, {:error, box, output}}
        {:timeout, output} -> {:halt, {:error, box, output}}
        {:error, reason} -> {:halt, {:error, box, inspect(reason)}}
      end
    end)
  end

  defp run_command(command, workspace, timeout_ms), do: Workspace.run_step_command(command, workspace, nil, %{}, timeout_ms)

  defp commands(nil, _box), do: []
  defp commands(%Toolchain{install: install}, "install"), do: Enum.map(install, & &1["run"])
  defp commands(%Toolchain{prepare: prepare}, "prepare"), do: Enum.map(prepare, & &1["run"])

  @doc """
  `command` run with the runtimes of the manifest `toolchain` (`mise exec <tool>@<version> … -- sh -c
  <command>`), as every command of the run runs; `command` itself when it names none.
  """
  @spec in_runtimes(String.t(), Toolchain.t() | nil) :: String.t()
  def in_runtimes(command, %Toolchain{runtimes: runtimes}) when map_size(runtimes) > 0,
    do: Enum.join(["mise", "exec" | tools(runtimes)] ++ ["--", "sh", "-c", shell_quote(command)], " ")

  def in_runtimes(command, _toolchain), do: command

  @doc "The first toolchain of the manifest `document` a spec carries, nil when it has none or is not one."
  @spec toolchain(map() | nil) :: Toolchain.t() | nil
  def toolchain(document) when is_map(document) do
    case RepoManifest.from_document(document) do
      {:ok, %RepoManifest{toolchains: [toolchain | _rest]}} -> toolchain
      _none -> nil
    end
  end

  def toolchain(_none), do: nil

  defp tools(runtimes), do: runtimes |> Enum.sort() |> Enum.map(fn {tool, version} -> "#{tool}@#{version}" end)

  defp shell_quote(text), do: "'" <> String.replace(text, "'", "'\\''") <> "'"

  # Git with the run token (`SymphonyElixir.Runner.Git`); a failure names the step it failed in.
  defp git_runner(run_token) do
    fn args, directory, step ->
      case Git.run(args, directory, run_token) do
        {:ok, _output} -> :ok
        {:error, output} -> {:error, step, output}
      end
    end
  end
end
