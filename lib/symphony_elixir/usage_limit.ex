defmodule SymphonyElixir.UsageLimit do
  @moduledoc """
  Per-provider holds on dispatch after a provider usage limit (`execution.usage_limit`).

  A run that ends on a usage limit (for Claude, a used-up five-hour or weekly window; for
  Codex, a used-up primary or secondary window) holds new runs of the same provider until the
  window resets. A run's provider is its `runs:` entry's (codex on its own models is `"openai"`), so a Claude hold
  never holds them and a Codex hold never holds Claude runs. Each hold is keyed by
  `{provider, scope}`: scope `:all` holds every run of the provider, a model scope
  (`"opus"`, `"sonnet"`) only runs whose model is in that family. A run that sees a limit for a
  provider other than its own — an OpenRouter run through the Claude runtime can see the Claude
  subscription's window — records the hold for that provider but is not held itself: the
  orchestrator retries it with the normal backoff. Only the Claude runtime's `rate_limit_event`
  is the subscription's own signal; a limit read from a run's result text is the limit of the
  provider the run was on (a fallback such as OpenCode Go answers through the Claude runtime with
  its own `usage limit reached (weekly, resets in 15h 11m)`), so that provider is held, with the
  reset read from its message, and the run's next start takes the next fallback its provider
  list has free. When every provider of a run's list is held, its ticket waits on one line naming
  them all and the earliest reset (`all_held_line/3`).

  At `resume_at` a hold moves to `phase: :canary`: one held run goes out alone while the
  hold keeps covering every other run, and the canary's outcome decides whether the hold
  clears or pauses again. A person who knows the limit is back sooner moves a paused hold to the
  canary phase at once (`checking/1`): the same canary decides, and a refused one keeps the hold
  with the provider's latest reset, marked `still_on`.

  With a reserve set for the provider (`execution.providers.<provider>.reserve`), a window at or
  above it puts a hold in `phase: :headroom` on new runs of the provider until the window resets,
  so the rest of the limit is left for interactive sessions: the provider is at its reserve. The
  hold keeps the `reserve` it was set at. It holds no landing run and no continuation, and clears
  at `resume_at` without a canary. A change of the provider's reserve in the settings decides the
  hold again at once with the usage last read (the orchestrator, on the config reload): it clears
  under the new reserve and otherwise takes it, so its text names the reserve in force. A person may
  lift it (Try Now on a headroom hold), and it stays lifted on that window until the window resets,
  the reserve changes, or the provider refuses a run.

  A run whose agent could not reach the model API at all (`source: :api_unreachable`, reason
  `model_api_unreachable`) holds the provider the same way, with a canary as the probe: the
  first one goes out after 60 seconds, and each canary that still can't reach the API doubles
  the wait, up to `unknown_reset_retry_seconds`. With no run held on it (QA, a PR run) the hold is released at `resume_at` and remembered for `outage_memory_seconds/1`, so
  the next run finding the outage again doubles the wait as a canary would.

  A run whose agent could not sign in to the model API (the provider refused it: a 401 or 403, an
  expired token; the info's `cause: :sign_in`) is held the same way, for a second cause: reason
  `model_api_sign_in_failed`, with the provider's message as its `error` (`sign_in_failed?/1`). Its
  lines say the agent can't sign in, with the message and since when.

  The orchestrator owns the holds and persists them with `RunStore.put_usage_limits/1`;
  this module builds and matches them. Each hold is also an `:environment` reason of Symphony's
  pause (`SymphonyElixir.Pauses`, `reason/3`), set with the hold and cleared when it ends
  (`sync_reasons/3`); the hold keeps its headroom and canary details.
  """

  alias SymphonyElixir.{AgentProviders, Pauses, RunStore}

  @condition_prefix "usage_limit:"

  @type key :: {String.t(), String.t() | :all}

  @api_unreachable_reason "model_api_unreachable"
  @sign_in_failed_reason "model_api_sign_in_failed"
  @outage_reasons [@api_unreachable_reason, @sign_in_failed_reason]
  @api_unreachable_first_retry_seconds 60
  @api_outage_min_memory_seconds 600

  @type entry :: %{
          optional(:error) => String.t(),
          optional(:retry_seconds) => pos_integer(),
          optional(:still_on) => true,
          optional(:reserve) => float(),
          provider: String.t(),
          scope: String.t() | :all,
          reason: String.t(),
          window: String.t() | nil,
          since: DateTime.t(),
          resets_at: DateTime.t() | nil,
          resume_at: DateTime.t(),
          source: atom() | nil,
          phase: :paused | :canary | :headroom,
          canary_issue_id: String.t() | nil,
          issue_identifier: String.t() | nil,
          utilization: number() | nil
        }

  @typedoc "The latest reset time and utilization seen per `{provider, window}`."
  @type windows :: %{
          optional({String.t(), String.t()}) => %{resets_at: DateTime.t() | nil, utilization: number() | nil}
        }

  @doc "The hold key for a usage-limit `info` from the agent."
  @spec key(map()) :: key()
  def key(info) when is_map(info), do: {Map.get(info, :provider) || "anthropic", Map.get(info, :scope) || :all}

  @doc """
  Creates the hold for `info`, or refreshes `existing`. A known reset time is used as
  reported; an unknown one falls back to the remembered reset time of the window (see
  `remember_windows/2`), then to `now + unknown_reset_retry_seconds`. A refresh without
  a known reset time never brings the resume time forward. A canary hold goes back to
  `:paused`, marked `still_on: true`: the provider refused the canary, so the limit is still on.
  A refresh of a hold so marked keeps the mark.
  """
  @spec put(entry() | nil, map(), keyword()) :: entry()
  def put(existing, %{source: :api_unreachable} = info, opts) do
    case existing do
      # Another run already found the outage, or a usage limit holds the provider for longer
      # (its canary will find the outage): the hold stays as it is.
      %{phase: :paused} = existing -> existing
      _canary_headroom_or_none -> put_api_unreachable(existing, info, opts)
    end
  end

  def put(existing, info, opts) when is_map(info) do
    now = Keyword.fetch!(opts, :now)
    config = Keyword.fetch!(opts, :config)
    {provider, scope} = key(info)
    resets_at = Map.get(info, :resets_at)

    resume_at =
      if resets_at do
        DateTime.add(resets_at, config.resume_margin_seconds)
      else
        unknown_reset_resume_at(info, Keyword.get(opts, :windows, %{}), now, config)
      end

    resume_at =
      case existing do
        %{resume_at: %DateTime{} = previous} when is_nil(resets_at) -> latest(previous, resume_at)
        _ -> resume_at
      end

    %{
      provider: provider,
      scope: scope,
      reason: reason(provider),
      window: Map.get(info, :window),
      since: (existing && existing.since) || now,
      resets_at: resets_at,
      resume_at: resume_at,
      source: Map.get(info, :source),
      phase: :paused,
      canary_issue_id: nil,
      issue_identifier: Keyword.get(opts, :issue_identifier),
      utilization: Map.get(info, :utilization)
    }
    |> still_on(existing)
  end

  defp still_on(entry, %{phase: :canary}), do: Map.put(entry, :still_on, true)
  defp still_on(entry, %{still_on: true}), do: Map.put(entry, :still_on, true)
  defp still_on(entry, _existing), do: entry

  # A canary that still couldn't reach the API doubles the wait to the next probe, and so does a
  # run that finds the outage again soon after its hold was released with no run held on it
  # (`opts[:last_outage]`, see `outage_memory_seconds/1`).
  defp put_api_unreachable(existing, info, opts) do
    now = Keyword.fetch!(opts, :now)
    config = Keyword.fetch!(opts, :config)
    {provider, scope} = key(info)

    previous =
      case existing do
        %{phase: :canary, reason: reason} when reason in @outage_reasons -> existing
        _other -> recent_outage(Keyword.get(opts, :last_outage), now, config)
      end

    {since, retry_seconds} =
      case previous do
        %{retry_seconds: seconds} when is_integer(seconds) ->
          {previous.since, min(seconds * 2, config.unknown_reset_retry_seconds)}

        _new_outage ->
          {now, @api_unreachable_first_retry_seconds}
      end

    %{
      provider: provider,
      scope: scope,
      reason: outage_reason(info),
      window: nil,
      since: since,
      resets_at: nil,
      resume_at: DateTime.add(now, retry_seconds),
      source: :api_unreachable,
      phase: :paused,
      canary_issue_id: nil,
      issue_identifier: Keyword.get(opts, :issue_identifier),
      utilization: nil,
      error: Map.get(info, :error) || "connection error",
      retry_seconds: retry_seconds
    }
  end

  defp outage_reason(%{cause: :sign_in}), do: @sign_in_failed_reason
  defp outage_reason(_info), do: @api_unreachable_reason

  defp recent_outage(%{reason: reason, resume_at: %DateTime{} = released_at} = outage, now, config) when reason in @outage_reasons do
    if DateTime.diff(now, released_at) < outage_memory_seconds(config), do: outage
  end

  defp recent_outage(_outage, _now, _config), do: nil

  @doc """
  How long an unreachable-API hold released with no run held on it is remembered: a run that
  finds the outage again within it continues the outage (its `since` and backoff) instead of
  starting a new one. `unknown_reset_retry_seconds`, and at least 10 minutes, since an agent
  retries the API for a few minutes before its turn ends.
  """
  @spec outage_memory_seconds(map()) :: pos_integer()
  def outage_memory_seconds(config), do: max(config.unknown_reset_retry_seconds, @api_outage_min_memory_seconds)

  @reported_fields [:provider, :window, :scope, :resets_at, :utilization, :overage, :source, :error, :cause]
  @reported_atoms %{
    scope: %{"all" => :all},
    source: %{"rate_limit_event" => :rate_limit_event, "result_text" => :result_text, "api_unreachable" => :api_unreachable},
    cause: %{"sign_in" => :sign_in}
  }

  @doc """
  The agent's info for a hold (a harness's `{:usage_limited, info}` or `{:model_api_unreachable,
  info}`) as a remote run reports it in its `run.finished` (`usage_limit`): its fields as JSON
  values, a reset time in ISO 8601. `from_report/1` reads it back.
  """
  @spec to_report(map()) :: %{optional(atom()) => String.t() | number() | boolean()}
  def to_report(info) when is_map(info) do
    for {field, value} <- Map.take(info, @reported_fields), not is_nil(value), into: %{}, do: {field, reported_value(value)}
  end

  defp reported_value(%DateTime{} = at), do: DateTime.to_iso8601(at)
  defp reported_value(value) when is_atom(value) and not is_boolean(value), do: Atom.to_string(value)
  defp reported_value(value), do: value

  @doc """
  The agent's info for a hold from what a remote run reported (`to_report/1`, string or atom keys),
  as the harness gave it on this Mac: the reset time a `DateTime` (nil when unreadable), the known
  scope, source and cause atoms. Fields it does not know are dropped.
  """
  @spec from_report(map()) :: map()
  def from_report(reported) when is_map(reported) do
    unknown = %{provider: nil, window: nil, resets_at: nil, utilization: nil}

    for field <- @reported_fields, {:ok, value} <- [reported_field(reported, field)], into: unknown do
      {field, read_reported(field, value)}
    end
  end

  # A field the run reported, `false` as much as any other value; nil is none.
  defp reported_field(reported, field) do
    case Map.get(reported, field, Map.get(reported, Atom.to_string(field))) do
      nil -> :error
      value -> {:ok, value}
    end
  end

  defp read_reported(:resets_at, value) when is_binary(value) do
    case DateTime.from_iso8601(value) do
      {:ok, at, _offset} -> at
      {:error, _unreadable} -> nil
    end
  end

  defp read_reported(field, value) when is_binary(value), do: get_in(@reported_atoms, [field, value]) || value
  defp read_reported(_field, value), do: value

  @doc """
  Whether `entry` (a hold, or the agent's info for one) is for a model API that could not be reached,
  or that refused the agent's sign-in: both are probed on a backoff.
  """
  @spec api_unreachable?(map()) :: boolean()
  def api_unreachable?(entry) when is_map(entry) do
    Map.get(entry, :reason) in @outage_reasons or Map.get(entry, :source) in [:api_unreachable, "api_unreachable"]
  end

  @doc "Whether `entry` (a hold, or the agent's info for one) is for an agent that could not sign in to the model API."
  @spec sign_in_failed?(map()) :: boolean()
  def sign_in_failed?(entry) when is_map(entry) do
    Map.get(entry, :reason) == @sign_in_failed_reason or Map.get(entry, :cause) in [:sign_in, "sign_in"]
  end

  @doc """
  The windows in a worker update's `usage_windows` still allowed (`allowed` or `allowed_warning`)
  whose utilization is at or above `reserve` (the provider's `execution.providers.<provider>.reserve`)
  and that reset after `now`, as hold infos for `put_headroom/3`, each with the `reserve`.

  Options: `provider` (default `anthropic`), whose windows they are, and `statuses`, the window
  statuses a crossing counts in. A usage read that is not a run's own (OpenCode Go's usage API,
  `SymphonyElixir.ProviderUsage`) counts a used-up window too: nothing else holds the provider for it.
  """
  @spec headroom_crossings(map(), number(), DateTime.t(), keyword()) :: [map()]
  def headroom_crossings(usage_windows, reserve, %DateTime{} = now, opts \\ []) when is_map(usage_windows) and is_number(reserve) do
    statuses = Keyword.get(opts, :statuses, ["allowed", "allowed_warning"])

    for {window, %{status: status, utilization: utilization, resets_at: %DateTime{} = resets_at}} <- Enum.sort(usage_windows),
        status in statuses,
        is_number(utilization) and utilization >= reserve and DateTime.compare(resets_at, now) == :gt do
      %{
        reserve: reserve / 1,
        provider: Keyword.get(opts, :provider, "anthropic"),
        window: window,
        scope: scope_for_window(window),
        resets_at: resets_at,
        utilization: utilization,
        source: :rate_limit_event
      }
    end
  end

  @doc """
  Creates the headroom hold for `info` from `headroom_crossings/3`, or refreshes the headroom
  hold `existing` when `info` resumes later. A crossing of the same window that resumes no
  later only raises the held utilization; an earlier window leaves `existing` as it is.
  """
  @spec put_headroom(entry() | nil, map(), keyword()) :: entry()
  def put_headroom(existing, info, opts) when is_map(info) do
    entry = nil |> put(info, opts) |> Map.merge(%{reason: "claude_usage_headroom", phase: :headroom}) |> put_reserve(info)

    case existing do
      %{phase: :headroom} = existing ->
        cond do
          DateTime.compare(entry.resume_at, existing.resume_at) == :gt -> %{entry | since: existing.since}
          entry.window == existing.window -> %{existing | utilization: max(existing.utilization || 0, entry.utilization)} |> put_reserve(info)
          true -> existing
        end

      nil ->
        entry
    end
  end

  defp put_reserve(entry, %{reserve: reserve}) when is_number(reserve), do: Map.put(entry, :reserve, reserve)
  defp put_reserve(entry, _info), do: entry

  @doc "The reserve a headroom hold was set at, as a whole percent (`90`); nil when it doesn't say."
  @spec reserve_percent(map()) :: non_neg_integer() | nil
  def reserve_percent(entry) when is_map(entry) do
    case Map.get(entry, :reserve) do
      reserve when is_number(reserve) -> round(reserve * 100)
      _none -> nil
    end
  end

  # `Anthropic at its 90% reserve`, or `Anthropic at its reserve` for a hold that doesn't say where.
  defp at_reserve(entry) do
    name = AgentProviders.display_name(Map.get(entry, :provider) || "anthropic")

    case reserve_percent(entry) do
      nil -> "#{name} at its reserve"
      percent -> "#{name} at its #{percent}% reserve"
    end
  end

  @doc """
  The hold scope a usage window limits: a weekly model window (`seven_day_<family>`, such as
  `seven_day_opus`) holds only that model family; every other window holds all models.
  """
  @spec scope_for_window(String.t() | nil) :: String.t() | :all
  def scope_for_window("seven_day_" <> family) when family != "", do: family
  def scope_for_window(_window), do: :all

  @doc "Whether `entry` is a headroom hold; `phase` may be an atom or, from the state API, a string."
  @spec headroom?(map()) :: boolean()
  def headroom?(entry) when is_map(entry), do: Map.get(entry, :phase) in [:headroom, "headroom"]

  defp reason("openai"), do: "codex_usage_limit"
  defp reason(provider) when provider in [nil, "anthropic"], do: "claude_usage_limit"
  defp reason(_provider), do: "provider_usage_limit"

  defp unknown_reset_resume_at(info, windows, now, config) do
    case remembered_reset(info, windows, now) do
      %DateTime{} = resets_at -> DateTime.add(resets_at, config.resume_margin_seconds)
      nil -> DateTime.add(now, config.unknown_reset_retry_seconds)
    end
  end

  # With no window named (the result-text fallback), the window closest to used up is
  # the best guess for the one that ran out.
  defp remembered_reset(info, windows, now) do
    provider = Map.get(info, :provider) || "anthropic"
    window = Map.get(info, :window)

    windows
    |> Enum.filter(fn {{window_provider, window_name}, %{resets_at: resets_at}} ->
      window_provider == provider and (is_nil(window) or window_name == window) and
        match?(%DateTime{}, resets_at) and DateTime.compare(resets_at, now) == :gt
    end)
    |> Enum.max_by(fn {_key, seen} -> {seen.utilization || 0, DateTime.to_unix(seen.resets_at)} end, fn -> nil end)
    |> case do
      {_key, %{resets_at: resets_at}} -> resets_at
      nil -> nil
    end
  end

  defp latest(a, b), do: if(DateTime.compare(a, b) == :lt, do: b, else: a)

  @doc """
  Keeps the reset time and utilization from a worker update's `usage_windows`
  (`%{window => %{resets_at:, utilization:}}`), so a later rejection without a reset
  time can still be timed.
  """
  @spec remember_windows(windows(), map(), String.t()) :: windows()
  def remember_windows(windows, usage_windows, provider \\ "anthropic") when is_map(windows) and is_map(usage_windows) do
    Enum.reduce(usage_windows, windows, fn
      {window, %{} = seen}, acc when is_binary(window) ->
        Map.put(acc, {provider, window}, %{resets_at: Map.get(seen, :resets_at), utilization: Map.get(seen, :utilization)})

      _other, acc ->
        acc
    end)
  end

  @doc "Whether `entry` (or a key) holds a run with `profile` (its `provider` and `model`)."
  @spec covers?(entry() | key(), map()) :: boolean()
  def covers?(%{provider: provider, scope: scope}, profile), do: covers?({provider, scope}, profile)

  def covers?({provider, scope}, %{} = profile) do
    Map.get(profile, :provider, "anthropic") == provider and scope_matches?(scope, Map.get(profile, :model))
  end

  defp scope_matches?(:all, _model), do: true
  defp scope_matches?(scope, model) when is_binary(scope) and is_binary(model), do: String.contains?(String.downcase(model), scope)
  defp scope_matches?(_scope, _model), do: false

  @doc """
  Whether `entry` holds a run with `profile`. A headroom hold only holds new runs: a landing
  run (`kind`) and a continuation (`continuation: true`) still go out.
  """
  @spec holds?(entry(), map()) :: boolean()
  def holds?(entry, profile) when is_map(entry) and is_map(profile) do
    covers?(entry, profile) and not (headroom?(entry) and headroom_exempt?(profile))
  end

  defp headroom_exempt?(profile) do
    to_string(Map.get(profile, :kind)) == "landing" or Map.get(profile, :continuation) == true
  end

  @doc "Moves `entry` to the canary phase with `issue_id` as the one run let through."
  @spec canary(entry(), String.t()) :: entry()
  def canary(entry, issue_id) when is_binary(issue_id), do: Map.merge(entry, %{phase: :canary, canary_issue_id: issue_id})

  @doc """
  A paused hold moved to the canary phase before its `resume_at`, because a person said the limit
  is back: no canary is picked yet (`canary_issue_id: nil`), so the hold keeps every run back
  until the orchestrator lets one through with `canary/2`. Its `resume_at` stays, for a canary the
  provider refuses without a reset time.
  """
  @spec checking(entry()) :: entry()
  def checking(%{phase: :paused} = entry), do: Map.merge(entry, %{phase: :canary, canary_issue_id: nil})

  @doc "Whether `entry` is in the canary phase with `issue_id` as its canary."
  @spec canary?(entry(), String.t() | nil) :: boolean()
  def canary?(entry, issue_id), do: Map.get(entry, :phase) == :canary and Map.get(entry, :canary_issue_id) == issue_id

  @doc "`entry` back in the paused phase; a canary restored after a restart is chosen again. A headroom hold stays as it is."
  @spec paused(entry()) :: entry()
  def paused(%{phase: :headroom} = entry), do: entry
  def paused(entry), do: Map.merge(entry, %{phase: :paused, canary_issue_id: nil})

  @doc """
  The first hold in `usage_limits` that holds `profile` (see `holds?/2`), or nil. A hold in
  the canary phase does not hold its own canary, `issue_id`.
  """
  @spec holding(map(), map(), String.t() | nil) :: entry() | nil
  def holding(usage_limits, profile, issue_id \\ nil) when is_map(usage_limits) and is_map(profile) do
    usage_limits
    |> Enum.sort_by(fn {_key, entry} -> DateTime.to_unix(entry.resume_at) end, :desc)
    |> Enum.find_value(fn {_key, entry} -> if holds?(entry, profile) and not canary?(entry, issue_id), do: entry end)
  end

  @doc "The persisted hold that covers `profile`, or nil; for dispatch paths outside the orchestrator."
  @spec persisted_holding(map(), module()) :: entry() | nil
  def persisted_holding(profile, run_store \\ RunStore) when is_map(profile) do
    case run_store.get_usage_limits() do
      %{} = usage_limits -> holding(usage_limits, profile)
      {:error, _reason} -> nil
    end
  end

  @doc "Milliseconds from `now` until `entry` resumes, never negative."
  @spec remaining_ms(entry(), DateTime.t()) :: non_neg_integer()
  def remaining_ms(%{resume_at: resume_at}, %DateTime{} = now), do: max(DateTime.diff(resume_at, now, :millisecond), 0)

  @doc "The `scope` as it reads in logs."
  @spec scope_label(String.t() | :all) :: String.t()
  def scope_label(:all), do: "all"
  def scope_label(scope) when is_binary(scope), do: scope

  @doc """
  The limit a hold is on, as people read it: `Claude 5-hour limit`, `Claude API unreachable`, or
  `The agent can't sign in to Claude`.
  """
  @spec limit_label(map()) :: String.t()
  def limit_label(entry) when is_map(entry) do
    cond do
      sign_in_failed?(entry) -> "The agent can't sign in to #{provider_label(Map.get(entry, :provider))}"
      api_unreachable?(entry) -> "#{provider_label(Map.get(entry, :provider))} API unreachable"
      true -> "#{provider_label(Map.get(entry, :provider))} #{window_label(Map.get(entry, :window))}"
    end
  end

  @doc """
  A hold as a blocker line reads: `Claude 5-hour limit reached`, `Anthropic at its 90% reserve:
  holding new runs` or `Claude API unreachable`.
  """
  @spec hold_label(map()) :: String.t()
  def hold_label(entry) when is_map(entry) do
    cond do
      headroom?(entry) -> "#{at_reserve(entry)}: holding new runs"
      api_unreachable?(entry) -> limit_label(entry)
      true -> "#{limit_label(entry)} reached"
    end
  end

  @doc "A provider as people name it: `Claude` for `anthropic`, `OpenCode Go` for `opencode-go`."
  @spec provider_name(String.t() | nil) :: String.t()
  def provider_name(provider), do: provider_label(provider)

  defp provider_label(provider) when provider in [nil, "anthropic"], do: "Claude"
  defp provider_label(provider), do: provider |> to_string() |> AgentProviders.display_name()

  defp window_label("five_hour"), do: "5-hour limit"
  defp window_label("seven_day"), do: "weekly limit"
  defp window_label("seven_day_" <> family) when family != "", do: "weekly #{String.capitalize(family)} limit"
  defp window_label(nil), do: "usage limit"
  defp window_label(window), do: "#{window} limit"

  @doc """
  The dashboard banner for a hold: `Paused: Claude 5-hour limit, resumes ~14:05`, for a
  headroom hold `Holding new runs: Anthropic at its 90% reserve, resets ~14:05`, and for an unreachable API
  `Paused: Claude API unreachable (ENOTFOUND), retries ~14:05`. The time is in local time,
  with the date when it is not today. `resume_at` and `resets_at` may be `DateTime`s or ISO
  8601 strings. `opts[:to_local]` converts a UTC `NaiveDateTime` to local time (default: the
  host's time zone).
  """
  @spec banner(map(), DateTime.t(), keyword()) :: String.t()
  def banner(entry, %DateTime{} = now, opts \\ []) when is_map(entry) do
    cond do
      headroom?(entry) ->
        "Holding new runs: #{at_reserve(entry)}" <> time_suffix("resets", datetime(Map.get(entry, :resets_at)), now, opts)

      api_unreachable?(entry) ->
        "Paused: #{limit_label(entry)}#{error_suffix(entry)}" <> time_suffix("retries", datetime(Map.get(entry, :resume_at)), now, opts)

      true ->
        "Paused: #{limit_label(entry)}#{still_on_words(entry)}" <> time_suffix("resumes", datetime(Map.get(entry, :resume_at)), now, opts)
    end
  end

  defp still_on_words(entry), do: if(Map.get(entry, :still_on) == true, do: " still on", else: "")

  defp error_suffix(entry) do
    case Map.get(entry, :error) do
      error when is_binary(error) -> " (#{error})"
      _none -> ""
    end
  end

  defp time_suffix(_verb, nil, _now, _opts), do: ""

  defp time_suffix(verb, %DateTime{} = at, now, opts), do: ", #{verb} ~#{local_time(at, now, opts)}"

  @doc """
  `at` in local time as `14:05`, or `Oct 7 14:05` when it is not on `now`'s day.
  `opts[:to_local]` converts a UTC `NaiveDateTime` to local time (default: the host's time zone).
  """
  @spec local_time(DateTime.t(), DateTime.t(), keyword()) :: String.t()
  def local_time(%DateTime{} = at, %DateTime{} = now, opts) do
    to_local = Keyword.get(opts, :to_local, &host_local_time/1)
    local = to_local.(DateTime.to_naive(at))
    time = local |> NaiveDateTime.to_time() |> Calendar.strftime("%H:%M")

    if NaiveDateTime.to_date(local) == NaiveDateTime.to_date(to_local.(DateTime.to_naive(now))),
      do: time,
      else: "#{Calendar.strftime(local, "%b %-d")} #{time}"
  end

  defp datetime(%DateTime{} = datetime), do: datetime

  defp datetime(value) when is_binary(value) do
    case DateTime.from_iso8601(value) do
      {:ok, datetime, _offset} -> datetime
      {:error, _reason} -> nil
    end
  end

  defp datetime(_value), do: nil

  defp host_local_time(%NaiveDateTime{} = utc) do
    utc
    |> NaiveDateTime.to_erl()
    |> :calendar.universal_time_to_local_time()
    |> NaiveDateTime.from_erl!()
  end

  @doc """
  The `:environment` reason `entry` gives Symphony's pause, waiting on condition
  `usage_limit:<provider>:<scope>`: `Claude's 5-hour limit until 14:30 UTC-3` (its resume time),
  `Claude's 5-hour limit is still on, until 17:30 UTC-3` once a canary was refused, for a
  headroom hold `Anthropic at its 90% reserve: new runs wait until 14:30 UTC-3` (its reset time)
  for an unreachable API `Claude API unreachable, retrying at 14:05 UTC-3`, and for a refused sign-in
  `The agent can't sign in to Claude since 13:46 UTC-3 (Failed to authenticate. …), trying again at
  14:05 UTC-3`. Times as
  `local_time/3`, followed by their zone (`zone_label/2`), so the line reads in one clock beside
  the hold's UTC times.
  """
  @spec reason(entry(), DateTime.t(), keyword()) :: Pauses.reason_input()
  def reason(entry, %DateTime{} = now, opts) when is_map(entry) do
    %{kind: :environment, waits_on: %{condition: condition(entry)}, text: reason_text(entry, now, opts)}
  end

  @doc """
  The one line a ticket waits on when every provider its run could start on is held: `Claude and
  OpenCode Go are at their usage limits; the earliest reset is 13:02 UTC-3`. Each provider is named
  once, in the order of `holds` (the run's own choice first, then its fallbacks), and the time is the
  soonest `resume_at` among them, worded as `reason/3` words it. A headroom hold's provider counts
  as held: it is at its reserve.
  """
  @spec all_held_line([entry()], DateTime.t(), keyword()) :: String.t()
  def all_held_line([_ | _] = holds, %DateTime{} = now, opts) do
    names = holds |> Enum.map(&provider_label(Map.get(&1, :provider))) |> Enum.uniq()
    earliest = holds |> Enum.map(&datetime(Map.get(&1, :resume_at))) |> Enum.reject(&is_nil/1) |> Enum.min(DateTime, fn -> nil end)
    subject = if length(names) == 1, do: "#{hd(names)} is at its usage limit", else: "#{join_names(names)} are at their usage limits"
    subject <> at("; the earliest reset is ", earliest, now, opts)
  end

  defp join_names([one, two]), do: "#{one} and #{two}"
  defp join_names(names), do: Enum.join(Enum.drop(names, -1), ", ") <> " and " <> List.last(names)

  @doc "The condition a hold's reason on Symphony's pause waits on: `usage_limit:anthropic:all`."
  @spec condition(map()) :: String.t()
  def condition(%{provider: provider, scope: scope}), do: "#{@condition_prefix}#{provider}:#{scope_label(scope)}"

  defp reason_text(entry, now, opts) do
    cond do
      headroom?(entry) ->
        "#{at_reserve(entry)}: new runs wait" <> at(" until ", entry.resets_at, now, opts)

      sign_in_failed?(entry) ->
        limit_label(entry) <> at(" since ", entry.since, now, opts) <> error_suffix(entry) <> at(", trying again at ", entry.resume_at, now, opts)

      api_unreachable?(entry) ->
        limit_label(entry) <> at(", retrying at ", entry.resume_at, now, opts)

      Map.get(entry, :still_on) == true ->
        "#{provider_label(entry.provider)}'s #{window_label(entry.window)} is still on" <> at(", until ", entry.resume_at, now, opts)

      true ->
        "#{provider_label(entry.provider)}'s #{window_label(entry.window)}" <> at(" until ", entry.resume_at, now, opts)
    end
  end

  defp at(_words, nil, _now, _opts), do: ""
  defp at(words, %DateTime{} = at, now, opts), do: words <> local_time(at, now, opts) <> " " <> zone_label(at, opts)

  @doc """
  The zone `local_time/3` writes `at` in, as its offset from UTC: `UTC`, `UTC-3`, `UTC+5:30`.
  `opts[:to_local]` as for `local_time/3`.
  """
  @spec zone_label(DateTime.t(), keyword()) :: String.t()
  def zone_label(%DateTime{} = at, opts) do
    to_local = Keyword.get(opts, :to_local, &host_local_time/1)
    naive = DateTime.to_naive(at)
    offset_minutes = div(NaiveDateTime.diff(to_local.(naive), naive), 60)
    sign = if offset_minutes < 0, do: "-", else: "+"
    hours = div(abs(offset_minutes), 60)

    case rem(abs(offset_minutes), 60) do
      _minutes when offset_minutes == 0 -> "UTC"
      0 -> "UTC#{sign}#{hours}"
      minutes -> "UTC#{sign}#{hours}:#{String.pad_leading(Integer.to_string(minutes), 2, "0")}"
    end
  end

  @doc """
  Brings Symphony's pause in line with `usage_limits`: each hold's reason (`reason/3`) set, or its
  line refreshed when the hold changed, and the reason of each hold that ended cleared. Returns
  the first refused write, else `:ok`.
  """
  @spec sync_reasons(map(), DateTime.t(), keyword()) :: :ok | {:error, term()}
  def sync_reasons(usage_limits, %DateTime{} = now, opts \\ []) when is_map(usage_limits) do
    wanted = usage_limits |> Map.values() |> Map.new(&{condition(&1), reason(&1, now, opts)})

    with {:ok, pause} <- Pauses.get(:symphony) do
      held = held_reasons(pause)
      ended = for {condition, reason} <- held, text(wanted, condition) != reason.text, do: {:clear, reason}
      started = for {condition, reason} <- wanted, text(held, condition) != reason.text, do: {:set, reason}
      Enum.reduce_while(ended ++ started, :ok, &write_reason/2)
    end
  end

  defp held_reasons(nil), do: %{}

  defp held_reasons(pause) do
    for %{kind: :environment, waits_on: %{condition: @condition_prefix <> _key = condition}} = reason <- pause.reasons,
        into: %{},
        do: {condition, reason}
  end

  defp text(reasons, condition), do: with(%{text: text} <- Map.get(reasons, condition), do: text)

  defp write_reason(write, :ok) do
    case write_pause(write) do
      {:ok, _pause} -> {:cont, :ok}
      error -> {:halt, error}
    end
  end

  defp write_pause({:clear, reason}), do: Pauses.clear_reason(:symphony, reason)
  defp write_pause({:set, reason}), do: Pauses.set(:symphony, reason)

  @doc """
  The holds as the status snapshot lists them, soonest resume first, each with the latest
  utilization seen for its window.
  """
  @spec snapshot(map(), windows()) :: [map()]
  def snapshot(usage_limits, windows) when is_map(usage_limits) and is_map(windows) do
    usage_limits
    |> Map.values()
    |> Enum.sort_by(&DateTime.to_unix(&1.resume_at))
    |> Enum.map(fn entry ->
      seen = Map.get(windows, {entry.provider, entry.window}, %{})

      entry
      |> Map.take([:provider, :scope, :reason, :window, :phase, :since, :resets_at, :resume_at, :source, :issue_identifier, :error, :still_on, :reserve])
      |> Map.put(:utilization, Map.get(seen, :utilization) || Map.get(entry, :utilization))
    end)
  end
end
