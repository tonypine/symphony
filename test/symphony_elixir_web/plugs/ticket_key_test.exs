defmodule SymphonyElixirWeb.Plugs.TicketKeyTest do
  use ExUnit.Case, async: true

  import Plug.Conn
  import Plug.Test

  alias SymphonyElixir.{RunStore, TicketState}
  alias SymphonyElixirWeb.Plugs.TicketKey
  alias SymphonyElixirWeb.Router

  defmodule Store do
    @moduledoc false
    def list_all_ticket_states do
      [
        TicketState.new("default", "sym-104", %{issue_identifier: "QA-104", references: [%{system: "linear", id: "lin-uuid-7", key: "LIN-7"}]}),
        TicketState.new("default", "sym-105", %{issue_identifier: "QA-105"})
      ]
    end
  end

  setup do
    n = System.unique_integer([:positive])
    repo = "ticket-key-#{n}"

    ticket = %{
      issue_identifier: "QA-#{n}",
      phase: "Todo",
      title: "Export",
      priority: 4,
      labels: ["backend"],
      references: [%{system: "linear", id: "lin-#{n}", key: "LIN-#{n}"}]
    }

    :ok = RunStore.put_ticket_state(TicketState.new(repo, "sym-#{n}", ticket))
    %{repo: repo, identifier: ticket.issue_identifier, key: "LIN-#{n}"}
  end

  defp get(path, ctx) do
    conn(:get, path)
    |> assign(:director_priority, records: RunStore.list_ticket_states(ctx.repo))
    |> assign(:director_labels, records: RunStore.list_ticket_states(ctx.repo))
    |> Router.call(Router.init([]))
  end

  test "a route that takes a ticket identifier finds the ticket by an external key, and names it by its own identifier", ctx do
    for route <- ["priority", "labels"] do
      by_key = get("/api/v1/tickets/#{ctx.key}/#{route}", ctx)
      by_identifier = get("/api/v1/tickets/#{ctx.identifier}/#{route}", ctx)

      assert by_key.status == 200
      assert by_key.resp_body == by_identifier.resp_body
      assert Jason.decode!(by_key.resp_body)["issue_identifier"] == ctx.identifier
    end

    assert get("/api/v1/tickets/LIN-0/priority", ctx).status == 404
  end

  test "every identifier a move takes, in the path or the body, resolves to the ticket's own identifier" do
    params = %{"issue_identifier" => "LIN-7", "identifier" => "LIN-7", "blocker" => "QA-105", "on" => "LIN-7", "before" => "LIN-7", "after" => "sym-105", "action" => "LIN-7"}

    conn =
      conn(:post, "/api/v1/control/move")
      |> Map.merge(%{params: params, body_params: params, path_params: %{"issue_identifier" => "LIN-7"}})
      |> TicketKey.call(TicketKey.init(store: Store))

    assert conn.params == %{params | "issue_identifier" => "QA-104", "identifier" => "QA-104", "on" => "QA-104", "before" => "QA-104"}
    assert conn.body_params == conn.params
    assert conn.path_params == %{"issue_identifier" => "QA-104"}
  end

  test "a request that names no ticket, or whose body isn't read, passes as it is" do
    conn = conn(:get, "/api/v1/tickets") |> Map.put(:params, %{"view" => "LIN-7"})
    assert TicketKey.call(conn, store: Store) == conn

    unread = conn(:get, "/api/v1/tickets/LIN-7/priority") |> Map.put(:params, %{"issue_identifier" => "LIN-7"}) |> assign(:ticket_key_store, Store)
    resolved = TicketKey.call(unread, [])

    assert resolved.params == %{"issue_identifier" => "QA-104"}
    assert %Plug.Conn.Unfetched{} = resolved.body_params
  end
end
