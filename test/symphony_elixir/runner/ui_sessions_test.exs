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

  test "an Android session waits for a heavy step's turn and keeps it until it ends; beside a macOS app it does not wait", context do
    start_agent(context.socket, relay_to(FixtureApp.start(evidence_directory: context.evidence)))
    heavy = Path.join(context.root, "heavy.sock")
    SymphonyElixir.HeavyStepsAgent.start(heavy)
    phone = %Product{name: "Phone", kind: :frontend, platform: :android, ui: %Ui{adapter: "android-appium", target: %{package: "dev.app"}}}
    asker = %{agent_socket: heavy, ticket: "SY-7", on_wait: fn _notice -> :ok end}
    adapters = [%{"name" => "android-appium", "tree" => "ccc"}]
    manifest = %RepoManifest{version: 6, products: [phone, desktop_app()]}
    options = options(context, adapters: adapters, heavy_asker: asker, manifest: manifest, subjects: ["Phone"])

    assert {:ok, %{session: session}} = UiSessions.open_session(phone, options)
    assert_receive {:heavy_step, %{"name" => "Android session", "at_once" => false}}
    refute_receive {:turn_given_back, _name}, 50
    Session.close(session)
    assert_receive {:turn_given_back, "Android session"}

    # One that could not open gives its turn back; a pass of every product drives the macOS app too.
    assert {:error, {:environment_fault, _no_agent}} = UiSessions.open_session(phone, Keyword.merge(options, agent_socket: nil, subjects: []))
    assert_receive {:heavy_step, %{"at_once" => true}}
    assert_receive {:turn_given_back, "Android session"}

    assert {:ok, %{session: session}} = UiSessions.open_session(phone, Keyword.delete(options, :heavy_asker))
    Session.close(session)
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

  @targeted %{gallery_windows: [], qa_target: %{window: %{width: 2560, height: 1440}, appearance: nil}}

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
    unnamed = %{gallery_windows: [], qa_target: %{window: nil, appearance: nil}}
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

  test "a web adapter that ends says whether its input ended first and the last lines of its log", context do
    start_agent(context.socket, relay_dying_adapter(%{"status" => "exited with status 0", "stderr" => "", "input_ended" => true}))
    File.mkdir_p!(context.evidence)
    lines = Enum.map_join(1..10, "", &"2026-12-23T04:00:0#{rem(&1, 10)}Z request status id=#{&1} ok 2ms\n")
    File.write!(Path.join(context.evidence, "adapter.log"), lines <> "2026-12-23T04:00:10Z input ended\n")

    assert {:error, {"adapter_fault", detail}} = UiSessions.open_session(web_app(), options(context))
    assert detail =~ "the adapter exited with status 0, and wrote nothing on its stderr; its input had ended first; the last lines of its log: "
    assert detail =~ "request status id=4 ok 2ms | "
    assert String.ends_with?(detail, "request status id=10 ok 2ms | 2026-12-23T04:00:10Z input ended")
    refute detail =~ "id=3 "

    # A long end is cut to its last 800 characters.
    File.write!(Path.join(context.evidence, "adapter.log"), String.duplicate("x", 900) <> "\nlast line\n")
    assert {:error, {"adapter_fault", detail}} = UiSessions.open_session(web_app(), options(context))
    assert String.ends_with?(detail, "; the last lines of its log: …" <> String.duplicate("x", 788) <> " | last line")

    File.rm!(Path.join(context.evidence, "adapter.log"))
    assert {:error, {"adapter_fault", detail}} = UiSessions.open_session(web_app(), options(context))
    assert String.ends_with?(detail, "; its log could not be read: adapter.log is not in the evidence directory")

    # A desktop adapter keeps no log: nothing is said of one.
    assert {:error, {"adapter_fault", detail}} = UiSessions.open_session(desktop_app(), options(context))
    assert detail == "the adapter ended before it answered hello: the adapter exited with status 0, and wrote nothing on its stderr; its input had ended first"
  end

  test "a pass keeps its web adapter's log on the ticket when it ends, and says when it cannot", context do
    start_agent(context.socket, relay_to(FixtureApp.start(evidence_directory: context.evidence)))
    test = self()
    manifest = %RepoManifest{version: 6, products: [web_app()]}
    pass_options = options(context, manifest: manifest, workspace: context.root, keep_evidence: &send(test, {:kept, &1}), end_pass: fn -> :closed end)

    {:ok, pass} = UiSessions.start(pass_options)
    assert %{"success" => true} = UiSessions.call_tool(pass, "ui_start_app", %{"window" => %{"width" => 1280, "height" => 800}})
    log = "2026-12-23T04:00:00Z request start id=2 ok 5ms\n2026-12-23T04:00:01Z input ended\n"
    File.write!(Path.join(context.evidence, "adapter.log"), log)
    UiSessions.close(pass)
    assert_received {:kept, [%{kind: :report, label: "adapter.log", bytes: ^log}]}

    File.rm!(Path.join(context.evidence, "adapter.log"))
    {:ok, pass} = UiSessions.start(pass_options)
    assert %{"success" => true} = UiSessions.call_tool(pass, "ui_start_app", %{"window" => %{"width" => 1280, "height" => 800}})
    assert %{evidence: evidence} = UiSessions.close(pass)
    assert_received {:kept, [%{kind: :note, label: "the web-playwright adapter's log could not be read back: adapter.log is not in the evidence directory"}]}
    assert is_list(evidence)
  end

  test "every adapter is the host's to run, a web one too, so the host ends what it leaves; a product with no ui sends no target", context do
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

  test "a Linux host whose run image lacks the adapter's Node is an environment fault naming that Node", context do
    missing = "starting adapter web-playwright: the run image has no Node 24 for the adapter web-playwright (looked under /opt/mise/installs/node)"

    start_agent(context.socket, fn connection ->
      body = missing <> "\n"
      :gen_tcp.send(connection, "HTTP/1.1 502 Bad Gateway\r\nContent-Type: text/plain\r\nContent-Length: #{byte_size(body)}\r\n\r\n#{body}")
    end)

    assert UiSessions.open_session(web_app(nil), options(context)) ==
             {:error, {:environment_fault, %{detail: "the host could not start the adapter (502): " <> missing}}}
  end

  test "an agent that ends its answer early or never answers is an environment fault", context do
    start_agent(context.socket, fn connection -> :gen_tcp.send(connection, "HTTP/1.1 400 Bad Request\r\nContent-Length: 100\r\n\r\nbad tree") end)
    assert {:error, {:environment_fault, %{detail: "the host could not start the adapter (400): bad tree"}}} = UiSessions.open_session(desktop_app(), options(context))

    File.rm!(context.socket)
    start_agent(context.socket, fn connection -> :gen_tcp.send(connection, "HTTP/1.1 503 Service Unavailable\r\n\r\n") end)
    assert {:error, {:environment_fault, %{detail: "the host could not start the adapter (503): "}}} = UiSessions.open_session(desktop_app(), options(context))

    File.rm!(context.socket)
    start_agent(context.socket, &:gen_tcp.close/1)

    assert {:error, {:environment_fault, %{detail: "the host agent did not answer the session request: it closed the connection before it answered"}}} =
             UiSessions.open_session(desktop_app(), options(context))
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

    assert {:error, {"adapter_fault", "the adapter speaks protocol 1; Symphony needs protocol 8: update the adapter"}} = UiSessions.open_session(desktop_app(), options(context))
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

    # Symphony's check of the places hands no picture over.
    assert %{"success" => true, "output" => checked} = UiSessions.check_places(pass, %{"product" => web_app().name, "places" => []})
    assert Jason.decode!(checked) == %{"checked" => []}
    refute_received {:evidence, _evidence}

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
    assert %{"output" => listed} = UiSessions.list_entries(pass, %{})
    assert %{"gap" => "ui_catalog_list"} = Jason.decode!(listed)
    assert %{evidence: ["runner-picture", "runner-tree"]} = UiSessions.pass_result(pass)
    assert UiSessions.evidence_directory(pass) == context.evidence
    GenServer.stop(pass)
  end

  test "a coding run's sessions list the ui_* tools without qa_verdict, and refuse a verdict", context do
    {:ok, pass} =
      UiSessions.start_link(
        manifest: %RepoManifest{version: 6, products: [web_app()]},
        workspace: context.root,
        evidence_directory: context.evidence,
        open_session: fn _product -> {:error, {"adapter_fault", "not opened"}} end,
        verdict: false
      )

    names = Enum.map(UiSessions.tools(pass), & &1["name"])
    assert "ui_look" in names and "ui_start_app" in names
    refute "qa_verdict" in names

    verdict = %{"verdict" => "pass", "summary" => "It works.", "steps" => [%{"name" => "Open", "status" => "pass"}]}
    assert %{"success" => false, "output" => refused} = UiSessions.call_tool(pass, "qa_verdict", verdict)
    assert %{"error" => %{"code" => "not_found", "detail" => detail}} = Jason.decode!(refused)
    assert detail =~ "not a QA result"
    assert %{verdict: nil} = UiSessions.pass_result(pass)
    GenServer.stop(pass)
  end

  test "a file named as evidence is kept once as it is, again when it was written again, and one that could not be kept is said", context do
    test = self()

    keep = fn evidence ->
      send(test, {:kept, Enum.map(evidence, &{&1.kind, &1.label})})
      if Enum.any?(evidence, &(&1.label == "refused.md")), do: [], else: for(%{kind: kind} <- evidence, kind != :note, do: "runner-#{kind}")
    end

    manifest = %RepoManifest{version: 6, products: [web_app()]}
    {:ok, pass} = UiSessions.start_link(manifest: manifest, workspace: context.root, evidence_directory: context.evidence, keep_evidence: keep)
    transcript = Path.join(context.evidence, "cli-transcript.md")
    for name <- ["cli-transcript.md", "refused.md"], do: File.write!(Path.join(context.evidence, name), "one")

    assert UiSessions.keep_files(pass, [transcript, "https://ci/7", "unknown.png"]) == %{kept: [transcript], refused: []}
    assert_received {:kept, [report: "cli-transcript.md"]}
    assert UiSessions.keep_files(pass, ["cli-transcript.md"]) == %{kept: ["cli-transcript.md"], refused: []}
    refute_received {:kept, _again}

    File.write!(transcript, "one, two")
    gone = Path.join(context.evidence, "gone.png")
    verdict = %{"verdict" => "pass", "steps" => [%{"name" => "Open", "status" => "pass", "evidence" => [transcript, gone]}]}
    assert %{"success" => true} = UiSessions.call_tool(pass, "qa_verdict", verdict)
    assert_received {:kept, [report: "cli-transcript.md"]}
    assert_received {:kept, [note: "gone.png, named as evidence, could not be kept: gone.png cannot be read: no such file or directory"]}
    assert %{verdict: %{"steps" => [%{"evidence" => ["cli-transcript.md", "gone.png"]}]}} = UiSessions.pass_result(pass)

    assert %{kept: [], refused: [{"refused.md", "the ticket could not keep it, as its note says"}]} = UiSessions.keep_files(pass, ["refused.md"])

    # Every tool that writes or takes a file names the folder to the agent.
    descriptions = inspect(UiSessions.tools(pass), limit: :infinity, printable_limit: :infinity)
    refute descriptions =~ "{{evidence_folder}}"
    assert descriptions =~ "Write a file in #{context.evidence}/"
    GenServer.stop(pass)
  end

  test "a file the ticket has is named as the ticket names it, and not told as lost, once it is gone or when it was kept from $TMPDIR", context do
    test = self()

    keep = fn evidence ->
      send(test, {:kept, Enum.map(evidence, &{&1.kind, &1.label})})
      for %{kind: kind} <- evidence, kind != :note, do: "runner-#{kind}"
    end

    manifest = %RepoManifest{version: 6, products: [web_app()]}
    {:ok, pass} = UiSessions.start_link(manifest: manifest, workspace: context.root, evidence_directory: context.evidence, keep_evidence: keep)
    gone = Path.join(context.evidence, "notes.md")
    temporary = Path.join(System.tmp_dir!(), "ui-sessions-kept-#{System.unique_integer([:positive])}.md")
    label = Path.basename(temporary)

    for path <- [gone, temporary] do
      File.write!(path, "one")
      assert %{"success" => true} = UiSessions.call_tool(pass, "ui_keep_file", %{"path" => path})
      File.rm!(path)
    end

    assert_received {:kept, [report: "notes.md"]}
    assert_received {:kept, [report: _temporary]}

    verdict = %{"verdict" => "pass", "steps" => [%{"name" => "Open", "status" => "pass", "evidence" => [gone, temporary]}]}
    assert %{"success" => true} = UiSessions.call_tool(pass, "qa_verdict", verdict)
    refute_received {:kept, _told_as_lost}
    assert %{verdict: %{"steps" => [%{"evidence" => ["notes.md", ^label]}]}} = UiSessions.pass_result(pass)
    assert UiSessions.keep_files(pass, [gone, temporary, label, "other.md"]) == %{kept: [gone, temporary, label], refused: []}

    # Asked which entries name no file, it only looks: a file is its path alone, in the folder or on the ticket.
    File.write!(Path.join(context.evidence, "look-1.png"), "png")
    named = [gone, temporary, label, "look-1.png", " #{Path.join(context.evidence, "look-1.png")} "]
    unnamed = ["look-1.png (the open list)", "#{gone} (its notes)", "look-2.png", "/etc/hosts", "", %{"path" => "look-1.png"}]
    assert UiSessions.entries_without_file(pass, named ++ unnamed) == unnamed
    refute_received {:kept, _nothing}

    # One whose file is there and cannot be read is not the one the ticket has.
    File.mkdir_p!(gone)
    assert %{kept: [], refused: [{"notes.md", _why}]} = UiSessions.keep_files(pass, [gone])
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

    test "is what the host agent answers: it looked and all is closed", context do
      assert end_answer(context, 200, ~s({"closed":true,"checked":true})) == :closed
    end

    test "a host that did not look is not taken for closed, and says why", context do
      assert end_answer(context, 200, ~s({"closed":true,"checked":false,"detail":"the agent started since"})) == {:not_checked, "the host did not look (the agent started since)"}
    end

    test "names what still runs", context do
      assert end_answer(context, 200, ~s|{"closed":false,"detail":"Symphony (pid 7) still running"}|) == {:not_closed, "on its host, Symphony (pid 7) still running"}
    end

    test "an agent older than the request did not check", context do
      assert {:not_checked, "the host agent is older than this runner" <> _rest} = end_answer(context, 404, "404 page not found")
    end

    test "an agent that refuses or is not there did not check", context do
      assert {:not_checked, "the host agent refused /run/ui-session/end (HTTP 500): boom"} = end_answer(context, 500, "boom")
      assert {:not_checked, "the host agent did not say: " <> _why} = UiSessions.end_pass(Path.join(context.root, "none.sock"), "run-7")
      assert UiSessions.end_pass(nil, "run-7") == :not_asked
    end

    test "an answer that is not JSON checked nothing", context do
      assert {:not_checked, "the host agent's answer to /run/ui-session/end could not be read"} = end_answer(context, 200, "<html>")
    end
  end

  describe "closing a pass" do
    # A pass on a fake adapter run on the host, its app started. `answers` overrides what the adapter answers by method.
    defp started_pass(context, answers, options) do
      test = self()

      answer = fn
        "hello", _params, state -> {{:result, FakeAdapter.hello()}, state}
        "resize", size, state -> {{:result, size}, state}
        method, _params, state -> {Map.get(answers, method, {:result, %{"state" => "running"}}), state}
      end

      fake = FakeAdapter.start(answer, nil)

      open_session = fn _product ->
        {:ok, session} = Session.open(fake.connect)
        {:ok, %{session: session, adapter: "web-fake", capabilities: Session.hello(session).capabilities, fetch_evidence: fn _name -> {:error, :enoent} end}}
      end

      options =
        Keyword.merge(
          [
            manifest: %RepoManifest{version: 6, products: [web_app()]},
            workspace: context.root,
            evidence_directory: context.evidence,
            open_session: open_session,
            keep_evidence: &send(test, {:kept, &1}),
            end_pass: fn ->
              send(test, :host_asked)
              :closed
            end,
            close_waits_ms: %{calling: 50, stopping: 50, asking_host: 50}
          ],
          options
        )

      {:ok, pass} = UiSessions.start(options)
      assert %{"success" => true} = UiSessions.call_tool(pass, "ui_start_app", %{"window" => %{"width" => 1280, "height" => 800}})
      {pass, options, fake}
    end

    defp kept do
      receive do
        {:kept, evidence} -> Enum.map(evidence, &{&1.kind, &1.label}) ++ kept()
      after
        0 -> []
      end
    end

    test "a tool call in progress is cut short, the host says what is left, and the pass keeps what it had come to", context do
      for {host_end, told} <- [
            {:closed, {:note, "Web did not stop when asked (its UI sessions were ended in the middle of a tool call); the host ended it and checked that it is gone"}},
            {{:not_closed, "App (pid 7)"}, {:fault, "Web: its UI sessions were ended in the middle of a tool call; App (pid 7)"}}
          ] do
        {pass, options, fake} = started_pass(context, %{"status" => :no_answer}, end_pass: fn -> host_end end)
        spawn(fn -> UiSessions.call_tool(pass, "ui_app_status", %{}) end)
        wait_for(fn -> List.last(FakeAdapter.calls(fake)) == {"status", %{}} end)
        result = UiSessions.close(pass, options)
        refute Process.alive?(pass)
        assert result.app_started
        assert length(result.faults) == if(elem(told, 0) == :fault, do: 1, else: 0)
        assert kept() == [told]
      end
    end

    test "a tool call in progress holds the pass's close for 5 seconds, not for as long as the call may take", context do
      {pass, options, fake} = started_pass(context, %{"status" => :no_answer}, [])
      spawn(fn -> UiSessions.call_tool(pass, "ui_app_status", %{}) end)
      wait_for(fn -> List.last(FakeAdapter.calls(fake)) == {"status", %{}} end)
      {took_us, _result} = :timer.tc(fn -> UiSessions.close(pass, Keyword.delete(options, :close_waits_ms)) end)
      assert_in_delta took_us / 1_000_000, 5, 3
    end

    test "a tool call that ends in time is let end, and the app is stopped", context do
      {pass, options, fake} =
        started_pass(context, %{"status" => {:later, 60, {:result, %{"state" => "running"}}}, "stop" => {:later, 60, {:result, %{"state" => "stopped"}}}},
          close_waits_ms: %{calling: 100, stopping: 100, asking_host: 50}
        )

      spawn(fn -> UiSessions.call_tool(pass, "ui_app_status", %{}) end)
      wait_for(fn -> List.last(FakeAdapter.calls(fake)) == {"status", %{}} end)
      assert %{faults: []} = UiSessions.close(pass, options)
      assert {"stop", %{}} = List.last(FakeAdapter.calls(fake))
      assert_received :host_asked
      assert kept() == []
    end

    test "apps that do not stop in time are the host's to end and say", context do
      {pass, options, _fake} = started_pass(context, %{"stop" => :no_answer}, [])
      assert %{faults: []} = UiSessions.close(pass, options)
      assert_received :host_asked
      assert [{:note, "Web did not stop when asked (its apps did not stop in time); the host" <> _rest}] = kept()
    end

    test "a host that does not answer in time has not checked", context do
      {pass, options, _fake} = started_pass(context, %{"stop" => {:result, %{"state" => "stopped"}}}, end_pass: fn -> Process.sleep(:infinity) end)
      assert %{faults: []} = UiSessions.close(pass, options)
      assert kept() == [{:note, "whether the app is closed was not checked: the host agent did not answer in time. No adapter said its app still runs"}]
    end

    test "two closers take one end, told once", context do
      test = self()

      end_pass = fn ->
        send(test, {:host_asked, self()})
        receive do: (:answer -> {:not_closed, "App (pid 7)"})
      end

      stops = %{"stop" => {:result, %{"state" => "stopped"}}}
      {pass, options, _fake} = started_pass(context, stops, end_pass: end_pass, close_waits_ms: %{})
      closers = for _closer <- 1..2, do: Task.async(fn -> UiSessions.close(pass, options) end)
      assert_receive {:host_asked, ^pass}
      wait_for(fn -> Enum.any?(elem(Process.info(pass, :messages), 1), &match?({:"$gen_call", _from, :close}, &1)) end)
      send(pass, :answer)
      assert [%{faults: [%{kind: "not_closed"}]} = ended, ended] = Task.await_many(closers)
      assert kept() == [{:fault, "Web: App (pid 7)"}]
      refute_received {:host_asked, _pass}
    end

    test "a pass whose owner is gone is ended the same way", context do
      owner = spawn(fn -> Process.sleep(:infinity) end)
      end_pass = fn -> {:not_closed, "App (pid 7)"} end
      {pass, _options, _fake} = started_pass(context, %{"stop" => {:result, %{"state" => "stopped"}}}, owner: owner, end_pass: end_pass)
      monitor = Process.monitor(pass)
      Process.exit(owner, :kill)
      assert_receive {:DOWN, ^monitor, :process, ^pass, :normal}, 5_000
      assert kept() == [{:fault, "Web: App (pid 7)"}]
    end

    test "a relayed session cut short as it opens is asked of the host", context do
      test = self()
      start_agent(context.socket, fn _connection -> Process.sleep(:infinity) end)
      options = options(context, manifest: %RepoManifest{version: 6, products: [desktop_app()]}, workspace: context.root, keep_evidence: &send(test, {:kept, &1}), close_waits_ms: %{calling: 20})
      options = Keyword.put(options, :pass_id, "run-7")
      end_pass = fn -> {:not_checked, "the host agent restarted"} end
      {:ok, pass} = UiSessions.start(Keyword.put(options, :end_pass, end_pass))
      spawn(fn -> UiSessions.start_app(pass, %{}) end)
      assert_receive {:session_request, _request}, 5_000
      assert %{app_started: false, faults: []} = UiSessions.close(pass, options)
      assert [{:note, "whether the app is closed was not checked: the pass: its UI sessions were ended in the middle of a tool call; the host agent restarted"}] = kept()
    end

    test "sessions that had ended before leave only what their host says", context do
      {pass, options, _fake} = started_pass(context, %{}, [])
      Process.exit(pass, :kill)
      wait_for(fn -> not Process.alive?(pass) end)
      had_ended = "the pass's UI sessions had ended before they were closed"
      assert %{verdict: nil, faults: []} = UiSessions.close(pass, options)
      assert kept() == []

      named = Keyword.put(options, :end_pass, fn -> {:not_closed, "App (pid 7)"} end)
      detail = "#{had_ended}: App (pid 7)"
      assert [%{kind: "not_closed", product: "the pass", detail: ^detail}] = UiSessions.close(pass, named).faults

      for {host_end, why} <- [{:not_asked, ""}, {{:not_checked, "no record"}, "; no record"}] do
        _fault = kept()
        assert %{faults: []} = UiSessions.close(pass, Keyword.put(options, :end_pass, fn -> host_end end))
        assert kept() == [{:note, "whether the app is closed was not checked: #{had_ended}#{why}"}]
      end
    end

    test "a process that told nothing of its pass is ended, and its host asked", context do
      {:ok, silent} = GenServer.start(__MODULE__.Silent, nil)
      test = self()
      assert %{verdict: nil, faults: []} = UiSessions.close(silent, agent_socket: context.socket, keep_evidence: &send(test, {:kept, &1}), close_waits_ms: %{calling: 20})
      refute Process.alive?(silent)
      assert [{:note, "whether the app is closed was not checked: its UI sessions were ended in the middle of a tool call"}] = kept()
    end

    defp wait_for(condition, tries \\ 500) do
      cond do
        condition.() -> :ok
        tries == 0 -> flunk("did not come")
        true -> Process.sleep(10) && wait_for(condition, tries - 1)
      end
    end
  end

  # Sessions that answer nothing, stuck as they start.
  defmodule Silent do
    use GenServer
    @impl true
    def init(state), do: {:ok, state}
    @impl true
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
