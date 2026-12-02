defmodule SymphonyElixirWeb.IssuedTicketApiTest do
  # TP-1727 c5: the control API names a ticket filed under a Symphony identifier by that identifier,
  # finds it by its Linear key, and its read carries its Linear reference.
  use SymphonyElixir.TestSupport

  import Phoenix.ConnTest, only: [build_conn: 0, get: 2, json_response: 2]

  alias SymphonyElixir.{TicketObservation, TicketRecord}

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

    overrides = [secret_key_base: String.duplicate("s", 64), orchestrator: orchestrator, snapshot_timeout_ms: 1_000]

    endpoint_config =
      :symphony_elixir
      |> Application.get_env(SymphonyElixirWeb.Endpoint, [])
      |> Keyword.merge([server: false] ++ overrides)

    Application.put_env(:symphony_elixir, SymphonyElixirWeb.Endpoint, endpoint_config)
    start_supervised!({SymphonyElixirWeb.Endpoint, []})
    :ok
  end

  test "a new-scheme ticket is named by its Symphony identifier, found by its Linear key, and its read carries its Linear reference" do
    issue = %Issue{
      id: "lin-42",
      identifier: "ACME-42",
      title: "Numbered by Symphony",
      state: "Todo",
      labels: [],
      sub_issues: [],
      url: "https://linear.app/acme/issue/ACME-42"
    }

    {:ok, :updated} = TicketObservation.observe(Config.repo_key!(), issue, now: ~U[2026-12-01 09:00:00Z])
    identifier = TicketRecord.canonical_identifier("ACME-42")
    refute identifier == "ACME-42"

    by_key = build_conn() |> get("/api/v1/ACME-42") |> json_response(200)
    by_identifier = build_conn() |> get("/api/v1/#{identifier}") |> json_response(200)

    for payload <- [by_key, by_identifier] do
      assert payload["issue_identifier"] == identifier
      assert payload["ticket"]["references"] == [%{"system" => "linear", "key" => "ACME-42", "url" => issue.url}]
    end

    assert by_key["issue_id"] == by_identifier["issue_id"]
    refute by_key["issue_id"] == "lin-42"

    state = build_conn() |> get("/api/v1/state") |> json_response(200)
    assert %{"identifier" => identifier, "key" => "ACME-42"} in state["external_keys"]
  end
end
