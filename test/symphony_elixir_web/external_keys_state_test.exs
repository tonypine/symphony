defmodule SymphonyElixirWeb.ExternalKeysStateTest do
  # The state payload's `external_keys`: the keys of each ticket's external references that differ from
  # its own identifier, which the app's Find a ticket finds the ticket by.
  use SymphonyElixir.TestSupport

  import Phoenix.ConnTest, only: [build_conn: 0, get: 2, json_response: 2]

  alias SymphonyElixir.TicketState

  @endpoint SymphonyElixirWeb.Endpoint

  defmodule IdleOrchestrator do
    use GenServer

    def start_link(name), do: GenServer.start_link(__MODULE__, nil, name: name)

    @impl true
    def init(nil), do: {:ok, nil}

    @impl true
    def handle_call(:snapshot, _from, state), do: {:reply, %{running: [], retrying: [], rate_limits: nil}, state}
  end

  setup do
    :ok = RunStore.clear()
    write_workflow_file!(Workflow.workflow_file_path())
    orchestrator = Module.concat(__MODULE__, "Orchestrator#{System.unique_integer([:positive])}")
    start_supervised!(%{id: IdleOrchestrator, start: {IdleOrchestrator, :start_link, [orchestrator]}})

    endpoint_config =
      :symphony_elixir
      |> Application.get_env(SymphonyElixirWeb.Endpoint, [])
      |> Keyword.merge(server: false, secret_key_base: String.duplicate("s", 64), orchestrator: orchestrator, snapshot_timeout_ms: 1_000)

    Application.put_env(:symphony_elixir, SymphonyElixirWeb.Endpoint, endpoint_config)
    start_supervised!({SymphonyElixirWeb.Endpoint, []})
    :ok
  end

  defp external_keys, do: build_conn() |> get("/api/v1/state") |> json_response(200) |> Map.fetch!("external_keys")

  test "the state names each external key that differs from its ticket's identifier, and no other" do
    assert external_keys() == []

    reference = fn id, key -> %{system: "linear", id: id, key: key, url: "https://linear.app/acme/issue/#{key}"} end
    :ok = RunStore.put_ticket_state(TicketState.new("default", "sym-104", %{issue_identifier: "QA-104", references: [reference.("lin-7", "LIN-7")]}))
    :ok = RunStore.put_ticket_state(TicketState.new("default", "lin-12", %{issue_identifier: "TP-12", references: [reference.("lin-12", "TP-12")]}))
    :ok = RunStore.put_ticket_state(TicketState.new("default", "sym-300", %{issue_identifier: "QA-300", references: []}))

    assert external_keys() == [%{"identifier" => "QA-104", "key" => "LIN-7"}]
  end

  test "a record stored for a ticket's Linear issue is listed nowhere as a ticket of its own; the ticket is listed once, under its identifier" do
    at = ~U[2026-12-03 19:00:00Z]
    linear = %Issue{id: "lin-1745", identifier: "TP-1745", title: "The Linear issue", state: "Todo", priority: 1, url: "https://linear.app/acme/issue/TP-1745"}
    # The record an earlier read stored under the Linear issue's own id and key, and SY-9, the ticket it is.
    :ok = RunStore.put_ticket_state("default" |> TicketState.new(linear.id) |> TicketState.observe(linear, at, :poll))
    :ok = RunStore.put_ticket_state("default" |> TicketState.new("sym-9", %{issue_identifier: "SY-9", phase: "Rework"}) |> TicketState.observe(linear, at, :poll))

    state = build_conn() |> get("/api/v1/state") |> json_response(200)
    assert state["external_keys"] == [%{"identifier" => "SY-9", "key" => "TP-1745"}]

    for body <- [Map.delete(state, "external_keys"), build_conn() |> get("/api/v1/home") |> json_response(200)] do
      refute Enum.any?(ticket_names(body), &(&1 in ["lin-1745", "TP-1745"]))
    end

    tickets = build_conn() |> get("/api/v1/tickets") |> json_response(200) |> Map.fetch!("tickets")
    assert Enum.map(tickets, & &1["issue_id"]) == ["sym-9"]
  end

  # Every ticket id and identifier a payload names, at any depth.
  defp ticket_names(%{} = map) do
    Enum.flat_map(map, fn
      {key, value} when key in ["issue_id", "issue_identifier", "identifier"] and is_binary(value) -> [value]
      {_key, value} -> ticket_names(value)
    end)
  end

  defp ticket_names(list) when is_list(list), do: Enum.flat_map(list, &ticket_names/1)
  defp ticket_names(_value), do: []
end
