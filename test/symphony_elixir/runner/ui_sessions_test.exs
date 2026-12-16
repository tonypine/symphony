defmodule SymphonyElixir.Runner.UiSessionsTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.RepoManifest
  alias SymphonyElixir.RepoManifest.{Product, Toolchain}
  alias SymphonyElixir.RepoManifest.Product.{Catalog, Ui}
  alias SymphonyElixir.Runner.{QaStepDriver, QaSteps, UiSessions}
  alias SymphonyElixir.UiDriver.{FakeAdapter, Session}
  alias SymphonyElixir.UiDriver.FakeAdapter.FixtureApp

  setup do
    root = Path.join(System.tmp_dir!(), "ui-sessions-#{System.unique_integer([:positive])}")
    File.mkdir_p!(root)
    on_exit(fn -> File.rm_rf(root) end)
    %{root: root, socket: Path.join(root, "agent.sock"), evidence: Path.join(root, "evidence")}
  end

  defp desktop_app, do: %Product{name: "Symphony.app", kind: :frontend, platform: :macos, ui: %Ui{adapter: "macos-appium", target: %{bundle_id: "dev.symphony.app"}}}
  defp web_app(ui \\ %Ui{target: %{base_url: "http://app.test"}}), do: %Product{name: "Web", kind: :frontend, platform: :web, ui: ui}

  defp options(context, extra \\ []) do
    Keyword.merge(
      [
        adapters: [%{"name" => "macos-appium", "tree" => "aaa"}, %{"name" => "web-playwright", "tree" => "bbb"}],
        adapters_root: context.root,
        agent_socket: context.socket,
        evidence_directory: context.evidence
      ],
      extra
    )
  end

  # A host agent on `socket` that hands each session request to the test and answers it with `answer`,
  # every connection in a process of its own.
  defp start_agent(socket, answer) do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, ifaddr: {:local, socket}, active: false])
    test = self()
    acceptor = spawn_link(fn -> accept(listener, test, answer) end)
    :ok = :gen_tcp.controlling_process(listener, acceptor)
  end

  defp accept(listener, test, answer) do
    {:ok, connection} = :gen_tcp.accept(listener)
    send(test, {:session_request, read_request(connection, "")})

    handler =
      spawn_link(fn ->
        receive do
          :owned -> answer.(connection)
        end
      end)

    :ok = :gen_tcp.controlling_process(connection, handler)
    send(handler, :owned)
    accept(listener, test, answer)
  end

  defp read_request(connection, buffer) do
    with [head, body] <- :binary.split(buffer, "\r\n\r\n"),
         [_line, length] <- Regex.run(~r/Content-Length: (\d+)/, head),
         true <- byte_size(body) >= String.to_integer(length) do
      %{line: head |> String.split("\r\n") |> hd(), body: Jason.decode!(body)}
    else
      _incomplete ->
        {:ok, data} = :gen_tcp.recv(connection, 0)
        read_request(connection, buffer <> data)
    end
  end

  # Answers 101, then relays the connection to `fake`'s adapter.
  defp relay_to(fake) do
    fn connection ->
      :ok = :gen_tcp.send(connection, "HTTP/1.1 101 Switching Protocols\r\nConnection: Upgrade\r\nUpgrade: symphony-ui-session\r\n\r\n")
      {:ok, adapter} = fake.connect.()
      :ok = :inet.setopts(connection, active: true)
      :ok = :inet.setopts(adapter, active: true)
      relay(connection, adapter)
    end
  end

  defp relay(connection, adapter) do
    receive do
      {:tcp, ^connection, data} -> :gen_tcp.send(adapter, data) && relay(connection, adapter)
      {:tcp, ^adapter, data} -> :gen_tcp.send(connection, data) && relay(connection, adapter)
      {:tcp_closed, _either} -> Enum.each([connection, adapter], &:gen_tcp.close/1)
    end
  end

  test "a desktop app's session is relayed by the host agent, which starts the adapter at the run's tree", context do
    start_agent(context.socket, relay_to(FixtureApp.start(evidence_directory: context.evidence)))

    assert {:ok, opened} = UiSessions.open_session(desktop_app(), options(context, pass_id: "run-7"))
    assert %{session: session, adapter: "macos-appium", capabilities: capabilities} = opened
    assert capabilities.adapter == "web-fake"

    assert_received {:session_request, %{line: "POST /run/ui-session HTTP/1.1", body: body}}
    assert body == %{"adapter" => "macos-appium", "tree" => "aaa", "target" => %{"bundle_id" => "dev.symphony.app"}, "evidence_dir" => context.evidence, "pass_id" => "run-7"}

    assert {:ok, %{"state" => "running"}} = Session.call(session, "start", %{"target" => %{"bundle_id" => "dev.symphony.app"}}, 5_000)
    Session.close(session)
  end

  @targeted %{qa_target: %{window: %{width: 2560, height: 1440}, appearance: nil}}

  test "a stepped pass's driver on 2 UI products builds and launches the main app through the host agent", context do
    start_agent(context.socket, relay_to(FixtureApp.start(evidence_directory: context.evidence)))
    app = %{desktop_app() | catalogs: [%Catalog{kind: :gallery, product: "SymphonyGallery"}]}
    gallery = %{desktop_app() | name: "SymphonyGallery", kind: :catalog, ui: %Ui{adapter: "macos-appium", target: %{bundle_id: "dev.symphony.gallery"}}}
    manifest = %RepoManifest{version: 6, toolchains: [%Toolchain{host: :macos}], products: [gallery, app]}

    {:ok, sessions} = UiSessions.start_link(options(context, manifest: manifest, workspace: context.root, pass_id: "run-9"))
    walk = %{ui_sessions: sessions, manifest: manifest, workspace: context.root, base_branch: "main", spec: %{}, run_id: "run-9", agent_socket: context.socket}
    {:ok, driver} = QaStepDriver.start_link(QaSteps.driver_options(walk, @targeted, app.name))

    assert QaStepDriver.call_tool(driver, "qa_build", %{}) == {:ok, %{"exit_status" => 0, "output" => "Symphony built the change's app and started it once."}}
    assert_received {:session_request, %{body: %{"target" => %{"bundle_id" => "dev.symphony.app"}, "pass_id" => "run-9"}}}

    assert QaStepDriver.call_tool(driver, "qa_launch_app", %{}) == {:ok, %{"pid" => 1, "root" => 1, "window" => %{"width" => 2560, "height" => 1440}}}
    assert_receive {:session_request, %{body: %{"target" => %{"bundle_id" => "dev.symphony.app"}}}}
    assert %{"success" => true, "output" => output} = UiSessions.call_tool(sessions, "ui_app_status", %{})
    assert %{"state" => "running"} = Jason.decode!(output)

    # With no size named by a check or the app, the app opens as it does by itself.
    unnamed = %{qa_target: %{window: nil, appearance: nil}}
    {:ok, driver} = QaStepDriver.start_link(QaSteps.driver_options(walk, unnamed, app.name))
    assert {:ok, %{"pid" => 1, "opening_note" => note} = launched} = QaStepDriver.call_tool(driver, "qa_launch_app", %{})
    assert note =~ "No check of the plan names a window size"
    refute Map.has_key?(launched, "window")
    assert UiSessions.pass_result(sessions).app_started
    GenServer.stop(sessions)
  end

  # Answers 101, then, as the host agent does for an adapter that died at its start, how it ended
  # (`$/ended`, sent with the 101 when `together`), and closes the connection.
  defp relay_dying_adapter(ended, together \\ true) do
    fn connection ->
      switch = "HTTP/1.1 101 Switching Protocols\r\nConnection: Upgrade\r\nUpgrade: symphony-ui-session\r\n\r\n"
      line = "\n" <> Jason.encode!(%{"jsonrpc" => "2.0", "method" => "$/ended", "params" => ended}) <> "\n"

      if together do
        :ok = :gen_tcp.send(connection, switch <> line)
      else
        :ok = :gen_tcp.send(connection, switch)
        Process.sleep(50)
        :ok = :gen_tcp.send(connection, line)
      end

      :gen_tcp.close(connection)
    end
  end

  @eacces "Error: EACCES: permission denied, mkdir '/var/db/symphony-ui-evidence/SY-1/run-9/adapter-logs'"

  test "a stepped pass's build on an adapter that dies at its start says its exit status and stderr", context do
    start_agent(context.socket, relay_dying_adapter(%{"status" => "exited with status 1", "stderr" => @eacces}))
    manifest = %RepoManifest{version: 6, toolchains: [%Toolchain{host: :macos}], products: [desktop_app()]}
    {:ok, sessions} = UiSessions.start_link(options(context, manifest: manifest, workspace: context.root, pass_id: "run-9"))
    walk = %{ui_sessions: sessions, manifest: manifest, workspace: context.root, base_branch: "main", spec: %{}, run_id: "run-9", agent_socket: context.socket}
    {:ok, driver} = QaStepDriver.start_link(QaSteps.driver_options(walk, @targeted, "Symphony.app"))

    output = "adapter_fault: the adapter ended before it answered hello: the adapter exited with status 1: " <> @eacces
    assert QaStepDriver.call_tool(driver, "qa_build", %{}) == {:ok, %{"exit_status" => 1, "output" => output}}
    GenServer.stop(sessions)
  end

  test "an adapter that dies at its start is an adapter fault saying how it ended, whenever its end comes", context do
    start_agent(context.socket, relay_dying_adapter(%{"status" => "was killed by signal 9 (killed)", "stderr" => ""}, false))
    detail = "the adapter ended before it answered hello: the adapter was killed by signal 9 (killed), and wrote nothing on its stderr"
    assert {:error, {"adapter_fault", ^detail}} = UiSessions.open_session(desktop_app(), options(context))

    # An older agent says nothing of the end.
    File.rm!(context.socket)
    start_agent(context.socket, fn connection -> :gen_tcp.send(connection, "HTTP/1.1 101 Switching Protocols\r\n\r\n") && :gen_tcp.close(connection) end)
    assert {:error, {"adapter_fault", "the adapter ended before it answered hello: the adapter closed its stream"}} = UiSessions.open_session(desktop_app(), options(context))
  end

  test "an adapter the sandbox does not hold is relayed too; a product with no ui sends no target", context do
    start_agent(context.socket, relay_to(FixtureApp.start(evidence_directory: context.evidence)))

    assert {:ok, %{adapter: "web-playwright"}} = UiSessions.open_session(web_app(nil), options(context))
    assert_received {:session_request, %{body: %{"adapter" => "web-playwright", "tree" => "bbb", "target" => %{}}}}
  end

  test "the host refusing to start the adapter is an environment fault naming what it lacks", context do
    start_agent(context.socket, fn connection ->
      body = "the host lacks the Accessibility grant\n"
      :gen_tcp.send(connection, "HTTP/1.1 502 Bad Gateway\r\nContent-Type: text/plain\r\n")
      Process.sleep(20)
      :gen_tcp.send(connection, "Content-Length: #{byte_size(body)}\r\n\r\nthe host lacks ")
      Process.sleep(20)
      :gen_tcp.send(connection, "the Accessibility grant\n")
    end)

    assert UiSessions.open_session(desktop_app(), options(context)) ==
             {:error, {:environment_fault, %{detail: "the host could not start the adapter (502): the host lacks the Accessibility grant"}}}
  end

  test "an agent that ends its answer early or never answers is an environment fault", context do
    start_agent(context.socket, fn connection -> :gen_tcp.send(connection, "HTTP/1.1 400 Bad Request\r\nContent-Length: 100\r\n\r\nbad tree") end)
    assert {:error, {:environment_fault, %{detail: "the host could not start the adapter (400): bad tree"}}} = UiSessions.open_session(desktop_app(), options(context))

    File.rm!(context.socket)
    start_agent(context.socket, fn connection -> :gen_tcp.send(connection, "HTTP/1.1 503 Service Unavailable\r\n\r\n") end)
    assert {:error, {:environment_fault, %{detail: "the host could not start the adapter (503): "}}} = UiSessions.open_session(desktop_app(), options(context))

    File.rm!(context.socket)
    start_agent(context.socket, &:gen_tcp.close/1)
    assert {:error, {:environment_fault, %{detail: "the host agent did not answer the session request: :closed"}}} = UiSessions.open_session(desktop_app(), options(context))
  end

  test "an adapter whose hello names a missing grant is an environment fault with that grant", context do
    fake = FakeAdapter.scripted([{"hello", {:error, :environment_fault, "Accessibility is not granted", "accessibility-grant"}}])
    start_agent(context.socket, relay_to(fake))

    assert {:error, {:environment_fault, fault}} = UiSessions.open_session(desktop_app(), options(context))
    assert %{detail: "Accessibility is not granted", grant: "accessibility-grant"} = fault
  end

  test "an adapter speaking an older protocol is an adapter fault naming the protocol needed", context do
    fake = FakeAdapter.scripted([{"hello", {:result, FakeAdapter.hello(FakeAdapter.capabilities(), 1)}}])
    start_agent(context.socket, relay_to(fake))

    assert {:error, {"adapter_fault", "the adapter speaks protocol 1; Symphony needs protocol 5: update the adapter"}} = UiSessions.open_session(desktop_app(), options(context))
  end

  test "an adapter whose hello brings invalid capabilities is an adapter fault naming why", context do
    core_missing = FakeAdapter.capabilities(%{"ui_find" => %{"status" => "unsupported", "reason" => "no"}})
    start_agent(context.socket, relay_to(FakeAdapter.scripted([{"hello", {:result, FakeAdapter.hello(core_missing)}}])))

    assert {:error, {"adapter_fault", "the adapter's session could not open: " <> reason}} = UiSessions.open_session(desktop_app(), options(context))
    assert reason =~ "ui_find is a core tool and must be supported"
  end

  test "no host agent, no adapter of the run, no adapter for the platform", context do
    no_agent = options(context, agent_socket: nil)
    assert {:error, {:environment_fault, %{detail: "this sandbox has no host agent socket"}}} = UiSessions.open_session(desktop_app(), no_agent)

    assert {:error, {:environment_fault, %{detail: detail}}} = UiSessions.open_session(desktop_app(), options(context))
    assert detail =~ "the host agent's socket #{context.socket} does not answer"

    no_adapters = options(context, adapters: [])
    detail = "the run carries no macos-appium adapter for this host"
    assert {:error, {:environment_fault, %{detail: ^detail}}} = UiSessions.open_session(desktop_app(), no_adapters)

    no_default = %{desktop_app() | ui: %Ui{target: %{}}}
    assert {:error, {:environment_fault, %{detail: ^detail}}} = UiSessions.open_session(no_default, no_adapters)
    assert {:error, {"no_adapter", "Symphony.app names no ui.adapter and its platform (none) has no default adapter"}} = UiSessions.open_session(%{no_default | platform: nil}, options(context))
  end

  test "an adapter the sandbox holds starts here, not through the agent", context do
    folder = Path.join(context.root, "web-playwright-bbb")
    File.mkdir_p!(Path.join(folder, "bin"))
    File.write!(Path.join(folder, "bin/adapter"), "#!/bin/sh\nexit 3\n")
    File.chmod!(Path.join(folder, "bin/adapter"), 0o755)

    local = options(context, agent_socket: nil, hello_timeout_ms: 2_000)
    assert {:error, {"adapter_fault", "the adapter ended before it answered hello: the adapter exited with status 3 (its stderr is not read here)"}} = UiSessions.open_session(web_app(), local)
  end

  test "the pass runs each tool call, hands its evidence over, and stops its apps when it ends", context do
    test = self()
    fake = FixtureApp.start(evidence_directory: context.evidence)

    open_session = fn _product ->
      {:ok, session} = Session.open(fake.connect)
      {:ok, %{session: session, adapter: "web-fake", capabilities: Session.hello(session).capabilities}}
    end

    manifest = %RepoManifest{version: 6, products: [web_app()]}

    {:ok, pass} =
      UiSessions.start_link(
        manifest: manifest,
        workspace: context.root,
        evidence_directory: context.evidence,
        open_session: open_session,
        keep_evidence: &send(test, {:evidence, &1})
      )

    assert "ui_look" in Enum.map(UiSessions.tools(pass), & &1["name"])
    assert %{"success" => true} = UiSessions.call_tool(pass, "ui_start_app", %{"window" => %{"width" => 1280, "height" => 800}})
    refute_received {:evidence, _evidence}
    assert %{"success" => true} = UiSessions.call_tool(pass, "ui_look", %{"target" => "window"})
    assert_received {:evidence, [%{kind: :picture}, %{kind: :tree}]}

    send(pass, :unrelated)
    GenServer.stop(pass)
    assert fake |> FakeAdapter.calls() |> List.last() |> elem(0) == "stop"

    # Without keep_evidence the evidence is dropped.
    {:ok, pass} = UiSessions.start_link(manifest: manifest, workspace: context.root, evidence_directory: context.evidence, open_session: open_session)
    assert %{"success" => false} = UiSessions.call_tool(pass, "ui_look", %{"target" => "window"})
    assert %{"success" => true} = UiSessions.call_tool(pass, "ui_start_app", %{"window" => %{"width" => 1280, "height" => 800}})
    assert %{"success" => true} = UiSessions.call_tool(pass, "ui_look", %{"target" => "window"})
    GenServer.stop(pass)
  end

  test "qa_verdict holds the pass's verdict, refuses one it cannot read, and the pass result carries gaps, evidence and the start", context do
    fake = FixtureApp.start(evidence_directory: context.evidence)

    open_session = fn _product ->
      {:ok, session} = Session.open(fake.connect)
      {:ok, %{session: session, adapter: "web-fake", capabilities: Session.hello(session).capabilities}}
    end

    {:ok, pass} =
      UiSessions.start_link(
        manifest: %RepoManifest{version: 6, products: [web_app()]},
        workspace: context.root,
        evidence_directory: context.evidence,
        open_session: open_session,
        keep_evidence: fn evidence -> Enum.map(evidence, &"runner-#{&1.kind}") end
      )

    assert "qa_verdict" in Enum.map(UiSessions.tools(pass), & &1["name"])
    assert %{verdict: nil, gaps: [], evidence: [], app_started: false} = UiSessions.pass_result(pass)

    assert %{"success" => false, "output" => refused} = UiSessions.call_tool(pass, "qa_verdict", %{"verdict" => "maybe"})
    assert %{"error" => %{"code" => "invalid_verdict", "detail" => "The verdict was not recorded: " <> _why}} = Jason.decode!(refused)
    assert %{"success" => false} = UiSessions.call_tool(pass, "qa_verdict", nil)

    assert %{"success" => true} = UiSessions.call_tool(pass, "ui_start_app", %{"window" => %{"width" => 1280, "height" => 800}})
    assert %{"success" => true} = UiSessions.call_tool(pass, "ui_look", %{"target" => "window"})

    verdict = %{"verdict" => "pass", "summary" => "It works.", "steps" => [%{"name" => "Open", "status" => "pass"}]}
    assert %{"success" => true, "output" => recorded} = UiSessions.call_tool(pass, "qa_verdict", verdict)
    assert %{"recorded" => true, "verdict" => "pass"} = Jason.decode!(recorded)

    assert %{verdict: ^verdict, evidence: ["runner-picture", "runner-tree"], app_started: true} = UiSessions.pass_result(pass)

    # A stepped pass takes the verdict, read, once; a call it makes unkept keeps no evidence.
    assert %{verdict: :pass, summary: "It works.", steps: [%{name: "Open", status: "pass"}]} = UiSessions.take_verdict(pass)
    assert UiSessions.take_verdict(pass) == nil
    assert %{"success" => true} = UiSessions.call_tool_unkept(pass, "ui_look", %{"target" => "window"})
    assert %{"output" => drawn} = UiSessions.draw_entries(pass, %{"width" => 400, "entries" => [%{"component" => "Button", "state" => "default", "appearance" => "dark"}]})
    assert %{"gap" => "ui_catalog_draw"} = Jason.decode!(drawn)
    assert %{evidence: ["runner-picture", "runner-tree"]} = UiSessions.pass_result(pass)
    assert UiSessions.evidence_directory(pass) == context.evidence
    GenServer.stop(pass)
  end

  test "a start the adapter answers with a gap started no app", context do
    fake = FakeAdapter.scripted([{"hello", {:result, FakeAdapter.hello()}}, {"start", {:error, :gap, "this adapter launches no app"}}])

    open_session = fn _product ->
      {:ok, session} = Session.open(fake.connect)
      {:ok, %{session: session, adapter: "web-fake", capabilities: Session.hello(session).capabilities}}
    end

    {:ok, pass} = UiSessions.start_link(manifest: %RepoManifest{version: 6, products: [web_app()]}, workspace: context.root, evidence_directory: context.evidence, open_session: open_session)

    assert %{"success" => true, "output" => output} = UiSessions.call_tool(pass, "ui_start_app", %{"window" => %{"width" => 1280, "height" => 800}})
    assert %{"gap" => "ui_start_app"} = Jason.decode!(output)
    assert %{app_started: false, gaps: [%{tool: "ui_start_app", adapter: "web-fake"}]} = UiSessions.pass_result(pass)
    GenServer.stop(pass)
  end

  test "a start answered with an environment fault started no app", context do
    manifest = %RepoManifest{version: 6, products: [web_app()]}
    open_session = fn _product -> {:error, {:environment_fault, %{detail: "no desktop", grant: "accessibility"}}} end
    {:ok, pass} = UiSessions.start_link(manifest: manifest, workspace: context.root, evidence_directory: context.evidence, open_session: open_session)

    assert %{"success" => true} = UiSessions.call_tool(pass, "ui_start_app", %{"window" => %{"width" => 1280, "height" => 800}})
    assert %{app_started: false} = UiSessions.pass_result(pass)
    GenServer.stop(pass)
  end

  test "the agent's socket sits beside the runner's control socket: agent.sock where there is one, else the desktop socket", context do
    control = Path.join(context.root, "control.sock")
    assert UiSessions.agent_socket_path(control) == Path.join(context.root, "desktop.sock")
    File.write!(Path.join(context.root, "agent.sock"), "")
    assert UiSessions.agent_socket_path(control) == Path.join(context.root, "agent.sock")
  end

  describe "the end of a pass on its host" do
    defp end_answer(context, status, body) do
      start_agent(context.socket, fn connection ->
        :ok = :gen_tcp.send(connection, "HTTP/1.1 #{status} X\r\nContent-Length: #{byte_size(body)}\r\n\r\n#{body}")
        :gen_tcp.close(connection)
      end)

      ended = UiSessions.end_pass(context.socket, "run-7")
      assert_received {:session_request, %{line: "POST /run/ui-session/end HTTP/1.1", body: %{"pass_id" => "run-7"}}}
      ended
    end

    test "is what the host agent answers: closed, checked or not, or what still runs", context do
      assert end_answer(context, 200, ~s({"closed":true,"checked":true})) == {:closed, true}
    end

    test "a host that did not look says so", context do
      assert end_answer(context, 200, ~s({"closed":true,"checked":false})) == {:closed, false}
    end

    test "names what still runs", context do
      assert end_answer(context, 200, ~s|{"closed":false,"detail":"Symphony (pid 7) still running"}|) == {:not_closed, "on its host, Symphony (pid 7) still running"}
    end

    test "an agent that does not say is never taken for closed", context do
      assert {:not_closed, detail} = end_answer(context, 404, "404 page not found")
      assert detail =~ "its build is older than this runner"
    end

    test "an agent that refuses, answers no JSON, or is not there is named", context do
      assert {:not_closed, "the host agent refused /run/ui-session/end (HTTP 500): boom"} = end_answer(context, 500, "boom")
      assert {:not_closed, "the host agent did not say whether the app is closed: " <> _why} = UiSessions.end_pass(Path.join(context.root, "none.sock"), "run-7")
      assert UiSessions.end_pass(nil, "run-7") == :not_asked
    end

    test "an answer that is not JSON is not closed", context do
      assert {:not_closed, "the host agent's answer to /run/ui-session/end could not be read"} = end_answer(context, 200, "<html>")
    end

    test "a pass whose sessions do not close in time keeps what it had come to", context do
      {:ok, slow} = GenServer.start(__MODULE__.Stuck, %{verdict: %{"verdict" => "pass"}, gaps: [], evidence: [], app_started: true, faults: []})
      assert %{verdict: %{"verdict" => "pass"}, app_started: true, faults: [%{kind: "not_closed"}]} = UiSessions.close(slow, timeout_ms: 20)
      refute Process.alive?(slow)
      assert context.socket
    end

    test "sessions stuck in a call, or gone, are ended and the host alone says what they left", context do
      test = self()
      keep = &send(test, {:kept, &1})
      {:ok, stuck} = GenServer.start(__MODULE__.Stuck, nil)
      assert %{verdict: nil, faults: [%{kind: "not_closed", detail: "the pass's UI sessions did not close in time"}]} = UiSessions.close(stuck, timeout_ms: 20, keep_evidence: keep)
      refute Process.alive?(stuck)
      assert_received {:kept, [%{kind: :fault, label: "the pass: the pass's UI sessions did not close in time"}]}

      start_agent(context.socket, fn connection ->
        body = Agent.get_and_update(:end_answers, fn [next | rest] -> {next, rest} end)
        :ok = :gen_tcp.send(connection, "HTTP/1.1 200 OK\r\nContent-Length: #{byte_size(body)}\r\n\r\n#{body}")
      end)

      {:ok, _answers} = Agent.start_link(fn -> [~s({"closed":true,"checked":true}), ~s({"closed":true}), ~s|{"closed":false,"detail":"App (pid 7)"}|] end, name: :end_answers)
      gone = [agent_socket: context.socket, pass_id: "run-7"]
      assert %{faults: []} = UiSessions.close(stuck, gone)
      assert %{faults: [%{detail: unchecked}]} = UiSessions.close(stuck, gone)
      assert unchecked == "the pass's UI sessions had ended before they were closed, and the host does not look for what they left"
      assert %{faults: [%{detail: "the pass's UI sessions had ended before they were closed: on its host, App (pid 7)"}]} = UiSessions.close(stuck, gone)
    end
  end

  # A pass's sessions that never close, and answer no call at all with no result to tell.
  defmodule Stuck do
    use GenServer
    @impl true
    def init(state), do: {:ok, state}
    @impl true
    def handle_call(:pass_result, _from, %{} = result), do: {:reply, result, result}
    def handle_call(_call, _from, state), do: {:noreply, state}
  end

  test "a relayed session of a pass reads back the evidence its adapter wrote on the host", context do
    start_agent(context.socket, relay_to(FixtureApp.start(evidence_directory: context.evidence)))
    options = options(context, pass_id: "run-7")
    assert {:ok, %{session: session, fetch_evidence: fetch}} = UiSessions.open_session(desktop_app(), options)
    Session.close(session)

    serve_evidence(context.socket, "HTTP/1.1 200 OK\r\nContent-Length: 7\r\n\r\npicture")
    assert fetch.("looks/look 1.png") == {:ok, "picture"}
    assert_received {:evidence_request, "GET /run/ui-session/evidence?name=looks%2Flook+1.png&pass=run-7 HTTP/1.1"}

    serve_evidence(context.socket, "HTTP/1.1 404 Not Found\r\nContent-Length: 10\r\n\r\nno such\n\n\n")
    assert fetch.("gone.png") == {:error, {:evidence_refused, 404, "no such"}}

    serve_evidence(context.socket, "")
    assert fetch.("late.png") == {:error, {:relay_unanswered, :closed}}

    File.rm!(context.socket)
    assert {:error, {:agent_unreachable, _detail}} = UiSessions.fetch_evidence(context.socket, "run-7", "look.png")
  end

  test "a session opened here, or relayed without a pass, reads no evidence back", context do
    start_agent(context.socket, relay_to(FixtureApp.start(evidence_directory: context.evidence)))
    assert {:ok, opened} = UiSessions.open_session(desktop_app(), options(context))
    refute Map.has_key?(opened, :fetch_evidence)
    Session.close(opened.session)
  end

  # A host agent on `socket` that answers one evidence request with `answer`, telling the test its line.
  defp serve_evidence(socket, answer) do
    File.rm(socket)
    {:ok, listener} = :gen_tcp.listen(0, [:binary, ifaddr: {:local, socket}, active: false])
    test = self()

    acceptor =
      spawn_link(fn ->
        {:ok, connection} = :gen_tcp.accept(listener)
        {:ok, request} = :gen_tcp.recv(connection, 0)
        send(test, {:evidence_request, request |> String.split("\r\n") |> hd()})
        :ok = :gen_tcp.send(connection, answer)
        :gen_tcp.close(connection)
        :gen_tcp.close(listener)
      end)

    :ok = :gen_tcp.controlling_process(listener, acceptor)
  end
end
