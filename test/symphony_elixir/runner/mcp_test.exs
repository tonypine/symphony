defmodule SymphonyElixir.Runner.McpTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.Harnesses.ToolSession
  alias SymphonyElixir.{McpServer, RepoManifest}
  alias SymphonyElixir.Runner.{Mcp, ReportBuffer, RunApiClient, UiTools}

  @spec_map %{"run_id" => "run-1", "ticket" => %{"issue_id" => "issue-1"}, "manifest" => %{"version" => 5}}

  setup do
    unique = System.unique_integer([:positive])
    directory = Path.join(System.tmp_dir!(), "runner-mcp-#{unique}")
    on_exit(fn -> File.rm_rf(directory) end)

    buffer = :"mcp_buffer_#{unique}"
    start_supervised!({ReportBuffer, directory: directory, name: buffer}, id: buffer)

    %{buffer: buffer, client: :"mcp_client_#{unique}", server: :"mcp_server_#{unique}", workspace: directory}
  end

  # A Run API answering each request with `answer.(method, path, body)`, which sends the test the request.
  defp start_client(context, answer) do
    test = self()

    plug = fn conn ->
      {:ok, raw, conn} = Plug.Conn.read_body(conn)
      body = if raw == "", do: nil, else: Jason.decode!(raw)
      send(test, {:request, conn.method, conn.request_path, body})
      {status, reply} = answer.(conn.method, conn.request_path, body)
      conn |> Plug.Conn.put_status(status) |> Req.Test.json(reply)
    end

    start_supervised!(
      {RunApiClient,
       name: context.client, buffer: context.buffer, api_url: "https://symphony.test/api/v1/runs/run-1", run_token: fn -> "token" end, on_stop: fn _reason -> :ok end, req_options: [plug: plug]},
      id: context.client
    )

    %{step_id: "code", run_api: context.client, report_buffer: context.buffer}
  end

  # A Run API answering every forwarded tool with `text`, as a failure when `error?`.
  defp tool_result(text, error? \\ false), do: fn _method, _path, _body -> {200, %{"content" => [%{"type" => "text", "text" => text}], "isError" => error?}} end

  test "an MCP tools/list from the runner's session returns the local and forwarded tools, and no other", context do
    forwarding = start_client(context, tool_result("ok"))
    start_supervised!({McpServer, name: context.server})

    options = Mcp.session_options(@spec_map, "code", run_api: forwarding.run_api, report_buffer: forwarding.report_buffer)
    {:ok, session} = ToolSession.start(context.workspace, nil, options ++ [mcp_server: context.server, mcp_shim_path: "/tmp/shim"])
    socket = connect!(session)

    try do
      names = socket |> request!(1, "tools/list") |> get_in(["result", "tools"]) |> Enum.map(& &1["name"]) |> Enum.sort()
      expected = McpServer.tool_specs() |> Enum.map(& &1["name"]) |> Enum.filter(&(&1 in (McpServer.local_tool_names() ++ McpServer.forwarded_tool_names())))
      expected = Enum.sort(["runtime_add" | expected])

      assert names == expected
      assert "run_checks" in names
      assert "ticket_record" in names
      refute "github_push_branch" in names

      response = request!(socket, 2, "tools/call", %{"name" => "linear_add_comment", "arguments" => %{"body" => "hi"}})
      assert_receive {:request, "POST", "/api/v1/runs/run-1/tools/linear_add_comment", %{"body" => "hi"}}
      assert response["result"]["isError"] == false

      response = request!(socket, 3, "tools/call", %{"name" => "github_push_branch", "arguments" => %{}})
      assert response["result"]["isError"] == true
      assert hd(response["result"]["content"])["text"] =~ "tool_not_found"
    after
      :socket.close(socket)
      McpServer.stop_session(session, server: context.server)
    end
  end

  test "a session of a ticket with no Linear lists no tool that calls Linear's API, and a call to one is not a tool of the run", context do
    forwarding = start_client(context, tool_result("ok"))
    start_supervised!({McpServer, name: context.server})

    options = Mcp.session_options(Map.put(@spec_map, "linear", false), "code", run_api: forwarding.run_api, report_buffer: forwarding.report_buffer)
    {:ok, session} = ToolSession.start(context.workspace, nil, options ++ [mcp_server: context.server, mcp_shim_path: "/tmp/shim"])
    socket = connect!(session)

    try do
      names = socket |> request!(1, "tools/list") |> get_in(["result", "tools"]) |> Enum.map(& &1["name"])

      assert names |> Enum.filter(&String.starts_with?(&1, "linear_")) |> Enum.sort() ==
               ~w(linear_record_walkthrough_proofs linear_request_human_action linear_withdraw_human_action)

      assert "ticket_record" in names

      response = request!(socket, 2, "tools/call", %{"name" => "linear_update_issue_summary", "arguments" => %{}})
      assert response["result"]["isError"] == true
      assert hd(response["result"]["content"])["text"] =~ "tool_not_found"
      refute_received {:request, "POST", _path, _body}
    after
      :socket.close(socket)
      McpServer.stop_session(session, server: context.server)
    end
  end

  test "a QA run's session also lists the runner's ui_* tools and answers them in the runner", context do
    forwarding = start_client(context, tool_result("ok"))
    start_supervised!({McpServer, name: context.server})
    test = self()

    # A pass that answers its tools and one call.
    ui_sessions =
      spawn_link(fn ->
        receive do
          {:"$gen_call", from, :tools} -> GenServer.reply(from, UiTools.tools("/evidence"))
        end

        receive do
          {:"$gen_call", from, {:call_tool, name, arguments}} ->
            send(test, {:ui_tool, name, arguments})
            GenServer.reply(from, %{"output" => ~s({"elements":[]}), "success" => true})
        end
      end)

    options = Mcp.session_options(@spec_map, "code", Map.to_list(Map.take(forwarding, [:run_api, :report_buffer])) ++ [ui_sessions: ui_sessions])
    assert Enum.map(options[:runner_tools].specs, & &1["name"]) == ["runtime_add" | UiTools.tool_names()]
    {:ok, session} = ToolSession.start(context.workspace, nil, options ++ [mcp_server: context.server, mcp_shim_path: "/tmp/shim"])
    socket = connect!(session)

    try do
      names = socket |> request!(1, "tools/list") |> get_in(["result", "tools"]) |> Enum.map(& &1["name"])
      assert "ui_look" in names and "run_checks" in names and "ticket_record" in names

      response = request!(socket, 2, "tools/call", %{"name" => "ui_find", "arguments" => %{"test_id" => "save"}})
      assert_receive {:ui_tool, "ui_find", %{"test_id" => "save"}}
      assert response["result"]["isError"] == false

      response = request!(socket, 3, "tools/call", %{"name" => "linear_add_comment", "arguments" => %{"body" => "hi"}})
      assert_receive {:request, "POST", "/api/v1/runs/run-1/tools/linear_add_comment", %{"body" => "hi"}}
      assert response["result"]["isError"] == false
    after
      :socket.close(socket)
      McpServer.stop_session(session, server: context.server)
    end

    assert Enum.map(Mcp.session_options(@spec_map, "code")[:runner_tools].specs, & &1["name"]) == ["runtime_add"]
  end

  test "the runner answers runtime_add itself, asking the host agent its sandbox has" do
    %{call: call} = Mcp.session_options(@spec_map, "code")[:runner_tools]

    answer = call.("runtime_add", %{"tool" => "node", "version" => "24"})

    assert answer["success"] == false
    assert answer["output"] =~ "runtime_not_installed"
  end

  test "session options name the manifest the workspace tools read, the host's sandbox and the run" do
    document = %{"version" => 5, "status" => "mapped", "facts_hash" => "0000000000000000", "products" => [], "toolchain" => %{"host" => "linux"}}

    assert %RepoManifest{toolchains: [_toolchain]} = Mcp.session_options(%{@spec_map | "manifest" => document}, "code")[:manifest]
    assert Mcp.session_options(Map.delete(@spec_map, "manifest"), "code")[:manifest] == nil

    options = Mcp.session_options(@spec_map, "code")
    assert options[:manifest] == nil
    assert options[:sandbox] == :host_provided
    assert options[:run_id] == "run-1"
    assert options[:issue_id] == "issue-1"
    assert is_function(options[:forward_tool], 2)
  end

  test "session options carry what the workspace tools read in the runner: the ticket's repository, the base branch, the buffer and the secrets" do
    spec = Map.merge(@spec_map, %{"kind" => "rework", "ticket" => %{"issue_id" => "issue-1", "repo_key" => "symphony"}, "repo" => %{"base_branch" => "dev"}})
    options = Mcp.session_options(spec, "code", report_buffer: :a_buffer)

    assert options[:run_kind] == "rework"
    assert options[:repo_key] == "symphony"
    assert options[:base_branch] == "dev"
    assert options[:report_buffer] == :a_buffer
    assert is_function(options[:secrets], 1)
    assert Mcp.session_options(@spec_map, "code")[:base_branch] == "main"
  end

  test "session options start the agent with the model and effort the spec names, and with neither when it names none" do
    agent = %{"harness" => "claude", "model" => "claude-test-model", "effort" => "high"}

    assert Mcp.session_options(Map.put(@spec_map, "agent", agent), "code")[:run_profile] == %{model: "claude-test-model", effort: "high"}
    assert Mcp.session_options(Map.put(@spec_map, "agent", %{agent | "effort" => nil}), "code")[:run_profile] == %{model: "claude-test-model"}
    assert Mcp.session_options(@spec_map, "code")[:run_profile] == %{}
  end

  test "only a secret the manifest names is read from the runner's environment, never the run token or a credential the spec names" do
    unique = System.unique_integer([:positive])
    repository_secret = "RUNNER_MCP_SECRET_#{unique}"
    check_secret = "RUNNER_MCP_CHECK_SECRET_#{unique}"
    unlisted = "RUNNER_MCP_UNLISTED_#{unique}"
    credential = "RUNNER_MCP_CREDENTIAL_#{unique}"
    unset = "RUNNER_MCP_UNSET_#{unique}"
    for name <- [repository_secret, check_secret, unlisted, credential], do: System.put_env(name, "value-of-#{name}")
    on_exit(fn -> for name <- [repository_secret, check_secret, unlisted, credential], do: System.delete_env(name) end)

    toolchain = %{"secrets" => [repository_secret, credential, "SYMPHONY_RUN_TOKEN", unset], "tests" => [%{"run" => "x", "secrets" => [check_secret]}]}
    spec = %{@spec_map | "manifest" => %{"version" => 5, "toolchain" => toolchain}} |> Map.put("credentials", [credential])
    read = Mcp.secret_reader(spec)

    assert read.(repository_secret) == "value-of-#{repository_secret}"
    assert read.(check_secret) == "value-of-#{check_secret}"
    assert read.(unlisted) == nil
    assert read.(credential) == nil
    assert read.("SYMPHONY_RUN_TOKEN") == nil
    assert read.(unset) == nil
    assert Mcp.secret_reader(@spec_map).("PATH") == nil
  end

  test "a forwarded tool's MCP result comes back as the tool's output", context do
    forwarding = start_client(context, tool_result("done"))

    assert Mcp.forward_tool("linear_add_comment", %{"body" => "hi"}, forwarding) == %{"output" => "done", "success" => true}
    assert ReportBuffer.remembered(context.buffer) == []
  end

  test "an event the ledger tool recorded is remembered in the report buffer", context do
    event = %{"id" => "event-1", "type" => "step.completed", "payload" => %{"step_id" => "code", "outcome" => "passed"}}
    output = Jason.encode!(%{"event" => event})
    forwarding = start_client(context, tool_result(output))

    assert %{"success" => true} = Mcp.forward_tool("ticket_record", %{"type" => "step.completed"}, forwarding)
    assert [remembered] = ReportBuffer.remembered(context.buffer)
    assert Map.delete(remembered, "received_at") == event
  end

  test "a ledger tool that refused or answered no event remembers nothing", context do
    forwarding = start_client(context, tool_result("not json"))
    assert %{"success" => true} = Mcp.forward_tool("ticket_record", %{}, forwarding)

    refused = start_client(%{context | client: :"#{context.client}_refused"}, tool_result(~s({"event":{}}), true))
    assert %{"success" => false} = Mcp.forward_tool("ticket_record", %{}, refused)
    assert ReportBuffer.remembered(context.buffer) == []
  end

  test "the question tool is asked as the run's question at the agent's step, and answers its id", context do
    forwarding = start_client(context, fn "POST", "/api/v1/runs/run-1/questions", _body -> {200, %{"question_id" => "q-1", "answer" => nil}} end)

    arguments = %{
      "title" => "Pick a name",
      "why" => "Two fit",
      "if_unanswered" => "Waits",
      "unblocks" => "the code step",
      "decision" => %{
        "question" => "Which name?",
        "recommendation_reason" => "Shorter",
        "options" => [
          %{"label" => "A", "effect" => "Uses A", "recommended" => true, "unlocks" => ["WORKFLOW.md"]},
          %{"label" => "B", "effect" => "Uses B"}
        ]
      }
    }

    assert %{"success" => true, "output" => output} = Mcp.forward_tool("linear_request_human_action", arguments, forwarding)
    assert Jason.decode!(output) == %{"requested" => true, "question_id" => "q-1", "answer" => nil}

    assert_receive {:request, "POST", _path, body}

    assert body == %{
             "step_id" => "code",
             "title" => "Pick a name",
             "why" => "Two fit",
             "question" => "Which name?",
             "if_unanswered" => "Waits",
             "recommendation_reason" => "Shorter",
             "options" => [%{"label" => "A", "effect" => "Uses A", "recommended" => true}, %{"label" => "B", "effect" => "Uses B"}]
           }
  end

  test "a refusal or an unreachable Run API is the tool's failure", context do
    refusing = start_client(context, fn _m, _p, _b -> {422, %{"error" => %{"code" => "invalid", "message" => "no"}}} end)
    assert %{"success" => false, "output" => output} = Mcp.forward_tool("linear_request_human_action", %{}, refusing)
    assert Jason.decode!(output) == %{"error" => %{"code" => "invalid", "message" => "no"}}

    odd = start_client(%{context | client: :"#{context.client}_odd"}, fn _m, _p, _b -> {500, "boom"} end)
    assert %{"success" => false, "output" => output} = Mcp.forward_tool("linear_add_comment", %{}, odd)
    assert Jason.decode!(output)["error"]["code"] == "run_api_unreachable"
  end

  defp connect!(%{transport: :unix, socket_path: path, token: token}) do
    {:ok, socket} = :socket.open(:local, :stream)
    :ok = :socket.connect(socket, %{family: :local, path: path})
    handshake!(socket, token)
  end

  defp connect!(%{transport: :tcp, tcp_port: port, token: token}) do
    {:ok, socket} = :socket.open(:inet, :stream)
    :ok = :socket.connect(socket, %{family: :inet, addr: {127, 0, 0, 1}, port: port})
    handshake!(socket, token)
  end

  defp handshake!(socket, token) do
    :ok = :socket.send(socket, "symphony-session-token: #{token}\r\n\r\n")
    socket
  end

  defp request!(socket, id, method, params \\ %{}) do
    :ok = :socket.send(socket, Jason.encode!(%{"jsonrpc" => "2.0", "id" => id, "method" => method, "params" => params}) <> "\n")
    read_response!(socket, "")
  end

  defp read_response!(socket, buffer) do
    case String.split(buffer, "\n", parts: 2) do
      [line, _rest] when line != "" ->
        Jason.decode!(line)

      _more ->
        {:ok, data} = :socket.recv(socket)
        read_response!(socket, String.trim_leading(buffer) <> data)
    end
  end
end
