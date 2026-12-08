defmodule SymphonyElixir.Infrastructure.RunnerBuild do
  @moduledoc """
  Symphony builds the runner a run on a host needs (`SymphonyElixir.Infrastructure.RunnerTarball`)
  itself when it runs from a source checkout and does not hold it: the dispatch gate asks
  (`request/3`) whenever it would hold a run for a runner of this build's tree on a platform
  (`SymphonyElixir.RemoteRuns.Dispatcher`), and the first ask starts
  `scripts/build-runner.sh <platform> <checkout>/_build/runner-dist` in Symphony's own source
  checkout (`SymphonyElixir.RemoteRuns.RunnerRelease.source_dir/0`, the one the runner tree is read
  from and `RunnerTarball` reads `_build/runner-dist` of). One build per runner tree and platform at
  a time, in a task, so an ask never waits on it.

  A build stands `building` (since when), `failed` (why, in a sentence a person reads, and when it
  is tried again) or done. Why it failed is one of: the source checkout has uncommitted changes
  (the script builds only a committed tree), Docker isn't running, the build took longer than 20
  minutes (its whole process group is killed), or the build failed for another reason, which the
  log says: the build's last output lines are logged at warning level (`runner_build.failed`), never
  shown. A failure is tried again ten minutes later, except uncommitted changes: tried again once the
  checkout has none, or with another tree (a new commit), or after a restart. Its end, either way,
  and its retry falling due each ask for a dispatch cycle at once (`notify`, by default
  `SymphonyElixir.Orchestrator.request_refresh/0`, the path `POST /api/v1/refresh` queues), never
  waiting for the next poll. Kept in memory: a restart forgets a failure, so the next ask builds again.

  Symphony builds nothing (`:not_buildable`) outside a source checkout: in a release (it records its
  runner tree, and carries every platform's runner), where `:host_agent` `runner_dir` names the one
  folder runners are read from, when the checkout has no `scripts/build-runner.sh`, with no runner
  tree (no git checkout), or when no builder runs (tests, unless a test starts one). An ask the
  builder does not answer in time reads as a build under way with no known start, never as a build
  that carries no runner.

  Options (`start_link/1`): `checkout` (default `RunnerRelease.source_dir/0`), `notify`,
  `retry_after_ms` (default ten minutes), `build_timeout_ms` (default twenty minutes) and `name`.
  """

  use GenServer

  require Logger

  alias SymphonyElixir.Infrastructure.RunnerTarball
  alias SymphonyElixir.Orchestrator
  alias SymphonyElixir.ProcessTree
  alias SymphonyElixir.RemoteRuns.RunnerRelease
  alias SymphonyElixir.Workspace

  @retry_after_ms :timer.minutes(10)
  @build_timeout_ms :timer.minutes(20)
  @script "scripts/build-runner.sh"
  @out_dir "_build/runner-dist"
  @log_tail_lines 20

  @reasons %{
    dirty_checkout: "the source checkout has uncommitted changes",
    docker_unavailable: "Docker isn't running on this Mac",
    timeout: "the build took longer than 20 minutes",
    failed: "the build failed (see the Symphony log)"
  }

  @typedoc """
  Where the build of a missing runner stands: building since when (nil when the builder did not
  answer in time), failed with why and when it is tried again (nil: once the checkout has no
  uncommitted changes), or never built here (`:not_buildable`).
  """
  @type status :: {:building, DateTime.t() | nil} | {:failed, String.t(), DateTime.t() | nil} | :not_buildable

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))

  @doc """
  Asks for the runner of `runner_tree` on `platform`, which Symphony does not hold: starts its build
  unless one is under way or failed and is not due again, and answers where it stands. Options:
  `server` (default this module), `timeout` (of the ask, default 5 s) and `ticket` (`issue_id`, `identifier`), the ticket whose run asks,
  which the build's log lines name.
  """
  @spec request(String.t() | nil, String.t(), keyword()) :: status()
  def request(runner_tree, platform, opts \\ []) when is_binary(platform) do
    server = Keyword.get(opts, :server, __MODULE__)
    ask = {:request, runner_tree, platform, Keyword.get(opts, :ticket, %{})}
    if is_binary(runner_tree), do: GenServer.call(server, ask, Keyword.get(opts, :timeout, 5_000)), else: :not_buildable
  catch
    :exit, {:noproc, _call} -> :not_buildable
    :exit, _busy_or_gone -> {:building, nil}
  end

  @impl true
  def init(opts) do
    {:ok,
     %{
       checkout: Keyword.get_lazy(opts, :checkout, &RunnerRelease.source_dir/0),
       notify: Keyword.get(opts, :notify, &Orchestrator.request_refresh/0),
       retry_after_ms: Keyword.get(opts, :retry_after_ms, @retry_after_ms),
       build_timeout_ms: Keyword.get(opts, :build_timeout_ms, @build_timeout_ms),
       builds: %{},
       tasks: %{}
     }}
  end

  @impl true
  def handle_call({:request, runner_tree, platform, ticket}, _from, state) do
    key = {runner_tree, platform}

    cond do
      not buildable?(state.checkout) -> {:reply, :not_buildable, state}
      build = standing(state.builds[key], state.checkout) -> {:reply, build, state}
      true -> start_build(state, key, ticket)
    end
  end

  @impl true
  def handle_info({ref, result}, state) when is_map_key(state.tasks, ref) do
    Process.demonitor(ref, [:flush])
    {build, tasks} = Map.pop(state.tasks, ref)
    {:noreply, finish(%{state | tasks: tasks}, build, result)}
  end

  def handle_info({:DOWN, ref, :process, _pid, reason}, state) when is_map_key(state.tasks, ref) do
    {build, tasks} = Map.pop(state.tasks, ref)
    {:noreply, finish(%{state | tasks: tasks}, build, {:error, :failed, nil, Exception.format_exit(reason)})}
  end

  def handle_info(:retry_due, state) do
    notify(state)
    {:noreply, state}
  end

  # What an ask answers without starting a build: one under way, one failed whose retry is not due,
  # or one the checkout's uncommitted changes failed while it still has them.
  defp standing({:building, _since} = building, _checkout), do: building

  defp standing({:failed, _why, nil} = failed, checkout) do
    if uncommitted_changes?(checkout), do: failed
  end

  defp standing({:failed, _why, retry_at} = failed, _checkout) do
    if DateTime.before?(DateTime.utc_now(), retry_at), do: failed
  end

  defp standing(_done_or_none, _checkout), do: nil

  defp start_build(state, {runner_tree, platform} = key, ticket) do
    %{checkout: checkout, build_timeout_ms: timeout_ms} = state
    out_dir = Path.join(checkout, @out_dir)
    tarball = Path.join(out_dir, RunnerTarball.file_name(runner_tree, platform))
    run_build = fn -> build(checkout, platform, out_dir, tarball, timeout_ms) end
    task = Task.Supervisor.async_nolink(SymphonyElixir.TaskSupervisor, run_build)
    building = {:building, DateTime.truncate(DateTime.utc_now(), :second)}
    Logger.info("runner_build.started #{context(key, ticket)}")
    state = %{state | builds: Map.put(state.builds, key, building), tasks: Map.put(state.tasks, task.ref, {key, ticket})}
    {:reply, building, state}
  end

  # Runs the script in a port, which leads its own process group, so a build past its deadline is
  # killed with every process it started.
  defp build(checkout, platform, out_dir, tarball, timeout_ms) do
    port_opts = [:binary, :exit_status, :stderr_to_stdout, :hide, args: [platform, out_dir], cd: checkout]
    port = Port.open({:spawn_executable, Path.join(checkout, @script)}, port_opts)

    case collect(port, [], System.monotonic_time(:millisecond) + timeout_ms) do
      {:timeout, output} -> {:error, :timeout, nil, output}
      {0, output} -> if File.regular?(tarball), do: :ok, else: {:error, :failed, 0, output <> "\n(no runner tarball written)"}
      {status, output} -> {:error, cause(output), status, output}
    end
  end

  defp collect(port, output, deadline) do
    receive do
      {^port, {:data, data}} -> collect(port, [output, data], deadline)
      {^port, {:exit_status, status}} -> {status, IO.iodata_to_binary(output)}
    after
      max(deadline - System.monotonic_time(:millisecond), 0) ->
        kill(port)
        {:timeout, IO.iodata_to_binary(output)}
    end
  end

  defp kill(port) do
    {:os_pid, os_pid} = Port.info(port, :os_pid)
    System.cmd("kill", ["-STOP", "--", "-#{os_pid}"], stderr_to_stdout: true)
    ProcessTree.terminate_port_descendants(port)
    System.cmd("kill", ["-KILL", "--", "-#{os_pid}"], stderr_to_stdout: true)
    close(port)
  end

  # The killed group's end may close the port first (Linux does), and `Port.close/1` on a closed
  # port raises; sending the close command to it does not.
  defp close(port), do: send(port, {self(), :close})

  # The known causes, read from the script's and Docker's own words.
  defp cause(output) do
    cond do
      output =~ "uncommitted changes" -> :dirty_checkout
      output =~ ~r/Cannot connect to the Docker daemon|Is the docker daemon running|docker: (command )?not found|docker: No such file/i -> :docker_unavailable
      true -> :failed
    end
  end

  defp finish(state, {key, ticket}, :ok) do
    Logger.info("runner_build.done #{context(key, ticket)}")
    notify(state)
    %{state | builds: Map.put(state.builds, key, :done)}
  end

  defp finish(state, {key, ticket}, {:error, cause, exit_status, output}) do
    Logger.warning("runner_build.failed #{context(key, ticket)} cause=#{cause} exit_status=#{inspect(exit_status)} output_tail=#{inspect(tail(output))}")
    retry_at = retry_at(cause, state)
    notify(state)
    %{state | builds: Map.put(state.builds, key, {:failed, Map.fetch!(@reasons, cause), retry_at})}
  end

  # Uncommitted changes fail every build of the tree until they are committed: no timer.
  defp retry_at(:dirty_checkout, _state), do: nil

  defp retry_at(_cause, state) do
    Process.send_after(self(), :retry_due, state.retry_after_ms)
    DateTime.add(DateTime.utc_now(), state.retry_after_ms, :millisecond)
  end

  defp uncommitted_changes?(checkout) do
    {_output, status} = Workspace.safe_git(["-C", checkout, "diff", "--quiet", "HEAD", "--"], stderr_to_stdout: true)
    status != 0
  end

  # The ask runs in its own process: the orchestrator may be asking this server at that moment.
  defp notify(state) do
    {:ok, _pid} = Task.start(state.notify)
    :ok
  end

  defp buildable?(checkout) do
    host_agent = Application.get_env(:symphony_elixir, :host_agent, [])
    recorded_tree = Application.get_env(:symphony_elixir, :build, [])[:runner_tree]

    host_agent[:runner_dir] == nil and recorded_tree in [nil, ""] and File.regular?(Path.join(checkout, @script))
  end

  defp context({runner_tree, platform}, ticket) do
    "issue_id=#{ticket[:issue_id]} issue_identifier=#{ticket[:identifier]} runner_tree=#{runner_tree} platform=#{platform}"
  end

  defp tail(output), do: output |> String.split("\n", trim: true) |> Enum.take(-@log_tail_lines) |> Enum.join("\n")
end
