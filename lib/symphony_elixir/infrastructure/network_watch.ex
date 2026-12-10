defmodule SymphonyElixir.Infrastructure.NetworkWatch do
  @moduledoc """
  Tells Symphony's address when this machine's network changes (`Address.network_changed/1`), so an
  address that couldn't come back is brought back at once, not at the end of its backoff: a change
  is a trigger, never a timer.

  It reads the OS's own monitor: `ip monitor address route` on Linux, `route -n monitor` on a Mac
  (so a Mac running Symphony without the app has it too), each printing lines for every address or
  route added or removed; lines within `settle_ms` (2 seconds) of the last are one change. When the
  command ends, it is started again after `settle_ms`. On a Mac the app tells Symphony too
  (`NWPathMonitor`, `POST /api/v1/control/infrastructure/network_changed`): the address takes the two
  as one change (`Address.network_changed/1`).
  """

  use GenServer

  require Logger

  alias SymphonyElixir.Infrastructure.Address

  @linux {"ip", ["monitor", "address", "route"]}
  @mac {"route", ["-n", "monitor"]}
  @settle_ms 2_000

  @doc """
  Starts the watch. `opts`: `:name`, `:command` (`{program, args}`, the OS's monitor by default:
  `command/1`), `:notify` (called once per change, `Address.network_changed/0` by default) and
  `:settle_ms`. Ignored (`:ignore`) when the program isn't on this machine.
  """
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))

  @doc "The network monitor of the OS `os` (this one by default)."
  @spec command({atom(), atom()}) :: {String.t(), [String.t()]}
  def command(os \\ :os.type()), do: if(os == {:unix, :darwin}, do: @mac, else: @linux)

  @impl true
  def init(opts) do
    {program, args} = Keyword.get_lazy(opts, :command, fn -> command() end)

    case System.find_executable(program) do
      nil ->
        Logger.info("network_watch.off reason=#{program} not found")
        :ignore

      path ->
        state = %{path: path, args: args, notify: Keyword.get(opts, :notify, &Address.network_changed/0), settle_ms: Keyword.get(opts, :settle_ms, @settle_ms), timer: nil}
        {:ok, open(state)}
    end
  end

  @impl true
  def handle_info({port, {:data, _line}}, %{port: port} = state) do
    if state.timer, do: Process.cancel_timer(state.timer)
    {:noreply, %{state | timer: Process.send_after(self(), :settled, state.settle_ms)}}
  end

  def handle_info(:settled, state) do
    Logger.info("network_watch.changed")
    state.notify.()
    {:noreply, %{state | timer: nil}}
  end

  def handle_info({port, {:exit_status, status}}, %{port: port} = state) do
    Logger.warning("network_watch.stopped exit_status=#{status}")
    Process.send_after(self(), :reopen, state.settle_ms)
    {:noreply, %{state | port: nil}}
  end

  def handle_info(:reopen, state), do: {:noreply, open(state)}

  defp open(state) do
    port = Port.open({:spawn_executable, state.path}, [:binary, :exit_status, :stderr_to_stdout, args: state.args])
    Map.put(state, :port, port)
  end
end
