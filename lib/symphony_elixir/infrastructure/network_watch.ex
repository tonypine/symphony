defmodule SymphonyElixir.Infrastructure.NetworkWatch do
  @moduledoc """
  Tells Symphony's address when this machine's network changes (`Address.network_changed/1`), so an
  address that couldn't come back is brought back at once, not at the end of its backoff: a change
  is a trigger, never a timer.

  On Linux (a headless Symphony) it reads `ip monitor address route`, which prints a line for each
  address or route added or removed; lines within `settle_ms` (2 seconds) of the last are one
  change. When the command ends, it is started again after `settle_ms`. On a Mac nothing runs here:
  the app watches the network itself (`NWPathMonitor`) and tells Symphony through the control API
  (`POST /api/v1/control/infrastructure/network_changed`).
  """

  use GenServer

  require Logger

  alias SymphonyElixir.Infrastructure.Address

  @command {"ip", ["monitor", "address", "route"]}
  @settle_ms 2_000

  @doc """
  Starts the watch. `opts`: `:name`, `:command` (`{program, args}`, `ip monitor address route` by
  default), `:notify` (called once per change, `Address.network_changed/0` by default) and
  `:settle_ms`. Ignored (`:ignore`) when the program isn't on this machine.
  """
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))

  @impl true
  def init(opts) do
    {program, args} = Keyword.get(opts, :command, @command)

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
