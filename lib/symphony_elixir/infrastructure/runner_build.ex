defmodule SymphonyElixir.Infrastructure.RunnerBuild do
  @moduledoc """
  Symphony builds the runner a run on a host needs (`SymphonyElixir.Infrastructure.RunnerTarball`)
  itself when it runs from a source checkout and does not hold it: the dispatch gate asks
  (`request/3`) whenever it would hold a run for a runner of this build's tree on a platform
  (`SymphonyElixir.RemoteRuns.Dispatcher`), and the first ask starts
  `scripts/build-runner.sh <platform> <checkout>/_build/runner-dist`, the folder `RunnerTarball`
  reads. One build per runner tree and platform at a time, in a task, so an ask never waits on it.

  A build stands `building` (since when), `failed` (the last lines of its output, and when it is
  tried again: ten minutes after it failed) or done. Its end, either way, and its retry falling due
  each ask for a dispatch cycle at once (`notify`, by default `SymphonyElixir.Orchestrator.request_refresh/0`,
  the path `POST /api/v1/refresh` queues), never waiting for the next poll: a run waiting for the
  runner then goes, and the hold that says the build failed says so now. Kept in memory: a restart
  forgets a failure, so the next ask builds again.

  Symphony builds nothing (`:not_buildable`) outside a source checkout: in a release (it records its
  runner tree, and carries every platform's runner), where `:host_agent` `runner_dir` names the one
  folder runners are read from, when the checkout has no `scripts/build-runner.sh`, with no runner
  tree (no git checkout), or when no builder runs (tests, unless a test starts one).

  Options (`start_link/1`): `checkout` (default the working directory, where `RunnerTarball` reads
  `_build/runner-dist`), `notify`, `retry_after_ms` (default ten minutes) and `name`.
  """

  use GenServer

  alias SymphonyElixir.Infrastructure.RunnerTarball
  alias SymphonyElixir.Orchestrator

  @retry_after_ms :timer.minutes(10)
  @script "scripts/build-runner.sh"
  @out_dir "_build/runner-dist"
  @reason_lines 3
  @reason_length 300

  @typedoc """
  Where the build of a missing runner stands: building since when, failed with why and when it is
  tried again, or never built here (`:not_buildable`).
  """
  @type status :: {:building, DateTime.t()} | {:failed, String.t(), DateTime.t()} | :not_buildable

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))

  @doc """
  Asks for the runner of `runner_tree` on `platform`, which Symphony does not hold: starts its build
  unless one is under way or failed less than the retry delay ago, and answers where it stands.
  """
  @spec request(String.t() | nil, String.t(), GenServer.server()) :: status()
  def request(runner_tree, platform, server \\ __MODULE__) when is_binary(platform) do
    if is_binary(runner_tree), do: GenServer.call(server, {:request, runner_tree, platform}), else: :not_buildable
  catch
    :exit, _not_running -> :not_buildable
  end

  @impl true
  def init(opts) do
    {:ok,
     %{
       checkout: Keyword.get_lazy(opts, :checkout, &File.cwd!/0),
       notify: Keyword.get(opts, :notify, &Orchestrator.request_refresh/0),
       retry_after_ms: Keyword.get(opts, :retry_after_ms, @retry_after_ms),
       builds: %{},
       tasks: %{}
     }}
  end

  @impl true
  def handle_call({:request, runner_tree, platform}, _from, state) do
    key = {runner_tree, platform}

    cond do
      not buildable?(state.checkout) -> {:reply, :not_buildable, state}
      build = standing(state.builds[key]) -> {:reply, build, state}
      true -> start_build(state, key)
    end
  end

  @impl true
  def handle_info({ref, result}, state) when is_map_key(state.tasks, ref) do
    Process.demonitor(ref, [:flush])
    {key, tasks} = Map.pop(state.tasks, ref)
    {:noreply, finish(%{state | tasks: tasks}, key, result)}
  end

  def handle_info({:DOWN, ref, :process, _pid, reason}, state) when is_map_key(state.tasks, ref) do
    {key, tasks} = Map.pop(state.tasks, ref)
    {:noreply, finish(%{state | tasks: tasks}, key, {:error, "the build stopped: " <> first_line(Exception.format_exit(reason))})}
  end

  def handle_info(:retry_due, state) do
    notify(state)
    {:noreply, state}
  end

  # What an ask answers without starting a build: one under way, or one failed whose retry is not due.
  defp standing({:building, _since} = building), do: building

  defp standing({:failed, _why, retry_at} = failed) do
    if DateTime.before?(DateTime.utc_now(), retry_at), do: failed
  end

  defp standing(_done_or_none), do: nil

  defp start_build(state, {runner_tree, platform} = key) do
    checkout = state.checkout
    out_dir = Path.join(checkout, @out_dir)
    tarball = Path.join(out_dir, RunnerTarball.file_name(runner_tree, platform))
    run_build = fn -> build(checkout, platform, out_dir, tarball) end
    task = Task.Supervisor.async_nolink(SymphonyElixir.TaskSupervisor, run_build)
    building = {:building, DateTime.truncate(DateTime.utc_now(), :second)}
    state = %{state | builds: Map.put(state.builds, key, building), tasks: Map.put(state.tasks, task.ref, key)}
    {:reply, building, state}
  end

  defp build(checkout, platform, out_dir, tarball) do
    {output, status} = System.cmd(Path.join(checkout, @script), [platform, out_dir], cd: checkout, stderr_to_stdout: true)

    cond do
      status != 0 -> {:error, last_lines(output) || "the build exited with status #{status}"}
      File.regular?(tarball) -> :ok
      true -> {:error, "the build ended without the runner tarball"}
    end
  end

  defp finish(state, key, :ok) do
    notify(state)
    %{state | builds: Map.put(state.builds, key, :done)}
  end

  defp finish(state, key, {:error, why}) do
    retry_at = DateTime.add(DateTime.utc_now(), state.retry_after_ms, :millisecond)
    Process.send_after(self(), :retry_due, state.retry_after_ms)
    notify(state)
    %{state | builds: Map.put(state.builds, key, {:failed, why, retry_at})}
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

  # The last lines of the build's output, plain: no colour codes, no blank lines, no closing period.
  defp last_lines(output) do
    lines =
      output
      |> String.replace(~r/\e\[[0-9;]*[A-Za-z]/, "")
      |> String.split("\n")
      |> Enum.map(&String.trim/1)
      |> Enum.reject(&(&1 == ""))
      |> Enum.take(-@reason_lines)

    case lines do
      [] -> nil
      lines -> lines |> Enum.join(" ") |> String.trim_trailing(".") |> keep_end()
    end
  end

  defp keep_end(text), do: if(String.length(text) > @reason_length, do: String.slice(text, -@reason_length, @reason_length), else: text)

  defp first_line(text), do: text |> String.split("\n") |> hd()
end
