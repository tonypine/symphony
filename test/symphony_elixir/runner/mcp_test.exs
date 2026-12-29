defmodule SymphonyElixir.Runner.McpTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.Codex.DynamicTool
  alias SymphonyElixir.Config.Schema.Execution
  alias SymphonyElixir.Harnesses.ToolSession
  alias SymphonyElixir.{MachinePlatform, McpServer, RepoManifest}
  alias SymphonyElixir.RepoManifest.Product
  alias SymphonyElixir.RepoManifest.Product.Ui
  alias SymphonyElixir.Runner.{Mcp, ReportBuffer, RunApiClient, UiSessions, UiTools}
  alias SymphonyElixir.UiDriver.FakeAdapter
  alias SymphonyElixir.UiDriver.FakeAdapter.FixtureApp
  alias SymphonyElixir.UiDriver.Session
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
       name: context.client, buffer: context.buffer, api_url: "https://symphony.test/run-api/run-1", run_token: fn -> "token" end, on_stop: fn _reason -> :ok end, req_options: [plug: plug]},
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
    {:ok, session} = ToolSession.start(context.workspace, nil, "claude", options ++ [mcp_server: context.server, mcp_shim_path: "/tmp/shim"])
    socket = connect!(session)

    try do
      names = socket |> request!(1, "tools/list") |> get_in(["result", "tools"]) |> Enum.map(& &1["name"]) |> Enum.sort()
      expected = McpServer.tool_specs() |> Enum.map(& &1["name"]) |> Enum.filter(&(&1 in (McpServer.local_tool_names() ++ McpServer.forwarded_tool_names())))
      expected = Enum.sort(["runtime_add", "services", "start_service"] ++ expected)

      assert names == expected
      assert "run_checks" in names
      assert "ticket_record" in names
      refute "github_push_branch" in names

      response = request!(socket, 2, "tools/call", %{"name" => "linear_add_comment", "arguments" => %{"body" => "hi"}})
      assert_receive {:request, "POST", "/run-api/run-1/tools/linear_add_comment", %{"body" => "hi"}}
      assert response["result"]["isError"] == false

      response = request!(socket, 3, "tools/call", %{"name" => "github_push_branch", "arguments" => %{}})
      assert response["result"]["isError"] == true
      assert hd(response["result"]["content"])["text"] =~ "tool_not_found"
    after
      :socket.close(socket)
      McpServer.stop_session(session, server: context.server)
    end
  end

  test "a QA run's session lists and takes only the tools a QA pass has on the Mac", context do
    forwarding = start_client(context, tool_result("ok"))
    start_supervised!({McpServer, name: context.server})
    spec = Map.put(@spec_map, "kind", "qa")

    options = Mcp.session_options(spec, "qa", run_api: forwarding.run_api, report_buffer: forwarding.report_buffer)
    assert options[:tool_scope] == :qa
    assert Mcp.session_options(@spec_map, "code")[:tool_scope] == nil
    {:ok, session} = ToolSession.start(context.workspace, nil, "claude", options ++ [mcp_server: context.server, mcp_shim_path: "/tmp/shim"])
    socket = connect!(session)

    try do
      names = socket |> request!(1, "tools/list") |> get_in(["result", "tools"]) |> Enum.map(& &1["name"])
      remote = McpServer.local_tool_names() ++ McpServer.forwarded_tool_names()
      qa = :qa |> DynamicTool.tool_specs() |> Enum.map(& &1["name"]) |> Enum.filter(&(&1 in remote))

      assert Enum.sort(names) == Enum.sort(["runtime_add", "services", "start_service"] ++ qa)
      assert "github_get_pull_request" in names and "ticket_record" in names
      refute Enum.any?(~w(run_checks run_tests github_merge_pull_request github_create_pull_request linear_add_comment linear_update_state), &(&1 in names))

      response = request!(socket, 2, "tools/call", %{"name" => "github_merge_pull_request", "arguments" => %{}})
      assert hd(response["result"]["content"])["text"] =~ "tool_not_found"
      refute_received {:request, "POST", "/run-api/run-1/tools/github_merge_pull_request", _body}

      response = request!(socket, 3, "tools/call", %{"name" => "github_get_pull_request", "arguments" => %{}})
      assert_receive {:request, "POST", "/run-api/run-1/tools/github_get_pull_request", _body}
      assert response["result"]["isError"] == false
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
    assert Enum.map(options[:runner_tools].specs, & &1["name"]) == ["runtime_add", "services", "start_service"] ++ UiTools.tool_names()
    {:ok, session} = ToolSession.start(context.workspace, nil, "claude", options ++ [mcp_server: context.server, mcp_shim_path: "/tmp/shim"])
    socket = connect!(session)

    try do
      names = socket |> request!(1, "tools/list") |> get_in(["result", "tools"]) |> Enum.map(& &1["name"])
      assert "ui_look" in names and "run_checks" in names and "ticket_record" in names

      response = request!(socket, 2, "tools/call", %{"name" => "ui_find", "arguments" => %{"test_id" => "save"}})
      assert_receive {:ui_tool, "ui_find", %{"test_id" => "save"}}
      assert response["result"]["isError"] == false

      response = request!(socket, 3, "tools/call", %{"name" => "linear_add_comment", "arguments" => %{"body" => "hi"}})
      assert_receive {:request, "POST", "/run-api/run-1/tools/linear_add_comment", %{"body" => "hi"}}
      assert response["result"]["isError"] == false
    after
      :socket.close(socket)
      McpServer.stop_session(session, server: context.server)
    end

    assert Enum.map(Mcp.session_options(@spec_map, "code")[:runner_tools].specs, & &1["name"]) == ["runtime_add", "services", "start_service"]
  end

  test "a coding run's session with its web app's sessions lists the ui_* tools and every coding tool, never qa_verdict, and refuses it", context do
    forwarding = start_client(context, tool_result("ok"))
    start_supervised!({McpServer, name: context.server})
    web = %Product{name: "Web", kind: :frontend, platform: :web, ui: %Ui{target: %{base_url: "http://fixture.test"}}}
    folders = [workspace: context.workspace, evidence_directory: Path.join(context.workspace, "coding-evidence")]
    open_session = fn _product -> {:error, {"adapter_fault", "not opened"}} end
    manifest = %RepoManifest{version: 6, products: [web]}
    {:ok, pass} = UiSessions.start_link([manifest: manifest, open_session: open_session, verdict: false] ++ folders)

    spec = Map.put(@spec_map, "kind", "implementation")
    options = Mcp.session_options(spec, "code", Map.to_list(Map.take(forwarding, [:run_api, :report_buffer])) ++ [ui_sessions: pass])
    assert options[:tool_scope] == nil
    {:ok, session} = ToolSession.start(context.workspace, nil, "claude", options ++ [mcp_server: context.server, mcp_shim_path: "/tmp/shim"])
    socket = connect!(session)

    try do
      names = socket |> request!(1, "tools/list") |> get_in(["result", "tools"]) |> Enum.map(& &1["name"])
      assert "ui_start_app" in names and "ui_look" in names and "run_tests" in names and "ticket_record" in names
      refute "qa_verdict" in names

      response = request!(socket, 2, "tools/call", %{"name" => "qa_verdict", "arguments" => %{"verdict" => "pass"}})
      assert response["result"]["isError"] == true
      refute_received {:request, "POST", "/run-api/run-1/tools/qa_verdict", _body}
    after
      :socket.close(socket)
      McpServer.stop_session(session, server: context.server)
    end
  end

  test "a picture asked for with no target, and a wait for nothing, reach the agent as a readable message; a look brings its picture", context do
    forwarding = start_client(context, tool_result("ok"))
    start_supervised!({McpServer, name: context.server})
    evidence = Path.join(context.workspace, "evidence")

    # A look at the window has a smaller picture beside its own, as a dense screen's has.
    fake =
      FakeAdapter.start(
        fn method, params, state ->
          case {method, params, FixtureApp.handle(method, params, state)} do
            {"look", %{"target" => "window", "preview" => true}, {{:result, look}, state}} ->
              File.write!(Path.join(evidence, "preview.png"), "the smaller picture")
              {{:result, Map.put(look, "preview", "preview.png")}, state}

            {_method, _params, answered} ->
              answered
          end
        end,
        FixtureApp.initial_state(evidence_directory: evidence)
      )

    open_session = fn _product ->
      {:ok, session} = Session.open(fake.connect)
      {:ok, %{session: session, adapter: "web-fake", capabilities: Session.hello(session).capabilities}}
    end

    web = %Product{name: "Web", kind: :frontend, platform: :web, ui: %Ui{target: %{base_url: "http://fixture.test"}}}
    manifest = %RepoManifest{version: 6, products: [web]}
    folders = [workspace: context.workspace, evidence_directory: evidence]
    {:ok, pass} = UiSessions.start_link([manifest: manifest, open_session: open_session] ++ folders)

    options = Mcp.session_options(@spec_map, "qa", Map.to_list(Map.take(forwarding, [:run_api, :report_buffer])) ++ [ui_sessions: pass])
    {:ok, session} = ToolSession.start(context.workspace, nil, "claude", options ++ [mcp_server: context.server, mcp_shim_path: "/tmp/shim"])
    socket = connect!(session)

    answer = fn id, tool, arguments ->
      %{"content" => [%{"text" => text}], "isError" => error?} = request!(socket, id, "tools/call", %{"name" => tool, "arguments" => arguments})["result"]
      {error?, text}
    end

    try do
      assert {false, _started} = answer.(1, "ui_start_app", %{"window" => %{"width" => 1280, "height" => 800}})
      assert {true, text} = answer.(2, "ui_look", %{})
      assert Jason.decode!(text)["error"]["detail"] =~ "`target` is missing: every picture says what it shows."
      assert {true, text} = answer.(3, "ui_click", %{"target" => %{"test_id" => "save"}, "look" => true})
      assert Jason.decode!(text)["error"]["detail"] =~ "`look` is true, which is not what a picture can show."
      assert {true, text} = answer.(4, "ui_wait_for", %{"seconds" => "10", "page" => "overview"})
      assert Jason.decode!(text)["error"]["detail"] =~ "mcp__symphony__ui_wait_for takes no `page`, `seconds`. mcp__symphony__ui_wait_for takes at least one of"

      look = fn id, arguments ->
        answered = request!(socket, id, "tools/call", %{"name" => "ui_look", "arguments" => arguments})["result"]
        assert %{"content" => [%{"type" => "text", "text" => text}, image], "isError" => false} = answered
        assert %{"type" => "image", "mimeType" => "image/png", "data" => data} = image
        {Jason.decode!(text), Base.decode64!(data)}
      end

      assert {%{"picture" => _picture, "frame" => %{"width" => 1280}}, "the smaller picture"} = look.(5, %{"target" => "window"})
      assert {%{"picture" => picture}, bytes} = look.(6, %{"target" => "crop", "crop" => %{"x" => 0, "y" => 0, "width" => 50, "height" => 40}})
      assert bytes == File.read!(Path.join(evidence, picture))
    after
      :socket.close(socket)
      McpServer.stop_session(session, server: context.server)
      GenServer.stop(pass)
    end
  end

  test "a QA run's verdict waits on its items, read from Symphony's record at the call, as on the Mac", context do
    test = self()
    open = :counters.new(1, [])
    :counters.put(open, 1, 1)

    # Symphony's record: one item open, then none once the agent answered it.
    forwarding =
      start_client(context, fn _method, "/run-api/run-1/tools/ticket_items", _body ->
        ids = if :counters.get(open, 1) == 1, do: ["i2"], else: []
        {200, %{"content" => [%{"type" => "text", "text" => Jason.encode!(%{"items" => [], "open" => ids})}], "isError" => false}}
      end)

    ui_sessions =
      spawn_link(fn ->
        receive do
          {:"$gen_call", from, :tools} -> GenServer.reply(from, UiTools.tools("/evidence"))
        end

        receive do
          {:"$gen_call", from, {:call_tool, "qa_verdict", arguments}} ->
            send(test, {:verdict_kept, arguments})
            GenServer.reply(from, %{"output" => ~s({"recorded":true}), "success" => true})
        end
      end)

    %{call: call} = Mcp.session_options(@spec_map, "qa", Map.to_list(Map.take(forwarding, [:run_api, :report_buffer])) ++ [ui_sessions: ui_sessions])[:runner_tools]
    verdict = %{"verdict" => "pass", "summary" => "It works."}

    assert %{"success" => false, "output" => output} = call.("qa_verdict", verdict)
    assert %{"error" => %{"code" => "invalid_verdict", "detail" => detail}} = Jason.decode!(output)
    assert detail =~ "items i2 are still open"
    refute_received {:verdict_kept, _arguments}

    :counters.put(open, 1, 0)
    assert %{"success" => true} = call.("qa_verdict", verdict)
    assert_received {:verdict_kept, ^verdict}
  end

  test "a QA run's verdict is held while Symphony cannot say whether its items are answered", context do
    ui_sessions = fn ->
      spawn_link(fn ->
        receive do
          {:"$gen_call", from, :tools} -> GenServer.reply(from, UiTools.tools("/evidence"))
        end

        receive do
          :done -> :ok
        end
      end)
    end

    forwarding = start_client(context, tool_result("the Run API is down", true))
    %{call: call} = Mcp.session_options(@spec_map, "qa", Map.to_list(Map.take(forwarding, [:run_api, :report_buffer])) ++ [ui_sessions: ui_sessions.()])[:runner_tools]

    assert %{"success" => false, "output" => output} = call.("qa_verdict", %{"verdict" => "pass"})
    assert Jason.decode!(output)["error"]["detail"] =~ "could not say whether this run's items are answered (the Run API is down)"

    forwarding = start_client(%{context | client: :"#{context.client}_2"}, tool_result("not json"))
    %{call: call} = Mcp.session_options(@spec_map, "qa", Map.to_list(Map.take(forwarding, [:run_api, :report_buffer])) ++ [ui_sessions: ui_sessions.()])[:runner_tools]
    assert %{"success" => false, "output" => output} = call.("qa_verdict", %{"verdict" => "pass"})
    assert Jason.decode!(output)["error"]["detail"] =~ "could not say whether this run's items are answered. Call {{tool:qa_verdict}} again."
  end

  test "run_tests and run_checks run their commands with the manifest's runtimes and the agent's environment, as the machine steps do", context do
    start_supervised!({McpServer, name: context.server})
    test = self()
    File.mkdir_p!(Path.join(context.workspace, "test"))
    File.write!(Path.join(context.workspace, "test/a_test.exs"), "")

    run_command = fn command, directory, worker_host, env, _timeout_ms ->
      send(test, {:ran, command, directory, worker_host, env})
      {:ok, {"1 test, 0 failures\n", 0}}
    end

    tests = [%{"name" => "exunit", "tool" => "exunit", "test_files" => ["test/**/*_test.exs"], "run" => "mix test {files}", "source" => "test"}]

    document = %{
      "version" => 6,
      "status" => "mapped",
      "facts_hash" => "0000000000000000",
      "products" => [],
      "toolchain" => %{"host" => "linux", "runtimes" => %{"elixir" => "1.19.5-otp-28", "erlang" => "28"}, "tests" => tests}
    }

    spec = %{@spec_map | "manifest" => document} |> put_in(["ticket", "repo_key"], "symphony")
    # The host's own added runtimes (an agent run's go or python) are not this test's.
    options = Mcp.session_options(spec, "code", report_buffer: context.buffer, workspace: context.workspace, run_command: run_command, added_runtimes: fn -> %{} end)

    assert options[:test_command_runner] == options[:checks_command_runner]
    {:ok, session} = ToolSession.start(context.workspace, nil, "claude", options ++ [mcp_server: context.server, mcp_shim_path: "/tmp/shim"])
    socket = connect!(session)

    try do
      response = request!(socket, 1, "tools/call", %{"name" => "run_tests", "arguments" => %{"files" => ["test/a_test.exs"]}})
      assert response["result"]["isError"] == false, inspect(response)

      assert_receive {:ran, "mise exec elixir@1.19.5-otp-28 erlang@28 -- sh -c 'mix test test/a_test.exs" <> _rest, directory, nil, %{}}
      assert directory == context.workspace
    after
      :socket.close(socket)
      McpServer.stop_session(session, server: context.server)
    end
  end

  test "a test command whose program the run lacks gets its runtime first, and the answer asks to declare it in the manifest", context do
    start_supervised!({McpServer, name: context.server})
    test = self()
    File.mkdir_p!(Path.join(context.workspace, "test/support/tests"))
    File.write!(Path.join(context.workspace, "test/support/tests/test_stub.py"), "")
    {:ok, added} = Agent.start_link(fn -> %{} end)

    # python3 is found only once python is among the command's runtimes.
    run_command = fn command, _directory, _host, _env, _timeout_ms ->
      send(test, {:ran, command})

      cond do
        command =~ "command -v python3" -> if command =~ "python@3.12", do: {:ok, {"/x/python3", 0}}, else: {:ok, {"", 1}}
        command =~ "python@3.12" -> {:ok, {"Ran 1 test in 0.001s\n\nOK\n", 0}}
        true -> {:ok, {"sh: 1: python3: not found\n", 127}}
      end
    end

    install = fn {tool, version}, _timeout_ms ->
      send(test, {:installed, tool, version})
      Agent.update(added, &Map.put(&1, tool, version))
    end

    tests = [
      %{"name" => "shared test helpers", "tool" => "unittest", "test_files" => ["test/support/tests/test*.py"], "run" => "python3 -m unittest discover -s test/support/tests", "source" => "test"}
    ]

    document = %{
      "version" => 6,
      "status" => "mapped",
      "facts_hash" => "0000000000000000",
      "products" => [],
      "toolchain" => %{"host" => "linux", "runtimes" => %{"erlang" => "28"}, "tests" => tests}
    }

    File.write!(Path.join(context.workspace, ".python-version"), "3.12\n")

    spec = %{@spec_map | "manifest" => document} |> put_in(["ticket", "repo_key"], "symphony")

    options =
      Mcp.session_options(spec, "code",
        report_buffer: context.buffer,
        workspace: context.workspace,
        run_command: run_command,
        added_runtimes: fn -> Agent.get(added, & &1) end,
        install_runtime: install
      )

    {:ok, session} = ToolSession.start(context.workspace, nil, "claude", options ++ [mcp_server: context.server, mcp_shim_path: "/tmp/shim"])
    socket = connect!(session)

    try do
      response = request!(socket, 1, "tools/call", %{"name" => "run_tests", "arguments" => %{"files" => ["test/support/tests/test_stub.py"]}})
      assert response["result"]["isError"] == false, inspect(response)
      answer = response["result"]["content"] |> hd() |> Map.fetch!("text") |> Jason.decode!()

      assert_received {:installed, "python", "3.12"}
      assert_received {:ran, "mise exec erlang@28 python@3.12 -- sh -c 'python3 -m unittest discover -s test/support/tests" <> _rest}
      assert %{"ran" => ["test/support/tests/test_stub.py"], "passed" => 1, "undeclared_runtimes" => ["python 3.12"], "undeclared_runtimes_message" => message} = answer
      assert message =~ "Declare it under toolchain.runtimes in .symphony/manifest.yml in this change"
    after
      :socket.close(socket)
      McpServer.stop_session(session, server: context.server)
    end
  end

  # The manifest's `toolchain.host` says where its runs go when nothing else does; a run is where it is.
  describe "run_tests and run_checks in a host run's session take the entries of the host the run is on" do
    @swift_file "macos/Tests/AppTests.swift"

    defp run_both_tools(context, toolchain_host, entry_hosts, session_options) do
      start_supervised!({McpServer, name: context.server})
      test = self()
      File.mkdir_p!(Path.join(context.workspace, Path.dirname(@swift_file)))
      File.write!(Path.join(context.workspace, @swift_file), "func testA() {}\n")

      run_command = fn command, _directory, _worker_host, _env, _timeout_ms ->
        cond do
          command =~ "merge-base" ->
            {:ok, {"A\t#{@swift_file}\n", 0}}

          command =~ "git status" ->
            {:ok, {"", 0}}

          true ->
            send(test, {:ran, command})
            {:ok, {"", 0}}
        end
      end

      entry = %{"hosts" => entry_hosts, "source" => "test"}
      tests = [Map.merge(entry, %{"name" => "swift tests", "tool" => "other", "test_files" => ["macos/Tests/**/*.swift"], "run" => "swift test"})]
      lint = [Map.merge(entry, %{"name" => "swift-format", "tool" => "other", "check" => "swift format lint", "files" => ["macos/**/*.swift"], "cost" => "fast"})]

      document = %{
        "version" => 6,
        "status" => "mapped",
        "facts_hash" => "0000000000000000",
        "products" => [],
        "toolchain" => %{"host" => toolchain_host, "tests" => tests, "lint" => lint}
      }

      spec = %{@spec_map | "manifest" => document} |> put_in(["ticket", "repo_key"], "symphony")
      # No runtime added during a run: the machine's own record (a sandbox's home) is not this test's.
      options = [report_buffer: context.buffer, workspace: context.workspace, run_command: run_command, added_runtimes: fn -> %{} end] ++ session_options
      options = Mcp.session_options(spec, "code", options) ++ [mcp_server: context.server, mcp_shim_path: "/tmp/shim"]
      {:ok, session} = ToolSession.start(context.workspace, nil, "claude", options)
      socket = connect!(session)

      try do
        for {name, arguments} <- [{"run_tests", %{"files" => [@swift_file]}}, {"run_checks", %{}}] do
          response = request!(socket, 1, "tools/call", %{"name" => name, "arguments" => arguments})
          response["result"]["content"] |> hd() |> Map.fetch!("text") |> Jason.decode!()
        end
      after
        :socket.close(socket)
        McpServer.stop_session(session, server: context.server)
      end
    end

    test "on a macOS host, a Swift test and its lint run, whatever host the manifest's toolchain names", context do
      assert [%{"recorded" => _event}, %{"checks" => checks}] = run_both_tools(context, "linux", ["macos"], host: :macos)
      assert_received {:ran, "swift test" <> _rest}
      assert_received {:ran, "swift format lint" <> _rest}
      assert %{"ran" => ["swift-format"]} = Enum.find(checks, &(&1["box"] == "lint"))
    end

    test "on a Linux host neither runs, and the refusal names the host the run is on", context do
      assert [%{"error" => %{"reason" => "no_test_runner", "message" => message}}, %{"checks" => [], "message" => nothing}] =
               run_both_tools(context, "macos", ["macos"], host: :linux)

      assert message =~ "runs on a linux host (`hosts`)"
      assert nothing =~ "nothing ran"
      refute_received {:ran, _command}
    end

    test "which is the machine's own when nothing says otherwise", context do
      here = MachinePlatform.current()
      elsewhere = if here == :macos, do: "linux", else: "macos"
      run_both_tools(context, elsewhere, [Atom.to_string(here)], [])
      assert_received {:ran, "swift test" <> _rest}
      assert_received {:ran, "swift format lint" <> _rest}
    end
  end

  test "the runner answers runtime_add itself, asking the host agent its sandbox has, and reports a runtime it could not add", context do
    %{call: call} = Mcp.session_options(@spec_map, "code", report_buffer: context.buffer)[:runner_tools]

    answer = call.("runtime_add", %{"tool" => "node", "version" => "24"})

    assert answer["success"] == false
    assert answer["output"] =~ "runtime_not_installed"
    assert [%{"type" => "runtime.not_added", "payload" => %{"runtime" => "node@24"}}] = ReportBuffer.journal(context.buffer)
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
    # `run_e2e_tests` runs its tests with the host's desktop jobs the walk has, and refuses without.
    assert options[:desktop_jobs] == nil
    jobs = fn _context, _products, _deadline -> {:ok, [], ""} end
    assert Mcp.session_options(@spec_map, "code", desktop_jobs: jobs)[:desktop_jobs] == jobs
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

  test "the run's agent is on the harness the spec names, else on Claude Code, the one the runner starts" do
    assert Mcp.agent_harness(@spec_map) == "claude"
    assert Mcp.agent_harness(Map.put(@spec_map, "agent", %{"harness" => "codex"})) == "codex"
    assert Mcp.agent_harness(Map.put(@spec_map, "agent", %{"model" => "big"})) == "claude"
  end

  test "the harness settings carry the endpoint the spec's agent names as Anthropic's" do
    agent = %{"harness" => "claude", "base_url" => "http://127.0.0.1:8099"}
    settings = Mcp.session_options(Map.put(@spec_map, "agent", agent), "code")[:settings]

    assert Execution.base_url(settings.execution, "anthropic") == "http://127.0.0.1:8099"
    assert Execution.base_url(Mcp.harness_settings(@spec_map).execution, "anthropic") == nil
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
    assert "value-of-#{repository_secret}" in Mcp.secret_values(spec)
  end

  test "a service the change declares in its workspace's manifest is one the run's services tool reads as declared", context do
    document = %{"version" => 7, "status" => "empty"}
    file = Path.join(context.workspace, ".symphony/manifest.yml")
    File.mkdir_p!(Path.dirname(file))
    File.write!(file, "version: 7\nstatus: empty\nservices:\n  - {name: nats, version: \"2.10\", required_by: [{stage: tests}], source: compose.yml}\n")
    options = [report_buffer: context.buffer, workspace: context.workspace, run_services: [home: Path.join(context.workspace, "home")]]
    %{call: call} = Mcp.session_options(Map.put(@spec_map, "manifest", document), "code", options)[:runner_tools]
    assert %{"success" => true, "output" => output} = call.("services", %{})
    assert %{"services" => [%{"service" => "nats", "image" => "nats:2.10", "declared" => true}]} = Jason.decode!(output)
  end

  test "a forwarded tool's MCP result comes back as the tool's output", context do
    forwarding = start_client(context, tool_result("done"))

    assert Mcp.forward_tool("linear_add_comment", %{"body" => "hi"}, forwarding) == %{"output" => "done", "success" => true}
    assert ReportBuffer.remembered(context.buffer) == []
  end

  test "a record is sent with the head of the run's workspace, and without one from a folder that has none", context do
    forwarding = start_client(context, tool_result(~s({"event":{"id":"event-1"}})))
    workspace = Path.join(context.workspace, "clone")
    File.mkdir_p!(workspace)
    note = %{"type" => "note", "payload" => %{"text" => "x"}}

    assert %{"success" => true} = Mcp.forward_tool("ticket_record", note, Map.put(forwarding, :workspace, workspace))
    assert_received {:request, "POST", "/run-api/run-1/tools/ticket_record", sent}
    refute Map.has_key?(sent, "workspace_head")

    git = fn args -> System.cmd("git", ["-C", workspace, "-c", "user.name=t", "-c", "user.email=t@example.com" | args], stderr_to_stdout: true) end
    git.(["init", "-q"])
    git.(["commit", "-q", "--allow-empty", "-m", "start"])
    {head, 0} = git.(["rev-parse", "HEAD"])

    assert %{"success" => true} = Mcp.forward_tool("ticket_record", note, Map.put(forwarding, :workspace, workspace))
    assert_received {:request, "POST", "/run-api/run-1/tools/ticket_record", %{"workspace_head" => sent_head}}
    assert sent_head == String.trim(head)
  end

  # MA-39 (2026-12-25): Symphony holds no checkout of a run on a host, so its
  # proofs were first looked for 19 minutes later.
  test "a proof by a test the run's workspace does not hold is refused before it is sent; one it holds goes to Symphony", context do
    forwarding = context |> start_client(tool_result(~s({"event":{"id":"event-1"}}))) |> Map.put(:workspace, context.workspace)
    {_out, 0} = System.cmd("git", ["init", "-q"], cd: context.workspace)
    File.write!(Path.join(context.workspace, "a.test.ts"), ~s|it("keeps `a`", () => {})\n|)
    here = %{"tests" => [%{"file" => "a.test.ts", "name" => "keeps `a`"}]}
    gone = %{"tests" => [%{"file" => "a.test.ts", "name" => "keeps `a`"}, %{"file" => "b.test.ts"}]}
    proofs = &Mcp.forward_tool("linear_record_walkthrough_proofs", %{"proofs" => &1}, forwarding)
    record = &Mcp.forward_tool("ticket_record", %{"type" => &1, "payload" => &2}, forwarding)
    check = &Map.merge(&1, %{"check_id" => "c1", "by" => "test"})
    why = "test not found: `b.test.ts` is not in the checkout. Name each test in `tests`, by its `file` and its `name` as the file writes it."

    for {refused, message} <- [
          {proofs.([Map.put(here, "step", "c1"), Map.put(gone, "step", "c2")]), "check c2: " <> why},
          {proofs.([Map.put(gone, "step", 2)]), "step 2: " <> why},
          {record.("check.proved", check.(gone)), why},
          {record.("evidence", %{"caption" => "x", "proof" => Map.put(gone, "step", 1)}), why}
        ] do
      assert %{"success" => false, "output" => output} = refused
      assert %{"error" => %{"reason" => "test_not_found", "message" => ^message}} = Jason.decode!(output)
    end

    refute_received {:request, "POST", _path, _body}

    assert %{"success" => true} = proofs.([Map.put(here, "step", "c1"), %{"step" => 1, "test" => "keeps `a`"}])
    assert_received {:request, "POST", "/run-api/run-1/tools/linear_record_walkthrough_proofs", _body}
    assert %{"success" => true} = record.("check.proved", check.(here))
    assert_received {:request, "POST", "/run-api/run-1/tools/ticket_record", %{"payload" => %{"tests" => [_one]}}}

    # What names no test is Symphony's to refuse.
    for out_of_shape <- [nil, [%{"step" => "c1"}], [%{"step" => %{}}], ["c1"]], do: assert(%{"success" => true} = proofs.(out_of_shape))
  end

  test "an event the ledger tool recorded is remembered in the report buffer", context do
    event = %{"id" => "event-1", "type" => "step.completed", "payload" => %{"step_id" => "code", "outcome" => "passed"}}
    output = Jason.encode!(%{"event" => event})
    forwarding = start_client(context, tool_result(output))

    assert %{"success" => true} = Mcp.forward_tool("ticket_record", %{"type" => "step.completed"}, forwarding)
    assert [remembered] = ReportBuffer.remembered(context.buffer)
    assert Map.delete(remembered, "received_at") == event
  end

  test "the code step's end is not held by a test of a file that no longer declares it, as the run's own manifest reads the file", context do
    file = "tools/a_test.go"
    File.mkdir_p!(Path.join(context.workspace, "tools"))
    write = &File.write!(Path.join(context.workspace, file), "//go:build integration\n\npackage a\n" <> &1)
    ReportBuffer.append("tests.ran", %{passed: 0, failed: 1, tests: ["#{file}: TestA"], failed_tests: ["#{file}: TestA"]}, nil, server: context.buffer)
    runner = %{"name" => "go", "test_files" => ["tools/*_test.go"], "run" => "go test ./...", "tool" => "go", "source" => "test"}

    spec = %{
      "run_id" => "run-1",
      "kind" => "implementation",
      "manifest" => %{"version" => 5, "status" => "mapped", "facts_hash" => "0000000000000000", "products" => [], "toolchain" => %{"host" => "linux", "tests" => [runner]}}
    }

    forwarding = start_client(context, tool_result(Jason.encode!(%{"event" => %{}})))
    options = [run_api: forwarding.run_api, report_buffer: context.buffer, workspace: context.workspace, host: :linux]
    session = Mcp.session_options(spec, "code", options)
    assert session[:manifest]
    code_passed = %{"type" => "step.completed", "payload" => %{"step_id" => "code", "title" => "Write the code", "mode" => "delegated", "outcome" => "passed"}}

    write.("func TestA(t *testing.T) {}\n")
    assert %{"success" => false} = session[:forward_tool].("ticket_record", code_passed)
    write.("")
    assert %{"success" => true} = session[:forward_tool].("ticket_record", code_passed)
  end

  test "SY-60: the code step's end is refused before it is forwarded while the run's own last run_tests left a coverage gap", context do
    forwarding = start_client(context, tool_result(Jason.encode!(%{"event" => %{"id" => "event-1", "type" => "step.completed"}})))
    code_passed = %{"type" => "step.completed", "payload" => %{"step_id" => "code", "title" => "Write the code", "mode" => "delegated", "outcome" => "passed"}}
    gap = %{passed: 2, failed: 0, files: ["test/a_test.exs"], failed_files: [], coverage_gap: ["cover.changed: App 50.00%, uncovered: lib/app.ex:2"]}
    ReportBuffer.append("tests.ran", gap, nil, server: context.buffer)

    assert %{"success" => false, "output" => output} = Mcp.forward_tool("ticket_record", code_passed, forwarding)
    assert %{"error" => %{"reason" => "tests_not_passed", "message" => message}} = Jason.decode!(output)
    assert message =~ "cover.changed: App 50.00%"
    # Ended skipped, which the walk goes on from as passed, it is held the same way.
    skipped = code_passed |> put_in(["payload", "outcome"], "skipped") |> put_in(["payload", "reason"], "Nothing to change.")
    assert %{"success" => false, "output" => skipped_output} = Mcp.forward_tool("ticket_record", skipped, forwarding)
    assert %{"error" => %{"reason" => "tests_not_passed"}} = Jason.decode!(skipped_output)
    refute_received {:request, "POST", "/run-api/run-1/tools/ticket_record", _body}

    # Another step's end goes through; so does the code step's once the file ran clean.
    assert %{"success" => true} = Mcp.forward_tool("ticket_record", put_in(code_passed, ["payload", "step_id"], "handoff"), forwarding)
    ReportBuffer.append("tests.ran", %{gap | coverage_gap: []}, nil, server: context.buffer)
    assert %{"success" => true} = Mcp.forward_tool("ticket_record", code_passed, forwarding)
    assert_received {:request, "POST", "/run-api/run-1/tools/ticket_record", %{"payload" => %{"step_id" => "code"}}}
  end

  describe "the files the ledger tool attaches, with the docker sandbox's own folders" do
    # The Linux sandbox as a run sees it: the clone in ~/workspace, and /tmp as its $TMPDIR.
    setup context do
      sandbox = Path.join(context.workspace, "sandbox")
      workspace = Path.join(sandbox, "home/runner/workspace")
      tmp_dir = Path.join(sandbox, "tmp")

      for {path, text} <- [{Path.join(workspace, ".turbo/ma9-evidence/build.txt"), "built"}, {Path.join(tmp_dir, "ma9/lint.txt"), "linted"}, {Path.join(sandbox, "home/runner/.ssh/key"), "secret"}] do
        File.mkdir_p!(Path.dirname(path))
        File.write!(path, text)
      end

      %{sandbox: sandbox, sandbox_workspace: workspace, sandbox_tmp: tmp_dir}
    end

    test "a QA pass attaches a file of its evidence folder, which no other run may", context do
      transcript = Path.join(context.sandbox, "qa-evidence-issue-1/cli-transcript.md")
      File.mkdir_p!(Path.dirname(transcript))
      File.write!(transcript, "$ bin/x")

      assert %{"success" => false} = attach(context, [transcript])
      assert %{"success" => true} = context |> Map.put(:evidence_folder, Path.dirname(transcript)) |> attach([transcript])
      assert_receive {:request, "POST", "/run-api/run-1/tools/ticket_record", %{"artifact_files" => [%{"name" => "cli-transcript.md"}]}}
    end

    defp attach(context, artifacts, answer \\ tool_result(~s({"event":{"id":"event-1"}}))) do
      client = :"#{context.client}_#{System.unique_integer([:positive])}"
      forwarding = start_client(%{context | client: client}, answer)
      forwarding = Map.merge(forwarding, %{workspace: context.sandbox_workspace, tmp_dir: context.sandbox_tmp, evidence_folder: context[:evidence_folder]})
      Mcp.forward_tool("ticket_record", %{"type" => "note", "payload" => %{"text" => "x"}, "artifacts" => artifacts}, forwarding)
    end

    test "a file by its path in the workspace, absolute or relative, and one under $TMPDIR travel as bytes", context do
      absolute = Path.join(context.sandbox_workspace, ".turbo/ma9-evidence/build.txt")
      in_tmp = Path.join(context.sandbox_tmp, "ma9/lint.txt")

      assert %{"success" => true} = attach(context, [absolute, ".turbo/ma9-evidence/build.txt", in_tmp])
      assert_receive {:request, "POST", "/run-api/run-1/tools/ticket_record", body}
      refute Map.has_key?(body, "artifacts")
      assert %{"type" => "note", "payload" => %{"text" => "x"}} = body

      assert body["artifact_files"] == [
               %{"name" => "build.txt", "bytes" => Base.encode64("built")},
               %{"name" => "build.txt", "bytes" => Base.encode64("built")},
               %{"name" => "lint.txt", "bytes" => Base.encode64("linted")}
             ]

      assert [%{"id" => "event-1"}] = ReportBuffer.remembered(context.buffer)
    end

    test "a file outside both folders is refused in the sandbox, naming them, and nothing is sent", context do
      {:ok, workspace} = SymphonyElixir.PathSafety.canonicalize(context.sandbox_workspace)
      {:ok, tmp_dir} = SymphonyElixir.PathSafety.canonicalize(context.sandbox_tmp)
      File.ln_s!(Path.join(context.sandbox, "home/runner/.ssh/key"), Path.join(context.sandbox_workspace, "link.txt"))
      File.write!(Path.join(context.sandbox_tmp, "big.bin"), "")
      {:ok, big} = :file.open(Path.join(context.sandbox_tmp, "big.bin"), [:write])
      {:ok, _position} = :file.position(big, 52_428_801)
      :ok = :file.truncate(big)
      :ok = :file.close(big)

      for {artifacts, why} <- [
            {["../.ssh/key"], "it is outside the workspace and $TMPDIR (#{workspace}, #{tmp_dir})"},
            {["link.txt"], "it is outside the workspace and $TMPDIR"},
            {[".turbo"], "it is not a regular file"},
            {["missing.txt"], "it cannot be read"},
            {[Path.join(context.sandbox_tmp, "big.bin")], "it is larger than 50 MB"},
            {[1], "it is not a path"},
            {"build.txt", "artifacts must be a list of file paths"}
          ] do
        assert %{"success" => false, "output" => output} = attach(context, artifacts)
        assert %{"error" => %{"reason" => "invalid_artifact", "message" => message, "path" => _path}} = Jason.decode!(output)
        assert message =~ why
      end

      refute_receive {:request, _method, _path, _body}
    end

    test "files too large together for one call are refused as files, and a call with none is forwarded as it is", context do
      assert %{"success" => false, "output" => output} = attach(context, ["../../../tmp/ma9/lint.txt"], fn _method, _path, _body -> {413, %{}} end)
      assert %{"error" => %{"reason" => "invalid_artifact", "message" => "The files are larger together" <> _rest}} = Jason.decode!(output)

      assert %{"success" => true} = attach(context, nil)
      assert_receive {:request, "POST", "/run-api/run-1/tools/ticket_record", %{"artifacts" => nil}}
    end

    test "files that together fill one request through Cloudflare are sent; a byte more is refused before anything is sent", context do
      sized = fn name, size ->
        path = Path.join(context.sandbox_tmp, name)
        {:ok, file} = :file.open(path, [:write])
        {:ok, _position} = :file.position(file, size)
        :ok = :file.truncate(file)
        :ok = :file.close(file)
        path
      end

      # 93 MB as base64: the most one call carries beside its envelope (`TransferLimits`). The
      # Run API here takes a body of any size, as the real one's route for this tool does.
      test = self()

      adapter = fn request ->
        send(test, {:sent, request.url.path, IO.iodata_length(request.body)})
        {request, Req.Response.new(status: 200, body: %{"content" => [%{"type" => "text", "text" => "{}"}], "isError" => false})}
      end

      client = :"#{context.client}_large"
      options = [name: client, buffer: context.buffer, api_url: "https://symphony.test/run-api/run-1", run_token: fn -> "token" end, on_stop: fn _reason -> :ok end]
      start_supervised!({RunApiClient, options ++ [req_options: [adapter: adapter]]}, id: client)
      forwarding = %{step_id: "code", run_api: client, report_buffer: context.buffer, workspace: context.sandbox_workspace, tmp_dir: context.sandbox_tmp}

      fitting = for index <- 1..3, do: sized.("part-#{index}.bin", 23_250_000)
      assert %{"success" => true} = Mcp.forward_tool("ticket_record", %{"type" => "note", "payload" => %{"text" => "x"}, "artifacts" => fitting}, forwarding)
      assert_receive {:sent, "/run-api/run-1/tools/ticket_record", bytes}
      assert bytes > 93_000_000 and bytes < 95_000_000

      over = fitting ++ [sized.("one-more.bin", 1)]
      assert %{"success" => false, "output" => output} = attach(context, over)
      assert %{"error" => %{"message" => message}} = Jason.decode!(output)
      assert message =~ "together they are 93 MB as sent, more than the 93 MB one call carries; attach them over several calls"
      refute_receive {:request, _method, _path, _body}
    end

    test "a session's forwarding knows the run's workspace and the sandbox's temp folder", context do
      forwarding = start_client(context, fn "POST", "/run-api/run-1/tools/ticket_record", body -> {200, %{"content" => [%{"type" => "text", "text" => Jason.encode!(body)}], "isError" => false}} end)
      folders = [workspace: context.sandbox_workspace, tmp_dir: context.sandbox_tmp]
      clients = [run_api: forwarding.run_api, report_buffer: forwarding.report_buffer]
      options = Mcp.session_options(@spec_map, "code", clients ++ folders)

      assert %{"success" => true, "output" => sent} = options[:forward_tool].("ticket_record", %{"artifacts" => [Path.join(context.sandbox_tmp, "ma9/lint.txt")]})
      assert %{"artifact_files" => [%{"name" => "lint.txt"}]} = Jason.decode!(sent)
    end
  end

  test "a ledger tool that refused or answered no event remembers nothing", context do
    forwarding = start_client(context, tool_result("not json"))
    assert %{"success" => true} = Mcp.forward_tool("ticket_record", %{}, forwarding)

    refused = start_client(%{context | client: :"#{context.client}_refused"}, tool_result(~s({"event":{}}), true))
    assert %{"success" => false} = Mcp.forward_tool("ticket_record", %{}, refused)
    assert ReportBuffer.remembered(context.buffer) == []
  end

  test "the question tool is asked as the run's question at the agent's step, its options' unlocks included, and answers its id", context do
    forwarding = start_client(context, fn "POST", "/run-api/run-1/questions", _body -> {200, %{"question_id" => "q-1", "answer" => nil}} end)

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
          %{"label" => "B", "effect" => "Uses B", "waives" => ["c2"], "back_to_review" => true},
          %{"label" => "C", "effect" => "Stops", "pause" => true}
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
             "options" => [
               %{"label" => "A", "effect" => "Uses A", "recommended" => true, "unlocks" => ["WORKFLOW.md"]},
               %{"label" => "B", "effect" => "Uses B", "waives" => ["c2"], "back_to_review" => true},
               %{"label" => "C", "effect" => "Stops", "pause" => true}
             ]
           }
  end

  test "a refusal or an unreachable Run API is the tool's failure", context do
    refusing = start_client(context, fn _m, _p, _b -> {422, %{"error" => %{"code" => "invalid", "message" => "no"}}} end)
    assert %{"success" => false, "output" => output} = Mcp.forward_tool("linear_request_human_action", %{}, refusing)
    assert Jason.decode!(output) == %{"error" => %{"code" => "invalid", "message" => "no"}}

    odd = start_client(%{context | client: :"#{context.client}_odd"}, fn _m, _p, _b -> {500, "boom"} end)
    assert %{"success" => false, "output" => output} = Mcp.forward_tool("linear_add_comment", %{}, odd)

    assert Jason.decode!(output)["error"] ==
             %{"code" => "run_api_unreachable", "message" => "The call to Symphony failed: it answered HTTP 500."}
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
