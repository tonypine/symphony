defmodule SymphonyElixir.Runner.Answers do
  @moduledoc """
  Where the answer to a remote run's question meets the step waiting on it.

  The walker posts a question to the Run API (`POST /run-api/:run_id/questions`) and, with the
  `question_id` Symphony gives it, calls `await/2`, which blocks until the answer comes. The host
  agent sends the answer down the control socket (`SymphonyElixir.Runner.ControlSocket`, an
  `answer` line), which calls `deliver/3`. An answer that arrives before anyone waits is kept, so
  the wait that follows returns it at once; every process waiting on the question gets it. A
  question withdrawn (a `question_ended` line) is delivered as `{:ended, reason}`: the wait returns
  `{:ended, reason}`, as every later one does. A later answer to the same question (one the Director
  took back and gave again) replaces the one kept.

  An answer the walk already went on from (a wait returned it, or the run resumed on it from its
  spec, `took/2`) that changes after (a new `delivery_id`: the Director took it back and gave
  another) is a correction: it waits for the walk's next agent turn (`corrections/1`), which opens
  with it and takes it once its session started (`took_corrections/2`). A correction to an answer
  the walk takes again before that turn (`current/2`: it waited on another question of the same
  pause meanwhile) is no correction: the walk goes on from the answer as it stands.

  An answer the Director took back with none given yet comes as a notice (`"taken_back" => true`):
  the answer kept is dropped, so a wait on the question blocks again until the new one comes, and
  when the walk went on from it the notice is owed to its next turn as a correction. One that comes
  before the walk took the answer its spec resumes on (its workspace is still prepared) is kept, and
  the walk takes the notice in the answer's place. Deliveries are
  ordered by their `delivery_id` (`<question>`, `<question>:N:back`, `<question>:N`, ...): one older
  than the newest delivered for its question, come late down the host's stream, is dropped.
  """

  use GenServer

  @doc "Starts the answers' meeting point; option `name`."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(options), do: GenServer.start_link(__MODULE__, :ok, name: Keyword.get(options, :name, __MODULE__))

  @doc """
  Waits for the answer to `question_id`, or `{:ended, reason}` when the question was withdrawn.
  Options: `timeout` (milliseconds, `:infinity` by default) and `server`.
  """
  @spec await(String.t(), keyword()) :: {:ok, term()} | {:ended, String.t()} | {:error, :timeout}
  def await(question_id, options \\ []) when is_binary(question_id) do
    case GenServer.call(Keyword.get(options, :server, __MODULE__), {:await, question_id}, Keyword.get(options, :timeout, :infinity)) do
      {:ended, reason} -> {:ended, reason}
      answer -> {:ok, answer}
    end
  catch
    :exit, {:timeout, _call} -> {:error, :timeout}
  end

  @doc "Hands `answer` to whoever waits on `question_id`, now or later."
  @spec deliver(String.t(), term(), GenServer.server()) :: :ok
  def deliver(question_id, answer, server \\ __MODULE__) when is_binary(question_id), do: GenServer.call(server, {:deliver, question_id, answer})

  @doc "Notes the `answers` (each naming its `question_id`) the walk went on from without waiting: the ones its spec resumed it on."
  @spec took([map()], GenServer.server()) :: :ok
  def took(answers, server \\ __MODULE__) when is_list(answers), do: GenServer.call(server, {:took, answers})

  @doc "The changed answers to questions the walk already went on from, oldest first, still owed to its next turn."
  @spec corrections(GenServer.server()) :: [map()]
  def corrections(server \\ __MODULE__), do: GenServer.call(server, :corrections)

  @doc "Takes the `corrections` (as `corrections/1` gave them) off the queue: a turn's session started with them."
  @spec took_corrections([map()], GenServer.server()) :: :ok
  def took_corrections(corrections, server \\ __MODULE__) when is_list(corrections), do: GenServer.call(server, {:took_corrections, corrections})

  @doc """
  The answers kept now to the questions of `answers` (each naming its `question_id`), in their
  order: an answer taken back and given again while the walk waited on another question is given as
  it stands, and owed as no correction. One no answer is kept for stays as it was.
  """
  @spec current([map()], GenServer.server()) :: [map()]
  def current(answers, server \\ __MODULE__) when is_list(answers), do: GenServer.call(server, {:current, answers})

  @impl true
  def init(:ok), do: {:ok, %{waiting: %{}, answers: %{}, taken: %{}, corrections: [], newest: %{}, notices: %{}}}

  @impl true
  def handle_call({:await, question_id}, from, state) do
    case Map.fetch(state.answers, question_id) do
      {:ok, answer} -> {:reply, answer, take(state, question_id, answer)}
      :error -> {:noreply, %{state | waiting: Map.update(state.waiting, question_id, [from], &[from | &1])}}
    end
  end

  def handle_call({:deliver, question_id, answer}, _from, state) do
    rank = rank(answer)

    cond do
      rank == :unordered -> keep(question_id, answer, state)
      rank < Map.get(state.newest, question_id, -1) -> {:reply, :ok, state}
      taken_back?(answer) -> {:reply, :ok, taken_back(%{state | newest: Map.put(state.newest, question_id, rank)}, question_id, answer)}
      true -> keep(question_id, answer, %{state | newest: Map.put(state.newest, question_id, rank)})
    end
  end

  def handle_call({:took, answers}, _from, state) do
    {:reply, :ok, Enum.reduce(answers, state, fn answer, state -> take(state, answer["question_id"], since_taken_back(state, answer)) end)}
  end

  def handle_call(:corrections, _from, state), do: {:reply, state.corrections, state}

  def handle_call({:took_corrections, taken}, _from, state), do: {:reply, :ok, %{state | corrections: state.corrections -- taken}}

  def handle_call({:current, answers}, _from, state) do
    current = Enum.map(answers, &kept(state, &1))
    ids = for %{"question_id" => id} <- current, do: id
    state = Enum.reduce(current, state, fn answer, state -> take(state, question_id(answer), answer) end)
    {:reply, current, %{state | corrections: Enum.reject(state.corrections, &(&1["question_id"] in ids))}}
  end

  defp keep(question_id, answer, state) do
    {waiting, others} = Map.pop(state.waiting, question_id, [])
    Enum.each(waiting, &GenServer.reply(&1, answer))
    state = %{state | waiting: others, answers: Map.put(state.answers, question_id, answer), notices: Map.delete(state.notices, question_id)}

    state =
      cond do
        waiting != [] -> take(state, question_id, answer)
        changed?(Map.get(state.taken, question_id), answer) -> %{take(state, question_id, answer) | corrections: owe(state.corrections, question_id, answer)}
        true -> state
      end

    {:reply, :ok, state}
  end

  # The answer kept is gone: a wait blocks until the new one. A walk that went on from it is told at
  # its next turn.
  defp taken_back(state, question_id, notice) do
    state = %{state | answers: Map.delete(state.answers, question_id), notices: Map.put(state.notices, question_id, notice)}

    if Map.has_key?(state.taken, question_id),
      do: %{take(state, question_id, notice) | corrections: owe(state.corrections, question_id, notice)},
      else: state
  end

  # The notice that `answer` was taken back when one came that is newer than it, else `answer`.
  defp since_taken_back(state, answer) do
    notice = Map.get(state.notices, answer["question_id"])
    if notice != nil and rank(notice) > rank(answer), do: notice, else: answer
  end

  # The newest change to a question replaces one its next turn has not taken yet: a notice that the
  # answer was taken back, then the new answer, opens the turn with the new answer alone.
  defp owe(corrections, question_id, change), do: Enum.reject(corrections, &(is_map(&1) and &1["question_id"] == question_id)) ++ [change]

  defp taken_back?(answer), do: is_map(answer) and Map.get(answer, "taken_back") == true

  # Each delivery comes down the host's stream on its own, so one the person changed since can come
  # after its replacement. Its order, by `delivery_id`: "<question>" 0, "<question>:N:back" 2N-1,
  # "<question>:N" 2N; a delivery with no such id (a withdrawal, or none) is never dropped.
  defp rank(%{"delivery_id" => delivery_id}) when is_binary(delivery_id) do
    case String.split(delivery_id, ":") do
      [_question] -> 0
      [_question, n] -> 2 * count(n)
      [_question, n, "back"] -> max(2 * count(n) - 1, 0)
      _odd -> 0
    end
  end

  defp rank(_answer), do: :unordered

  defp count(n) do
    case Integer.parse(n) do
      {count, ""} -> count
      _odd -> 0
    end
  end

  defp question_id(%{"question_id" => id}), do: id
  defp question_id(_answer), do: nil

  # The answer kept now; for one taken back since with none given yet, the notice that it was: the
  # walk waits on the question again.
  defp kept(state, %{"question_id" => id} = answer) do
    case {Map.get(state.answers, id), Map.get(state.taken, id)} do
      {%{} = kept, _taken} -> Map.put_new(kept, "question_id", id)
      {nil, %{"taken_back" => true} = notice} -> notice
      _none_or_ended -> answer
    end
  end

  defp kept(_state, answer), do: answer

  defp take(state, question_id, answer) when is_binary(question_id), do: %{state | taken: Map.put(state.taken, question_id, answer)}
  defp take(state, _question_id, _answer), do: state

  # A new delivery of an answer the walk went on from; a withdrawal is no answer to redo with.
  defp changed?(%{"delivery_id" => taken}, %{"delivery_id" => delivered}) when is_binary(delivered), do: delivered != taken
  defp changed?(_taken, _answer), do: false
end
