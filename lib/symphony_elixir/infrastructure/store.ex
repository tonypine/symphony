defmodule SymphonyElixir.Infrastructure.Store do
  @moduledoc """
  The infrastructure entities' rows in the main store (`SymphonyElixir.RunStore`), one table per
  entity (`SymphonyElixir.Infrastructure.Entity`), each row `{table, id, record}`.

  `read/1` and `write/1` open the transaction; the other functions run inside one. `write/1`'s
  function returns `{:ok, result, events}`, and the events land on the infrastructure stream in the
  same transaction (`SymphonyElixir.RunStore.infrastructure_transaction/1`), so a write and its
  ledger event are kept together or not at all. Once the transaction committed, each event goes out
  on the live channel (`SymphonyElixir.TicketEvents.notify/1`, issue id `infrastructure`), so a
  client showing infrastructure reads it again.

  `write_with_notices/1` is the same write for rows that change too often to be a ledger event (a GitHub job or
  runner moving on): its events are notices only, kept on no stream, and go out on the live channel once the
  transaction committed, so an open Runs tab reads again at once.

  An append-only entity's record (an environment revision, a host report) is written once: `insert/2`
  refuses an id the table holds, and `update/4` and `delete/2` refuse it; only `erase/2` takes one away, with the
  environment it was of.
  """

  alias SymphonyElixir.Infrastructure.Entity
  alias SymphonyElixir.{RunStore, TicketEvents}
  alias SymphonyElixir.TicketEvents.Event

  @doc "Runs `fun`, which reads, in one transaction."
  @spec read((-> result)) :: result | {:error, term()} when result: term()
  def read(fun) when is_function(fun, 0), do: RunStore.infrastructure_read(fun)

  @doc "Runs `fun`, which writes and returns `{:ok, result, events}`, in one durable transaction."
  @spec write((-> {:ok, term(), [Event.t()]} | {:error, term()})) :: {:ok, term(), [Event.t()]} | {:error, term()}
  def write(fun) when is_function(fun, 0) do
    with {:ok, _result, events} = written <- RunStore.infrastructure_transaction(fun) do
      Enum.each(events, &TicketEvents.notify/1)
      written
    end
  end

  @doc """
  Runs `fun`, which writes and returns `{:ok, result, notices}`, in one durable transaction, as `write/1` does; the
  notices are kept on no stream, and each goes out on the live channel once the transaction committed.
  """
  @spec write_with_notices((-> {:ok, term(), [Event.t()]} | {:error, term()})) :: {:ok, term()} | {:error, term()}
  def write_with_notices(fun) when is_function(fun, 0) do
    with {:ok, {result, notices}, []} <- RunStore.infrastructure_transaction(fn -> without_events(fun) end) do
      Enum.each(notices, &TicketEvents.notify/1)
      {:ok, result}
    end
  end

  # The notices ride beside the result, so the transaction keeps no event of them.
  defp without_events(fun), do: with({:ok, result, notices} <- fun.(), do: {:ok, {result, notices}, []})

  @doc "Whether `updated` differs from `record` in anything but `updated_at`: a write that changed what a reader sees."
  @spec changed?(Entity.record(), Entity.record()) :: boolean()
  def changed?(record, updated), do: Map.delete(record, :updated_at) != Map.delete(updated, :updated_at)

  @doc "Every record of `entity`, oldest first by `created_at`, then `id`."
  @spec all(module()) :: [Entity.record()]
  def all(entity) do
    collect = fn {_table, _id, record}, acc -> [record | acc] end

    collect
    |> :mnesia.foldl([], entity.table())
    |> Enum.sort_by(&{&1.created_at, &1.id})
  end

  @doc "The records of `entity` whose `field` holds `value`, as `all/1` orders them."
  @spec where(module(), atom(), term()) :: [Entity.record()]
  def where(entity, field, value), do: entity |> all() |> Enum.filter(&(Map.get(&1, field) == value))

  @doc "The record of `entity` with `id`, or nil."
  @spec get(module(), String.t()) :: Entity.record() | nil
  def get(entity, id) do
    case :mnesia.read(entity.table(), id) do
      [{_table, ^id, record}] -> record
      [] -> nil
    end
  end

  @doc "Writes `record`, new: refused when the table holds its id."
  @spec insert(module(), Entity.record()) :: :ok | {:error, {:exists, String.t()}}
  def insert(entity, %{id: id} = record) do
    if get(entity, id), do: {:error, {:exists, id}}, else: :mnesia.write({entity.table(), id, record})
  end

  @doc """
  Merges `changes` into the record of `entity` with `id` and sets its `updated_at` to `at`; its
  `id` and `created_at` never change. Refused for an append-only entity and for an id the table
  does not hold.
  """
  @spec update(module(), String.t(), map(), DateTime.t()) :: {:ok, Entity.record()} | {:error, term()}
  def update(entity, id, changes, %DateTime{} = at) when is_map(changes) do
    with :ok <- mutable(entity),
         %{} = record <- get(entity, id) || {:error, {:not_found, id}} do
      updated =
        record
        |> Map.merge(Map.take(changes, entity.fields()))
        |> Map.put(:updated_at, DateTime.to_iso8601(at))

      :ok = :mnesia.write({entity.table(), id, updated})
      {:ok, updated}
    end
  end

  @doc "Deletes every record of `entity` that `gone?` holds for, an append-only entity's too: what is left of an environment a person removed."
  @spec erase(module(), (Entity.record() -> boolean())) :: :ok
  def erase(entity, gone?) when is_function(gone?, 1) do
    for record <- all(entity), gone?.(record), do: :ok = :mnesia.delete({entity.table(), record.id})
    :ok
  end

  @doc "Deletes the record of `entity` with `id`. Refused for an append-only entity."
  @spec delete(module(), String.t()) :: :ok | {:error, term()}
  def delete(entity, id) do
    with :ok <- mutable(entity), do: :mnesia.delete({entity.table(), id})
  end

  defp mutable(entity), do: if(entity.append_only?(), do: {:error, {:append_only, entity.table()}}, else: :ok)
end
