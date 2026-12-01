defmodule SymphonyElixir.TicketRecord do
  @moduledoc """
  The read of one ticket, or of a few by id, from Symphony's record of it (`SymphonyElixir.TicketState`
  in `SymphonyElixir.RunStore`), as the `SymphonyElixir.Linear.Issue` its readers take: its state is
  the record's phase, its repo the record's repo key, its sub-issues the ones the record keeps
  (`SymphonyElixir.Dispatch.Candidates.issue_from_record/1`).

  Linear is where a ticket is filed; once filed, Symphony's record is what every reader of the ticket
  reads. A ticket with no record, or one whose record says Linear removed it or the by-id read no
  longer found it, is not found.

  `opts[:store]` is the store the records are read from (`SymphonyElixir.RunStore`).
  """

  alias SymphonyElixir.{RunStore, TicketState}
  alias SymphonyElixir.Dispatch.Candidates
  alias SymphonyElixir.Linear.Issue

  @doc """
  The ticket `id_or_identifier` (its id or its identifier, such as `TP-12`) as its record describes it,
  `{:error, :ticket_record_not_found}` when it has none, or the store's error.
  """
  @spec fetch(String.t(), keyword()) :: {:ok, Issue.t()} | {:error, term()}
  def fetch(id_or_identifier, opts \\ []) when is_binary(id_or_identifier) do
    store = Keyword.get(opts, :store, RunStore)

    with {:ok, record} <- find(store, id_or_identifier) do
      {:ok, Candidates.issue_from_record(record)}
    end
  end

  @doc """
  The tickets `ids` that have a record, in the order of `ids`; an id with no record is left out, as a
  read by id leaves out a ticket it does not find. The store's error when it can't be read.
  """
  @spec fetch_many([String.t()], keyword()) :: {:ok, [Issue.t()]} | {:error, term()}
  def fetch_many(ids, opts \\ []) when is_list(ids) do
    store = Keyword.get(opts, :store, RunStore)

    Enum.reduce_while(ids, {:ok, []}, fn id, {:ok, acc} ->
      case by_id(store, id) do
        {:ok, record} -> {:cont, {:ok, [Candidates.issue_from_record(record) | acc]}}
        {:error, :ticket_record_not_found} -> {:cont, {:ok, acc}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
    |> case do
      {:ok, issues} -> {:ok, Enum.reverse(issues)}
      error -> error
    end
  end

  @doc "True when `reason`, an error `fetch/2` returned, says the ticket has no record."
  @spec not_found?(term()) :: boolean()
  def not_found?(reason), do: reason == :ticket_record_not_found

  defp find(store, id_or_identifier) do
    case by_id(store, id_or_identifier) do
      {:error, :ticket_record_not_found} -> by_identifier(store, id_or_identifier)
      result -> result
    end
  end

  defp by_id(store, issue_id) when is_binary(issue_id) do
    case store.get_ticket_state(issue_id) do
      %{} = record -> present(TicketState.normalize(record))
      nil -> {:error, :ticket_record_not_found}
      {:error, reason} -> {:error, reason}
    end
  end

  defp by_identifier(store, identifier) do
    case store.list_all_ticket_states() do
      records when is_list(records) ->
        records
        |> Enum.map(&TicketState.normalize/1)
        |> Enum.filter(&(&1.issue_identifier == identifier))
        |> Enum.find(&(&1.removed_at == nil and &1.not_found_at == nil))
        |> case do
          nil -> {:error, :ticket_record_not_found}
          record -> {:ok, record}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp present(%{removed_at: nil, not_found_at: nil} = record), do: {:ok, record}
  defp present(_record), do: {:error, :ticket_record_not_found}
end
