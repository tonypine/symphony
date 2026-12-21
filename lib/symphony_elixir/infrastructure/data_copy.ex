defmodule SymphonyElixir.Infrastructure.DataCopy do
  @moduledoc """
  One copy of a site's data from the host it is on to another (`data.copy`), for a move of the site
  (`SymphonyElixir.Infrastructure.EnvironmentMove`). Neither host reaches the other, so the bytes go through this
  process, which lives as long as the copy: the agent of one puts numbered pieces, the other's takes them in their order
  (`SymphonyElixirWeb.AgentDataCopyController`), and each says at its end what it read or wrote.

  The bytes are in memory only, 4 MB of them at most: past it a put is answered `:full` and sent again, so the side
  that writes slowly slows the other down. They are in no file, log, record or crash report of Symphony's.

  It is over once both sides said how it went, which is kept on its move at once (`EnvironmentMove.copy_ended/4`): the
  process stays ten minutes, and a move read after them goes on from what it kept. The first failure is the copy's, and ends the other side: its next
  request is answered with it. So does a side not heard for a minute, as each says every few seconds that it goes on.
  Symphony restarting ends the copy: both agents are answered that there is none, and the move starts another.
  """

  use GenServer, restart: :temporary

  require Logger

  alias SymphonyElixir.Infrastructure.{CommandStream, DeployRunner, EnvironmentMove}
  alias SymphonyElixir.Infrastructure.HostCommand.Carriers

  @type_name "data.copy"
  @room_bytes 4 * 1024 * 1024
  @answer_ms 5_000
  @timings %{check_ms: 1_000, silent_ms: 60_000, keep_ended_ms: 10 * 60_000}

  @typedoc """
  A copy to start: its id, the move it is for, the two hosts with the Compose project the data is in on each, and the
  services to copy, in order.
  """
  @type request :: %{
          required(:id) => String.t(),
          optional(:move_id) => String.t(),
          required(:from) => %{host_id: String.t(), project: String.t()},
          required(:to) => %{host_id: String.t(), project: String.t()},
          required(:services) => [String.t()]
        }

  @typedoc "A piece: its number from 1, its service, its bytes, and with `last?` the SHA-256 of all of the service's."
  @type piece :: %{
          number: pos_integer(),
          service: String.t(),
          data: binary(),
          last?: boolean(),
          sha256: String.t() | nil
        }

  @typedoc "What a side says it read or wrote of each service: `sha256`, `bytes` and `counts`."
  @type copied :: %{String.t() => %{String.t() => term()}}

  @typedoc "Where a copy stands: `bytes` so far while it goes on, what each side says once it is done, or why it failed."
  @type standing ::
          {:going, non_neg_integer()}
          | {:done, %{sent: copied(), received: copied()}}
          | {:failed, String.t()}
          | :not_found

  @doc "Starts the copy `request`: its process, then the command to each host."
  @spec start(request()) :: :ok | {:error, term()}
  def start(%{id: id} = request) when is_binary(id), do: with({:ok, _pid} <- Carriers.start_child({__MODULE__, request}), do: :ok)

  @doc false
  @spec start_link(request()) :: GenServer.on_start()
  def start_link(request), do: GenServer.start_link(__MODULE__, request, name: Carriers.name(request.id))

  @doc "Where the copy `id` stands; `:not_found` once its process is gone, as after a restart of Symphony."
  @spec standing(String.t()) :: standing()
  def standing(id) do
    case ask(id, :standing) do
      :busy -> {:going, 0}
      standing -> standing
    end
  end

  @doc "Ends the copy `id`, for `why`."
  @spec give_up(String.t(), String.t()) :: :ok
  def give_up(id, why) do
    _ended = ask(id, {:give_up, why})
    :ok
  end

  # The agents' side: `host_id` is the host its credential is of.

  @doc "Puts one piece, kept once by its number. `:full` with no room for it yet."
  @spec put_piece(String.t(), String.t(), piece()) :: :ok | :full | :gap | :busy | :not_found | {:failed, String.t()}
  def put_piece(id, host_id, piece), do: ask(id, {:from, host_id, {:put, piece}})

  @doc "The piece `number`, nil when it did not come yet. Those before it were taken."
  @spec take_piece(String.t(), String.t(), pos_integer()) ::
          {:ok, piece() | nil} | :gap | :busy | :not_found | {:failed, String.t()}
  def take_piece(id, host_id, number), do: ask(id, {:to, host_id, {:take, number}})

  @doc "Says the side of `host_id` goes on."
  @spec keep_alive(String.t(), String.t()) :: :ok | :busy | :not_found | {:failed, String.t()}
  def keep_alive(id, host_id), do: ask(id, {:either, host_id, :keep_alive})

  @doc "How the copy went on `host_id`: what it read or wrote, or why it failed."
  @spec finish(String.t(), String.t(), {:ok, copied()} | {:error, String.t()}) ::
          :ok | :busy | :not_found | {:failed, String.t()}
  def finish(id, host_id, result), do: ask(id, {:either, host_id, {:finish, result}})

  @doc "The agent of `host_id` declined the copy, saying `why`."
  @spec declined(String.t(), String.t(), String.t()) :: :ok
  def declined(id, host_id, why) do
    _failed = finish(id, host_id, {:error, why})
    :ok
  end

  # An exit is never let out: it would carry the site's bytes into a log.
  defp ask(id, request) do
    GenServer.call(Carriers.name(id), request, @answer_ms)
  catch
    :exit, {reason, _call} when reason in [:noproc, :normal] -> :not_found
    :exit, _slow_or_crashed -> :busy
  end

  @impl true
  def init(%{id: id, from: from, to: to, services: services} = request) do
    for {side, %{host_id: host_id, project: project}} <- [{"receives", to}, {"sends", from}] do
      {:ok, _command_id} = CommandStream.send(host_id, %{type: @type_name, host_id: host_id, copy_id: id, side: side, project: project, services: services})
    end

    state = %{
      request: Map.take(request, [:id, :move_id, :from, :to]),
      heard: %{from.host_id => now(), to.host_id => now()},
      pieces: [],
      waiting_bytes: 0,
      bytes: 0,
      next: 1,
      results: %{},
      failure: nil,
      ended_at: nil
    }

    {:ok, schedule_check(state)}
  end

  @impl true
  def handle_call(:standing, _from, state), do: {:reply, standing_of(state), state}
  def handle_call({:give_up, why}, _from, state), do: {:reply, :ok, fail(state, why)}

  def handle_call({side, host_id, request}, _from, %{request: request_of} = state) do
    cond do
      host_id not in hosts(side, request_of) -> {:reply, :not_found, state}
      state.failure -> {:reply, {:failed, state.failure}, state}
      true -> carry(request, host_id, put_in(state, [:heard, host_id], now()))
    end
  end

  defp hosts(:from, %{from: from}), do: [from.host_id]
  defp hosts(:to, %{to: to}), do: [to.host_id]
  defp hosts(:either, %{from: from, to: to}), do: [from.host_id, to.host_id]

  defp carry(:keep_alive, _host_id, state), do: {:reply, :ok, state}

  defp carry({:put, piece}, _host_id, state) do
    cond do
      piece.number < state.next -> {:reply, :ok, state}
      piece.number > state.next -> {:reply, :gap, state}
      state.waiting_bytes + byte_size(piece.data) > @room_bytes -> {:reply, :full, state}
      true -> {:reply, :ok, keep(state, piece)}
    end
  end

  defp carry({:take, number}, _host_id, state) do
    {taken, pieces} = Enum.split_while(state.pieces, &(&1.number < number))
    state = %{state | pieces: pieces, waiting_bytes: state.waiting_bytes - bytes(taken)}

    case pieces do
      [%{number: ^number} = piece | _rest] -> {:reply, {:ok, piece}, state}
      [] when number == state.next -> {:reply, {:ok, nil}, state}
      _another -> {:reply, :gap, state}
    end
  end

  defp carry({:finish, {:error, why}}, _host_id, state), do: {:reply, :ok, fail(state, why)}

  defp carry({:finish, {:ok, copied}}, host_id, state) do
    state = put_in(state, [:results, host_id], copied)
    {:reply, :ok, if(map_size(state.results) == 2, do: ended(state), else: state)}
  end

  @impl true
  def handle_info(:check, state) do
    now = now()
    waited_for = if state.ended_at, do: %{}, else: Map.drop(state.heard, Map.keys(state.results))
    silent = for {host_id, at} <- waited_for, now - at > timings().silent_ms, do: host_id

    cond do
      state.ended_at && now - state.ended_at > timings().keep_ended_ms -> {:stop, :normal, state}
      silent != [] -> {:noreply, state |> fail(silence(state, hd(silent))) |> schedule_check()}
      true -> {:noreply, schedule_check(state)}
    end
  end

  # The site's bytes stay out of a crash's report.
  @impl true
  def format_status(status) do
    Map.new(status, fn
      {:state, %{request: request, failure: failure}} -> {:state, %{request: request, failure: failure}}
      {:message, _message} -> {:message, :left_out}
      {:log, _log} -> {:log, []}
      other -> other
    end)
  end

  defp silence(%{request: %{from: %{host_id: from}}}, host_id) when host_id == from, do: "The host the site is on was not heard for a minute"
  defp silence(_state, _host_id), do: "The host the site moves to was not heard for a minute"

  defp standing_of(%{failure: why}) when is_binary(why), do: {:failed, why}
  defp standing_of(%{ended_at: nil, bytes: bytes}), do: {:going, bytes}
  defp standing_of(%{request: %{from: from, to: to}, results: results}), do: {:done, %{sent: results[from.host_id], received: results[to.host_id]}}

  defp keep(state, piece) do
    size = byte_size(piece.data)
    %{state | pieces: state.pieces ++ [piece], waiting_bytes: state.waiting_bytes + size, bytes: state.bytes + size, next: piece.number + 1}
  end

  defp bytes(pieces), do: pieces |> Enum.map(&byte_size(&1.data)) |> Enum.sum()

  defp fail(%{ended_at: nil} = state, why), do: ended(%{state | failure: why, pieces: [], waiting_bytes: 0})
  defp fail(state, _why), do: state

  # The move goes on by what came of it. A host that was away does not begin a copy that is over.
  defp ended(%{request: request} = state) do
    for %{host_id: host_id} <- [request.from, request.to], do: :ok = CommandStream.withdraw(host_id, @type_name)
    state = %{state | ended_at: now()}
    keep_end(state)
    :ok = DeployRunner.wake()
    state
  end

  defp keep_end(%{request: %{move_id: move_id, id: id}} = state) do
    with {:error, reason} <- EnvironmentMove.copy_ended(move_id, id, standing_of(state)) do
      Logger.warning("The end of copy #{id} could not be kept on move #{move_id}, which reads it while the copy lasts: #{inspect(reason)}")
    end
  end

  defp keep_end(_no_move), do: :ok

  defp schedule_check(state) do
    Process.send_after(self(), :check, timings().check_ms)
    state
  end

  defp timings, do: Map.merge(@timings, Map.new(Application.get_env(:symphony_elixir, :data_copy_timings, [])))
  defp now, do: System.monotonic_time(:millisecond)
end
