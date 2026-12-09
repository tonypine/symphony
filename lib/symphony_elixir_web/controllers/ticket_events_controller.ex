defmodule SymphonyElixirWeb.TicketEventsController do
  @moduledoc """
  The read-only feed of a ticket's events (`SymphonyElixir.TicketEvents`), the debug API through
  which the event stream is visible:

      GET /api/v1/repos/:repo_key/tickets/:issue_identifier/events?since=&types=&run_id=&limit=&group=

  answers `{"events": [...], "next_since": seq}`: the events in the order they were written (by
  `seq`), each with its summary and its artifacts (`SymphonyElixirWeb.Presenter.ticket_events_json/3`),
  and the `seq` of the last one returned, which the next page passes as `since` (exclusive); an empty
  page echoes the `since` it was read with. The cursor is the write order, never `at`: an event can
  be written with an `at` equal to or earlier than one already served, and paging by `seq` still
  serves it (SY-15), so paging returns every event once. `at` is for display. `types` is a
  comma-separated list of catalog types (`SymphonyElixir.TicketEvents.Types`), `run_id` keeps one
  run's events, and `limit` defaults to 50 and is capped at 200.

  `group=run` answers `{"timeline": [...], "next_since": seq}` instead: the same page grouped
  by run and by parent (`SymphonyElixirWeb.Presenter.ticket_timeline_json/4`). Each run's header is
  read from the ticket's whole history, so a page that holds a run's newest events answers the
  run's header as it is now, and a run whose events span two pages shows on each with that page's
  events; a client merges them by `run_id`. A run reads `running` only while the orchestrator holds
  it, by its snapshot (`SymphonyElixir.Orchestrator.snapshot/2`); a run without its `run.ended` that
  it doesn't hold reads as ended.

  Every event of either shape carries `new`: whether it is later than when the person last looked
  at the ticket (`SymphonyElixir.Marks`, set by `POST /api/v1/control/looked`), true on a ticket they
  never looked at.

  The identifier resolves through the ticket's record (`SymphonyElixir.TicketState`): a ticket
  with none is 404. An unknown type, a `since` that is not a whole `seq`, a `limit` that
  is not a positive integer or a `group` other than `run` is 400. Like the other reads of
  `/api/v1`, it needs no token.
  """

  use Phoenix.Controller, formats: [:json]

  plug(SymphonyElixirWeb.Plugs.TicketKey)

  alias Plug.Conn
  alias SymphonyElixir.{Marks, Orchestrator, RunStore, TicketEvents, TicketState}
  alias SymphonyElixir.TicketEvents.{RunEnds, Types}
  alias SymphonyElixirWeb.{Endpoint, Presenter}

  # The events a run's header is read from.
  @run_header_types ["run.started", "run.ended", "verdict.recorded", "step.started", "step.completed"]

  @spec index(Conn.t(), map()) :: Conn.t()
  def index(conn, %{"repo_key" => repo_key, "issue_identifier" => issue_identifier} = params) do
    with {:ok, record} <- ticket(repo_key, issue_identifier),
         {:ok, opts} <- query_opts(params),
         {:ok, group} <- group(params["group"]),
         events when is_list(events) <- TicketEvents.query(record.issue_id, opts) do
      json(conn, conn |> page_json(record, events, group) |> Map.put(:next_since, next_since(events, opts[:after_seq])))
    else
      # A store error that is neither raises, as any read of a store that failed does.
      {:error, :not_found} -> error_response(conn, 404, "ticket_not_found", "No ticket #{issue_identifier} in #{repo_key}")
      {:error, {:invalid, message}} -> error_response(conn, 400, "invalid_query", message)
    end
  end

  @doc """
  The record of `repo_key`'s ticket `issue_identifier` (`SymphonyElixir.TicketState`), as the feed
  and the control API's note (`SymphonyElixirWeb.ControlApiController.note/2`) resolve it: a ticket
  with no record, or one whose record has no issue id, is `{:error, :not_found}`. A store that can't
  be read lists no record, so its tickets read as unknown.
  """
  @spec ticket(String.t(), String.t()) :: {:ok, TicketState.t()} | {:error, :not_found}
  def ticket(repo_key, issue_identifier) do
    repo_key
    |> RunStore.list_ticket_states()
    |> List.wrap()
    |> Enum.map(&TicketState.normalize/1)
    |> Enum.find(&(&1.issue_identifier == issue_identifier and is_binary(&1.issue_id)))
    |> case do
      nil -> {:error, :not_found}
      record -> {:ok, record}
    end
  end

  defp query_opts(params) do
    with {:ok, types} <- types(params["types"]),
         {:ok, since} <- since(params["since"]),
         {:ok, limit} <- limit(params["limit"]) do
      {:ok, [types: types, after_seq: since, run_id: blank_to_nil(params["run_id"]), limit: limit] |> Enum.reject(&is_nil(elem(&1, 1)))}
    end
  end

  defp types(value) when value in [nil, ""], do: {:ok, nil}

  defp types(value) when is_binary(value) do
    types = value |> String.split(",", trim: true) |> Enum.map(&String.trim/1) |> Enum.reject(&(&1 == ""))

    case Enum.reject(types, &Map.has_key?(Types.catalog(), &1)) do
      [] -> {:ok, types}
      unknown -> {:error, {:invalid, "Unknown event type(s): #{Enum.join(unknown, ", ")}"}}
    end
  end

  defp types(_value), do: {:error, {:invalid, "types must be a comma-separated list"}}

  # No cursor reads from the first event written: every `seq` is after 0.
  defp since(value) when value in [nil, ""], do: {:ok, 0}

  defp since(value) when is_binary(value) do
    case Integer.parse(value) do
      {since, ""} when since >= 0 -> {:ok, since}
      _invalid -> {:error, {:invalid, "since must be the seq of an event (next_since)"}}
    end
  end

  defp since(_value), do: {:error, {:invalid, "since must be the seq of an event (next_since)"}}

  defp limit(value) when value in [nil, ""], do: {:ok, nil}

  defp limit(value) when is_binary(value) do
    case Integer.parse(value) do
      {limit, ""} when limit > 0 -> {:ok, limit}
      _invalid -> {:error, {:invalid, "limit must be a positive integer"}}
    end
  end

  defp limit(_value), do: {:error, {:invalid, "limit must be a positive integer"}}

  defp group(value) when value in [nil, ""], do: {:ok, nil}
  defp group("run"), do: {:ok, :run}
  defp group(_value), do: {:error, {:invalid, "group must be run"}}

  defp page_json(_conn, record, events, nil) do
    looked_at = Marks.looked_at(record)
    %{events: Presenter.ticket_events_json(record.repo_key, record.issue_id, events, looked_at: looked_at)}
  end

  # A store error on the history read raises, as the page's own read does.
  defp page_json(conn, record, events, :run) do
    history = RunStore.list_ticket_events(record.issue_id, types: @run_header_types)
    opts = [looked_at: Marks.looked_at(record), held: held_run_ids(conn)]
    %{timeline: Presenter.ticket_timeline_json(record.repo_key, record.issue_id, events, history, opts)}
  end

  # The run ids the orchestrator holds, by its snapshot, with the runs on hosts Symphony keeps a
  # spec for (they live until they finish, waiting on an answer or across a restart too), and when
  # that snapshot was taken: the published one's own time, else the time before asking for a fresh
  # one. `:unknown` when either can't be read.
  defp held_run_ids(conn) do
    orchestrator = setting(conn, :orchestrator) || Orchestrator

    held =
      case Orchestrator.snapshot_cache_entry(orchestrator) do
        {:ok, %{snapshot: snapshot, system_ms: system_ms}} ->
          held_run_ids(snapshot, DateTime.from_unix!(system_ms, :millisecond))

        :missing ->
          taken_at = DateTime.utc_now()
          held_run_ids(Orchestrator.snapshot(orchestrator, setting(conn, :snapshot_timeout_ms) || 15_000), taken_at)
      end

    with_live_specs(held, RunEnds.live_run_ids(Map.get(conn.assigns, :run_specs, &RunStore.list_run_specs/0)))
  end

  defp with_live_specs({run_ids, taken_at}, {:ok, live}), do: {MapSet.union(run_ids, live), taken_at}
  defp with_live_specs(_held, _live), do: :unknown

  defp held_run_ids(%{running: running}, taken_at) when is_list(running),
    do: {for(%{run_id: run_id} when is_binary(run_id) <- running, into: MapSet.new(), do: run_id), taken_at}

  defp held_run_ids(_unavailable, _taken_at), do: :unknown

  # A conn's assign wins over the endpoint's config, as in the control API.
  defp setting(conn, key), do: Map.get_lazy(conn.assigns, key, fn -> Endpoint.config(key) end)

  # The page is in `seq` order, so its last event is the newest write it served. An empty first page
  # has no cursor yet.
  defp next_since([], 0), do: nil
  defp next_since([], since), do: since
  defp next_since(events, _since), do: events |> List.last() |> Map.fetch!(:seq)

  defp blank_to_nil(value) when is_binary(value), do: if(String.trim(value) == "", do: nil, else: value)
  defp blank_to_nil(_value), do: nil

  defp error_response(conn, status, code, message) do
    conn
    |> put_status(status)
    |> json(%{error: %{code: code, message: message}})
  end
end
