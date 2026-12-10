defmodule SymphonyElixir.RemoteRuns.ToolCalls do
  @moduledoc """
  Forwarded tool calls that outlast one request (`SymphonyElixir.RemoteRuns.ForwardedTools` may take
  5 minutes; Cloudflare ends a request whose answer hasn't started within 100 seconds). A call runs
  here, away from the request; the request waits for it at most
  `SymphonyElixir.RemoteRuns.TransferLimits.response_wait_ms/0` and then answers that it goes on,
  with its id, which the runner waits on again (`GET /run-api/:run_id/tool_calls/:id`) until its
  result. A result is kept for 10 minutes after it is ready, so a wait whose answer was lost can ask
  again; it is only ever given to the run that made the call.
  """

  use GenServer

  @keep_ms 600_000
  @task_supervisor SymphonyElixir.TaskSupervisor

  @doc "Starts the calls' owner. `opts`: `:name`, `:keep_ms`."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))

  @doc """
  Runs `call` for run `run_id` and waits `wait_ms` for its result: `{:ok, result}`, or
  `{:pending, id}` when it goes on.
  """
  @spec run(String.t(), (-> term()), non_neg_integer(), GenServer.server()) :: {:ok, term()} | {:pending, String.t()} | :unknown
  def run(run_id, call, wait_ms, server \\ __MODULE__) when is_binary(run_id) and is_function(call, 0) do
    id = GenServer.call(server, {:start, run_id, call})
    await(run_id, id, wait_ms, server)
  end

  @doc "Waits `wait_ms` more for call `id` of run `run_id`: `{:ok, result}`, `{:pending, id}`, or `:unknown`."
  @spec await(String.t(), String.t(), non_neg_integer(), GenServer.server()) :: {:ok, term()} | {:pending, String.t()} | :unknown
  def await(run_id, id, wait_ms, server \\ __MODULE__) when is_binary(run_id) and is_binary(id),
    do: GenServer.call(server, {:await, run_id, id, wait_ms}, :infinity)

  @impl true
  def init(opts), do: {:ok, %{calls: %{}, tasks: %{}, keep_ms: Keyword.get(opts, :keep_ms, @keep_ms)}}

  @impl true
  def handle_call({:start, run_id, call}, _from, state) do
    id = Base.url_encode64(:crypto.strong_rand_bytes(12), padding: false)
    task = Task.Supervisor.async_nolink(@task_supervisor, call)
    calls = Map.put(state.calls, id, %{run_id: run_id, result: nil, waiting: []})
    {:reply, id, %{state | calls: calls, tasks: Map.put(state.tasks, task.ref, id)}}
  end

  def handle_call({:await, run_id, id, wait_ms}, from, state) do
    case state.calls[id] do
      %{run_id: ^run_id, result: {:done, result}} ->
        {:reply, {:ok, result}, state}

      %{run_id: ^run_id} = call ->
        timer = Process.send_after(self(), {:waited, id, from}, wait_ms)
        {:noreply, put_in(state.calls[id], %{call | waiting: [{from, timer} | call.waiting]})}

      _none_or_another_runs ->
        {:reply, :unknown, state}
    end
  end

  @impl true
  def handle_info({ref, result}, state) when is_map_key(state.tasks, ref) do
    Process.demonitor(ref, [:flush])
    {:noreply, done(state, ref, result)}
  end

  def handle_info({:DOWN, ref, :process, _pid, reason}, state) when is_map_key(state.tasks, ref),
    do: {:noreply, done(state, ref, {:error, {:crashed, reason}})}

  def handle_info({:waited, id, from}, state) do
    case state.calls[id] do
      %{waiting: waiting} = call ->
        if List.keymember?(waiting, from, 0), do: GenServer.reply(from, {:pending, id})
        {:noreply, put_in(state.calls[id], %{call | waiting: List.keydelete(waiting, from, 0)})}

      nil ->
        {:noreply, state}
    end
  end

  def handle_info({:forget, id}, state), do: {:noreply, %{state | calls: Map.delete(state.calls, id)}}

  defp done(state, ref, result) do
    {id, tasks} = Map.pop(state.tasks, ref)
    call = state.calls[id]

    Enum.each(call.waiting, fn {from, timer} ->
      Process.cancel_timer(timer)
      GenServer.reply(from, {:ok, result})
    end)

    Process.send_after(self(), {:forget, id}, state.keep_ms)
    %{state | tasks: tasks, calls: Map.put(state.calls, id, %{call | result: {:done, result}, waiting: []})}
  end
end
