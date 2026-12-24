defmodule SymphonyElixir.Infrastructure.DeployRunner do
  @moduledoc """
  Moves the running deploys on (`SymphonyElixir.Infrastructure.Deploys.advance/2`), the sites that go to another
  host (`SymphonyElixir.Infrastructure.EnvironmentMove.advance/2`), and the removals of environments
  (`SymphonyElixir.Infrastructure.EnvironmentRemoval.advance/2`): at start, since a restart
  may have come in the middle of one, when one starts or its host said something new (`wake/1`), and every few
  seconds while one is not done, sooner while the address of one is answering. It also looks at the addresses of a host
  (`SymphonyElixir.Infrastructure.AddressKeeper`) at start, as the host reports (`keep_addresses/2`) and, by the same
  timer, when the host has said nothing for a while, one thing at a time, so that no check meets a deploy in the
  middle of a switch. With no deploy to move and no host with a tunnel it waits to be woken.
  """

  use GenServer

  require Logger

  alias SymphonyElixir.Infrastructure.{AddressKeeper, Deploys, EnvironmentMove, EnvironmentRemoval}

  @interval_ms 5_000
  # An address must answer several times in a row (`Deploys.advance/2`'s `:soon`): it is asked again this soon.
  @soon_ms 2_000
  # A host reports every 30 seconds: what came while the runner was busy is one check.
  @check_interval_ms 20_000
  # A host that has not reported for this long has its addresses looked at all the same: a late write waits for none.
  @silent_interval_ms 45_000

  @doc "Starts the runner; `opts` takes its `:name`, `:interval_ms`, `:soon_ms`, `:check_interval_ms` and `:silent_interval_ms`."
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
    state = %{
      interval_ms: Keyword.get(opts, :interval_ms, @interval_ms),
      soon_ms: Keyword.get(opts, :soon_ms, @soon_ms),
      check_interval_ms: Keyword.get(opts, :check_interval_ms, @check_interval_ms),
      silent_interval_ms: Keyword.get(opts, :silent_interval_ms, @silent_interval_ms),
      timer: nil,
      checked: %{}
    }

    {:ok, state, {:continue, :run}}
  end

  @impl true
  def handle_continue(:run, state) do
    {:noreply, run(state)}
  end

  @impl true
  def handle_cast(:wake, state), do: {:noreply, run(state)}

  def handle_cast({:keep_addresses, host_id}, state) do
    {:noreply, if(checked_within?(state, host_id, state.check_interval_ms), do: state, else: check(state, host_id))}
  end

  @impl true
  def handle_info(:run, state), do: {:noreply, run(state)}

  defp run(state) do
    if state.timer, do: Process.cancel_timer(state.timer)
    modules = [Deploys, EnvironmentMove, EnvironmentRemoval]
    unfinished = for module <- modules, %{id: id} <- module.unfinished(), do: advance(module, id)
    host_ids = AddressKeeper.host_ids()
    state = host_ids |> Enum.reject(&checked_within?(state, &1, state.silent_interval_ms)) |> Enum.reduce(state, &check(&2, &1))

    interval_ms =
      cond do
        :soon in unfinished -> state.soon_ms
        :wait in unfinished -> state.interval_ms
        host_ids != [] -> state.silent_interval_ms
        true -> nil
      end

    %{state | timer: interval_ms && Process.send_after(self(), :run, interval_ms)}
  end

  defp checked_within?(state, host_id, milliseconds) do
    checked_at = state.checked[host_id]
    checked_at != nil and System.monotonic_time(:millisecond) - checked_at < milliseconds
  end

  defp check(state, host_id) do
    :ok = AddressKeeper.keep(host_id, DateTime.utc_now())
    checked(state, host_id)
  rescue
    exception ->
      Logger.error("Addresses could not be checked host_id=#{host_id} reason=#{Exception.format(:error, exception, __STACKTRACE__)}")
      checked(state, host_id)
  end

  defp checked(state, host_id), do: put_in(state, [:checked, host_id], System.monotonic_time(:millisecond))

  defp advance(module, id) do
    case module.advance(id, DateTime.utc_now()) do
      :again -> advance(module, id)
      moved -> moved
    end
  rescue
    # One's defect stops neither the others nor its own next try.
    exception ->
      Logger.error("#{inspect(module)} could not be moved on id=#{id} reason=#{Exception.format(:error, exception, __STACKTRACE__)}")
      :wait
  end
end
