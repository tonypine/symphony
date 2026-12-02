defmodule SymphonyElixir.TicketRecord do
  @moduledoc """
  The read of one ticket, or of a few by id, from Symphony's record of it (`SymphonyElixir.TicketState`
  in `SymphonyElixir.RunStore`), as the `SymphonyElixir.Linear.Issue` its readers take: its state is
  the record's phase, its repo the record's repo key (`SymphonyElixir.Dispatch.Candidates.issue_from_record/1`),
  its sub-issues the tickets whose record names it as parent, each in the phase its own record holds
  (`SymphonyElixir.Dispatch.Candidates.with_sub_issues/2`): nothing about a ticket's sub-tickets is
  stored on its own record.

  Linear is where a ticket is filed; once filed, Symphony's record is what every reader of the ticket
  reads. A ticket with no record, or one whose record says Linear removed it or the by-id read no
  longer found it, is not found.

  `opts[:store]` is the store the records are read from (`SymphonyElixir.RunStore`).
  """

  alias SymphonyElixir.Dispatch.Candidates
  alias SymphonyElixir.Linear.Issue
  alias SymphonyElixir.{RunStore, TicketState}

  @doc """
  The ticket `id_or_identifier` (its id, its identifier such as `TP-12`, or the key of one of its
  external references, `t:SymphonyElixir.TicketState.external_reference/0`) as its record describes it,
  `{:error, :ticket_record_not_found}` when it has none, or the store's error.
  """
  @spec fetch(String.t(), keyword()) :: {:ok, Issue.t()} | {:error, term()}
  def fetch(id_or_identifier, opts \\ []) when is_binary(id_or_identifier) do
    store = Keyword.get(opts, :store, RunStore)

    with {:ok, record} <- find_record(store, id_or_identifier),
         {:ok, records} <- all_records(store) do
      {:ok, described(record, records)}
    end
  end

  # The ticket the record describes, its sub-issues as their own records say them.
  defp described(record, records), do: record |> Candidates.issue_from_record() |> Candidates.with_sub_issues(records)

  defp all_records(store) do
    case store.list_all_ticket_states() do
      records when is_list(records) -> {:ok, records}
      {:error, _reason} = error -> error
    end
  end

  @doc """
  The stored record of the ticket `issue_id` (nil when it has none) and its sub-tickets (the tickets
  whose record names it as parent, `SymphonyElixir.TicketState.sub_tickets/2`), from one read of
  the store: what a reader takes that needs both and no more. A store that can't be read gives no
  record and no sub-ticket.
  """
  @spec record_and_sub_tickets(String.t(), keyword()) :: {map() | nil, [TicketState.sub_ticket()]}
  def record_and_sub_tickets(issue_id, opts \\ []) when is_binary(issue_id) do
    case Keyword.get(opts, :store, RunStore).list_all_ticket_states() do
      records when is_list(records) ->
        record = Enum.find(records, &(Map.get(&1, :issue_id) == issue_id))
        {record, TicketState.sub_tickets(records, record && Map.get(record, :issue_identifier))}

      {:error, _reason} ->
        {nil, []}
    end
  end

  @doc """
  The tickets `ids` that have a record, in the order of `ids`; an id with no record is left out, as a
  read by id leaves out a ticket it does not find. The store's error when it can't be read.
  """
  @spec fetch_many([String.t()], keyword()) :: {:ok, [Issue.t()]} | {:error, term()}
  def fetch_many(ids, opts \\ []) when is_list(ids) do
    store = Keyword.get(opts, :store, RunStore)

    with {:ok, found} <- records_by_id(store, ids),
         {:ok, records} <- if(found == [], do: {:ok, []}, else: all_records(store)) do
      {:ok, Enum.map(found, &described(&1, records))}
    end
  end

  defp records_by_id(store, ids) do
    Enum.reduce_while(ids, {:ok, []}, fn id, {:ok, acc} ->
      case by_id(store, id) do
        {:ok, record} -> {:cont, {:ok, [record | acc]}}
        {:error, :ticket_record_not_found} -> {:cont, {:ok, acc}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
    |> case do
      {:ok, found} -> {:ok, Enum.reverse(found)}
      error -> error
    end
  end

  @doc """
  The ticket's own identifier when `key` is the key of an external reference of a ticket whose own
  identifier differs (`LIN-7` for the ticket `QA-104`); `key` as given otherwise: a ticket's id, its
  own identifier, or a key no ticket holds. A route that takes a ticket identifier reads it through
  here, so every read and move behind it finds the ticket by its own identifier.
  """
  @spec canonical_identifier(String.t(), keyword()) :: String.t()
  def canonical_identifier(key, opts \\ []) when is_binary(key) do
    store = Keyword.get(opts, :store, RunStore)

    case store.list_all_ticket_states() do
      records when is_list(records) -> if own_key?(records, key), do: key, else: external_identifier(records, key)
      _error -> key
    end
  end

  defp own_key?(records, key), do: Enum.any?(records, &(Map.get(&1, :issue_identifier) == key or Map.get(&1, :issue_id) == key))

  defp external_identifier(records, key) do
    records
    |> Enum.map(&TicketState.normalize/1)
    |> Enum.find(&(&1.removed_at == nil and &1.not_found_at == nil and is_binary(&1.issue_identifier) and TicketState.known_as?(&1, key)))
    |> case do
      %{issue_identifier: identifier} -> identifier
      nil -> key
    end
  end

  @doc """
  The id of the Linear issue that stands for the ticket `key` (its `linear` reference's,
  `SymphonyElixir.TicketState.linear_id/1`): `{:ok, linear_id}`, or `:none` when its record holds no
  `linear` reference, or one whose issue Linear has not created yet (its Linear copy is behind,
  `SymphonyElixir.TicketState.linear_behind?/1`), so a write to Linear about it does nothing. `key` resolves to its ticket as
  `fetch/2` does: its id, else its own identifier, else an external reference's key.

  A key no record holds passes as it is: it names a Linear issue Symphony has not filed yet (a ticket
  just created in Linear, before the poll or its webhook files it), which is Linear's own id or key.
  A store that can't be read passes it the same way.
  """
  @spec linear_id(String.t(), keyword()) :: {:ok, String.t()} | :none
  def linear_id(key, opts \\ []) when is_binary(key) do
    store = Keyword.get(opts, :store, RunStore)

    case record_for(store, key) do
      %{} = record ->
        case {TicketState.linear_id(record), TicketState.linear_behind?(record)} do
          {linear_id, false} when is_binary(linear_id) -> {:ok, linear_id}
          _none_or_behind -> :none
        end

      nil ->
        {:ok, key}
    end
  end

  # By id, whatever the record says of the ticket; else by its identifier or an external key.
  defp record_for(store, key) do
    case store.get_ticket_state(key) do
      %{} = record ->
        record

      _none ->
        case by_key(store, key) do
          {:ok, record} -> record
          {:error, _reason} -> nil
        end
    end
  end

  @doc """
  The id of the ticket whose `linear` reference is the Linear issue `linear_id`: what incoming Linear
  data (a poll, a by-id read, a webhook delivery) finds its ticket by. `linear_id` itself when no
  record holds it, the id a new ticket is filed under.
  """
  @spec ticket_id_for_linear(String.t(), keyword()) :: String.t()
  def ticket_id_for_linear(linear_id, opts \\ []) when is_binary(linear_id) do
    store = Keyword.get(opts, :store, RunStore)

    with %{} = record <- store.get_ticket_state(linear_id),
         ^linear_id <- TicketState.linear_id(record) do
      linear_id
    else
      _other -> by_linear_reference(store, linear_id) || linear_id
    end
  end

  defp by_linear_reference(store, linear_id) do
    case store.list_all_ticket_states() do
      records when is_list(records) ->
        Enum.find_value(records, &if(TicketState.linear_id(&1) == linear_id, do: TicketState.normalize(&1).issue_id))

      _error ->
        nil
    end
  end

  @doc "True when `reason`, an error `fetch/2` returned, says the ticket has no record."
  @spec not_found?(term()) :: boolean()
  def not_found?(reason), do: reason == :ticket_record_not_found

  defp find_record(store, key) do
    case by_id(store, key) do
      {:error, :ticket_record_not_found} -> by_key(store, key)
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

  # By identifier, else by an external reference's key: a ticket's own identifier wins.
  defp by_key(store, key) do
    case store.list_all_ticket_states() do
      records when is_list(records) ->
        live = records |> Enum.map(&TicketState.normalize/1) |> Enum.filter(&(&1.removed_at == nil and &1.not_found_at == nil))

        case Enum.find(live, &(&1.issue_identifier == key)) || Enum.find(live, &TicketState.known_as?(&1, key)) do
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
