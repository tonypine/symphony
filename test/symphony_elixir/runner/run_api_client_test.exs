defmodule SymphonyElixir.Runner.RunApiClientTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias SymphonyElixir.Runner.{EgressProxy, ReportBuffer, RunApiClient}

  # In place of the network: tells the test how long the client waits for the answer to each report it sends alone.
  defmodule WaitTeller do
    @spec run(Req.Request.t()) :: {Req.Request.t(), Req.Response.t()}
    def run(%{body: body, options: options} = request) do
      [%{"seq" => seq, "payload" => %{"test" => test}}] = body |> IO.iodata_to_binary() |> Jason.decode!() |> Map.fetch!("reports")
      send(String.to_existing_atom(test), {:waits, seq, options.receive_timeout})
      {request, Req.Response.json(%{"applied_through" => seq})}
    end
  end

  # In place of the network too, for bodies over the 1 MB a plug of `Req.Test` takes: gives the answers of the agent the
  # address ends with, in turn, and tells its test the `seq`s of each batch.
  defmodule Answering do
    @spec run(Req.Request.t()) :: {Req.Request.t(), Req.Response.t() | Exception.t()}
    def run(%{body: body, url: url} = request) do
      %{"reports" => reports} = body |> IO.iodata_to_binary() |> Jason.decode!()
      ["", "run-api", answers, "reports"] = String.split(url.path, "/")

      answer =
        Agent.get_and_update(String.to_existing_atom(answers), fn {test, [answer | rest]} ->
          send(test, {:sent, Enum.map(reports, & &1["seq"])})
          {answer, {test, rest}}
        end)

      case answer do
        :unanswered -> {request, %Req.TransportError{reason: :timeout}}
        {status, answer} -> {request, Req.Response.new(status: status, body: answer)}
      end
    end
  end

  @fake_run_token "run-token-test-not-a-real-token"
  @api_url "https://symphony.test/run-api/run-1"
  # A test tunnel quiet this long is closed, so none outlives its test.
  @tunnel_idle_ms 5_000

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

  defp start_client_answered(context, answers) do
    test = self()
    name = :"answers_#{System.unique_integer([:positive])}"
    {:ok, _agent} = Agent.start_link(fn -> {test, answers} end, name: name)
    start_client(Map.put(context, :plug, nil), req_options: [adapter: Answering], api_url: "https://symphony.test/run-api/#{name}")
  end

  defp append_large(context) do
    artifact = %{id: "session", bytes: :crypto.strong_rand_bytes(1_000_000), kind: "file", label: "session", extension: ".jsonl"}
    ReportBuffer.append("agent.event", %{kind: "transcript"}, artifact, server: context.buffer)
  end

  defp append(context, n \\ 1) do
    for _ <- 1..n, do: ReportBuffer.append("agent.event", %{kind: "message"}, nil, server: context.buffer)
  end

  test "a piece of saved work goes up with its SHA-256 and comes down into a file, as an attached file does; a refusal says its status", context do
    test = self()
    file = Path.join(context.directory, "piece")
    File.mkdir_p!(context.directory)
    File.write!(file, "bundle bytes")

    plug = fn conn ->
      {:ok, raw, conn} = Plug.Conn.read_body(conn)
      send(test, {conn.method, conn.request_path, Plug.Conn.get_req_header(conn, "x-sha256"), raw})

      case {conn.method, conn.request_path} do
        {"PUT", "/run-api/run-1/saved_work/commits.bundle"} -> Req.Test.json(conn, %{kept: true})
        {"GET", "/run-api/run-1/saved_work/commits.bundle"} -> Plug.Conn.send_resp(conn, 200, "bundle bytes")
        {"GET", "/run-api/run-1/ticket_files/abc123"} -> Plug.Conn.send_resp(conn, 200, "<html>")
        {"GET", "/run-api/run-1/saved_work/refused"} -> Plug.Conn.send_resp(conn, 404, "{}")
        {_method, _path} -> Req.Test.transport_error(conn, :econnrefused)
      end
    end

    context = Map.put(context, :plug, plug)
    start_buffer(context)
    start_client(context, unreachable_wait_ms: 0)

    assert RunApiClient.put_saved_work("commits.bundle", file, "abc", context.client) == :ok
    assert_receive {"PUT", _path, ["abc"], "bundle bytes"}
    assert {:error, {:symphony_unreachable, %Req.TransportError{}}} = RunApiClient.put_saved_work("changes.patch", file, "abc", context.client)

    into = Path.join(context.directory, "fetched")
    assert RunApiClient.get_saved_work("commits.bundle", into, context.client) == :ok
    assert File.read!(into) == "bundle bytes"
    assert RunApiClient.get_ticket_file("abc123", into, context.client) == :ok
    assert File.read!(into) == "<html>"
    assert RunApiClient.get_saved_work("refused", into, context.client) == {:error, {:status, 404}}
    assert {:error, {:symphony_unreachable, %Req.TransportError{}}} = RunApiClient.get_saved_work("other", into, context.client)
    refute File.exists?(into)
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

    # Over a real server: `Req.Test` parses a body with Plug's own limit, 1 MB, below the report alone.
    bandit = start_supervised!({Bandit, plug: fn conn, _options -> context.plug.(conn) end, ip: :loopback, port: 0})
    {:ok, {_ip, port}} = ThousandIsland.listener_info(bandit)
    start_client(context, api_url: "http://127.0.0.1:#{port}/run-api/run-1", req_options: [])

    for seq <- 1..3, do: assert_receive({:request, _auth, %{"reports" => [%{"seq" => ^seq, "artifact_compression" => "zstd"}]}})
  end

  test "a report with a large artifact is waited for as long as Cloudflare waits, any other 30 s", context do
    test = :"waits_#{System.unique_integer([:positive])}"
    Process.register(self(), test)
    start_buffer(context)

    for {bytes, seq} <- [{"small", 1}, {:crypto.strong_rand_bytes(1_000_000), 2}] do
      artifact = %{id: "runner-#{seq}", bytes: bytes, kind: "file", label: "output", extension: ".bin"}
      ReportBuffer.append("step.completed", %{test: test}, artifact, server: context.buffer)
    end

    start_client(Map.put(context, :plug, nil), req_options: [adapter: WaitTeller])
    assert_receive {:waits, 1, 30_000}
    assert_receive {:waits, 2, 100_000}
  end

  test "a large report that got no answer is not sent again when Symphony says it has it", context do
    start_buffer(context)
    append_large(context)
    append(context)
    start_client_answered(context, [:unanswered, :unanswered, {200, %{"applied_through" => 1}}, {200, %{"applied_through" => 2}}])

    for seqs <- [[1], [], [], [2]], do: assert_receive({:sent, ^seqs})
    eventually(fn -> ReportBuffer.unacked(context.buffer) == [] end)
  end

  test "a large report Symphony does not have, or refuses to be asked about, is sent again", context do
    start_buffer(context)
    append_large(context)
    start_client_answered(context, [:unanswered, {200, %{"applied_through" => 0}}, :unanswered, {404, %{}}, {200, %{"applied_through" => 1}}])

    for seqs <- [[1], [], [1], [], [1]], do: assert_receive({:sent, ^seqs})
    eventually(fn -> ReportBuffer.unacked(context.buffer) == [] end)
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
    # The retry waits until the test has it come due, however slow the machine is.
    client = start_client(context, backoff_ms: {60_000, 60_000})

    assert_receive {:request, _auth, %{"reports" => [_one]}}
    append(context)
    refute_receive {:request, _auth, _body}, 100
    send(client, :retry)
    assert_receive {:request, _auth, %{"reports" => [_first, _second]}}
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

  test "a run's end sent again after its answer was lost, and refused because the end revoked the token, is delivered", context do
    context = answer_with(context, [:refused, {401, %{"error" => %{}}}])
    start_buffer(context)
    append(context)
    ReportBuffer.append("run.finished", %{outcome: "succeeded"}, nil, server: context.buffer)
    start_client(context)

    capture_log(fn ->
      assert RunApiClient.await_delivered(context.client) == :ok
    end)

    assert ReportBuffer.unacked(context.buffer) == []
    refute_received {:stopped, _reason}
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

  # A plug answering each request but the reports with `answers` in turn, telling the test its path and tool call key.
  defp answer_calls(context, answers) do
    test = self()
    {:ok, left} = Agent.start_link(fn -> answers end)

    plug = fn conn ->
      send(test, {:called, conn.method, conn.request_path, Plug.Conn.get_req_header(conn, "symphony-tool-call-key")})

      case Agent.get_and_update(left, &next_answer/1) do
        :refused -> Req.Test.transport_error(conn, :econnrefused)
        {status, body} when is_binary(body) -> Plug.Conn.send_resp(conn, status, body)
        {status, body} -> conn |> Plug.Conn.put_status(status) |> Req.Test.json(body)
      end
    end

    context = Map.put(context, :plug, plug)
    start_buffer(context)
    context
  end

  defp called_keys(keys \\ []) do
    receive do
      {:called, "POST", _path, [key]} -> called_keys([key | keys])
      {:called, _method, _path, _none} -> called_keys(keys)
    after
      0 -> keys
    end
  end

  @done %{"content" => [], "isError" => false}

  test "a call Symphony is out of reach for is sent again until it answers, a tool call with the one key it has", context do
    context = answer_calls(context, [:refused, {530, "error code: 1033"}, {502, "bad gateway"}, {503, %{"error" => %{"code" => "unavailable"}}}, {200, @done}])
    start_client(context)

    log = capture_log(fn -> assert RunApiClient.call_tool("ticket_record", %{}, context.client) == {:ok, @done} end)
    assert log =~ "could not reach Symphony"
    assert log =~ "it answered HTTP 530"

    assert [key, key, key, key, key] = called_keys()
    refute RunApiClient.away?(context.client)

    assert RunApiClient.call_tool("ticket_record", %{}, context.client) == {:ok, @done}
    assert [other] = called_keys()
    assert other != key
  end

  test "a crash inside Symphony is its answer, not sent again", context do
    context = answer_calls(context, [{500, %{"error" => %{"code" => "tool_failed"}}}, {502, %{"error" => %{"code" => "tool_failed"}}}])
    start_client(context)

    assert {:error, {:status, 500, _body}} = RunApiClient.call_tool("ticket_record", %{}, context.client)
    assert {:error, {:status, 502, _body}} = RunApiClient.call_tool("ticket_record", %{}, context.client)
    assert length(called_keys()) == 2
  end

  test "a call past its wait ends as Symphony unreachable, which the client keeps until Symphony answers", context do
    context = answer_calls(context, [{530, "error code: 1033"}, :refused, :refused, {404, %{}}, {200, @done}])
    start_client(context, unreachable_wait_ms: 0)
    before = System.monotonic_time()
    refute RunApiClient.gave_up_since?(before, context.client)

    assert RunApiClient.call_tool("ticket_record", %{}, context.client) == {:error, {:symphony_unreachable, {:status, 530}}}
    assert RunApiClient.away?(context.client)
    assert RunApiClient.gave_up_since?(before, context.client)
    refute RunApiClient.gave_up_since?(System.monotonic_time(), context.client)

    assert {:error, {:symphony_unreachable, %Req.TransportError{}}} = RunApiClient.await_reachable(context.client)
    assert RunApiClient.away?(context.client)

    # A refusal is an answer: Symphony is back.
    assert RunApiClient.await_reachable(context.client) == {:ok, :at_once}
    refute RunApiClient.away?(context.client)
    assert RunApiClient.unreachable_wait_ms() > 0
  end

  test "waiting for Symphony alone goes on for as long as it is told to", context do
    context = answer_calls(context, List.duplicate(:refused, 6) ++ [{200, %{}}])
    start_client(context, unreachable_wait_ms: 0)

    capture_log(fn -> assert RunApiClient.await_reachable(context.client, :infinity) == {:ok, :waited} end)
  end

  test "a call a restarted Symphony no longer knows is sent again with its key", context do
    unknown = {404, %{"error" => %{"code" => "unknown_call"}}}
    context = answer_calls(context, [{202, %{"call_id" => "c1"}}, :refused, unknown, {200, @done}])
    start_client(context)

    capture_log(fn -> assert RunApiClient.call_tool("ticket_record", %{}, context.client) == {:ok, @done} end)
    assert [key, key] = called_keys()
  end

  test "a tool call that outlasts one request is waited on again until its result; a lost wait is sent again", context do
    test = self()
    pending = {202, %{"call_id" => "c/1"}}
    {:ok, answers} = Agent.start_link(fn -> [pending, pending, :refused, {200, %{"content" => [], "isError" => false}}] end)

    plug = fn conn ->
      send(test, {:tool_request, conn.method, conn.request_path, Plug.Conn.get_req_header(conn, "symphony-tool-calls")})

      case Agent.get_and_update(answers, fn [next | rest] -> {next, rest} end) do
        :refused -> Req.Test.transport_error(conn, :closed)
        {status, body} -> conn |> Plug.Conn.put_status(status) |> Req.Test.json(body)
      end
    end

    context = Map.put(context, :plug, plug)
    start_buffer(context)
    start_client(context)

    assert RunApiClient.call_tool("linear_add_comment", %{"body" => "hi"}, context.client) == {:ok, %{"content" => [], "isError" => false}}
    assert_received {:tool_request, "POST", "/run-api/run-1/tools/linear_add_comment", ["continue"]}
    for _wait <- 1..3, do: assert_received({:tool_request, "GET", "/run-api/run-1/tool_calls/c%2F1", []})
  end

  test "a wait for the Conductor's answers is asked again when it is lost, and ends on an answer or a refusal", context do
    lost = [
      :refused,
      {502, "bad gateway"},
      {404, %{"error" => %{"code" => "unknown_call"}}},
      {202, %{"call_id" => "c1"}},
      {200, %{"refused" => [], "unanswered" => []}},
      {500, %{"error" => %{"code" => "tool_failed"}}}
    ]

    {:ok, answers} = Agent.start_link(fn -> lost end)

    plug = fn conn ->
      case Agent.get_and_update(answers, fn [next | rest] -> {next, rest} end) do
        :refused -> Req.Test.transport_error(conn, :closed)
        {status, body} -> conn |> Plug.Conn.put_status(status) |> Req.Test.json(body)
      end
    end

    context = Map.put(context, :plug, plug)
    start_buffer(context)
    start_client(context)

    capture_log(fn ->
      assert RunApiClient.await_waiver_answers(["c1"], context.client) == {:ok, %{"refused" => [], "unanswered" => []}}
      # A crash inside Symphony would only crash again.
      assert {:error, {:status, 500, _body}} = RunApiClient.await_waiver_answers(["c1"], context.client)
    end)

    assert Agent.get(answers, & &1) == []
  end

  test "a wait for the Conductor's answers gives up on a Symphony out of reach, as every call does", context do
    context = answer_calls(context, [:refused])
    start_client(context, unreachable_wait_ms: 0)

    assert {:error, {:symphony_unreachable, %Req.TransportError{}}} = RunApiClient.await_waiver_answers(["c1"], context.client)
    assert RunApiClient.away?(context.client)
  end

  test "a client with nothing to send sends nothing", context do
    context = answer_with(context, [{200, %{"applied_through" => 0}}])
    start_buffer(context)
    start_client(context)

    RunApiClient.flush(context.client)
    refute_receive {:request, _auth, _body}, 50
  end

  describe "through the sandbox's egress proxy" do
    # Symphony's Run API over HTTPS on loopback (a test certificate), behind a CONNECT-only proxy
    # on 127.0.0.1 as a macOS sandbox's is: the proxy tells the test each request line it read.
    setup context do
      test = self()

      symphony = fn conn, _options ->
        {:ok, raw, conn} = Plug.Conn.read_body(conn)
        body = if raw == "", do: %{}, else: Jason.decode!(raw)
        send(test, {:symphony, conn.method, conn.request_path, Plug.Conn.get_req_header(conn, "authorization"), body})
        applied = body |> Map.get("reports", [%{"seq" => 0}]) |> List.last() |> Map.fetch!("seq")
        Req.Test.json(conn, %{"applied_through" => applied, "unproved" => []})
      end

      rsa_key = [key: {:rsa, 2048, 65_537}]
      server_chain = %{root: rsa_key, intermediates: [], peer: rsa_key}
      chains = %{server_chain: server_chain, client_chain: %{root: [], intermediates: [], peer: []}}
      server_config = :public_key.pkix_test_data(chains)[:server_config]

      transport_options = [cert: server_config[:cert], key: server_config[:key]]
      island_options = [transport_options: transport_options]
      bandit_options = [plug: symphony, scheme: :https, ip: :loopback, port: 0, thousand_island_options: island_options]
      bandit = start_supervised!({Bandit, bandit_options})
      {:ok, {_ip, symphony_port}} = ThousandIsland.listener_info(bandit)

      proxy_port = start_connect_proxy(test)
      {:ok, [connect_options: proxy]} = EgressProxy.req_options(&Map.get(%{"https_proxy" => "http://127.0.0.1:#{proxy_port}"}, &1))
      # The test certificate is its own: the run's real address is checked as any other.
      req_options = [connect_options: proxy ++ [transport_opts: [verify: :verify_none]]]

      Map.merge(context, %{symphony_port: symphony_port, req_options: req_options})
    end

    test "reports and the run's other calls reach Symphony over HTTPS through a CONNECT tunnel", context do
      start_buffer(context)
      append(context, 2)

      start_client(Map.put(context, :plug, nil),
        api_url: "https://localhost:#{context.symphony_port}/run-api/run-1",
        req_options: context.req_options
      )

      assert_receive {:proxy, connect_line}, 5_000
      assert connect_line == "CONNECT localhost:#{context.symphony_port} HTTP/1.1"
      assert_receive {:symphony, "POST", "/run-api/run-1/reports", ["Bearer " <> @fake_run_token], %{"reports" => [%{"seq" => 1}, %{"seq" => 2}]}}, 5_000
      eventually(fn -> ReportBuffer.unacked(context.buffer) == [] end)

      assert {:ok, %{"unproved" => []}} = RunApiClient.unproved_checks(context.client)
      assert_receive {:symphony, "GET", "/run-api/run-1/unproved_checks", ["Bearer " <> @fake_run_token], %{}}
    end
  end

  # A CONNECT-only proxy on 127.0.0.1, as the host agent's: a CONNECT is tunnelled to its target,
  # any other request (a plain http:// one, forwarded by absolute URI) is refused.
  defp start_connect_proxy(test) do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}, reuseaddr: true])
    {:ok, port} = :inet.port(listener)
    acceptor = spawn_link(fn -> accept_tunnels(listener, test) end)
    :ok = :gen_tcp.controlling_process(listener, acceptor)
    on_exit(fn -> Process.exit(acceptor, :kill) end)
    port
  end

  defp accept_tunnels(listener, test) do
    {:ok, client} = :gen_tcp.accept(listener)
    # Linked: the test's end kills the acceptor, and with it every tunnel still open.
    tunnel = spawn_link(fn -> receive(do: (:owned -> open_tunnel(client, test))) end)
    :ok = :gen_tcp.controlling_process(client, tunnel)
    send(tunnel, :owned)
    accept_tunnels(listener, test)
  end

  defp open_tunnel(client, test) do
    head = read_request_head(client, "")
    [request_line | _headers] = String.split(head, "\r\n")
    send(test, {:proxy, request_line})

    case String.split(request_line, " ") do
      ["CONNECT", authority, _version] ->
        [host, port] = String.split(authority, ":")
        {:ok, upstream} = :gen_tcp.connect(String.to_charlist(host), String.to_integer(port), [:binary, active: true])
        :ok = :gen_tcp.send(client, "HTTP/1.1 200 Connection established\r\n\r\n")
        :ok = :inet.setopts(client, active: true)
        relay(client, upstream)

      _not_connect ->
        :gen_tcp.send(client, "HTTP/1.1 405 Method Not Allowed\r\ncontent-length: 0\r\n\r\n")
        :gen_tcp.close(client)
    end
  end

  defp read_request_head(client, read) do
    if String.contains?(read, "\r\n\r\n") do
      read
    else
      {:ok, more} = :gen_tcp.recv(client, 0, 5_000)
      read_request_head(client, read <> more)
    end
  end

  defp relay(client, upstream) do
    receive do
      {:tcp, ^client, data} -> :gen_tcp.send(upstream, data) && relay(client, upstream)
      {:tcp, ^upstream, data} -> :gen_tcp.send(client, data) && relay(client, upstream)
      {:tcp_closed, _either} -> :gen_tcp.close(client) && :gen_tcp.close(upstream)
    after
      @tunnel_idle_ms -> :gen_tcp.close(client) && :gen_tcp.close(upstream)
    end
  end

  defp eventually(check, tries \\ 200) do
    cond do
      check.() -> :ok
      tries == 0 -> flunk("condition never held")
      true -> Process.sleep(10) && eventually(check, tries - 1)
    end
  end
end
