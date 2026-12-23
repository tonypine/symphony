defmodule SymphonyElixir.ProviderUsage do
  @moduledoc """
  The one place a provider's usage is read from the provider itself (TP-1642, TP-1735): Anthropic
  through the Claude Code CLI's usage request (`SymphonyElixir.ClaudeCode.Usage`), OpenCode Go
  through its usage API (`SymphonyElixir.OpencodeGo.Usage`).

  A read is made when something happens that it is for, never on a timer: the orchestrator asks with
  `request/2` at boot, when a run ends and before it starts a run on a provider that has a reserve.
  Nothing that shows usage starts one: the state (`/api/v1/state`, `SymphonyElixirWeb.Presenter`),
  which the app asks for every few seconds, answers the latest reading (`latest/2`), so what is used
  outside Symphony shows at the next read. While a read of a provider is in flight, every ask for
  that provider joins it: one request for all, which matters most for Anthropic, whose read starts a
  CLI process (about a second, no tokens).

  This process never reads in itself: each read runs in a task under
  `SymphonyElixir.TaskSupervisor`, so the callers and the orchestrator never block on the network.
  Each finished read is sent to every subscriber (`subscribe/1`, or an ask of `request/2` that
  carries its `subscriber`: the orchestrator's every ask does) as
  `{:provider_usage_read, provider, result}`, whoever asked for it, so the reserve holds follow
  every read.

  It keeps each provider's latest reading: a good read replaces it, a failed one leaves it, and a reading a Claude run sends inside the run
  (`rate_limit_event`) is merged into it at its time (`remember/3`). A provider never read and
  never reported by a run has none, so its window list is empty only then. Nothing is kept across
  restarts.

  Tests swap the read with the `:reader` option of `start_link/1` or the `:provider_usage_reader`
  app env, a `(provider -> {:ok, windows} | {:error, reason})` function.
  """

  use GenServer

  require Logger

  alias SymphonyElixir.ClaudeCode
  alias SymphonyElixir.OpencodeGo
  alias SymphonyElixir.UsageReadings

  @providers ["anthropic", "opencode-go"]

  @typedoc "A provider's windows, by name, in the shape `SymphonyElixir.OpencodeGo.Usage.read/1` returns."
  @type windows :: %{optional(String.t()) => map()}

  @doc "Starts the reader. Options: `name` (default this module), `reader`, `supervisor`."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts) do
    GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))
  end

  @doc "The providers whose usage Symphony reads from the provider itself."
  @spec providers() :: [String.t()]
  def providers, do: @providers

  @doc "The latest reading of `provider` this process has, without reading. Options: `server`."
  @spec latest(String.t(), keyword()) :: windows()
  def latest(provider, opts \\ []) do
    GenServer.call(Keyword.get(opts, :server, __MODULE__), {:latest, provider})
  catch
    :exit, _not_running -> %{}
  end

  @doc """
  Starts a read of `provider`'s usage unless one is in flight, without waiting. Options: `server`,
  and `subscriber`, a pid subscribed (`subscribe/1`) before the read starts: an ask that carries it
  gets its answer even from a reader that restarted, or started, after an earlier subscription.
  A reader that is not running drops the ask.
  """
  @spec request(String.t() | nil, keyword()) :: :ok
  def request(provider, opts) do
    GenServer.cast(Keyword.get(opts, :server, __MODULE__), {:request, provider, Keyword.get(opts, :subscriber)})
  end

  @doc """
  A reading of `provider`'s windows a run sent (Claude's `rate_limit_event`), as a reading at its
  time: merged into the latest, window by window. Options: `server`.
  """
  @spec remember(String.t(), windows(), keyword()) :: :ok
  def remember(provider, windows, opts) when is_map(windows) do
    GenServer.cast(Keyword.get(opts, :server, __MODULE__), {:remember, provider, windows})
  end

  @doc """
  Sends the caller every finished read as `{:provider_usage_read, provider, result}` until it
  exits. `:ok`, or `{:error, :not_running}` when the reader is not running.
  """
  @spec subscribe(GenServer.server()) :: :ok | {:error, :not_running}
  def subscribe(server \\ __MODULE__) do
    GenServer.call(server, {:subscribe, self()})
  catch
    :exit, _not_running -> {:error, :not_running}
  end

  @doc "Reads `provider`'s usage now, in the caller."
  @spec read(String.t()) :: {:ok, windows()} | {:error, term()}
  def read("anthropic"), do: ClaudeCode.Usage.read()
  def read("opencode-go"), do: OpencodeGo.Usage.read()

  @doc """
  Logs a failed read per `docs/logging.md`. A provider Symphony has nothing to read with (OpenCode
  Go's key not set, Claude Code not signed in to a plan) is not an error, so it is a debug line.
  """
  @spec log_failure(String.t(), term()) :: :ok
  def log_failure(provider, reason) when reason in [:no_key, :rate_limits_unavailable] do
    Logger.debug("Provider usage not read provider=#{provider} reason=#{inspect(format_reason(provider, reason))}")
  end

  def log_failure(provider, reason) do
    Logger.warning("Provider usage read failed; keeping the last windows provider=#{provider} reason=#{inspect(format_reason(provider, reason))}")
  end

  defp format_reason("anthropic", reason), do: ClaudeCode.Usage.format_reason(reason)
  defp format_reason(_provider, reason), do: OpencodeGo.Usage.format_reason(reason)

  @impl true
  def init(opts) do
    {:ok,
     %{
       reader: Keyword.get(opts, :reader),
       supervisor: Keyword.get(opts, :supervisor, SymphonyElixir.TaskSupervisor),
       # provider => its read's task ref
       in_flight: %{},
       latest: %{},
       subscribers: %{}
     }}
  end

  @impl true
  def handle_call({:latest, provider}, _from, state), do: {:reply, Map.get(state.latest, provider, %{}), state}

  def handle_call({:subscribe, pid}, _from, state), do: {:reply, :ok, put_subscriber(state, pid)}

  @impl true
  def handle_cast({:request, provider, subscriber}, state) do
    state = if is_pid(subscriber), do: put_subscriber(state, subscriber), else: state
    if provider in @providers, do: {:noreply, start_read(state, provider)}, else: {:noreply, state}
  end

  def handle_cast({:remember, provider, windows}, state) do
    {:noreply, %{state | latest: Map.update(state.latest, provider, windows, &Map.merge(&1, windows))}}
  end

  @impl true
  def handle_info({ref, result}, state) when is_reference(ref) do
    Process.demonitor(ref, [:flush])
    {:noreply, finish_read(state, ref, result)}
  end

  def handle_info({:DOWN, ref, :process, _pid, reason}, state) do
    case Map.pop(state.subscribers, find_subscriber(state, ref)) do
      {^ref, subscribers} -> {:noreply, %{state | subscribers: subscribers}}
      _not_a_subscriber -> {:noreply, finish_read(state, ref, {:error, {:exit, reason}})}
    end
  end

  def handle_info(_message, state), do: {:noreply, state}

  defp put_subscriber(state, pid) do
    if Map.has_key?(state.subscribers, pid), do: state, else: %{state | subscribers: Map.put(state.subscribers, pid, Process.monitor(pid))}
  end

  defp find_subscriber(state, ref), do: Enum.find_value(state.subscribers, fn {pid, monitor} -> if monitor == ref, do: pid end)

  defp start_read(state, provider) when is_map_key(state.in_flight, provider), do: state

  defp start_read(state, provider) do
    reader = state.reader || Application.get_env(:symphony_elixir, :provider_usage_reader, &read/1)
    task = Task.Supervisor.async_nolink(state.supervisor, fn -> reader.(provider) end)
    %{state | in_flight: Map.put(state.in_flight, provider, task.ref)}
  catch
    :exit, reason ->
      # A read that can't start leaves the latest reading; the next ask tries again.
      Logger.warning("Provider usage read not started provider=#{provider} reason=#{inspect(reason)}")
      state
  end

  defp finish_read(state, ref, result) do
    case Enum.find(state.in_flight, fn {_provider, in_flight} -> in_flight == ref end) do
      {provider, _ref} ->
        record_reading(provider, result)
        Enum.each(Map.keys(state.subscribers), &send(&1, {:provider_usage_read, provider, result}))
        %{state | in_flight: Map.delete(state.in_flight, provider), latest: put_result(state.latest, provider, result)}

      nil ->
        state
    end
  end

  # Every finished read is one reading per window in the history (`SymphonyElixir.UsageReadings`),
  # stored here once, whoever asked for it.
  defp record_reading(provider, {:ok, %{} = windows}), do: UsageReadings.record_read(provider, windows, DateTime.utc_now())
  defp record_reading(_provider, _failed), do: :ok

  defp put_result(latest, provider, {:ok, %{} = windows}), do: Map.put(latest, provider, windows)
  defp put_result(latest, _provider, _failed), do: latest
end
