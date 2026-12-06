defmodule SymphonyElixir.Runner.RunApiClientTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias SymphonyElixir.Runner.{ReportBuffer, RunApiClient}

  @fake_run_token "run-token-test-not-a-real-token"
  @api_url "https://symphony.test/api/v1/runs/run-1"

  setup do
    directory = Path.join(System.tmp_dir!(), "run-api-client-#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf(directory) end)
    unique = System.unique_integer([:positive])
    %{directory: directory, buffer: :"buffer_#{unique}", client: :"client_#{unique}"}
  end

  defp start_buffer(%{directory: directory, buffer: buffer, client: client}) do
    start_supervised!({ReportBuffer, directory: directory, name: buffer, on_append: fn -> RunApiClient.flush(client) end}, id: buffer)
  end

  defp start_client(%{buffer: buffer, client: client, plug: plug}, extra \\ []) do
    test = self()

    options =
      [
        name: client,
        buffer: buffer,
        api_url: @api_url,
        run_token: fn -> @fake_run_token end,
        on_stop: fn reason -> send(test, {:stopped, reason}) end,
        backoff_ms: {1, 4},
        req_options: [plug: plug]
      ]
      |> Keyword.merge(extra)

    start_supervised!({RunApiClient, options}, id: client)
  end

  # A plug answering each request with `answers` in turn (the last one again once they run out),
  # which sends the test each body it received.
  defp answer_with(context, answers) do
    test = self()
    {:ok, counter} = Agent.start_link(fn -> answers end)

    plug = fn conn ->
      {:ok, raw, conn} = Plug.Conn.read_body(conn)
      send(test, {:request, Plug.Conn.get_req_header(conn, "authorization"), Jason.decode!(raw)})

      case Agent.get_and_update(counter, &next_answer/1) do
        :refused -> Req.Test.transport_error(conn, :econnrefused)
        {status, body} -> conn |> Plug.Conn.put_status(status) |> Req.Test.json(body)
      end
    end

    Map.put(context, :plug, plug)
  end

  defp next_answer([only]), do: {only, [only]}
  defp next_answer([next | rest]), do: {next, rest}

  defp append(context, n \\ 1) do
    for _ <- 1..n, do: ReportBuffer.append("agent.event", %{kind: "message"}, nil, server: context.buffer)
  end

  test "a refused connection then 200 delivers the reports once and acks them", context do
    context = answer_with(context, [:refused, {200, %{"applied_through" => 3}}])
    start_buffer(context)
    append(context, 3)
    start_client(context)

    assert_receive {:request, ["Bearer " <> @fake_run_token], %{"protocol" => 1, "reports" => reports}}
    assert Enum.map(reports, & &1["seq"]) == [1, 2, 3]
    assert Enum.all?(reports, &(Map.keys(&1) |> Enum.sort() == ~w(artifact artifact_meta head_sha payload seq type)))

    assert_receive {:request, _auth, %{"reports" => again}}
    assert Enum.map(again, & &1["seq"]) == [1, 2, 3]

    eventually(fn -> ReportBuffer.unacked(context.buffer) == [] end)
    refute_receive {:request, _auth, _body}, 50
  end

  test "an append flushes: the new report is sent and acked", context do
    context = answer_with(context, [{200, %{"applied_through" => 1}}])
    start_buffer(context)
    start_client(context)

    append(context)

    assert_receive {:request, _auth, %{"reports" => [%{"seq" => 1}]}}
    eventually(fn -> ReportBuffer.unacked(context.buffer) == [] end)
  end

  test "batches hold at most 100 reports", context do
    context = answer_with(context, [{200, %{"applied_through" => 100}}, {200, %{"applied_through" => 101}}])
    start_buffer(context)
    append(context, 101)
    start_client(context)

    assert_receive {:request, _auth, %{"reports" => first}}
    assert length(first) == 100
    assert_receive {:request, _auth, %{"reports" => [%{"seq" => 101}]}}
  end

  test "batches hold at most 1 MB, and a larger report goes alone", context do
    context = answer_with(context, [{200, %{"applied_through" => 1}}, {200, %{"applied_through" => 2}}, {200, %{"applied_through" => 3}}])
    start_buffer(context)
    big = :binary.copy("x", 600_000)

    for bytes <- [big, big, :binary.copy("y", 1_100_000)] do
      artifact = %{id: "runner-#{System.unique_integer([:positive])}", bytes: bytes, kind: "step_output", label: "output", extension: ".log"}
      ReportBuffer.append("step.completed", %{step_id: "tests"}, artifact, server: context.buffer)
    end

    start_client(context)

    for seq <- 1..3, do: assert_receive({:request, _auth, %{"reports" => [%{"seq" => ^seq}]}})
  end

  test "503 acks what Symphony applied and resends the rest", context do
    context = answer_with(context, [{503, %{"error" => %{"code" => "unavailable", "applied_through" => 1}}}, {200, %{"applied_through" => 2}}])
    start_buffer(context)
    append(context, 2)
    start_client(context)

    assert_receive {:request, _auth, %{"reports" => [%{"seq" => 1}, %{"seq" => 2}]}}
    assert_receive {:request, _auth, %{"reports" => [%{"seq" => 2}]}}
    eventually(fn -> ReportBuffer.unacked(context.buffer) == [] end)
  end

  test "503 that says nothing of what was applied acks nothing and resends all", context do
    context = answer_with(context, [{503, "busy"}, {200, %{"applied_through" => 2}}])
    start_buffer(context)
    append(context, 2)
    start_client(context)

    assert_receive {:request, _auth, %{"reports" => [_first, _second]}}
    assert_receive {:request, _auth, %{"reports" => [_first_again, _second_again]}}
    eventually(fn -> ReportBuffer.unacked(context.buffer) == [] end)
  end

  test "a 200 that applies nothing new retries later instead of looping", context do
    context = answer_with(context, [{200, %{"applied_through" => 0}}, {200, %{"applied_through" => 1}}])
    start_buffer(context)
    append(context)
    start_client(context)

    assert_receive {:request, _auth, _body}
    assert_receive {:request, _auth, _body}
    eventually(fn -> ReportBuffer.unacked(context.buffer) == [] end)
  end

  test "500 is retried like a storage error", context do
    context = answer_with(context, [{500, %{}}, {200, %{"applied_through" => 1}}])
    start_buffer(context)
    append(context)
    start_client(context)

    eventually(fn -> ReportBuffer.unacked(context.buffer) == [] end)
  end

  test "an append while a retry waits does not send before the retry", context do
    context = answer_with(context, [:refused, {200, %{"applied_through" => 2}}])
    start_buffer(context)
    append(context)
    start_client(context, backoff_ms: {200, 200})

    assert_receive {:request, _auth, %{"reports" => [_one]}}
    append(context)
    refute_receive {:request, _auth, _body}, 100
    assert_receive {:request, _auth, %{"reports" => [_first, _second]}}, 1_000
  end

  test "422 is a defect: flushing stops and the runner is told why", context do
    problems = %{"code" => "invalid_reports", "reports" => [%{"seq" => 1, "reasons" => ["bad"]}]}
    context = answer_with(context, [{422, %{"error" => problems}}])
    start_buffer(context)
    append(context)

    log = capture_log(fn -> start_client(context) && assert_receive({:stopped, {:invalid_reports, ^problems}}) end)
    assert log =~ "refused"
    refute log =~ @fake_run_token
    assert_receive {:request, _auth, _body}

    append(context)
    refute_receive {:request, _auth, _body}, 100
    assert length(ReportBuffer.unacked(context.buffer)) == 2
  end

  @refusals [
    {413, {:too_large, [1]}},
    {404, :unknown_run},
    {426, :protocol_refused},
    {401, :unauthorized},
    {418, {:refused, 418}}
  ]

  for {status, reason} <- @refusals do
    test "#{status} stops flushing with #{inspect(reason)}", context do
      context = answer_with(context, [{unquote(status), %{"error" => %{}}}])
      start_buffer(context)
      append(context)

      capture_log(fn -> start_client(context) && assert_receive({:stopped, unquote(Macro.escape(reason))}) end)
    end
  end

  test "waiting for delivery answers once Symphony acknowledged every report, or why the client stopped", context do
    context = answer_with(context, [:refused, {200, %{"applied_through" => 1}}])
    start_buffer(context)
    append(context)
    # The retry after the refused connection waits long enough for the wait to start before it.
    start_client(context, backoff_ms: {200, 200})

    assert RunApiClient.await_delivered(context.client, 5_000) == :ok
    assert ReportBuffer.unacked(context.buffer) == []

    names = %{client: :"#{context.client}_stopping", buffer: :"#{context.buffer}_stopping", directory: context.directory <> "-stopping"}
    stopping = answer_with(Map.merge(context, names), [{404, %{"error" => %{}}}])
    start_buffer(stopping)
    append(stopping)

    capture_log(fn ->
      start_client(stopping)
      assert_receive {:stopped, :unknown_run}
    end)

    assert RunApiClient.await_delivered(stopping.client, 5_000) == {:error, :unknown_run}
  end

  test "a request Symphony cannot be reached for answers the transport's error", context do
    context = answer_with(context, [:refused])
    start_buffer(context)
    start_client(context)

    assert {:error, %Req.TransportError{reason: :econnrefused}} = RunApiClient.call_tool("linear_add_comment", %{"body" => "hi"}, context.client)
  end

  test "a client with nothing to send sends nothing", context do
    context = answer_with(context, [{200, %{"applied_through" => 0}}])
    start_buffer(context)
    start_client(context)

    RunApiClient.flush(context.client)
    refute_receive {:request, _auth, _body}, 50
  end

  defp eventually(check, tries \\ 200) do
    cond do
      check.() -> :ok
      tries == 0 -> flunk("condition never held")
      true -> Process.sleep(10) && eventually(check, tries - 1)
    end
  end
end
