defmodule SymphonyElixir.Infrastructure.Tunnels do
  @moduledoc """
  The `cloudflared` connectors Symphony runs, one per Cloudflare tunnel its public address uses
  (`SymphonyElixir.Infrastructure.Address`): `cloudflared tunnel --no-autoupdate run`, the tunnel's
  token in the environment as `TUNNEL_TOKEN`, so it is on no command line (`ps`) and in no log. The
  connector's ingress is the configuration Cloudflare keeps for the tunnel.

  A connector that stops is started again after 1 s, the wait doubling up to 5 minutes while it
  keeps stopping, and starting over once it ran a minute; each stop is told to `on_stop`
  (`fn tunnel_id, sentence -> _ end`), so the address it carries shows it at once. Stopping a
  connector kills it and its children.

  `cloudflared` is the `:address` `cloudflared` path in the app's environment, else the one on the
  path or Homebrew's. `install/1` installs it with Homebrew when it is missing.
  """

  use GenServer

  require Logger

  alias SymphonyElixir.ProcessTree

  @min_backoff_ms 1_000
  @max_backoff_ms 300_000
  @stable_ms 60_000
  @homebrew_paths ["/opt/homebrew/bin/cloudflared", "/usr/local/bin/cloudflared"]
  @brew_paths ["/opt/homebrew/bin/brew", "/usr/local/bin/brew"]

  @typedoc "Runs a command with its arguments: `{output, exit status}`, as `System.cmd/3`."
  @type runner :: (String.t(), [String.t()] -> {String.t(), non_neg_integer()})

  @doc """
  Starts the connectors' owner. `opts`: `:name`, `:executable` (a path, or nil for none), `:on_stop`,
  `:timer` (`fn ms, message -> ref end`) and `:clock` (monotonic milliseconds), for tests.
  """
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))

  @doc "Runs the connector of `tunnel_id` with `token`, unless it runs; a missing `cloudflared` is refused."
  @spec run(GenServer.server(), String.t(), String.t()) :: :ok | {:error, String.t()}
  def run(server, tunnel_id, token) when is_binary(tunnel_id) and is_binary(token) do
    GenServer.call(server, {:run, tunnel_id, token})
  end

  @doc "Stops the connector of `tunnel_id`; one that doesn't run is stopped."
  @spec stop(GenServer.server(), String.t()) :: :ok
  def stop(server, tunnel_id) when is_binary(tunnel_id), do: GenServer.call(server, {:stop, tunnel_id})

  @doc "The tunnels whose connector runs or waits to start again."
  @spec running(GenServer.server()) :: [String.t()]
  def running(server), do: GenServer.call(server, :running)

  @doc "The path of `cloudflared`, or nil when this Mac has none."
  @spec executable() :: String.t() | nil
  def executable do
    case Application.get_env(:symphony_elixir, :address, [])[:cloudflared] do
      nil -> System.find_executable("cloudflared") || Enum.find(@homebrew_paths, &File.exists?/1)
      configured -> if File.exists?(configured), do: configured
    end
  end

  @doc """
  Installs `cloudflared` with Homebrew when it is missing; answers its path, or why it couldn't.
  `opts`: `:runner` (`fn command, args -> {output, status} end`) and `:brews`, the paths Homebrew
  may be at, for tests.
  """
  @spec install(keyword()) :: {:ok, String.t()} | {:error, String.t()}
  def install(opts \\ []) do
    runner = Keyword.get(opts, :runner, fn command, args -> System.cmd(command, args, stderr_to_stdout: true) end)
    brews = Keyword.get(opts, :brews, @brew_paths)

    case executable() do
      nil -> brew_install(Enum.find(brews, &File.exists?/1), runner)
      path -> {:ok, path}
    end
  end

  defp new_tunnel(token), do: %{token: token, failures: 0, port: nil, os_pid: nil, began: nil, timer: nil}

  defp brew_install(nil, _runner), do: {:error, "cloudflared isn't installed on this Mac, and Homebrew isn't there to install it."}

  defp brew_install(brew, runner) do
    case runner.(brew, ["install", "--quiet", "cloudflared"]) do
      {_output, 0} -> if path = executable(), do: {:ok, path}, else: {:error, "Homebrew installed cloudflared, but Symphony can't find it."}
      {_output, _status} -> {:error, "Homebrew couldn't install cloudflared."}
    end
  end

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)
    me = self()

    {:ok,
     %{
       executable: Keyword.get_lazy(opts, :executable, &executable/0),
       on_stop: Keyword.get(opts, :on_stop, fn _tunnel_id, _sentence -> :ok end),
       timer: Keyword.get(opts, :timer, fn ms, message -> Process.send_after(me, message, ms) end),
       clock: Keyword.get(opts, :clock, fn -> System.monotonic_time(:millisecond) end),
       tunnels: %{}
     }}
  end

  @impl true
  def handle_call({:run, _tunnel_id, _token}, _from, %{executable: nil} = state) do
    {:reply, {:error, "cloudflared isn't installed on this Mac."}, state}
  end

  def handle_call({:run, tunnel_id, token}, _from, state) do
    case Map.fetch(state.tunnels, tunnel_id) do
      {:ok, _running} -> {:reply, :ok, state}
      :error -> {:reply, :ok, start(state, tunnel_id, new_tunnel(token))}
    end
  end

  def handle_call({:stop, tunnel_id}, _from, state) do
    case Map.pop(state.tunnels, tunnel_id) do
      {nil, _tunnels} ->
        {:reply, :ok, state}

      {tunnel, tunnels} ->
        kill(tunnel)
        if tunnel.timer, do: Process.cancel_timer(tunnel.timer)
        {:reply, :ok, %{state | tunnels: tunnels}}
    end
  end

  def handle_call(:running, _from, state), do: {:reply, state.tunnels |> Map.keys() |> Enum.sort(), state}

  @impl true
  def handle_info({port, {:exit_status, status}}, state) when is_port(port) do
    case Enum.find(state.tunnels, fn {_id, tunnel} -> tunnel.port == port end) do
      {tunnel_id, tunnel} -> {:noreply, stopped(state, tunnel_id, tunnel, status)}
      nil -> {:noreply, state}
    end
  end

  def handle_info({:start, tunnel_id}, state) do
    case Map.fetch(state.tunnels, tunnel_id) do
      {:ok, tunnel} -> {:noreply, start(state, tunnel_id, %{tunnel | timer: nil})}
      :error -> {:noreply, state}
    end
  end

  # cloudflared's output, which names no token, and the links of ports already closed.
  def handle_info(_message, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, state) do
    Enum.each(state.tunnels, fn {_id, tunnel} -> kill(tunnel) end)
    :ok
  end

  defp start(state, tunnel_id, tunnel) do
    options = [
      :binary,
      :exit_status,
      :stderr_to_stdout,
      :hide,
      args: ["tunnel", "--no-autoupdate", "run"],
      env: [{~c"TUNNEL_TOKEN", String.to_charlist(tunnel.token)}]
    ]

    port = Port.open({:spawn_executable, state.executable}, options)
    os_pid = with {:os_pid, pid} <- Port.info(port, :os_pid), do: pid
    Logger.info("address.tunnel_started tunnel_id=#{tunnel_id}")
    put_in(state.tunnels[tunnel_id], %{tunnel | port: port, os_pid: os_pid, began: state.clock.()})
  rescue
    error in ErlangError ->
      Logger.warning("address.tunnel_start_failed tunnel_id=#{tunnel_id} reason=#{inspect(Exception.message(error))}")
      stopped(state, tunnel_id, tunnel, nil)
  end

  defp stopped(state, tunnel_id, tunnel, status) do
    ran_ms = if tunnel.began, do: state.clock.() - tunnel.began, else: 0
    failures = if ran_ms >= @stable_ms, do: 1, else: tunnel.failures + 1
    wait_ms = backoff_ms(failures)
    sentence = stop_sentence(status)
    Logger.warning("address.tunnel_stopped tunnel_id=#{tunnel_id} reason=#{inspect(sentence)} restart_in_ms=#{wait_ms}")
    state.on_stop.(tunnel_id, sentence)
    timer = state.timer.(wait_ms, {:start, tunnel_id})
    put_in(state.tunnels[tunnel_id], %{tunnel | port: nil, os_pid: nil, began: nil, failures: failures, timer: timer})
  end

  @doc "How long a connector waits before its `failures`th start in a row: 1 s, doubling, at most 5 minutes."
  @spec backoff_ms(pos_integer()) :: pos_integer()
  def backoff_ms(failures) when is_integer(failures) and failures > 0, do: min(@min_backoff_ms * Integer.pow(2, min(failures - 1, 20)), @max_backoff_ms)

  defp stop_sentence(nil), do: "cloudflared didn't start."
  defp stop_sentence(status) when status > 128, do: "cloudflared was killed by signal #{status - 128}."
  defp stop_sentence(status), do: "cloudflared stopped (exit status #{status})."

  defp kill(%{port: nil}), do: :ok

  defp kill(%{port: port, os_pid: os_pid}) do
    ProcessTree.terminate_port_descendants(port)
    if is_integer(os_pid), do: System.cmd("kill", ["-TERM", Integer.to_string(os_pid)], stderr_to_stdout: true)

    # Asked, not called: a port that already closed (its process gone) ignores it.
    send(port, {self(), :close})
    :ok
  end
end
