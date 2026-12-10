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

  @impl true
  def init(:ok), do: {:ok, %{waiting: %{}, answers: %{}}}

  @impl true
  def handle_call({:await, question_id}, from, state) do
    case Map.fetch(state.answers, question_id) do
      {:ok, answer} -> {:reply, answer, state}
      :error -> {:noreply, %{state | waiting: Map.update(state.waiting, question_id, [from], &[from | &1])}}
    end
  end

  def handle_call({:deliver, question_id, answer}, _from, state) do
    {waiting, others} = Map.pop(state.waiting, question_id, [])
    Enum.each(waiting, &GenServer.reply(&1, answer))
    {:reply, :ok, %{state | waiting: others, answers: Map.put(state.answers, question_id, answer)}}
  end
end
