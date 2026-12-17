defmodule SymphonyElixir.Infrastructure.DeployRunner do
  @moduledoc """
  Moves the running deploys on (`SymphonyElixir.Infrastructure.Deploys.advance/2`): at start, since a restart
  may have come in the middle of one, when one starts or its host said something new (`wake/1`), and every few
  seconds while one is not done. With none left it waits to be woken.
  """

  use GenServer

  require Logger

  alias SymphonyElixir.Infrastructure.Deploys

  @interval_ms 5_000

  @doc "Starts the runner; `opts` takes its `:name` and `:interval_ms`."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))

  @doc "Has the runner look at the deploys now."
  @spec wake(GenServer.server()) :: :ok
  def wake(server \\ __MODULE__), do: GenServer.cast(server, :wake)

  @impl true
  def init(opts), do: {:ok, %{interval_ms: Keyword.get(opts, :interval_ms, @interval_ms), timer: nil}, {:continue, :run}}

  @impl true
  def handle_continue(:run, state), do: {:noreply, run(state)}

  @impl true
  def handle_cast(:wake, state), do: {:noreply, run(state)}

  @impl true
  def handle_info(:run, state), do: {:noreply, run(state)}

  defp run(state) do
    if state.timer, do: Process.cancel_timer(state.timer)
    waiting? = Deploys.unfinished() |> Enum.map(&advance(&1.id)) |> Enum.any?(&(&1 == :wait))
    %{state | timer: if(waiting?, do: Process.send_after(self(), :run, state.interval_ms))}
  end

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
