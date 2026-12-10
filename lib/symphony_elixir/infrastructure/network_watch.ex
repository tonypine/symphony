defmodule SymphonyElixir.Infrastructure.NetworkWatch do
  @moduledoc """
  Tells Symphony's address when this machine's network changes (`Address.network_changed/1`), so an
  address that couldn't come back is brought back at once, not at the end of its backoff: a change
  is a trigger, never a timer.

  It reads the OS's own monitor: `ip monitor address route` on Linux, `route -n monitor` on a Mac
  (so a Mac running Symphony without the app has it too). Only what changes where this machine is
  on the network counts (`change?/3`):

  - on a Mac, an address added to or removed from an interface (`RTM_NEWADDR`, `RTM_DELADDR`), an
    interface going up or down (`RTM_IFINFO`), and the default route added, removed or changed
    (`RTM_ADD`, `RTM_DELETE`, `RTM_CHANGE` whose destination is `default`). The routing socket's
    other messages (`RTM_MISS`, several a second on a busy Mac; `RTM_GET`, `RTM_RESOLVE`, the host
    routes cloned per peer) are not changes;
  - on Linux, a global address added or deleted (not a link-local or host-scope one, nor the same
    address told again when its lifetime is renewed) and a default route added or deleted (not the
    same route told again).

  Changes within `settle_ms` (2 seconds) of the last are one. When the command ends, it is started
  again after `settle_ms`, knowing nothing (it may have missed changes meanwhile); when this process stops, the command is killed (it reads no input, so
  closing its pipe alone would leave it running). On a Mac the app tells Symphony too
  (`NWPathMonitor`, `POST /api/v1/control/infrastructure/network_changed`): the address takes the two
  as one change (`Address.network_changed/1`).
  """

  use GenServer

  require Logger

  alias SymphonyElixir.Infrastructure.Address

  @linux {"ip", ["monitor", "address", "route"]}
  @mac {"route", ["-n", "monitor"]}
  @settle_ms 2_000
  @mac_address_messages ~w(RTM_NEWADDR RTM_DELADDR RTM_IFINFO RTM_IFINFO2)
  @mac_route_messages ~w(RTM_ADD RTM_DELETE RTM_CHANGE)

  @typedoc "What `change?/3` keeps between lines: the message a Mac line belongs to, the Linux addresses and default routes seen."
  @type seen :: %{route: nil | :message | :addresses, known: %{optional(String.t()) => true}}

  @doc """
  Starts the watch. `opts`: `:name`, `:command` (`{program, args}`, the OS's monitor by default:
  `command/1`), `:kind` (`:mac` or `:linux`, how its lines read: the OS's by default), `:notify`
  (called once per change, `Address.network_changed/0` by default) and `:settle_ms`. Ignored
  (`:ignore`) when the program isn't on this machine.
  """
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))

  @doc "The network monitor of the OS `os` (this one by default)."
  @spec command({atom(), atom()}) :: {String.t(), [String.t()]}
  def command(os \\ :os.type()), do: if(mac?(os), do: @mac, else: @linux)

  @doc "Nothing seen yet: where `change?/3` starts."
  @spec unseen() :: seen()
  def unseen, do: %{route: nil, known: %{}}

  @doc """
  Whether `line` of the monitor of `kind` (`:mac` or `:linux`) says this machine's place on the
  network changed, given what was `seen` before it; answers the new `seen` too.
  """
  @spec change?(:mac | :linux, String.t(), seen()) :: {boolean(), seen()}
  def change?(:mac, line, seen) do
    case {seen.route, mac_message(line)} do
      {_route, type} when type in @mac_address_messages -> {true, %{seen | route: nil}}
      {_route, type} when type in @mac_route_messages -> {false, %{seen | route: :message}}
      {_route, type} when is_binary(type) -> {false, %{seen | route: nil}}
      {:message, nil} -> {false, %{seen | route: if(String.starts_with?(line, "sockaddrs:"), do: :addresses, else: :message)}}
      {:addresses, nil} -> {default_destination?(line), %{seen | route: nil}}
      {nil, nil} -> {false, seen}
    end
  end

  def change?(:linux, line, seen) do
    {deleted, rest} = linux_deleted(String.trim(line))

    case linux_key(rest) do
      nil -> {false, seen}
      key when deleted -> {Map.has_key?(seen.known, key), %{seen | known: Map.delete(seen.known, key)}}
      key -> {not Map.has_key?(seen.known, key), %{seen | known: Map.put(seen.known, key, true)}}
    end
  end

  defp mac_message(line) do
    case Regex.run(~r/^(RTM_[A-Z0-9]+):/, line) do
      [_line, type] -> type
      nil -> nil
    end
  end

  defp default_destination?(line), do: (line |> String.split() |> List.first()) in ["default", "0.0.0.0", "::"]

  defp linux_deleted("Deleted " <> rest), do: {true, rest}
  defp linux_deleted(line), do: {false, line}

  # "2: eth0    inet 10.0.0.5/24 brd … scope global dynamic eth0": the interface and its address, when
  # global. "default via 10.0.0.1 dev eth0 …": the gateway and the interface.
  defp linux_key(line) do
    cond do
      match = Regex.run(~r/^\d+:\s+(\S+)\s+inet6?\s+(\S+).*\bscope global\b/, line) ->
        [_line, interface, address] = match
        "address #{interface} #{address}"

      match = Regex.run(~r/^default\s+via\s+(\S+)\s+dev\s+(\S+)/, line) ->
        [_line, gateway, interface] = match
        "default #{gateway} #{interface}"

      true ->
        nil
    end
  end

  defp mac?(os), do: os == {:unix, :darwin}
  defp os_kind, do: if(mac?(:os.type()), do: :mac, else: :linux)

  @impl true
  def init(opts) do
    {program, args} = Keyword.get_lazy(opts, :command, fn -> command() end)

    case System.find_executable(program) do
      nil ->
        Logger.info("network_watch.off reason=#{program} not found")
        :ignore

      path ->
        Process.flag(:trap_exit, true)
        kind = Keyword.get_lazy(opts, :kind, &os_kind/0)
        notify = Keyword.get(opts, :notify, &Address.network_changed/0)
        state = %{path: path, args: args, kind: kind, notify: notify, settle_ms: Keyword.get(opts, :settle_ms, @settle_ms), timer: nil, seen: unseen()}
        {:ok, open(state)}
    end
  end

  @impl true
  def handle_info({port, {:data, {_eol, line}}}, %{port: port} = state) do
    case change?(state.kind, line, state.seen) do
      {true, seen} ->
        if state.timer, do: Process.cancel_timer(state.timer)
        {:noreply, %{state | seen: seen, timer: Process.send_after(self(), :settled, state.settle_ms)}}

      {false, seen} ->
        {:noreply, %{state | seen: seen}}
    end
  end

  def handle_info(:settled, state) do
    Logger.info("network_watch.changed")
    state.notify.()
    {:noreply, %{state | timer: nil}}
  end

  def handle_info({port, {:exit_status, status}}, %{port: port} = state) do
    Logger.warning("network_watch.stopped exit_status=#{status}")
    Process.send_after(self(), :reopen, state.settle_ms)
    {:noreply, %{state | port: nil, os_pid: nil}}
  end

  def handle_info(:reopen, state), do: {:noreply, open(state)}

  # The link of a port already closed.
  def handle_info({:EXIT, _port, _reason}, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, state) do
    if is_integer(state.os_pid), do: System.cmd("kill", ["-TERM", Integer.to_string(state.os_pid)], stderr_to_stdout: true)
    :ok
  end

  defp open(state) do
    port = Port.open({:spawn_executable, state.path}, [:binary, :exit_status, :stderr_to_stdout, {:line, 4096}, args: state.args])
    os_pid = with {:os_pid, pid} <- Port.info(port, :os_pid), do: pid
    Map.merge(state, %{port: port, os_pid: os_pid, seen: unseen()})
  end
end
