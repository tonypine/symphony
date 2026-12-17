defmodule SymphonyElixir.Infrastructure.DeployRunner do
  @moduledoc """
  Moves the running deploys on (`SymphonyElixir.Infrastructure.Deploys.advance/2`): at start, since a restart
  may have come in the middle of one, when one starts or its host said something new (`wake/1`), and every few
  seconds while one is not done. With none left it waits to be woken. It also looks at the addresses of a host
  (`SymphonyElixir.Infrastructure.AddressKeeper`) at start and as the host reports (`keep_addresses/2`), one thing at a
  time, so that no check meets a deploy in the middle of a switch.
  """

  use GenServer

  require Logger

  alias SymphonyElixir.Infrastructure.{AddressKeeper, Deploys}

  @interval_ms 5_000
  # A host reports every 30 seconds: what came while the runner was busy is one check.
  @check_interval_ms 20_000

  @doc "Starts the runner; `opts` takes its `:name`, `:interval_ms` and `:check_interval_ms`."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))

  @doc "Has the runner look at the deploys now."
  @spec wake(GenServer.server()) :: :ok
  def wake(server \\ __MODULE__), do: GenServer.cast(server, :wake)

  @doc "Has the runner look at the addresses of the host, which has just reported."
  @spec keep_addresses(GenServer.server(), String.t()) :: :ok
  def keep_addresses(server \\ __MODULE__, host_id), do: GenServer.cast(server, {:keep_addresses, host_id})

  @impl true
  def init(opts) do
    {:ok, %{interval_ms: Keyword.get(opts, :interval_ms, @interval_ms), check_interval_ms: Keyword.get(opts, :check_interval_ms, @check_interval_ms), timer: nil, checked: %{}}, {:continue, :run}}
  end

  @impl true
  def handle_continue(:run, state) do
    state = run(state)
    {:noreply, Enum.reduce(AddressKeeper.host_ids(), state, &check(&2, &1))}
  end

  @impl true
  def handle_cast(:wake, state), do: {:noreply, run(state)}

  def handle_cast({:keep_addresses, host_id}, state) do
    checked_at = state.checked[host_id]
    recent? = checked_at != nil and System.monotonic_time(:millisecond) - checked_at < state.check_interval_ms
    {:noreply, if(recent?, do: state, else: check(state, host_id))}
  end

  @impl true
  def handle_info(:run, state), do: {:noreply, run(state)}

  defp run(state) do
    if state.timer, do: Process.cancel_timer(state.timer)
    waiting? = Deploys.unfinished() |> Enum.map(&advance(&1.id)) |> Enum.any?(&(&1 == :wait))
    %{state | timer: if(waiting?, do: Process.send_after(self(), :run, state.interval_ms))}
  end

  defp check(state, host_id) do
    :ok = AddressKeeper.run(host_id, DateTime.utc_now())
    checked(state, host_id)
  rescue
    exception ->
      Logger.error("Addresses could not be checked host_id=#{host_id} reason=#{Exception.format(:error, exception, __STACKTRACE__)}")
      checked(state, host_id)
  end

  defp checked(state, host_id), do: put_in(state, [:checked, host_id], System.monotonic_time(:millisecond))

  defp advance(deploy_id) do
    case Deploys.advance(deploy_id, DateTime.utc_now()) do
      :again -> advance(deploy_id)
      moved -> moved
    end
  rescue
    # One deploy's defect stops neither the others nor its own next try.
    exception ->
      Logger.error("Deploy could not be moved on deploy_id=#{deploy_id} reason=#{Exception.format(:error, exception, __STACKTRACE__)}")
      :wait
  end
end
