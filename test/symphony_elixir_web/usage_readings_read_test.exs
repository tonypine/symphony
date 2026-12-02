defmodule SymphonyElixirWeb.UsageReadingsReadTest do
  # The history of usage readings through the read API (TP-1685).
  use SymphonyElixir.TestSupport

  import Phoenix.ConnTest, only: [build_conn: 0, get: 2, post: 2]

  @endpoint SymphonyElixirWeb.Endpoint
  @t0 ~U[2026-12-01 10:00:00.000000Z]
  @run %{id: "run-1", ticket_id: "issue-1", ticket: "TP-1", kind: "work", model: "claude-opus-5-5", effort: "high"}

  setup do
    write_workflow_file!(Workflow.workflow_file_path())
    :ok = RunStore.clear()
    on_exit(fn -> RunStore.clear() end)

    endpoint_config =
      :symphony_elixir
      |> Application.get_env(SymphonyElixirWeb.Endpoint, [])
      |> Keyword.merge(server: false, secret_key_base: String.duplicate("s", 64))

    Application.put_env(:symphony_elixir, SymphonyElixirWeb.Endpoint, endpoint_config)
    start_supervised!({SymphonyElixirWeb.Endpoint, []})

    # Appended out of time order: the read answers oldest first all the same.
    for {offset, provider, window, run} <- [{120, "anthropic", "seven_day", @run}, {0, "anthropic", "five_hour", @run}, {60, "opencode-go", "five_hour", nil}] do
      :ok =
        RunStore.append_usage_reading(%{
          received_at: DateTime.add(@t0, offset, :second),
          provider: provider,
          window: window,
          utilization: 0.4312,
          resets_at: ~U[2026-12-01 14:00:00Z],
          status: "allowed",
          run: run
        })
    end

    :ok
  end

  defp read(query) do
    conn = get(build_conn(), "/api/v1/usage/readings?" <> URI.encode_query(query))
    {conn.status, Jason.decode!(conn.resp_body)}
  end

  defp times({200, %{"readings" => readings}}), do: Enum.map(readings, & &1["received_at"])

  test "answers every reading in time order, with its run" do
    assert {200, %{"readings" => [first, second, third]}} = read(%{})

    assert first == %{
             "received_at" => "2026-12-01T10:00:00.000000Z",
             "provider" => "anthropic",
             "window" => "five_hour",
             "utilization" => 0.4312,
             "resets_at" => "2026-12-01T14:00:00Z",
             "status" => "allowed",
             "run" => %{"id" => "run-1", "ticket_id" => "issue-1", "ticket" => "TP-1", "kind" => "work", "model" => "claude-opus-5-5", "effort" => "high"}
           }

    assert %{"provider" => "opencode-go", "run" => nil} = second
    assert %{"window" => "seven_day"} = third
  end

  test "provider, window, since and until each narrow the readings" do
    assert times(read(%{provider: "anthropic"})) == ["2026-12-01T10:00:00.000000Z", "2026-12-01T10:02:00.000000Z"]
    assert times(read(%{window: "five_hour"})) == ["2026-12-01T10:00:00.000000Z", "2026-12-01T10:01:00.000000Z"]
    assert times(read(%{since: "2026-12-01T10:01:00Z"})) == ["2026-12-01T10:01:00.000000Z", "2026-12-01T10:02:00.000000Z"]
    assert times(read(%{until: "2026-12-01T10:01:00Z"})) == ["2026-12-01T10:00:00.000000Z", "2026-12-01T10:01:00.000000Z"]
    assert times(read(%{provider: "anthropic", window: "five_hour", since: "", until: "2026-12-01T10:05:00Z"})) == ["2026-12-01T10:00:00.000000Z"]
  end

  test "a since or until that is not a time is 400" do
    assert {400, %{"error" => %{"code" => "invalid_query", "message" => "since must be an ISO 8601 timestamp"}}} = read(%{since: "yesterday"})
    assert {400, %{"error" => %{"code" => "invalid_query", "message" => "until must be an ISO 8601 timestamp"}}} = read(%{until: "soon"})
  end

  test "only GET is served" do
    assert post(build_conn(), "/api/v1/usage/readings").status == 405
  end
end
