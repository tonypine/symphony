defmodule SymphonyElixir.RetiredStates do
  @moduledoc """
  The drain report: every ticket still sitting in a retired state, with what it waits on and the
  move that frees it.

  `Auto Review`, `In Review`, `Human Review` and `Plan Review` are retired
  (`docs/design/state-machine.md` §Retired): the transition guard refuses every move into them
  (`SymphonyElixir.TransitionGuard.retired_states/0`), nothing dispatches from them, and they left
  the Linear team workflow once they drained (decision D11: drain only, no migration command). A
  ticket still found in one is a straggler a person moves on by hand — a plan left in `Plan Review`
  into `Todo`, where the Conductor plans it, an open decision into its phase with a `Needs Decision`
  hold.

  `report/1` runs at startup and logs each straggler loudly, at error level. The poll task
  refreshes it at most every `@refresh_interval_ms` (`refresh_if_due/1`), logging only the
  stragglers that are new since the last report, and the dashboard reads the last result
  (`drain_report/0`). A ticket that leaves the report is looked up and logged with the state it
  landed in, so none vanishes from it without landing somewhere visible.

  Every ticket is read from Symphony's record of it (`SymphonyElixir.TicketState`): a straggler is a
  ticket whose record's phase is a retired state, and where one landed is its record's phase now.
  """

  require Logger

  alias SymphonyElixir.Dispatch.Candidates
  alias SymphonyElixir.{RunStore, TicketRecord, TicketState, TransitionGuard}

  @auto_review_state "auto review"
  @plan_review_state "plan review"
  @human_review_state "human review"
  @refresh_interval_ms 5 * 60 * 1000
  @landed_limit 20
  @cache_key {__MODULE__, :drain_report}

  @type straggler :: %{
          id: String.t() | nil,
          identifier: String.t() | nil,
          title: String.t() | nil,
          url: String.t() | nil,
          state: String.t() | nil,
          wait: atom(),
          waits_on: String.t(),
          move: String.t()
        }
  @type landing :: %{id: String.t() | nil, identifier: String.t() | nil, from: String.t() | nil, to: String.t() | nil}
  @type drain :: %{stragglers: [straggler()], landed: [landing()], checked_at_ms: integer() | nil}

  @doc "The states the report reads: the retired states."
  @spec states() :: [String.t()]
  def states, do: TransitionGuard.retired_states()

  @doc """
  Logs each ticket in a retired state, records the report for the dashboard and
  returns the tickets. `opts[:log]` is `:all` (the default, at startup) or `:new` (a refresh: only
  the tickets the last report did not list). `opts[:store]` is the run store the records are read
  from (`SymphonyElixir.RunStore`); `opts[:now_ms]` the clock; `opts[:record]` the key the report is
  recorded under (a test's own, which no running orchestrator's poll writes). Records that can't be
  read are logged as a warning, report nothing and keep the last report's tickets, but count as a
  check so the next one waits the interval.
  """
  @spec report(keyword()) :: [map()]
  def report(opts \\ []) do
    store = Keyword.get(opts, :store, RunStore)
    now_ms = Keyword.get_lazy(opts, :now_ms, fn -> System.monotonic_time(:millisecond) end)
    key = record_key(opts)

    case stragglers(store) do
      {:ok, issues} ->
        issues |> to_log(Keyword.get(opts, :log, :all), key) |> Enum.each(&log_straggler/1)
        record(issues, store, now_ms, key)
        issues

      {:error, reason} ->
        Logger.warning("Could not check for tickets left in a retired state (#{Enum.join(states(), ", ")}): #{inspect(reason)}")
        :persistent_term.put(key, %{drain_report(key) | checked_at_ms: now_ms})
        []
    end
  end

  @doc "`report/1` when the last report is older than the refresh interval (or there is none)."
  @spec refresh_if_due(keyword()) :: :ok
  def refresh_if_due(opts \\ []) do
    now_ms = Keyword.get_lazy(opts, :now_ms, fn -> System.monotonic_time(:millisecond) end)

    case drain_report(record_key(opts)) do
      %{checked_at_ms: checked} when is_integer(checked) and now_ms - checked < @refresh_interval_ms ->
        :ok

      _ ->
        _ = report(opts |> Keyword.put(:now_ms, now_ms) |> Keyword.put(:log, :new))
        :ok
    end
  end

  @doc "The last recorded report: the stragglers, the latest landings and when it was checked."
  @spec drain_report(term()) :: drain()
  def drain_report(key \\ @cache_key), do: :persistent_term.get(key, %{stragglers: [], landed: [], checked_at_ms: nil})

  @doc false
  @spec reset_for_test(term()) :: :ok
  def reset_for_test(key \\ @cache_key) do
    :persistent_term.erase(key)
    :ok
  end

  @doc """
  What a ticket in a retired state waits on, and the move that frees it: a ticket left in
  `Auto Review` or `Plan Review` waits on nothing; one left in `In Review` or `Human Review` waits on
  what it was parked there for (a decision, blocked QA or a supervisor check).
  """
  @spec wait(map()) :: {atom(), String.t(), String.t()}
  def wait(issue) do
    state = normalize(Map.get(issue, :state))
    labels = issue |> Map.get(:labels) |> List.wrap() |> Enum.map(&normalize/1)

    cond do
      state == @auto_review_state ->
        {:retired, "nothing: no path dispatches or moves on from this state", "move it with Move to… in the Director to Code Review (its PR is open) or In Progress"}

      state == @plan_review_state ->
        {:retired, "nothing: no path dispatches or moves on from this state", "move it with Move to… in the Director to Todo, where the Conductor plans it"}

      state == @human_review_state or Enum.any?(labels, &(&1 in ["needs decision", "needs-human", "human-action"])) ->
        {:open_decision, "an open decision for a person", "move it with Move to… in the Director into its phase; a Needs Decision hold keeps it there"}

      "blocked" in labels ->
        {:blocked_qa, "blocked QA", "move it with Move to… in the Director to QA; its Blocked hold keeps it there until the fix lands"}

      true ->
        {:supervisor_check, "a supervisor check of its PR", "move it with Move to… in the Director to Code Review (its PR is open) or In Progress"}
    end
  end

  defp record_key(opts), do: Keyword.get(opts, :record, @cache_key)

  # The tickets whose record is in a retired state, as their records describe them, by identifier.
  defp stragglers(store) do
    case store.list_all_ticket_states() do
      records when is_list(records) ->
        retired = MapSet.new(states(), &normalize/1)

        issues =
          for record <- Enum.map(records, &TicketState.normalize/1),
              record.removed_at == nil and record.not_found_at == nil and MapSet.member?(retired, normalize(record.phase)),
              do: Candidates.issue_from_record(record)

        {:ok, Enum.sort_by(issues, &(&1.identifier || &1.id))}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp to_log(issues, :all, _key), do: issues

  defp to_log(issues, :new, key) do
    known = MapSet.new(drain_report(key).stragglers, & &1.id)
    Enum.reject(issues, &MapSet.member?(known, Map.get(&1, :id)))
  end

  defp record(issues, store, now_ms, key) do
    previous = drain_report(key)
    stragglers = Enum.map(issues, &straggler/1)
    current_ids = MapSet.new(stragglers, & &1.id)
    left = Enum.reject(previous.stragglers, &MapSet.member?(current_ids, &1.id))
    landed = Enum.take(landings(left, store) ++ previous.landed, @landed_limit)

    :persistent_term.put(key, %{stragglers: stragglers, landed: landed, checked_at_ms: now_ms})
  end

  defp straggler(issue) do
    {wait, waits_on, move} = wait(issue)

    %{
      id: Map.get(issue, :id),
      identifier: Map.get(issue, :identifier),
      title: Map.get(issue, :title),
      url: Map.get(issue, :url),
      state: Map.get(issue, :state),
      wait: wait,
      waits_on: waits_on,
      move: move
    }
  end

  defp landings([], _store), do: []

  defp landings(left, store) do
    now_in =
      case TicketRecord.fetch_many(Enum.map(left, & &1.id), store: store) do
        {:ok, issues} -> Map.new(issues, &{Map.get(&1, :id), Map.get(&1, :state)})
        {:error, _reason} -> %{}
      end

    Enum.map(left, fn straggler ->
      to = Map.get(now_in, straggler.id)
      name = straggler.identifier || straggler.id

      Logger.info("#{name} left the #{straggler.state} state for #{to || "a state that could not be read"}; it is off the drain report")

      %{id: straggler.id, identifier: straggler.identifier, from: straggler.state, to: to}
    end)
  end

  defp log_straggler(issue) do
    {_wait, waits_on, move} = wait(issue)

    Logger.error("#{Map.get(issue, :identifier) || Map.get(issue, :id)} is still in the retired #{Map.get(issue, :state)} state, waiting on #{waits_on}: #{move}")
  end

  defp normalize(value) when is_binary(value), do: value |> String.trim() |> String.downcase()
  defp normalize(_value), do: nil
end
