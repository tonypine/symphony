defmodule SymphonyElixir.Infrastructure.Entity do
  @moduledoc """
  What every infrastructure entity (`SymphonyElixir.Infrastructure`) declares: its table in the main
  store, the prefix of its ids, its fields and whether it is append-only. A record is a map holding
  exactly those fields as atom keys, with `id`, `created_at` and `updated_at` always among them;
  the values under a field are data, and a map inside one keeps string keys.

  `new/3` builds a record from attributes given with atom or string keys. An append-only entity's
  record is never changed nor deleted once written (`SymphonyElixir.Infrastructure.Store`).
  """

  @typedoc "An infrastructure record: its fields, as atom keys."
  @type record :: %{
          required(:id) => String.t(),
          required(:created_at) => String.t(),
          required(:updated_at) => String.t(),
          optional(atom()) => term()
        }

  @doc "The Mnesia table that holds the entity's rows (`SymphonyElixir.RunStore`)."
  @callback table() :: atom()
  @doc "The prefix of the entity's ids: `prv` for `prv_magalu`."
  @callback prefix() :: String.t()
  @doc "The entity's fields, besides `id`, `created_at` and `updated_at`."
  @callback fields() :: [atom()]
  @doc "Whether a written record may never change."
  @callback append_only?() :: boolean()

  alias SymphonyElixir.TicketEvents.Event

  @stamps [:id, :created_at, :updated_at]

  @doc """
  A record of `entity` from `attrs` at `at`: every field the entity declares (nil when `attrs` has
  none), its `id` (the one given, else a new one with the entity's prefix) and `created_at` and
  `updated_at` set to `at`. A field the entity does not declare is left out.
  """
  @spec new(module(), map(), DateTime.t()) :: record()
  def new(entity, attrs, %DateTime{} = at) when is_map(attrs) do
    stamp = DateTime.to_iso8601(at)

    entity.fields()
    |> Map.new(&{&1, data(attr(attrs, &1))})
    |> Map.merge(%{id: attr(attrs, :id) || new_id(entity.prefix(), at), created_at: stamp, updated_at: stamp})
  end

  @doc "The fields every record carries: `id`, `created_at` and `updated_at`."
  @spec stamps() :: [atom()]
  def stamps, do: @stamps

  @doc "A new id with `prefix`: the prefix, an underscore and a ULID of `at`."
  @spec new_id(String.t(), DateTime.t()) :: String.t()
  def new_id(prefix, %DateTime{} = at), do: prefix <> "_" <> Event.ulid(at)

  @doc "A map's keys as strings, at every depth: a field's value is data."
  @spec data(term()) :: term()
  def data(%{__struct__: _} = struct), do: struct
  def data(map) when is_map(map), do: Map.new(map, fn {key, value} -> {to_string(key), data(value)} end)
  def data(list) when is_list(list), do: Enum.map(list, &data/1)
  def data(value), do: value

  defp attr(attrs, key), do: Map.get(attrs, key, Map.get(attrs, Atom.to_string(key)))
end
