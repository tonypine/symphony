defmodule SymphonyElixir.RemoteRuns.ToolCalls do
  @moduledoc """
  Forwarded tool calls that outlast one request (`SymphonyElixir.RemoteRuns.ForwardedTools` may take
  5 minutes; Cloudflare ends a request whose answer hasn't started within 100 seconds). A call runs
  here, away from the request; the request waits for it at most
  `SymphonyElixir.RemoteRuns.TransferLimits.response_wait_ms/0` and then answers that it goes on,
  with its id, which the runner waits on again (`GET /run-api/:run_id/tool_calls/:id`) until its
  result. A result is kept for 10 minutes after it is ready, so a wait whose answer was lost can ask
  again; it is only ever given to the run that made the call. A call sent with a key of its runner's
  (`run/5`) goes by that key as its id, so the same call sent again is the call already running, or
  its result, never a second one. One refused as `:unavailable` did
  nothing, so sent again it runs.
  """

  use GenServer

  @keep_ms 600_000
  @task_supervisor SymphonyElixir.TaskSupervisor

  @doc "Starts the calls' owner. `opts`: `:name`, `:keep_ms`."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))

  @doc """
  Runs `call` for run `run_id` and waits `wait_ms` for its result: `{:ok, result}`, or
  `{:pending, id}` when it goes on. A `key` the run already made a call with waits on that call.
  """
  @spec run(String.t(), (-> term()), non_neg_integer(), GenServer.server(), String.t() | nil) :: {:ok, term()} | {:pending, String.t()} | :unknown
  def run(run_id, call, wait_ms, server \\ __MODULE__, key \\ nil) when is_binary(run_id) and is_function(call, 0) do
    id = GenServer.call(server, {:start, run_id, call, key})
    await(run_id, id, wait_ms, server)
  end

  @doc "Waits `wait_ms` more for call `id` of run `run_id`: `{:ok, result}`, `{:pending, id}`, or `:unknown`."
  @spec await(String.t(), String.t(), non_neg_integer(), GenServer.server()) :: {:ok, term()} | {:pending, String.t()} | :unknown
  def await(run_id, id, wait_ms, server \\ __MODULE__) when is_binary(run_id) and is_binary(id),
    do: GenServer.call(server, {:await, run_id, id, wait_ms}, :infinity)

  @impl true
  def init(opts), do: {:ok, %{calls: %{}, tasks: %{}, keep_ms: Keyword.get(opts, :keep_ms, @keep_ms)}}

  @impl true
  def handle_call({:start, run_id, call, key}, _from, state) do
    case is_binary(key) && state.calls[key] do
      %{run_id: ^run_id, result: {:done, {:error, :unavailable}}} -> start(run_id, call, key, state)
      %{run_id: ^run_id} -> {:reply, key, state}
      # A key another run holds opens nothing of that run's: this call gets an id of its own.
      %{} -> start(run_id, call, new_id(), state)
      _not_made -> start(run_id, call, key || new_id(), state)
    end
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

  # A key that ran again since (`:start`) keeps its new call.
  def handle_info({:forget, id, task}, state), do: {:noreply, %{state | calls: Map.reject(state.calls, &match?({^id, %{task: ^task}}, &1))}}

  defp new_id, do: Base.url_encode64(:crypto.strong_rand_bytes(12), padding: false)

  defp start(run_id, call, id, state) do
    task = Task.Supervisor.async_nolink(@task_supervisor, call)
    calls = Map.put(state.calls, id, %{run_id: run_id, task: task.ref, result: nil, waiting: []})
    {:reply, id, %{state | calls: calls, tasks: Map.put(state.tasks, task.ref, id)}}
  end

  defp done(state, ref, result) do
    {id, tasks} = Map.pop(state.tasks, ref)
    call = state.calls[id]

    Enum.each(call.waiting, fn {from, timer} ->
      Process.cancel_timer(timer)
      GenServer.reply(from, {:ok, result})
    end)

    Process.send_after(self(), {:forget, id, ref}, state.keep_ms)
    %{state | tasks: tasks, calls: Map.put(state.calls, id, %{call | result: {:done, result}, waiting: []})}
  end
end
