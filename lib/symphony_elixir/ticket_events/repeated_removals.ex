defmodule SymphonyElixir.TicketEvents.RepeatedRemovals do
  @moduledoc """
  A one-time cleanup, run once in a task at start: an older Symphony recorded a `workspace.removed`
  event on every ended ticket at every start, once per configured repository, whether or not the
  ticket still had a workspace. A ticket that ended weeks ago so holds hundreds of them, and every
  read of its events pays for each. `SymphonyElixir.WorkspaceRebuild.record_removal/3` no longer
  records a removal the ticket's record already ends with; this deletes the ones already written
  (`SymphonyElixir.RunStore.delete_repeated_workspace_removals/1`): of each run of removals with
  the same reason and nothing else between them, the first stays. Every other event stays as it
  is, with its `seq`.

  The run store marker `repeated_workspace_removals_deleted_v1` is set once every ticket is done,
  so a second start does nothing; a ticket whose delete fails is retried at the next start.
  """

  require Logger

  alias SymphonyElixir.RunStore

  @marker "repeated_workspace_removals_deleted_v1"

  @doc "The run store marker the cleanup sets once it is done."
  @spec marker() :: String.t()
  def marker, do: @marker

  @doc """
  Starts `run/1` in a task under `SymphonyElixir.TaskSupervisor`, so the caller (the orchestrator's
  startup) never waits for it. Does nothing when the `:ticket_events_backfill` application setting
  is false, as the ledger's own backfill (`enabled:` overrides it). `supervisor:` replaces the task
  supervisor (tests); the rest of `opts` goes to the run.
  """
  @spec start(keyword()) :: {:ok, pid()} | :disabled | {:error, term()}
  def start(opts \\ []) do
    if Keyword.get(opts, :enabled, Application.get_env(:symphony_elixir, :ticket_events_backfill, true)) do
      Task.Supervisor.start_child(Keyword.get(opts, :supervisor, SymphonyElixir.TaskSupervisor), fn -> run(opts) end)
    else
      :disabled
    end
  catch
    :exit, reason ->
      Logger.warning("Failed to start the cleanup of repeated workspace.removed events: #{inspect(reason)}")
      {:error, reason}
  end

  @doc """
  Deletes every ticket's repeated removals (see the module doc), and returns how many events it
  deleted; `:done` once the marker is set. `opts[:store]` replaces `SymphonyElixir.RunStore`
  (tests).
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
    issue_ids = for %{issue_id: issue_id} <- records, is_binary(issue_id), uniq: true, do: issue_id
    results = Enum.map(issue_ids, &store.delete_repeated_workspace_removals/1)

    case Enum.filter(results, &match?({:error, _reason}, &1)) do
      [] ->
        _ = store.put_marker(@marker, DateTime.utc_now())
        deleted = results |> Enum.map(fn {:ok, count} -> count end) |> Enum.sum()
        if deleted > 0, do: Logger.info("Deleted #{deleted} repeated workspace.removed event(s)")
        {:ok, deleted}

      [{:error, reason} | _rest] = failed ->
        Logger.warning("Could not delete the repeated workspace.removed events of #{length(failed)} ticket(s): #{inspect(reason)}")
        {:error, reason}
    end
  end
end
