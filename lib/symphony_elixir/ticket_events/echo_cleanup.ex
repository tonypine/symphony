defmodule SymphonyElixir.TicketEvents.EchoCleanup do
  @moduledoc """
  A one-time cleanup, run once at start before the first tick: an older Symphony recorded a
  ticket's Linear description as `message.sent` events (`source: linear_description`). Once a
  ticket is filed Symphony's own record is its ask, so those echoes are deleted from every
  ticket's record, with what hangs only on them: the events nested under one (the Conductor's
  replies, and what is nested under those) and the `message.read` that names one. Every other
  event stays as it is, with its `seq`.

  The run store marker `linear_echoes_deleted_v1` is set once every ticket is done, so a
  second start does nothing; a ticket whose delete fails is retried at the next start.
  """

  require Logger

  alias SymphonyElixir.RunStore
  alias SymphonyElixir.TicketEvents.Event

  @marker "linear_echoes_deleted_v1"
  @source "linear_description"

  @doc "The run store marker the cleanup sets once it is done."
  @spec marker() :: String.t()
  def marker, do: @marker

  @doc """
  Deletes every ticket's echoes and what hangs only on them (see the module doc), and returns how
  many events it deleted; `:done` once the marker is set. `opts[:store]` replaces
  `SymphonyElixir.RunStore` (tests).
  """
  @spec run(keyword()) :: {:ok, non_neg_integer()} | :done | {:error, term()}
  def run(opts \\ []) do
    store = Keyword.get(opts, :store, RunStore)

    with nil <- store.get_marker(@marker),
         records when is_list(records) <- store.list_all_ticket_states() do
      clean_all(store, records)
    else
      %DateTime{} -> :done
      {:error, reason} -> {:error, reason}
    end
  end

  defp clean_all(store, records) do
    results =
      for %{issue_id: issue_id} <- records, is_binary(issue_id), uniq: true, do: clean_ticket(store, issue_id)

    case Enum.filter(results, &match?({:error, _reason}, &1)) do
      [] ->
        _ = store.put_marker(@marker, DateTime.utc_now())
        deleted = results |> Enum.map(fn {:ok, count} -> count end) |> Enum.sum()
        if deleted > 0, do: Logger.info("Deleted #{deleted} event(s) recorded from Linear descriptions")
        {:ok, deleted}

      [{:error, reason} | _rest] = failed ->
        Logger.warning("Could not delete the events recorded from #{length(failed)} ticket(s)' Linear descriptions: #{inspect(reason)}")
        {:error, reason}
    end
  end

  defp clean_ticket(store, issue_id) do
    with events when is_list(events) <- store.list_ticket_events(issue_id, []),
         ids = doomed(Enum.filter(events, &is_struct(&1, Event))),
         :ok <- store.delete_ticket_events(issue_id, ids) do
      {:ok, length(ids)}
    end
  end

  # The echoes' ids, with every event nested under one of them or reading one, to any depth.
  defp doomed(events) do
    echoes = for %Event{type: "message.sent", id: id, payload: payload} <- events, echo?(payload), into: MapSet.new(), do: id

    events |> hanging(echoes) |> MapSet.to_list()
  end

  defp hanging(events, ids) do
    more = for %Event{id: id} = event <- events, not MapSet.member?(ids, id), hangs_on?(event, ids), into: MapSet.new(), do: id

    if MapSet.size(more) == 0, do: ids, else: hanging(events, MapSet.union(ids, more))
  end

  defp hangs_on?(%Event{type: "message.read", parent: parent, payload: payload}, ids), do: MapSet.member?(ids, parent) or MapSet.member?(ids, field(payload, :message_id))
  defp hangs_on?(%Event{parent: parent}, ids), do: MapSet.member?(ids, parent)

  defp echo?(payload), do: field(payload, :source) == @source

  defp field(payload, key), do: Map.get(payload, key, Map.get(payload, Atom.to_string(key)))
end
