defmodule SymphonyElixir.Runner.CommitBuilds do
  @moduledoc """
  Makes the builds a commit's QA pass will ask for while the run that made the commit goes on, so the pass finds them in
  the build store (`SymphonyElixir.Runner.BuildStore`).

  The run says where it is at each of its steps (`step_started/1`). When its HEAD is a new commit, the builds of the
  clients that commit's changes reach (`SymphonyElixir.RepoManifest.Reach`) are made, those this host can make: a
  client's `app.prepare` steps and `app.builds` that name what they leave. A newer commit ends the build of the one
  before it.

  They are made in a copy of the workspace beside it, set to the commit: the agent goes on editing the workspace, and a
  build must never mix in what it has not committed. The copy has the installed dependencies, which a fresh checkout has
  not. It goes once the builds end. Nobody waits for them: one that fails is written to the runner's log, and the pass,
  which makes it again, says so.
  """

  use GenServer

  require Logger

  alias SymphonyElixir.MachinePlatform
  alias SymphonyElixir.RepoManifest
  alias SymphonyElixir.RepoManifest.{Product, Reach}
  alias SymphonyElixir.Runner.{AppEnvironment, BuildStore, Git}

  @copy_suffix ".commit-build"

  @typedoc "One build: the client it is of, and its manifest step."
  @type build :: {Product.t(), map()}

  @doc """
  Starts it for a run, linked to the caller. Options: `workspace`, `base_branch`, `manifest`, `log_directory`,
  `app_options` (`AppEnvironment.run_step/3`'s: `secrets`, `toolchain`), `in_turn` (runs a function in the run's turn for
  a heavy step), and `host` (this machine's platform by default). `:ignore` where the sandbox has no build store.
  """
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(options) do
    stored? = Keyword.get_lazy(options, :stored?, &BuildStore.available?/0)
    if stored?, do: GenServer.start_link(__MODULE__, options), else: :ignore
  end

  @doc "The run started a step: the builds of its HEAD start, when it is a new commit."
  @spec step_started(pid() | nil) :: :ok
  def step_started(nil), do: :ok
  def step_started(server), do: GenServer.cast(server, :step_started)

  @doc "The builds a QA pass of a change to `files` (paths from the repository's root) asks for on `host`, each once."
  @spec builds(RepoManifest.t(), [String.t()], MachinePlatform.t()) :: [build()]
  def builds(manifest, files, host) do
    products = Map.new(manifest.products, &{&1.name, &1})

    for %{part: part, platform: platform} <- Reach.trace(manifest, files).qa_passes,
        %Product{app: %Product.App{} = app} = product <- [Product.get_on_platform(products[part], platform)],
        made_on?(product, host),
        step <- app.prepare ++ Enum.map(app.builds, &(&1 |> Map.get(:store, %{}) |> Map.put("run", &1.run))),
        BuildStore.build?(step),
        uniq: true,
        do: {product, step}
  end

  # A Mac or an iPhone app is made on a Mac; any other wherever its app runs.
  defp made_on?(%Product{platform: platform}, host) when platform in [:macos, :ios], do: host == :macos
  defp made_on?(%Product{platform: :windows}, _host), do: false
  defp made_on?(%Product{app: %{host: app_host}}, host), do: app_host in [nil, host]

  @impl true
  def init(options) do
    Process.flag(:trap_exit, true)
    workspace = Keyword.fetch!(options, :workspace)
    # The commit the run starts from was built by the run that made it.
    copy = workspace <> @copy_suffix
    {:ok, %{options: options, workspace: workspace, copy: copy, commit: commit(workspace), task: nil}}
  end

  @impl true
  def handle_cast(:step_started, state) do
    case commit(state.workspace) do
      commit when commit in [nil, state.commit] -> {:noreply, state}
      commit -> {:noreply, %{end_builds(state) | commit: commit, task: Task.async(fn -> make(commit, state) end)}}
    end
  end

  @impl true
  def handle_info({ref, :ok}, %{task: %Task{ref: ref}} = state) do
    Process.demonitor(ref, [:flush])
    {:noreply, %{state | task: nil}}
  end

  def handle_info({:DOWN, ref, :process, _pid, reason}, %{task: %Task{ref: ref}} = state) do
    Logger.warning("The builds of commit #{state.commit} crashed: #{Exception.format_exit(reason)}")
    {:noreply, %{state | task: nil}}
  end

  def handle_info(_message, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, state), do: end_builds(state)

  # The command under way ends with the task (`AppEnvironment.Keeper`).
  defp end_builds(%{task: nil} = state), do: state

  defp end_builds(%{task: task} = state) do
    Task.shutdown(task, :brutal_kill)
    File.rm_rf(state.copy)
    %{state | task: nil}
  end

  defp make(commit, %{options: options} = state) do
    base = "origin/#{Keyword.fetch!(options, :base_branch)}"
    host = Keyword.get_lazy(options, :host, &MachinePlatform.current/0)

    with {:ok, changed} <- Git.run(["diff", "--name-only", "-z", "#{base}...#{commit}"], state.workspace, nil),
         files = String.split(changed, <<0>>, trim: true),
         [_build | _more] = builds <- builds(Keyword.fetch!(options, :manifest), files, host) do
      Keyword.fetch!(options, :in_turn).(fn -> make_in_copy(builds, commit, state) end)
    else
      [] -> :ok
      {:error, why} -> Logger.warning("The builds of commit #{commit} were not made: #{why}")
    end
  end

  defp make_in_copy(builds, commit, %{copy: copy, options: options} = state) do
    with :ok <- copy_workspace(state.workspace, copy),
         {:ok, _output} <- Git.run(["reset", "-q", "--hard", commit], copy, nil),
         {:ok, _output} <- Git.run(["clean", "-fdq"], copy, nil) do
      in_copy = [workspace: copy, log_directory: Keyword.fetch!(options, :log_directory)]
      Enum.each(builds, &make_build(&1, Keyword.merge(Keyword.get(options, :app_options, []), in_copy)))
    else
      {:error, why} -> Logger.warning("The builds of commit #{commit} were not made: #{why}")
    end
  after
    File.rm_rf(copy)
  end

  defp make_build({product, step}, app_options) do
    case AppEnvironment.run_step(product, step, app_options) do
      {:ok, 0} -> :ok
      {:exited, status, output} -> not_made(product, step, "exited #{status}: #{output}")
      {:error, why} -> not_made(product, step, why)
    end
  end

  defp not_made(product, step, why), do: Logger.warning("#{product.name}: `#{step["run"]}` was not made ahead of its QA pass: #{why}")

  # A file that goes while it is copied fails `cp`, which copies the rest: whether the copy is whole is git's to say,
  # which then sets it to the commit. A lock the agent's own git held at that moment is nobody's in the copy.
  defp copy_workspace(workspace, copy) do
    File.rm_rf(copy)
    options = if MachinePlatform.current() == :macos, do: ["-cRp"], else: ["-a", "--reflink=auto"]
    {_output, _status} = System.cmd("cp", options ++ [workspace, copy], stderr_to_stdout: true)
    File.rm(Path.join(copy, ".git/index.lock"))
    if File.dir?(Path.join(copy, ".git")), do: :ok, else: {:error, "the workspace could not be copied"}
  end

  defp commit(workspace) do
    case Git.run(["rev-parse", "HEAD"], workspace, nil) do
      {:ok, output} -> String.trim(output)
      {:error, _none} -> nil
    end
  end
end
