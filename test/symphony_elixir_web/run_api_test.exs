defmodule SymphonyElixirWeb.RunApiTest do
  # The Run API (SymphonyElixirWeb.RunApiController): a runner posts its reports with its run token.
  use SymphonyElixir.TestSupport

  import Phoenix.ConnTest, only: [build_conn: 0, post: 3, json_response: 2]
  import Plug.Conn, only: [put_req_header: 3]

  alias SymphonyElixir.{Paths, TicketEvents}
  alias SymphonyElixir.RemoteRuns.RunToken
  alias SymphonyElixirWeb.Plugs.RunCredential

  @endpoint SymphonyElixirWeb.Endpoint
  @issue_id "issue-1"

  setup do
    :ok = RunStore.clear()
    on_exit(fn -> RunStore.clear() end)

    endpoint_config =
      :symphony_elixir
      |> Application.get_env(SymphonyElixirWeb.Endpoint, [])
      |> Keyword.merge(server: false, secret_key_base: String.duplicate("s", 64))

    Application.put_env(:symphony_elixir, SymphonyElixirWeb.Endpoint, endpoint_config)
    start_supervised!({SymphonyElixirWeb.Endpoint, []})

    :ok = RunStore.put_run(%{repo_key: "symphony", run_id: "run-1", issue_id: @issue_id, started_at: DateTime.utc_now()})
    {token, _digest} = RunToken.mint("run-1")
    %{token: token}
  end

  defp report(seq), do: %{"seq" => seq, "type" => "agent.event", "payload" => %{"run_id" => "run-1", "kind" => "message", "text" => "seq #{seq}"}}

  defp post_reports(body, token, run_id \\ "run-1") do
    conn = put_req_header(build_conn(), "content-type", "application/json")
    conn = if token, do: put_req_header(conn, "authorization", "Bearer " <> token), else: conn
    post(conn, "/api/v1/runs/#{run_id}/reports", Jason.encode!(body))
  end

  defp batch(seqs, protocol \\ 1), do: %{"protocol" => protocol, "reports" => Enum.map(seqs, &report/1)}
  defp applied, do: [types: ["agent.event"], limit: :all] |> then(&TicketEvents.query(@issue_id, &1)) |> length()

  test "reports 1, 2, 3 and then 2, 3, 4 apply 4 once and answer applied through 4", %{token: token} do
    assert post_reports(batch([1, 2, 3]), token) |> json_response(200) == %{"applied_through" => 3}
    assert post_reports(batch([2, 3, 4]), token) |> json_response(200) == %{"applied_through" => 4}
    assert applied() == 4
  end

  test "reports 1 and 3 answer applied through 1 and do not apply 3", %{token: token} do
    assert post_reports(batch([1, 3]), token) |> json_response(200) == %{"applied_through" => 1}
    assert applied() == 1
  end

  test "the previous protocol is accepted and a newer one is 426", %{token: token} do
    assert post_reports(batch([1], 0), token) |> json_response(200) == %{"applied_through" => 1}
    assert %{"error" => %{"code" => "upgrade_required"}} = post_reports(batch([2], 2), token) |> json_response(426)
    assert applied() == 1
  end

  test "a revoked token gets 401, as do a missing, wrong and another run's token", %{token: token} do
    {other, _digest} = RunToken.mint("run-2")

    assert post_reports(batch([1]), nil) |> json_response(401)
    assert post_reports(batch([1]), "srt_wrong") |> json_response(401)
    assert post_reports(batch([1]), other) |> json_response(401)

    RunToken.revoke("run-1")
    assert %{"error" => %{"code" => "unauthorized"}} = post_reports(batch([1]), token) |> json_response(401)
    assert applied() == 0
  end

  test "a type a runner may not report is 422 with the seq and the reason, and none of the batch is applied", %{token: token} do
    forged = %{"seq" => 2, "type" => "verdict.recorded", "payload" => %{"kind" => "qa", "outcome" => "pass"}}
    body = %{"protocol" => 1, "reports" => [report(1), forged]}

    assert %{"error" => %{"code" => "invalid_reports", "reports" => [%{"seq" => 2, "reasons" => [reason]}]}} = post_reports(body, token) |> json_response(422)
    assert reason =~ "not one a runner may report"
    assert applied() == 0
  end

  test "the run id in a runner's event is the path's, not the body's", %{token: token} do
    finished = %{"seq" => 1, "type" => "run.finished", "payload" => %{"run_id" => "run-other", "outcome" => "passed"}}

    assert post_reports(%{"protocol" => 1, "reports" => [finished]}, token) |> json_response(200) == %{"applied_through" => 1}
    assert [%{payload: %{run_id: "run-1"}}] = TicketEvents.query(@issue_id, types: ["run.finished"])
  end

  test "a bad artifact, extension or head sha is 422 and nothing is applied", %{token: token} do
    bad = fn fields -> post_reports(%{"protocol" => 1, "reports" => [report(1), Map.merge(report(2), fields)]}, token) |> json_response(422) end

    bad.(%{"artifact" => "***"})
    bad.(%{"artifact" => Base.encode64("x"), "artifact_meta" => %{"extension" => "/x"}})
    bad.(%{"head_sha" => "abc"})
    assert applied() == 0
  end

  test "a store that cannot keep an artifact is 503 with where to resend from, and the seq does not advance", %{token: token} do
    artifacts_dir = Paths.artifacts_dir()
    File.rm_rf!(artifacts_dir)
    File.mkdir_p!(Path.dirname(artifacts_dir))
    File.write!(artifacts_dir, "not a directory")
    on_exit(fn -> File.rm_rf(artifacts_dir) end)

    body = %{"protocol" => 1, "reports" => [report(1), Map.put(report(2), "artifact", Base.encode64("out")), report(3)]}

    assert %{"error" => %{"code" => "unavailable", "applied_through" => 1}} = post_reports(body, token) |> json_response(503)
    assert applied() == 1

    File.rm!(artifacts_dir)
    assert post_reports(body, token) |> json_response(200) == %{"applied_through" => 3}
    assert applied() == 3
  end

  test "the plug takes no options" do
    assert RunCredential.init([]) == []
  end

  test "a malformed body is 422 and a run Symphony has no record of is 404", %{token: token} do
    assert post_reports(%{"protocol" => 1}, token) |> json_response(422)
    assert post_reports(%{"protocol" => 1, "reports" => [%{"seq" => 0, "type" => "agent.event", "payload" => %{}}]}, token) |> json_response(422)
    assert post_reports(%{"protocol" => 1, "reports" => ["not a report"]}, token) |> json_response(422)

    {unrecorded, _digest} = RunToken.mint("run-9")
    assert post_reports(batch([1]), unrecorded, "run-9") |> json_response(404)
  end
end
