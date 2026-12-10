defmodule SymphonyElixir.Infrastructure.Tunnels do
  @moduledoc """
  The `cloudflared` connectors Symphony runs, one per Cloudflare tunnel its public address uses
  (`SymphonyElixir.Infrastructure.Address`): `cloudflared tunnel --config <dir>/cloudflared.yml
  --no-autoupdate run`, the tunnel's token in the environment as `TUNNEL_TOKEN`, so it is on no
  command line (`ps`) and in no log. The connector's ingress is the configuration Cloudflare keeps
  for the tunnel; the config file is Symphony's own and empty, so a `~/.cloudflared/config.yml` or
  `/etc/cloudflared/config.yml` left from a setup by hand is never read.

  A connector that stops is started again after 1 s, the wait doubling up to 5 minutes while it
  keeps stopping, and starting over once it ran a minute; each stop is told to `on_stop`
  (`fn tunnel_id, sentence -> _ end`), so the address it carries shows it at once. The sentence
  says the exit status and the last line `cloudflared` wrote (its last error line when it wrote
  one): the last 20 lines of its output are kept, the token blanked out should it ever appear.
  Stopping a connector kills it and its children.

  `cloudflared` is the path `run/4` is given: the one
  `SymphonyElixir.Infrastructure.Cloudflared.install/2` answered, Symphony's pinned version in its
  own state folder. A `cloudflared` on the PATH or from Homebrew is never used.

  A restart of this process (it crashed) starts with no connector: the address's owner watches it
  and runs each connector again (`SymphonyElixir.Infrastructure.Address`).

  Each running connector's process id is kept in `<dir>/<tunnel id>.pid`, `<dir>` being
  `<state root>/tunnels`. A
  connector left running when Symphony itself stopped hard (the BEAM killed, the machine's power)
  is stopped when this process starts, before any connector runs again: a pid file whose process
  is still a `cloudflared tunnel` is that orphan. Every pid file is then removed.
  """

  use GenServer

  require Logger

  alias SymphonyElixir.{Paths, ProcessTree}

  @min_backoff_ms 1_000
  @max_backoff_ms 300_000
  @stable_ms 60_000
  @tail_lines 20

  @doc """
  Starts the connectors' owner. `opts`: `:name`, `:on_stop`, `:timer` (`fn ms, message -> ref end`),
  `:clock` (monotonic milliseconds) and `:dir` (where the config and pid files are), for tests.
  """
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))

  @doc """
  Runs the connector of `tunnel_id` with `token` and the `cloudflared` at `path`, unless it runs
  with that token and path, or waits to start again with them (its backoff goes on: a connector
  failing for its own reason isn't started sooner by being asked again). One with another token
  or another `cloudflared` (an older version) is started again with these.
  """
  @spec run(GenServer.server(), String.t(), String.t(), Path.t()) :: :ok
  def run(server, tunnel_id, token, path) when is_binary(tunnel_id) and is_binary(token) and is_binary(path) do
    GenServer.call(server, {:run, tunnel_id, token, path})
  end

  @doc """
  This machine's network changed (`Address.network_back/1`): each connector waiting to start again
  starts now, its wait starting over, since the network it lacked may be back. While this process
  restarts there is none waiting: nothing to do.
  """
  @spec network_changed(GenServer.server()) :: :ok
  def network_changed(server) do
    GenServer.call(server, :network_changed)
  catch
    :exit, _not_running -> :ok
  end

  @doc "Stops the connector of `tunnel_id`; one that doesn't run is stopped."
  @spec stop(GenServer.server(), String.t()) :: :ok
  def stop(server, tunnel_id) when is_binary(tunnel_id), do: GenServer.call(server, {:stop, tunnel_id})

  @doc "The tunnels whose connector runs or waits to start again."
  @spec running(GenServer.server()) :: [String.t()]
  def running(server), do: GenServer.call(server, :running)

  defp new_tunnel(token, path), do: %{token: token, path: path, failures: 0, port: nil, os_pid: nil, began: nil, timer: nil, tail: []}

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)
    me = self()
    dir = Keyword.get_lazy(opts, :dir, fn -> Path.join(Paths.state_root(), "tunnels") end)
    stop_orphans(dir)
    config = Path.join(dir, "cloudflared.yml")
    :ok = File.mkdir_p(dir)
    :ok = File.write(config, "{}\n")

    {:ok,
     %{
       pid_dir: dir,
       config: config,
       on_stop: Keyword.get(opts, :on_stop, fn _tunnel_id, _sentence -> :ok end),
       timer: Keyword.get(opts, :timer, fn ms, message -> Process.send_after(me, message, ms) end),
       clock: Keyword.get(opts, :clock, fn -> System.monotonic_time(:millisecond) end),
       tunnels: %{}
     }}
  end

  @impl true
  def handle_call({:run, tunnel_id, token, path}, _from, state) do
    case Map.fetch(state.tunnels, tunnel_id) do
      {:ok, %{path: ^path, token: ^token}} ->
        {:reply, :ok, state}

      {:ok, other} ->
        cancel(other)
        drop_pid(state.pid_dir, tunnel_id)
        {:reply, :ok, start(%{state | tunnels: Map.delete(state.tunnels, tunnel_id)}, tunnel_id, new_tunnel(token, path))}

      :error ->
        {:reply, :ok, start(state, tunnel_id, new_tunnel(token, path))}
    end
  end

  def handle_call({:stop, tunnel_id}, _from, state) do
    case Map.pop(state.tunnels, tunnel_id) do
      {nil, _tunnels} ->
        {:reply, :ok, state}

      {tunnel, tunnels} ->
        cancel(tunnel)
        drop_pid(state.pid_dir, tunnel_id)
        {:reply, :ok, %{state | tunnels: tunnels}}
    end
  end

  def handle_call(:network_changed, _from, state) do
    waiting = for {id, %{port: nil} = tunnel} <- state.tunnels, do: {id, tunnel}

    state =
      Enum.reduce(waiting, state, fn {id, tunnel}, state ->
        cancel(tunnel)
        start(state, id, %{tunnel | failures: 0, timer: nil})
      end)

    {:reply, :ok, state}
  end

  def handle_call(:running, _from, state), do: {:reply, state.tunnels |> Map.keys() |> Enum.sort(), state}

  @impl true
  def handle_info({port, {:exit_status, status}}, state) when is_port(port) do
    case Enum.find(state.tunnels, fn {_id, tunnel} -> tunnel.port == port end) do
      {tunnel_id, tunnel} -> {:noreply, stopped(state, tunnel_id, tunnel, status)}
      nil -> {:noreply, state}
    end
  end

  # A start whose wait was cut short (`run/4` started it already) finds it running: nothing to do.
  def handle_info({:start, tunnel_id}, state) do
    case Map.fetch(state.tunnels, tunnel_id) do
      {:ok, %{port: nil} = tunnel} -> {:noreply, start(state, tunnel_id, %{tunnel | timer: nil})}
      _running_or_stopped -> {:noreply, state}
    end
  end

  # cloudflared's output: its last lines are kept, for the sentence a stop says.
  def handle_info({port, {:data, data}}, state) when is_port(port) do
    case Enum.find(state.tunnels, fn {_id, tunnel} -> tunnel.port == port end) do
      {tunnel_id, tunnel} -> {:noreply, put_in(state.tunnels[tunnel_id], %{tunnel | tail: tail(tunnel, data)})}
      nil -> {:noreply, state}
    end
  end

  # The links of ports already closed.
  def handle_info(_message, state), do: {:noreply, state}

  defp tail(tunnel, data) do
    lines = data |> String.replace(tunnel.token, "…") |> String.split(["\r\n", "\n"], trim: true)
    Enum.take(tunnel.tail ++ lines, -@tail_lines)
  end

  @impl true
  def terminate(_reason, state) do
    Enum.each(state.tunnels, fn {id, tunnel} ->
      kill(tunnel)
      drop_pid(state.pid_dir, id)
    end)

    :ok
  end

  defp start(state, tunnel_id, tunnel) do
    options = [
      :binary,
      :exit_status,
      :stderr_to_stdout,
      :hide,
      args: ["tunnel", "--config", state.config, "--no-autoupdate", "run"],
      env: [{~c"TUNNEL_TOKEN", String.to_charlist(tunnel.token)}]
    ]

    port = Port.open({:spawn_executable, tunnel.path}, options)
    os_pid = with {:os_pid, pid} <- Port.info(port, :os_pid), do: pid
    if is_integer(os_pid), do: keep_pid(state.pid_dir, tunnel_id, os_pid)
    Logger.info("address.tunnel_started tunnel_id=#{tunnel_id}")
    put_in(state.tunnels[tunnel_id], %{tunnel | port: port, os_pid: os_pid, began: state.clock.(), tail: []})
  rescue
    error in ErlangError ->
      Logger.warning("address.tunnel_start_failed tunnel_id=#{tunnel_id} reason=#{inspect(Exception.message(error))}")
      stopped(state, tunnel_id, tunnel, nil)
  end

  defp keep_pid(pid_dir, tunnel_id, os_pid) do
    with :ok <- File.mkdir_p(pid_dir), do: File.write(pid_file(pid_dir, tunnel_id), Integer.to_string(os_pid))
  end

  defp drop_pid(pid_dir, tunnel_id), do: File.rm(pid_file(pid_dir, tunnel_id))
  defp pid_file(pid_dir, tunnel_id), do: Path.join(pid_dir, tunnel_id <> ".pid")

  # A pid file left behind names a connector Symphony didn't stop: stopped if its process is still
  # a `cloudflared tunnel` (a pid the system gave another process since is left alone).
  defp stop_orphans(pid_dir) do
    for file <- Path.wildcard(Path.join(pid_dir, "*.pid")) do
      with {:ok, text} <- File.read(file),
           {os_pid, ""} <- Integer.parse(String.trim(text)),
           {args, 0} <- System.cmd("ps", ["-p", Integer.to_string(os_pid), "-o", "args="], stderr_to_stdout: true),
           true <- args =~ "cloudflared" and args =~ "tunnel" do
        Logger.warning("address.tunnel_orphan_stopped os_pid=#{os_pid}")
        System.cmd("kill", ["-TERM", Integer.to_string(os_pid)], stderr_to_stdout: true)
      end

      File.rm(file)
    end
  end

  defp stopped(state, tunnel_id, tunnel, status) do
    drop_pid(state.pid_dir, tunnel_id)
    ran_ms = if tunnel.began, do: state.clock.() - tunnel.began, else: 0
    failures = if ran_ms >= @stable_ms, do: 1, else: tunnel.failures + 1
    wait_ms = backoff_ms(failures)
    sentence = stop_sentence(status, cause(tunnel.tail))
    Logger.warning("address.tunnel_stopped tunnel_id=#{tunnel_id} reason=#{inspect(sentence)} restart_in_ms=#{wait_ms}")
    state.on_stop.(tunnel_id, sentence)
    timer = state.timer.(wait_ms, {:start, tunnel_id})
    put_in(state.tunnels[tunnel_id], %{tunnel | port: nil, os_pid: nil, began: nil, failures: failures, timer: timer})
  end

  @doc "How long a connector waits before its `failures`th start in a row: 1 s, doubling, at most 5 minutes."
  @spec backoff_ms(pos_integer()) :: pos_integer()
  def backoff_ms(failures) when is_integer(failures) and failures > 0, do: min(@min_backoff_ms * Integer.pow(2, min(failures - 1, 20)), @max_backoff_ms)

  defp stop_sentence(nil, _cause), do: "cloudflared didn't start."
  defp stop_sentence(status, nil) when status > 128, do: "cloudflared was killed by signal #{status - 128}."
  defp stop_sentence(status, nil), do: "cloudflared stopped (exit status #{status})."
  defp stop_sentence(status, cause), do: String.trim_trailing(stop_sentence(status, nil), ".") <> ": " <> cause

  # Its last error line, else its last line, short enough for one line.
  defp cause([]), do: nil

  defp cause(lines) do
    line = Enum.find(Enum.reverse(lines), List.last(lines), &(&1 =~ ~r/\bERR\b|error/i))
    line = String.trim(line)
    if String.length(line) > 160, do: String.slice(line, 0, 159) <> "…", else: line
  end

  defp cancel(tunnel) do
    kill(tunnel)
    if tunnel.timer, do: Process.cancel_timer(tunnel.timer)
  end

  defp kill(%{port: nil}), do: :ok

  defp kill(%{port: port, os_pid: os_pid}) do
    ProcessTree.terminate_port_descendants(port)
    if is_integer(os_pid), do: System.cmd("kill", ["-TERM", Integer.to_string(os_pid)], stderr_to_stdout: true)

    # Asked, not called: a port that already closed (its process gone) ignores it.
    send(port, {self(), :close})
    :ok
  end
end
