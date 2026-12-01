defmodule SymphonyElixirWeb.Plugs.TicketKey do
  @moduledoc """
  Resolves an external key to its ticket in every request that names a ticket: each parameter that
  takes a ticket identifier (`issue_identifier`, `identifier`, `blocker`, `on`, `before`, `after`),
  in the path or the body, that is the key of a ticket's external reference (`LIN-7`) rather than a
  ticket's own identifier, is replaced by that ticket's own identifier
  (`SymphonyElixir.TicketRecord.canonical_identifier/2`). The action behind it then reads and moves
  the ticket as it would by its identifier, and its answer names the ticket by its own identifier.

  `opts[:store]` is the store the records are read from (`SymphonyElixir.RunStore`); a conn may
  carry it as the `:ticket_key_store` assign.
  """

  @behaviour Plug

  alias Plug.Conn
  alias SymphonyElixir.TicketRecord

  @keys ~w(issue_identifier identifier blocker on before after)

  @spec init(keyword()) :: keyword()
  def init(opts), do: opts

  @spec call(Conn.t(), keyword()) :: Conn.t()
  def call(%Conn{} = conn, opts) do
    store_opts = [store: Map.get(conn.assigns, :ticket_key_store) || Keyword.get(opts, :store, SymphonyElixir.RunStore)]

    case named(conn.params) do
      [] ->
        conn

      _named ->
        resolved = fn params -> resolve(params, store_opts) end
        %{conn | params: resolved.(conn.params), path_params: resolved.(conn.path_params), body_params: resolved.(conn.body_params)}
    end
  end

  # A body not fetched yet (`Plug.Conn.Unfetched`) names none.
  defp named(%Conn.Unfetched{}), do: []
  defp named(%{} = params), do: for(key <- @keys, is_binary(Map.get(params, key)), do: key)
  defp named(_params), do: []

  defp resolve(%Conn.Unfetched{} = params, _store_opts), do: params

  defp resolve(%{} = params, store_opts) do
    Enum.reduce(named(params), params, fn key, acc -> Map.put(acc, key, TicketRecord.canonical_identifier(Map.fetch!(acc, key), store_opts)) end)
  end

  defp resolve(params, _store_opts), do: params
end
