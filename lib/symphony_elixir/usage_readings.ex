defmodule SymphonyElixir.UsageReadings do
  @moduledoc """
  The history of every usage reading Symphony receives (TP-1685), kept append-only in files
  (`SymphonyElixir.UsageReadingFiles`) for 90 days, never in memory.

  A reading is one window of one provider at the time Symphony received it:

    * `received_at`: when Symphony received it, in UTC;
    * `provider` and `window` (`five_hour`, `seven_day`, `seven_day_opus`, ...);
    * `utilization`: the number exactly as it arrived, never rounded or turned into a percent;
    * `resets_at` and `status` (`allowed`, `allowed_warning`, `rejected`, ...);
    * `run`: the run that reported it (`id`, `ticket_id`, `ticket`, `kind`, `model`, `effort`), or
      nil for a read of the provider's usage that no run made (`SymphonyElixir.ProviderUsage`).

  Readings come from three places: a Claude run's `rate_limit_event`, allowed or a limit hit
  (`SymphonyElixir.Harnesses.EventStream` sends `{:usage_reading, reading}` through the run's
  `on_message`, which the orchestrator and the Conductor record with their run); and each
  successful direct read of a provider's usage. A reading equal to the one before it is kept too:
  its time bounds the interval between two changes.

  Nothing reads the history to decide anything: the latest windows, the holds, the reserve and the
  Providers page keep their own latest reading (`SymphonyElixir.UsageLimit`,
  `SymphonyElixir.ProviderUsage`), which a start takes from it (`last_windows/1`). A reading that fails to store is logged and dropped, never
  breaking the run that reported it.
  """

  require Logger

  alias SymphonyElixir.{ProviderUsage, UsageReadingFiles}

  # The windows a Claude `rate_limit_event` names that are usage windows (the same list the Claude
  # harness parses them with, `SymphonyElixir.ClaudeCode.AppServer`).
  @anthropic_windows ["five_hour", "seven_day", "seven_day_opus", "seven_day_sonnet"]

  @typedoc "The run that reported a reading."
  @type run :: %{
          id: String.t() | nil,
          ticket_id: String.t() | nil,
          ticket: String.t() | nil,
          kind: String.t() | nil,
          model: String.t() | nil,
          effort: String.t() | nil
        }

  @typedoc "One usage reading."
  @type reading :: %{
          received_at: DateTime.t(),
          provider: String.t(),
          window: String.t(),
          utilization: number() | nil,
          resets_at: DateTime.t() | nil,
          status: String.t() | nil,
          run: run() | nil
        }

  @doc """
  The reading a Claude run's allowed usage window makes (`{:usage_window, message, window}` of the
  Claude harness): Anthropic's, received now.
  """
  @spec from_window(map(), DateTime.t()) :: reading()
  def from_window(%{window: window} = seen, %DateTime{} = received_at) do
    %{
      received_at: received_at,
      provider: "anthropic",
      window: window,
      utilization: Map.get(seen, :utilization),
      resets_at: Map.get(seen, :resets_at),
      status: Map.get(seen, :status),
      run: nil
    }
  end

  @doc """
  The reading a raw `rate_limit_info` of a Claude `rate_limit_event` that is not allowed makes, when
  it names a usage window; nil otherwise (a per-minute rate limit is no usage reading).
  """
  @spec from_rate_limit_info(map(), DateTime.t()) :: reading() | nil
  def from_rate_limit_info(%{"rateLimitType" => window} = info, %DateTime{} = received_at) when window in @anthropic_windows do
    %{
      received_at: received_at,
      provider: "anthropic",
      window: window,
      utilization: number_or_nil(Map.get(info, "utilization")),
      resets_at: epoch_to_datetime(Map.get(info, "resetsAt")),
      status: Map.get(info, "status"),
      run: nil
    }
  end

  def from_rate_limit_info(_info, _received_at), do: nil

  @doc """
  The run a running entry of the orchestrator (or a Conductor turn's plan, in the same shape) names:
  its `run_id`, its issue, and its run profile's kind, model and effort.
  """
  @spec run(map()) :: run()
  def run(entry) when is_map(entry) do
    issue = Map.get(entry, :issue) || %{}
    profile = Map.get(entry, :run_profile) || %{}

    %{
      id: Map.get(entry, :run_id),
      ticket_id: Map.get(issue, :id),
      ticket: Map.get(entry, :identifier) || Map.get(issue, :identifier),
      kind: string_or_nil(Map.get(profile, :kind)),
      model: Map.get(profile, :model),
      effort: Map.get(profile, :effort)
    }
  end

  @doc "Stores `reading`, with `run` as the run that reported it (nil for none). A failed write is logged, never raised."
  @spec record(reading(), run() | nil) :: :ok
  def record(%{} = reading, run) do
    case UsageReadingFiles.append(%{reading | run: run}) do
      :ok ->
        :ok

      {:error, reason} ->
        Logger.warning(
          "Usage reading not stored provider=#{reading.provider} window=#{reading.window} run_id=#{inspect(run && run.id)} issue_identifier=#{inspect(run && run.ticket)} reason=#{inspect(reason)}"
        )

        :ok
    end
  end

  @doc "Stores one reading per window of a successful direct read of `provider`'s usage, received now; no run made it."
  @spec record_read(String.t(), map(), DateTime.t()) :: :ok
  def record_read(provider, windows, %DateTime{} = received_at) when is_binary(provider) and is_map(windows) do
    for {window, %{} = seen} <- Enum.sort(windows), is_binary(window) do
      record(%{from_window(Map.put(seen, :window, window), received_at) | provider: provider}, nil)
    end

    :ok
  end

  @doc """
  Wraps a run's `on_message` hook: a `{:usage_reading, reading}` is stored with `run`, becomes the
  provider's latest (`SymphonyElixir.ProviderUsage`, `server` when given) and is not passed on; every
  other message goes to `on_message`.
  """
  @spec recording((term() -> term()), run(), keyword()) :: (term() -> term())
  def recording(on_message, run, opts \\ []) when is_function(on_message, 1) do
    fn
      {:usage_reading, %{} = reading} ->
        :ok = ProviderUsage.remember(reading.provider, %{reading.window => window(reading)}, opts)
        record(reading, run)

      message ->
        on_message.(message)
    end
  end

  # A week, the longest window whose last reading a start needs: a longer one's is read again within it.
  @last_windows_days 7

  @doc """
  Each provider's windows as last read before `now`, for a start to show until the next reading. A window that
  reset since is left out: what was used of it says nothing of the new one.
  """
  @spec last_windows(DateTime.t()) :: %{optional(String.t()) => ProviderUsage.windows()}
  def last_windows(%DateTime{} = now) do
    last =
      [since: DateTime.add(now, -@last_windows_days, :day), until: now]
      |> UsageReadingFiles.list()
      |> Map.new(&{{&1.provider, &1.window}, &1})

    for {_window, %{resets_at: %DateTime{} = resets_at} = reading} <- last, DateTime.after?(resets_at, now), reduce: %{} do
      windows -> Map.update(windows, reading.provider, %{reading.window => window(reading)}, &Map.put(&1, reading.window, window(reading)))
    end
  end

  defp window(reading), do: Map.take(reading, [:status, :utilization, :resets_at])

  @doc "A reading as the read API answers it (`GET /api/v1/usage/readings`)."
  @spec json(reading()) :: map()
  def json(%{} = reading) do
    %{
      received_at: iso8601(reading.received_at),
      provider: reading.provider,
      window: reading.window,
      utilization: reading.utilization,
      resets_at: iso8601(reading.resets_at),
      status: reading.status,
      run: reading.run
    }
  end

  @doc "The reading `json/1` wrote, decoded; nil for what is none."
  @spec from_json(term()) :: reading() | nil
  def from_json(%{"received_at" => at, "provider" => provider, "window" => window} = said) when is_binary(provider) and is_binary(window) do
    with %DateTime{} = received_at <- datetime(at) do
      %{
        received_at: received_at,
        provider: provider,
        window: window,
        utilization: said["utilization"],
        resets_at: datetime(said["resets_at"]),
        status: said["status"],
        run: run_from_json(said["run"])
      }
    end
  end

  def from_json(_said), do: nil

  defp run_from_json(%{} = run), do: Map.new([:id, :ticket_id, :ticket, :kind, :model, :effort], &{&1, run[to_string(&1)]})
  defp run_from_json(_none), do: nil

  defp datetime(text) when is_binary(text) do
    case DateTime.from_iso8601(text) do
      {:ok, at, _offset} -> at
      {:error, _reason} -> nil
    end
  end

  defp datetime(_none), do: nil

  defp iso8601(%DateTime{} = at), do: DateTime.to_iso8601(at)
  defp iso8601(_at), do: nil

  defp string_or_nil(nil), do: nil
  defp string_or_nil(value), do: to_string(value)

  defp number_or_nil(value) when is_number(value), do: value
  defp number_or_nil(_value), do: nil

  defp epoch_to_datetime(seconds) when is_integer(seconds) and seconds > 0 do
    case DateTime.from_unix(seconds) do
      {:ok, datetime} -> datetime
      {:error, _reason} -> nil
    end
  end

  defp epoch_to_datetime(_seconds), do: nil
end
