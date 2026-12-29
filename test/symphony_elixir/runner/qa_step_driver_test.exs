defmodule SymphonyElixir.Runner.QaStepDriverTest do
  # The stepped QA pass's driver on a host: the Mac driver's tools answered with the `ui_*` tools.
  use ExUnit.Case, async: true

  alias SymphonyElixir.PngFixture
  alias SymphonyElixir.RepoManifest
  alias SymphonyElixir.RepoManifest.{Product, Toolchain}
  alias SymphonyElixir.RepoManifest.Product.{App, Ui}
  alias SymphonyElixir.Runner.{QaStepDriver, UiSessions}
  alias SymphonyElixir.UiDriver.{FakeAdapter, Session}
  alias SymphonyElixir.UiDriver.FakeAdapter.FixtureApp

  # A pass's sessions as `UiSessions` answers: each tool's results from `answers` (a list is one
  # per call, the last one repeating), every call sent to the test as `{:ui, label, kept?, name, arguments}`
  # (`draw_entries` as `ui_catalog_draw`).
  # As there, the catalog's tools answer no_session while no app is started, unless its own program answers
  # (`by_program: true`).
  defmodule FakeSessions do
    use GenServer

    def start(label, answers, directory, options \\ []) do
      GenServer.start(__MODULE__, %{label: label, answers: answers, directory: directory, test: self(), started?: false, by_program?: Keyword.get(options, :by_program, false)})
    end

    @impl true
    def init(state), do: {:ok, state}

    @impl true
    def handle_call(:evidence_directory, _from, state), do: {:reply, state.directory, state}

    def handle_call(:pass_result, _from, state), do: {:reply, %{faults: []}, state}

    def handle_call(:close, _from, state) do
      send(state.test, {:ui, state.label, false, "close", %{}})
      {:stop, :normal, %{faults: []}, state}
    end

    def handle_call({:keep_files, entries}, _from, state), do: {:reply, %{kept: [], refused: Enum.map(entries, &{&1, "no such file or directory"})}, state}

    def handle_call({:entries_without_file, entries}, _from, state), do: {:reply, entries, state}

    def handle_call({:call_tool, name, arguments}, _from, state), do: answer(state, true, name, arguments)
    def handle_call({:start_app, arguments}, _from, state), do: answer(state, :left_to_app, "ui_start_app", arguments)
    def handle_call({:call_tool_unkept, name, arguments}, _from, state), do: answer(state, false, name, arguments)
    def handle_call({:open_place, arguments}, _from, state), do: answer(state, true, "open_place", arguments)
    def handle_call({:check_places, arguments}, _from, state), do: answer(state, false, "check_places", arguments)
    def handle_call({:list_entries, arguments}, _from, state), do: answer(state, false, "ui_catalog_list", arguments)
    def handle_call({:draw_entries, arguments}, _from, state), do: answer(state, false, "ui_catalog_draw", arguments)

    defp answer(%{started?: false, by_program?: false} = state, kept?, "ui_catalog_" <> _rest = name, arguments) do
      send(state.test, {:ui, state.label, kept?, name, arguments})
      {:reply, encode({:error, "no_session", "No app is started in this pass: call {{tool:ui_start_app}} first."}), state}
    end

    defp answer(state, kept?, name, arguments) do
      send(state.test, {:ui, state.label, kept?, name, arguments})

      {result, answers} =
        case Map.get(state.answers, name, {:ok, %{}}) do
          [one] -> {one, state.answers}
          [one | rest] -> {one, Map.put(state.answers, name, rest)}
          one -> {one, state.answers}
        end

      started? = if name in ~w(ui_start_app ui_stop_app), do: name == "ui_start_app" and match?({:ok, _started}, result), else: state.started?
      {:reply, encode(result), %{state | answers: answers, started?: started?}}
    end

    defp encode({:ok, result}), do: %{"output" => Jason.encode!(result), "success" => true}
    defp encode({:error, code, detail}), do: %{"output" => Jason.encode!(%{"error" => %{"code" => code, "detail" => detail}}), "success" => false}
    defp encode({:fault, fault}), do: %{"output" => Jason.encode!(%{"environment_fault" => fault}), "success" => true}
    defp encode({:gap, gap}), do: %{"output" => Jason.encode!(gap), "success" => true}
    defp encode({:raw, raw}), do: raw
  end

  setup do
    root = Path.join(System.tmp_dir!(), "qa-step-driver-#{System.unique_integer([:positive])}")
    workspace = Path.join(root, "workspace")
    File.mkdir_p!(workspace)
    on_exit(fn -> File.rm_rf(root) end)
    %{root: root, workspace: workspace}
  end

  defp driver(ctx, answers, options \\ []) do
    directory = Path.join(ctx.root, "head-evidence")
    File.mkdir_p!(directory)
    {:ok, sessions} = FakeSessions.start(:head, answers, directory, by_program: Keyword.get(options, :catalog_needs_no_app?, false))

    options =
      Keyword.merge(
        [
          ui_sessions: sessions,
          target: {1400, 900},
          appearance: "dark",
          workspace: ctx.workspace,
          open_base: fn _checkout, _manifest -> {:error, :no_base} end
        ],
        options
      )

    {:ok, driver} = QaStepDriver.start_link(options)
    driver
  end

  test "the files a step names are the pass's to keep, and the ones it could not keep come back with why", ctx do
    assert QaStepDriver.keep_files(driver(ctx, %{}), ["gone.png"]) == %{kept: [], refused: [{"gone.png", "no such file or directory"}]}
    assert QaStepDriver.entries_without_file(driver(ctx, %{}), ["gone.png"]) == ["gone.png"]
  end

  defp calls, do: calls([])

  defp calls(acc) do
    receive do
      {:ui, label, kept?, name, arguments} -> calls([{label, kept?, name, arguments} | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  describe "the Mac driver's tools" do
    test "a build starts the app at the QA target once, then stops it; a start that fails is the build's failure", ctx do
      driver = driver(ctx, %{"ui_start_app" => [{:ok, %{"state" => "running"}}, {:error, "app_not_started", "the build failed: exit 65"}]}, product: "Symphony.app")

      assert QaStepDriver.call_tool(driver, "qa_build", %{}) == {:ok, %{"exit_status" => 0, "output" => "Symphony built the change's app and started it once."}}
      at_target = %{"product" => "Symphony.app", "window" => %{"width" => 1400, "height" => 900}, "settings" => %{"appearance" => "dark"}}
      assert [{:head, true, "ui_start_app", ^at_target}, {:head, true, "ui_stop_app", %{}}] = calls()
      assert QaStepDriver.launched_pids(driver) == []

      assert QaStepDriver.call_tool(driver, "qa_build", %{}) == {:ok, %{"exit_status" => 1, "output" => "app_not_started: the build failed: exit 65"}}
      # What the failed start may have started is stopped too.
      assert [{:head, true, "ui_start_app", _arguments}, {:head, true, "ui_stop_app", %{}}] = calls()
    end

    test "a build whose adapter closes its stream at hello leaves no process of the app environment it started, and its port binds again", ctx do
      {:ok, listener} = :gen_tcp.listen(0, ip: {127, 0, 0, 1})
      {:ok, port} = :inet.port(listener)
      :gen_tcp.close(listener)

      serve = "echo $$ > server.pid; exec python3 -m http.server #{port} --bind 127.0.0.1 > /dev/null 2>&1"
      app = %App{start: %{"run" => serve, "source" => "test"}, foreground: true, ready: "http://127.0.0.1:#{port}/"}
      ui = %Ui{target: %{base_url: "http://127.0.0.1:#{port}"}}
      product = %Product{name: "Symphony server", kind: :frontend, platform: :web, app: app, ui: ui}
      manifest = %RepoManifest{version: 6, toolchains: [%Toolchain{host: :linux}], products: [product]}
      # What `UiSessions.open_session/2` answers when the adapter closed its stream at hello.
      gone = fn _product -> {:error, {"adapter_fault", "the adapter ended before it answered hello: the adapter closed its stream"}} end

      {:ok, sessions} =
        UiSessions.start_link(
          manifest: manifest,
          workspace: ctx.workspace,
          evidence_directory: Path.join(ctx.root, "evidence"),
          open_session: gone,
          app_options: [records_dir: Path.join(ctx.root, "records"), ready_timeout_ms: 10_000]
        )

      no_base = fn _checkout, _manifest -> {:error, :no_base} end
      options = [ui_sessions: sessions, target: {1400, 900}, appearance: "dark", workspace: ctx.workspace]
      options = Keyword.merge(options, launch_settings: [], open_base: no_base)
      {:ok, driver} = QaStepDriver.start_link(options)

      assert {:ok, %{"exit_status" => 1, "output" => "adapter_fault: " <> _detail}} = QaStepDriver.call_tool(driver, "qa_build", %{})
      pid = ctx.workspace |> Path.join("server.pid") |> File.read!() |> String.trim()
      refute match?({_output, 0}, System.cmd("kill", ["-0", "--", "-#{pid}"], stderr_to_stdout: true))
      assert {:ok, listener} = :gen_tcp.listen(port, ip: {127, 0, 0, 1}, reuseaddr: true)
      :gen_tcp.close(listener)
    end

    test "a launch hands on the app that runs in the same settings, and starts any other anew, counting the starts", ctx do
      running = {:ok, %{"state" => "running"}}
      other = {:error, "app_running", "it runs in other launch settings"}
      starts = [running, {:ok, %{"state" => "running", "reused" => true}}, other, running, {:error, "timeout", "no answer"}, running, running]
      answers = %{"ui_app_status" => [{:error, "no_session", "none"}, running], "ui_start_app" => starts}
      driver = driver(ctx, answers, launch_settings: ~w(environment api_fixtures page))

      arguments = %{"environment" => "fixture", "api_fixtures" => "macos/Tests/Fixtures/x", "page" => "inbox", "ticket" => ""}
      assert QaStepDriver.call_tool(driver, "qa_launch_app", arguments) == {:ok, %{"pid" => 1, "root" => 1, "environment" => "fixture"}}

      assert [
               {:head, true, "ui_app_status", %{}},
               {:head, true, "ui_stop_app", %{}},
               {:head, true, "ui_start_app",
                %{"settings" => %{"environment" => "fixture", "api_fixtures" => "macos/Tests/Fixtures/x", "page" => "inbox"}, "window" => %{"width" => 1400, "height" => 900}}}
             ] = calls()

      assert QaStepDriver.launched_pids(driver) == [1]
      assert QaStepDriver.running_pids(driver) == [1]

      # The same start, at another size: the app that runs.
      setting = %{"width" => 800, "height" => 600}
      assert QaStepDriver.call_tool(driver, "qa_launch_app", Map.put(arguments, "window", setting)) == {:ok, %{"pid" => 1, "root" => 1, "environment" => "fixture", "reused" => true}}
      assert [{:head, true, "ui_app_status", _}, {:head, true, "ui_app_status", _}, {:head, true, "ui_start_app", %{"window" => ^setting}}] = calls()

      # Other settings: another app.
      assert QaStepDriver.call_tool(driver, "qa_launch_app", %{}) == {:ok, %{"pid" => 2, "root" => 1}}
      assert ["ui_app_status", "ui_start_app", "ui_stop_app", "ui_start_app"] = for({:head, true, name, _arguments} <- calls(), do: name)

      # One that should have been handed on and could not be: the launch says why.
      assert QaStepDriver.call_tool(driver, "qa_launch_app", %{}) == {:ok, %{"pid" => 3, "root" => 1, "not_reused" => "timeout: no answer"}}
      _calls = calls()

      # Asked for a fresh one, whatever runs.
      assert QaStepDriver.call_tool(driver, "qa_launch_app", %{"fresh" => true}) == {:ok, %{"pid" => 4, "root" => 1}}
      assert [{:head, true, "ui_stop_app", %{}}, {:head, true, "ui_start_app", %{"settings" => settings}}] = calls()
      assert settings == %{}

      # An app with no window of its own is started with none, and its catalog drawn at no width.
      phone = driver(ctx, %{}, target: nil)
      assert {:ok, %{"pid" => 1}} = QaStepDriver.call_tool(phone, "qa_launch_app", %{})
      assert {:head, true, "ui_start_app", started} = List.last(calls())
      refute Map.has_key?(started, "window")
    end

    test "a launch that names a setting the app does not declare is refused by name, and nothing is started", ctx do
      driver = driver(ctx, %{}, launch_settings: ~w(data page))

      assert QaStepDriver.call_tool(driver, "qa_launch_app", %{"data" => "shop", "api_fixtures" => "shop", "appearance" => nil}) ==
               {:error, {:qa_tool, "setting_not_declared", "the app declares no launch setting `api_fixtures`, so it was not started: it takes `data`, `page`"}}

      none = driver(ctx, %{}, launch_settings: [])
      assert {:error, {:qa_tool, "setting_not_declared", why}} = QaStepDriver.call_tool(none, "qa_launch_app", %{"data" => "shop"})
      assert why == "the app declares no launch setting `data`, so it was not started"
      assert calls() == []
    end

    test "an app that could not be handed on, and does not start anew either, fails the launch with both reasons", ctx do
      starts = [{:error, "timeout", "no answer"}, {:error, "app_not_started", "port taken"}]
      driver = driver(ctx, %{"ui_app_status" => [{:ok, %{"state" => "running"}}], "ui_start_app" => starts})

      assert QaStepDriver.call_tool(driver, "qa_launch_app", %{}) ==
               {:error, {:qa_tool, "app_not_started", "port taken (the app that ran before it: timeout: no answer)"}}
    end

    test "a catalog served beside the product is started in its place, in its own launch settings, and the product after it", ctx do
      answers = %{"ui_start_app" => [{:ok, %{"state" => "running"}}, {:error, "app_running", "site is running"}, {:ok, %{"state" => "running"}}], "ui_app_status" => {:ok, %{"state" => "running"}}}
      beside = %{"gallery" => %{launch_settings: [], left_to_app: []}}
      driver = driver(ctx, answers, product: "site", launch_settings: ["appearance", "page"], catalog_apps: beside)
      window = %{"width" => 1400, "height" => 900}

      assert {:ok, %{"pid" => 1}} = QaStepDriver.call_tool(driver, "qa_launch_app", %{"page" => "home"})
      calls()
      assert {:ok, %{"pid" => 2} = launched} = QaStepDriver.call_tool(driver, "qa_launch_app", %{"product" => "gallery"})
      refute Map.has_key?(launched, "not_reused")
      # The site's appearance is none of the gallery's settings; it is started once the site is stopped.
      in_gallery = %{"product" => "gallery", "window" => window, "settings" => %{}}
      assert [{_, _, "ui_app_status", _}, {_, _, "ui_start_app", ^in_gallery}, {_, _, "ui_stop_app", _}, {_, _, "ui_start_app", ^in_gallery}] = calls()

      assert {:error, {:qa_tool, "setting_not_declared", _detail}} = QaStepDriver.call_tool(driver, "qa_launch_app", %{"product" => "gallery", "page" => "home"})
      assert {:ok, _launched} = QaStepDriver.call_tool(driver, "qa_launch_app", %{"page" => "home", "fresh" => true})
      in_site = %{"product" => "site", "window" => window, "settings" => %{"appearance" => "dark", "page" => "home"}}
      assert {_, _, "ui_start_app", ^in_site} = List.last(calls())
    end

    # A launch on the pass's own sessions, over a fake adapter that serves `fixture`'s app.
    defp launches_over_sessions(ctx, fixture \\ []) do
      evidence = Path.join(ctx.root, "evidence")
      adapter = FixtureApp.start([evidence_directory: evidence] ++ fixture)
      effect = %{env: %{}, arguments: ["--page", "{value}"], route: nil, local_storage: %{}}
      none = %{env: %{}, arguments: [], route: nil, local_storage: %{}}

      settings = %{
        "page" => %{description: "The page", values: nil, pattern: "[a-z]+", directory: nil, effect: effect},
        "appearance" => %{description: "Light or dark", values: %{"light" => none, "dark" => none}, pattern: nil, directory: nil, effect: nil}
      }

      ui = %Ui{target: %{base_url: "http://fixture.test", test_id_attribute: "data-cy"}, launch_settings: settings}
      product = %Product{name: "Web", kind: :frontend, platform: :web, ui: ui}

      open_session = fn _product ->
        {:ok, session} = Session.open(adapter.connect)
        {:ok, %{session: session, adapter: "web-fake", capabilities: Session.hello(session).capabilities}}
      end

      manifest = %RepoManifest{version: 6, toolchains: [%Toolchain{host: :linux}], products: [product]}
      options = [manifest: manifest, workspace: ctx.workspace, evidence_directory: evidence, open_session: open_session]
      {:ok, sessions} = UiSessions.start_link([wait_poll_ms: 10, redraw_wait_ms: 60] ++ options)
      no_base = fn _checkout, _manifest -> {:error, :no_base} end
      options = [ui_sessions: sessions, target: {1400, 900}, appearance: "dark", workspace: ctx.workspace]
      {:ok, driver} = QaStepDriver.start_link([open_base: no_base] ++ options)
      on_exit(fn -> if Process.alive?(sessions), do: UiSessions.close(sessions) end)
      %{adapter: adapter, sessions: sessions, launch: fn arguments -> QaStepDriver.call_tool(driver, "qa_launch_app", arguments) end}
    end

    test "an app that reads its appearance only at its launch fails by name each time it is handed on in the other one", ctx do
      %{launch: launch} = launches_over_sessions(ctx, follows_appearance: false)
      assert {:ok, %{"pid" => 1}} = launch.(%{"page" => "home", "appearance" => "light"})

      for {appearance, pid, before} <- [{"dark", 2, "light"}, {"light", 3, "dark"}] do
        assert {:ok, %{"pid" => ^pid, "app_failure" => why} = launched} = launch.(%{"page" => "home", "appearance" => appearance})
        assert why =~ "Web was switched to #{appearance}, and 60 ms later its window looks as it did in #{before}"
        refute Map.has_key?(launched, "reused")
      end
    end

    test "what a step changed that a start does not set again has the next step's app launched anew, and its own appearance put back", ctx do
      %{adapter: adapter, sessions: sessions, launch: launch} = launches_over_sessions(ctx)
      page = %{"page" => "home", "appearance" => "light"}
      assert {:ok, %{"pid" => 1}} = launch.(page)

      changes = [
        {"ui_device", %{"rotation" => "landscape"}},
        {"ui_device", %{"font_scale" => 2}},
        {"ui_appearance", %{"mode" => "light", "reduced_motion" => true}}
      ]

      for {{tool, change}, pid} <- Enum.with_index(changes, 2) do
        _changed = UiSessions.call_tool(sessions, tool, change)
        assert {:ok, %{"pid" => ^pid} = launched} = launch.(page)
        refute Map.has_key?(launched, "reused")
        assert {:ok, %{"pid" => ^pid, "reused" => true}} = launch.(page)
      end

      assert Enum.count(FakeAdapter.calls(adapter), &(elem(&1, 0) == "start")) == 4
    end

    test "over the pass's own sessions, the same process serves two launches until a setting differs or it ends", ctx do
      %{adapter: adapter, launch: launched} = launches_over_sessions(ctx)

      launch = fn arguments ->
        {:ok, launched} = launched.(arguments)
        {launched["pid"], launched["reused"] == true}
      end

      starts = fn -> Enum.count(FakeAdapter.calls(adapter), &(elem(&1, 0) == "start")) end
      assert launch.(%{"page" => "home"}) == {1, false}
      assert launch.(%{"page" => "home"}) == {1, true}
      assert launch.(%{"page" => "home", "appearance" => "light", "window" => %{"width" => 800, "height" => 600}}) == {1, true}
      assert starts.() == 1

      assert launch.(%{"page" => "inbox"}) == {2, false}
      FakeAdapter.close(adapter)
      assert launch.(%{"page" => "inbox"}) == {3, false}
      assert launch.(%{"page" => "inbox", "fresh" => true}) == {4, false}
      assert starts.() == 4
    end

    test "what no check names is left to the app, and the start's record says so", ctx do
      driver = driver(ctx, %{}, target: nil, appearance: nil, left_to_app: [:window, :appearance])
      note = "No check of the plan names a window size or an appearance, so the app opened as it does by itself."

      assert {:ok, %{"exit_status" => 0, "output" => built}} = QaStepDriver.call_tool(driver, "qa_build", %{})
      assert built =~ note
      assert [{:head, :left_to_app, "ui_start_app", %{"settings" => settings} = started}, {:head, true, "ui_stop_app", %{}}] = calls()
      assert settings == %{}
      refute Map.has_key?(started, "window")

      assert {:ok, %{"opening_note" => ^note}} = QaStepDriver.call_tool(driver, "qa_launch_app", %{})
      named = %{"window" => %{"width" => 800, "height" => 600}, "appearance" => "light"}
      assert {:ok, launched} = QaStepDriver.call_tool(driver, "qa_launch_app", named)
      refute Map.has_key?(launched, "opening_note")
    end

    test "a launch that fails answers the tool's error, with no app running", ctx do
      driver = driver(ctx, %{"ui_start_app" => {:fault, %{"detail" => "no desktop session"}}})

      assert QaStepDriver.call_tool(driver, "qa_launch_app", %{}) == {:error, {:qa_tool, "environment_fault", "no desktop session"}}
      gap = driver(ctx, %{"ui_start_app" => {:gap, %{"gap" => "ui_start_app", "reason" => "no desktop"}}})
      assert QaStepDriver.call_tool(gap, "qa_launch_app", %{}) == {:error, {:qa_tool, "gap", "ui_start_app: no desktop"}}
      # A fault that names no detail is said whole.
      other = driver(ctx, %{"ui_start_app" => {:fault, %{"code" => "no_display"}}})
      assert QaStepDriver.call_tool(other, "qa_launch_app", %{}) == {:error, {:qa_tool, "environment_fault", ~s({"code":"no_display"})}}
      assert QaStepDriver.launched_pids(driver) == []
      assert QaStepDriver.running_pids(driver) == []
    end

    test "a check is healthy while the app runs; else its detail and crash reports are the problems", ctx do
      statuses = [
        {:ok, %{"state" => "running"}},
        {:ok, %{"state" => "crashed", "detail" => "exited with status 1", "crash_reports" => ["crash.ips"]}},
        # A QA tool's answer names the tool to call next by its marker.
        {:error, "no_session", "No app is started: call {{tool:ui_start_app}} first."}
      ]

      driver = driver(ctx, %{"ui_app_status" => statuses})

      assert QaStepDriver.call_tool(driver, "qa_check_app", %{"page" => "launch"}) == {:ok, %{"healthy" => true, "problems" => [], "state" => "running"}}

      assert QaStepDriver.call_tool(driver, "qa_check_app", %{}) ==
               {:ok, %{"healthy" => false, "problems" => ["exited with status 1", "crash.ips"], "state" => "crashed"}}

      # Symphony's own call reads it by the name Symphony defines the tool under: what it keeps is
      # for the pass's record.
      assert QaStepDriver.call_tool(driver, "qa_check_app", %{}) == {:error, {:qa_tool, "no_session", "No app is started: call ui_start_app first."}}
    end

    test "a quit stops the app, whatever it answers", ctx do
      driver = driver(ctx, %{"ui_stop_app" => [{:ok, %{}}, {:ok, %{"stopped" => ["Symphony.app"]}}, {:error, "tool_failed", "boom"}]})
      {:ok, _launched} = QaStepDriver.call_tool(driver, "qa_launch_app", %{})

      assert QaStepDriver.call_tool(driver, "qa_quit_app", %{"pid" => 1}) == {:ok, %{"quit" => true, "output" => ~s({"stopped":["Symphony.app"]})}}
      assert QaStepDriver.launched_pids(driver) == []
      assert QaStepDriver.running_pids(driver) == []
      assert QaStepDriver.call_tool(driver, "qa_quit_app", %{}) == {:error, {:qa_tool, "tool_failed", "boom"}}
    end

    test "the gallery lists the catalog's components with their states", ctx do
      entries = [%{"component" => "Button", "states" => ["default", "hover"]}, %{"component" => "Card"}, %{"name" => "not a component"}]
      driver = driver(ctx, %{"ui_catalog_list" => [{:ok, %{"entries" => entries}}, {:error, "adapter_fault", "crashed"}]})

      assert QaStepDriver.call_tool(driver, "qa_gallery", %{}) ==
               {:ok,
                %{
                  "entries" => [
                    %{"id" => "Button", "variations" => ["default", "hover"], "kind" => "component"},
                    %{"id" => "Card", "variations" => ["default"], "kind" => "component"}
                  ]
                }}

      # The catalog is read from an app of its own, whatever ran or did not, and none is left.
      assert ["ui_stop_app", "ui_start_app", "ui_catalog_list", "ui_stop_app"] = for({:head, false, name, _arguments} <- calls(), do: name)
      assert QaStepDriver.call_tool(driver, "qa_gallery", nil) == {:error, {:qa_tool, "adapter_fault", "crashed"}}
      assert List.last(calls()) == {:head, false, "ui_stop_app", %{}}
      assert QaStepDriver.launched_pids(driver) == []
    end

    test "on a manifest with 2 UI products, the build, the launch and the gallery name the pass's product", ctx do
      list = {:ok, %{"entries" => [%{"component" => "Button"}]}}
      driver = driver(ctx, %{"ui_catalog_list" => list}, product: "Symphony.app", launch_settings: ~w(page))

      assert {:ok, %{"exit_status" => 0}} = QaStepDriver.call_tool(driver, "qa_build", %{})
      assert [{:head, true, "ui_start_app", %{"product" => "Symphony.app"} = build}, {:head, true, "ui_stop_app", %{}}] = calls()
      assert build["settings"] == %{}

      assert {:ok, %{"pid" => 1}} = QaStepDriver.call_tool(driver, "qa_launch_app", %{"page" => "home"})
      assert [_status, {:head, true, "ui_stop_app", %{}}, {:head, true, "ui_start_app", %{"product" => "Symphony.app", "settings" => %{"page" => "home"}}}] = calls()

      assert {:ok, %{"entries" => [%{"id" => "Button"}]}} = QaStepDriver.call_tool(driver, "qa_gallery", %{})
      assert {:head, false, "ui_catalog_list", %{"product" => "Symphony.app"}} in calls()
    end

    test "a step's place is opened by the sessions, whatever else the call names", ctx do
      driver = driver(ctx, %{"open_place" => {:ok, %{"opened" => %{"place" => "home"}}}})
      assert QaStepDriver.call_tool(driver, "qa_open_place", %{"place" => "home", "params" => %{}, "page" => "x"}) == {:ok, %{"opened" => %{"place" => "home"}}}
      assert_received {:ui, :head, true, "open_place", %{"place" => "home", "params" => %{}} = asked}
      refute Map.has_key?(asked, "page")
    end

    test "the places the change reaches are checked at the QA target on starts of their own; none reached starts nothing", ctx do
      git = fn
        "git", arguments, _directory ->
          cond do
            "merge-base" in arguments -> {"abc\n", 0}
            "diff" in arguments -> {"macos/Home.swift\n", 0}
            "show" in arguments -> {"not: [a manifest", 0}
          end
      end

      test = self()
      reached = fn files, base -> send(test, {:reached, files, base}) && ["home"] end
      checked = %{"checked" => [%{"place" => "home"}]}
      driver = driver(ctx, %{"check_places" => {:ok, checked}}, command: git, product: "app", places_reached: reached)
      assert QaStepDriver.call_tool(driver, "qa_check_places", %{}) == {:ok, checked}
      assert_received {:reached, ["macos/Home.swift"], nil}
      assert_received {:ui, :head, false, "check_places", asked}
      assert %{"product" => "app", "places" => ["home"], "settings" => %{"appearance" => "dark"}} = asked
      assert asked["window"] == %{"width" => 1400, "height" => 900}
      assert_received {:ui, :head, false, "ui_stop_app", %{}}

      none = driver(ctx, %{}, command: git, places_reached: fn _files, _base -> [] end)
      assert QaStepDriver.call_tool(none, "qa_check_places", %{}) == {:ok, %{"checked" => []}}
      assert QaStepDriver.call_tool(none, "qa_reached_places", %{}) == {:ok, %{"places" => []}}
      assert QaStepDriver.call_tool(driver, "qa_reached_places", %{}) == {:ok, %{"places" => ["home"]}}
      refute_received {:ui, :head, false, "check_places", _arguments}

      broken = driver(ctx, %{}, command: fn "git", _arguments, _directory -> {"fatal: no base\n", 128} end)
      # A driver told of no places reaches none.
      assert QaStepDriver.call_tool(driver(ctx, %{}, command: git), "qa_check_places", %{}) == {:ok, %{"checked" => []}}

      assert {:error, {:qa_tool, "qa_places_failed", detail}} = QaStepDriver.call_tool(broken, "qa_check_places", %{})
      assert detail =~ "what the change reaches could not be read (git merge-base): fatal: no base"
      assert {:error, {:qa_tool, "qa_places_failed", ^detail}} = QaStepDriver.call_tool(broken, "qa_reached_places", %{})
    end

    test "any other tool is not a host's, and an answer the driver cannot read is a failed call", ctx do
      driver = driver(ctx, %{"ui_app_status" => {:raw, %{"output" => "not json", "success" => false}}})

      assert QaStepDriver.call_tool(driver, "qa_screenshot", %{}) == {:error, {:qa_tool, "qa_tool_unavailable", "qa_screenshot is not a tool of a pass on a host"}}
      assert QaStepDriver.call_tool(driver, "qa_check_app", %{}) == {:error, {:qa_tool, "tool_failed", "not json"}}
      assert QaStepDriver.call_tool(driver, "qa_launch_app", %{}) == {:ok, %{"pid" => 1, "root" => 1}}
      assert QaStepDriver.running_pids(driver) == []
    end
  end

  describe "gallery_changes/1" do
    defp png(pixel), do: PngFixture.encode(1, 1, pixel, 2)

    # A draw answers each entry's picture, written under the sessions' directory; one with no bytes is not there.
    defp drawing(directory, pictures) do
      File.mkdir_p!(directory)
      for {name, bytes} <- pictures, bytes, do: File.write!(Path.join(directory, name), bytes)
      {:ok, %{"drawn" => for({name, _bytes} <- pictures, do: %{"pictures" => [name]})}}
    end

    defp entry(component, state, appearance), do: %{"component" => component, "state" => state, "appearance" => appearance}

    test "draws every entry and state of the change and of its base, unkept, and saves the pictures that changed or are new", ctx do
      head_dir = Path.join(ctx.root, "head-evidence")
      base_dir = Path.join(ctx.root, "base-evidence")
      red = png(<<255, 0, 0, 255>>)
      # The same pixels written again (another compression) are the same picture.
      red_again = PngFixture.encode(1, 1, <<255, 0, 0, 255>>, 1)
      blue = png(<<0, 0, 255, 255>>)

      head_answers = %{
        "ui_catalog_list" => {:ok, %{"entries" => [%{"component" => "Button", "states" => ["default", "Hover State"]}, %{"component" => "New"}]}},
        "ui_catalog_draw" => drawing(head_dir, [{"h1.png", red}, {"h2.png", red}, {"h3.png", blue}])
      }

      base_answers = %{
        "ui_catalog_list" => {:ok, %{"entries" => [%{"component" => "Button", "states" => ["default", "Hover State"]}, %{"component" => "Gone"}]}},
        "ui_catalog_draw" => drawing(base_dir, [{"b1.png", red_again}, {"b2.png", blue}, {"b3.png", red}])
      }

      test = self()
      shown = git_with_base(manifest_drawn_with([]), "base1234567890abc")

      command = fn
        "git", ["merge-base", "origin/dev", "HEAD"], _dir -> {"base1234567890abc\n", 0}
        "git", ["worktree", "add", "--force", "--detach", checkout, "base1234567890abc"], _dir -> send(test, {:checkout, checkout}) && {"", 0}
        "git", ["worktree", "remove", "--force", _checkout], _dir -> {"", 0}
        "git", ["ls-tree" | _] = arguments, directory -> shown.("git", arguments, directory)
        "git", ["show" | _] = arguments, directory -> shown.("git", arguments, directory)
      end

      open_base = fn checkout, _manifest ->
        send(test, {:open_base, checkout})
        FakeSessions.start(:base, base_answers, base_dir)
      end

      options = [base_branch: "dev", command: command, open_base: open_base, product: "mac-app"]
      driver = driver(ctx, head_answers, options)

      assert {:ok, changes} = QaStepDriver.gallery_changes(driver)
      assert {base_pictures, changes} = Map.pop(changes, "base_pictures")
      assert base_pictures == %{"drawn" => %{"pictures" => 3, "not_kept" => "this pass has no store of them", "seconds" => 0}}
      assert {0, changes} = Map.pop(changes, "change_seconds")
      assert {"this pass has no store of them", changes} = Map.pop(changes, "change_not_kept")

      assert changes == %{
               "base" => "base1234567890abc",
               "appearances" => ["dark"],
               "sizes" => [%{"name" => nil, "width" => 1400}],
               "changed" => ["button-hover-state-1.png"],
               "new" => ["new-default-1.png"],
               "removed" => ["gone-default-1.png"],
               "same" => ["button-default-1.png"],
               "left_out" => 0,
               "files" => for(name <- ["button-hover-state-1.png", "new-default-1.png"], do: Path.join([ctx.root, "head-evidence", "gallery", name]))
             }

      checkout = ctx.workspace <> ".qa-base"
      assert_received {:checkout, ^checkout}
      assert_received {:open_base, ^checkout}
      assert File.read!(Path.join(ctx.root, "head-evidence/gallery/new-default-1.png")) == blue

      recorded = calls()
      # Nothing Symphony drew is kept as the pass's evidence.
      assert Enum.all?(recorded, fn {_label, kept?, _name, _arguments} -> not kept? end)
      # Each side's catalog is drawn whole by one call.
      asked = [entry("Button", "default", "dark"), entry("Button", "Hover State", "dark"), entry("New", "default", "dark")]
      assert [%{"width" => 1400, "entries" => ^asked}] = for({:head, false, "ui_catalog_draw", arguments} <- recorded, do: arguments)
      at_target = %{"product" => "mac-app", "window" => %{"width" => 1400, "height" => 900}, "settings" => %{"appearance" => "dark"}}
      assert {:base, false, "ui_start_app", at_target} in recorded
      # Both catalogs are listed on the pass's product, the change's and the base's.
      assert {:head, false, "ui_catalog_list", %{"product" => "mac-app"}} in recorded
      assert {:base, false, "ui_catalog_list", %{"product" => "mac-app"}} in recorded
      assert {:base, false, "close", %{}} in recorded
      # The change's app is gone before the base's starts, and the base's before it is started to be drawn: they hold
      # one desktop in turn.
      in_turn = recorded |> Enum.chunk_by(&elem(&1, 0)) |> Enum.map(fn [{label, _, _, _} | _] = calls -> {label, for({_, _, "ui_" <> _ = name, _} <- calls, do: name)} end)

      assert [
               {:head, ["ui_stop_app", "ui_start_app", "ui_catalog_list", "ui_stop_app"]},
               {:base, ["ui_start_app", "ui_catalog_list", "ui_catalog_draw"]},
               {:head, ["ui_stop_app", "ui_start_app", "ui_catalog_draw", "ui_stop_app"]}
             ] = in_turn
    end

    test "with no appearance named by a check, draws every entry in each one the app declares, head and base alike", ctx do
      red = png(<<255, 0, 0, 255>>)
      blue = png(<<0, 0, 255, 255>>)
      list = {:ok, %{"entries" => [%{"component" => "Button"}]}}
      [head_dir, base_dir] = for name <- ["head-evidence", "base-evidence"], do: Path.join(ctx.root, name)

      checks_out = fn
        "git", ["merge-base" | _], _dir -> {"abc\n", 0}
        "git", ["worktree" | _], _dir -> {"", 0}
      end

      base = %{"ui_catalog_list" => list, "ui_catalog_draw" => drawing(base_dir, [{"dark.png", red}, {"light.png", red}])}
      head = %{"ui_catalog_list" => list, "ui_catalog_draw" => drawing(head_dir, [{"dark.png", red}, {"light.png", blue}])}
      both = [appearance: nil, left_to_app: [:appearance], catalog_appearances: ["dark", "light"]]
      options = [command: checks_out, open_base: fn _checkout, _manifest -> FakeSessions.start(:base, base, base_dir) end]

      assert {:ok, changes} = QaStepDriver.gallery_changes(driver(ctx, head, options ++ both))
      assert changes["appearances"] == ["dark", "light"]
      assert changes["changed"] == ["button-default-light-1.png"]
      assert changes["same"] == ["button-default-dark-1.png"]

      recorded = calls()

      for label <- [:head, :base] do
        assert [[%{"appearance" => "dark"}, %{"appearance" => "light"}]] = for({^label, false, "ui_catalog_draw", %{"entries" => entries}} <- recorded, do: entries)
        starts = for {^label, :left_to_app, "ui_start_app", started} <- recorded, uniq: true, do: started
        assert [%{"window" => %{"width" => 1400}, "settings" => settings}] = starts
        assert settings == %{}
      end
    end

    test "with no size named by a check, draws every entry at each one the app declares, each picture under its size's name", ctx do
      [red, blue] = for pixel <- [<<255, 0, 0, 255>>, <<0, 0, 255, 255>>], do: png(pixel)
      # A state named as a size's end is still told from it.
      list = {:ok, %{"entries" => [%{"component" => "Button", "states" => ["default", "default large"]}]}}
      [head_dir, base_dir] = for name <- ["head-evidence", "base-evidence"], do: Path.join(ctx.root, name)

      checks_out = fn
        "git", ["merge-base" | _], _dir -> {"abc\n", 0}
        "git", ["worktree" | _], _dir -> {"", 0}
      end

      draws = fn directory, narrow ->
        wide = drawing(directory, [{"1.png", red}, {"2.png", red}])
        %{"ui_catalog_list" => list, "ui_catalog_draw" => [wide, drawing(directory, [{"3.png", red}, {"4.png", narrow}])]}
      end

      windows = [
        %{name: "large_phone", width: 430, height: 932},
        %{name: "phone", width: 390, height: 844},
        # Of the width of another: the same pictures.
        %{name: "short_phone", width: 390, height: 600}
      ]

      base = draws.(base_dir, red)
      options = [gallery_windows: windows, command: checks_out, open_base: fn _checkout, _manifest -> FakeSessions.start(:base, base, base_dir) end]
      assert {:ok, changes} = QaStepDriver.gallery_changes(driver(ctx, draws.(head_dir, blue), options))

      assert changes["sizes"] == [%{"name" => "large_phone", "width" => 430}, %{"name" => "phone", "width" => 390}]
      assert changes["changed"] == ["button-default-large-phone-1.png"]
      assert changes["same"] == ["button-default-large-large_phone-1.png", "button-default-large_phone-1.png", "button-default-phone-1.png"]
      assert File.read!(Path.join(head_dir, "gallery/button-default-large-phone-1.png")) == blue

      recorded = calls()

      for label <- [:head, :base] do
        assert [430, 390] = for({^label, false, "ui_catalog_draw", %{"width" => width}} <- recorded, do: width)
        # Whatever the sizes: the change's once to list its gallery and once to draw it.
        assert length(for({^label, false, "ui_start_app", started} <- recorded, do: started)) == if(label == :head, do: 2, else: 1)
      end

      # One not drawn says at which size, and with two appearances a name holds both.
      undrawn = %{"ui_catalog_list" => list, "ui_catalog_draw" => [drawing(head_dir, [{"1.png", red}, {"2.png", red}]), {:error, "adapter_fault", "crashed"}]}

      assert QaStepDriver.gallery_changes(driver(ctx, undrawn, options)) ==
               {:error, {:qa_tool, "adapter_fault", "crashed (drawn at `phone`, 390 px wide)"}}

      one = {:ok, %{"entries" => [%{"component" => "Button"}]}}
      both = %{"ui_catalog_list" => one, "ui_catalog_draw" => drawing(head_dir, [{"1.png", red}, {"2.png", red}])}
      base_of_both = fn _checkout, _manifest -> FakeSessions.start(:base, %{both | "ui_catalog_draw" => drawing(base_dir, [{"1.png", red}, {"2.png", red}])}, base_dir) end
      assert {:ok, %{"same" => same}} = QaStepDriver.gallery_changes(driver(ctx, both, (options ++ [catalog_appearances: ["dark", "light"]]) |> Keyword.put(:open_base, base_of_both)))
      assert same == for(size <- ["large_phone", "phone"], appearance <- ["dark", "light"], do: "button-default-#{size}-#{appearance}-1.png")
    end

    test "compares whatever the walks left: an app they stopped themselves, or one still running in their settings", ctx do
      checks_out = fn
        "git", ["merge-base" | _], _dir -> {"abc\n", 0}
        "git", ["worktree" | _], _dir -> {"", 0}
      end

      list = {:ok, %{"entries" => []}}
      answers = %{"ui_catalog_list" => list}
      open_base = fn _checkout, _manifest -> FakeSessions.start(:base, answers, ctx.root) end

      # As run 10: the walk's agent ended by stopping the app the driver had launched for it.
      {:ok, sessions} = FakeSessions.start(:head, answers, ctx.root)
      stopped = driver(ctx, %{}, ui_sessions: sessions, command: checks_out, open_base: open_base)
      {:ok, _launched} = QaStepDriver.call_tool(stopped, "qa_launch_app", %{})
      UiSessions.call_tool(sessions, "ui_stop_app", %{})
      assert {:ok, %{"same" => []}} = QaStepDriver.gallery_changes(stopped)

      running = driver(ctx, answers, command: checks_out, open_base: open_base)
      {:ok, _launched} = QaStepDriver.call_tool(running, "qa_launch_app", %{"page" => "inbox"})
      assert {:ok, %{"same" => []}} = QaStepDriver.gallery_changes(running)
      assert QaStepDriver.launched_pids(running) == [], "the comparison leaves no app running"
    end

    @list ["--shot-list", "{list}"]

    defp manifest_drawn_with(draw_args) do
      catalog = if draw_args, do: ", catalog: {kind: gallery, launch_args: [], draw_args: #{Jason.encode!(draw_args)}}", else: ""

      """
      version: 7
      status: empty
      parts:
        - {id: mac-app, kind: client, platforms: [macos], paths: [macos], delivery: release, ui: {macos: {adapter: macos-appium, app_id: com.example.app, target: {build: app}}}, app: {builds: [{name: app, run: make app, artifact: App.app}]}#{catalog}}
      """
    end

    # Git on a repository whose base, commit and branch tip alike, holds `manifest` (nil for none).
    defp git_with_base(manifest, base \\ "abc") do
      fn
        "git", ["merge-base" | _], _dir -> {base <> "\n", 0}
        "git", ["worktree" | _], _dir -> {"", 0}
        "git", ["ls-tree", "--name-only", ref, "--", path], _dir when ref in [base, "origin/main", "HEAD"] -> {if(manifest, do: path <> "\n", else: ""), 0}
        "git", ["show", "--no-ext-diff", "--no-textconv", _object], _dir -> {manifest, 0}
      end
    end

    defp one_button(directory, bytes) do
      %{"ui_catalog_list" => {:ok, %{"entries" => [%{"component" => "Button"}]}}, "ui_catalog_draw" => drawing(directory, [{"one.png", bytes}])}
    end

    test "each side is drawn by its own manifest, with no app started where its built program draws", ctx do
      [head_dir, base_dir] = for name <- ["head-evidence", "base-evidence"], do: Path.join(ctx.root, name)
      base = one_button(base_dir, png(<<0, 0, 255, 255>>))
      test = self()

      open_base = fn _checkout, manifest ->
        send(test, {:base_manifest, manifest})
        FakeSessions.start(:base, base, base_dir, by_program: true)
      end

      command = git_with_base(manifest_drawn_with(@list))
      options = [product: "mac-app", catalog_draw_args: ["--draw", "{list}"], catalog_needs_no_app?: true]
      options = options ++ [command: command, open_base: open_base]
      driver = driver(ctx, one_button(head_dir, png(<<255, 0, 0, 255>>)), options)
      assert {:ok, %{"entries" => [_button]} = listed} = QaStepDriver.call_tool(driver, "qa_gallery", %{})
      refute Map.has_key?(listed, "no_base")

      assert {:ok, %{"changed" => ["button-default-1.png"], "new" => []} = changes} = QaStepDriver.gallery_changes(driver)
      refute Map.has_key?(changes, "no_base")
      assert_received {:base_manifest, %RepoManifest{products: [%{name: "mac-app", catalogs: [%{draw_args: @list}]}]}}
      recorded = calls()
      assert [] = for({_label, _kept?, "ui_start_app", _arguments} <- recorded, do: :started)
      assert [:base, :head] = for({label, false, "ui_catalog_draw", %{"product" => "mac-app"}} <- recorded, do: label)
    end

    test "a base whose key can't be made, or changes while it is drawn, or that can't be kept, is compared all the same and says why it is not kept", ctx do
      base_dir = Path.join(ctx.root, "base-evidence")
      red = png(<<255, 0, 0, 255>>)
      open_base = fn _checkout, _manifest -> FakeSessions.start(:base, one_button(base_dir, red), base_dir, by_program: true) end
      git = git_with_base(manifest_drawn_with(@list))

      with_tree = fn
        "git", ["rev-parse", "--verify", "abc^{tree}"], _dir -> {"tree-1\n", 0}
        "git", ["rev-parse", "--verify", "HEAD^{tree}"], _dir -> {"tree-2\n", 0}
        "git", ["status", "--porcelain"], _dir -> {"", 0}
        program, arguments, directory -> git.(program, arguments, directory)
      end

      no_tree = fn
        "git", ["rev-parse" | _], _dir -> {"fatal: bad object\n", 128}
        "git", ["status", "--porcelain"], _dir -> {"", 0}
        program, arguments, directory -> git.(program, arguments, directory)
      end

      # The base's keys in turn: the last one again once they run out.
      store = fn keys, kept ->
        {:ok, left} = Agent.start_link(fn -> keys end)
        take = fn [next | rest] -> {next, if(rest == [], do: [next], else: rest)} end
        key = fn drawing, _manifest -> if drawing.tree == "tree-1", do: Agent.get_and_update(left, take), else: {:error, "not the change's"} end
        keep = fn "one", %{"button-default@-1.png" => ^red, "entries.json" => _entries} -> kept end
        %{key: key, fetch: fn "one", [], _wanted? -> {:error, "none are kept"} end, keep: keep}
      end

      told = fn product, command, store ->
        answers = one_button(Path.join(ctx.root, "head-evidence"), red)
        options = [product: product, catalog_draw_args: @list, catalog_needs_no_app?: true]
        options = options ++ [command: command, open_base: open_base, base_store: store]
        assert {:ok, changes} = QaStepDriver.gallery_changes(driver(ctx, answers, options))
        assert %{"same" => ["button-default-1.png"], "base_pictures" => %{"drawn" => told} = from} = changes
        assert map_size(from) == 1
        Map.delete(told, "seconds")
      end

      drawn = %{"pictures" => 1}
      assert told.("mac-app", no_tree, store.([{:ok, "one"}], :ok)) == Map.put(drawn, "not_kept", "the base's tree could not be read: fatal: bad object")
      assert told.("mac-app", with_tree, store.([{:error, "no version"}], :ok)) == Map.put(drawn, "not_kept", "no version")
      assert told.(nil, with_tree, store.([{:ok, "one"}], :ok)) == Map.put(drawn, "not_kept", "the pass drives no product, and those are kept by product")

      drawn = Map.put(drawn, "missed", "base abc at 1400 px wide: none are kept")
      assert told.("mac-app", with_tree, store.([{:ok, "one"}], :ok)) == drawn
      assert told.("mac-app", with_tree, store.([{:ok, "one"}], {:error, "too large"})) == Map.put(drawn, "not_kept", "too large")
      assert told.("mac-app", with_tree, store.([{:ok, "one"}, {:ok, "two"}], :ok)) == Map.put(drawn, "not_kept", "what they are drawn from changed meanwhile")
    end

    test "the change's pictures are kept by its commit's tree, as the base's by its own, or the answer says why they are not", ctx do
      base_dir = Path.join(ctx.root, "base-evidence")
      red = png(<<255, 0, 0, 255>>)
      yaml = manifest_drawn_with(@list)
      {:ok, %{raw: raw}} = RepoManifest.parse(yaml)
      git = git_with_base(yaml)
      test = self()

      told = fn options, answered ->
        command = fn
          "git", ["rev-parse", "--verify", "HEAD^{tree}"], _dir -> {"change-tree\n", 0}
          "git", ["rev-parse", "--verify", "abc^{tree}"], _dir -> {"base-tree\n", 0}
          "git", ["status", "--porcelain"] = arguments, _dir -> Map.get(answered, arguments, {"", 0})
          "git", ["ls-tree", _names, "HEAD" | _] = listed, directory -> answered["HEAD"] || git.("git", listed, directory)
          program, arguments, directory -> git.(program, arguments, directory)
        end

        {:ok, asked} = Agent.start_link(fn -> 0 end)
        turn = fn -> Agent.get_and_update(asked, &{&1, &1 + 1}) end
        key = fn %{tree: tree}, _manifest -> {:ok, if(tree == "change-tree" and answered[:other_day], do: "#{tree}-#{turn.()}", else: tree)} end
        keep = fn key, pictures -> send(test, {:kept, key, pictures}) && Map.get(answered, key, :ok) end
        fetch = fn key, _held, _wanted? -> send(test, {:fetched, key}) && {:error, "none are kept"} end

        open_base = fn _checkout, _manifest -> FakeSessions.start(:base, one_button(base_dir, red), base_dir, by_program: true) end
        defaults = [product: "mac-app", catalog_draw_args: @list, catalog_needs_no_app?: true]
        defaults = defaults ++ [command: command, open_base: open_base, run_manifest: raw]
        driver = driver(ctx, one_button(Path.join(ctx.root, "head-evidence"), red), Keyword.merge(defaults ++ [base_store: %{key: key, fetch: fetch, keep: keep}], options))
        assert {:ok, %{"same" => ["button-default-1.png"]} = changes} = QaStepDriver.gallery_changes(driver)
        changes["change_not_kept"]
      end

      assert told.([], %{}) == nil
      {:messages, messages} = Process.info(self(), :messages)
      pictures = %{"button-default@-1.png" => red, "entries.json" => ~s([{"component":"Button","sources_sha256":null,"states":["default"]}])}
      assert [{:fetched, "base-tree"}, {:kept, "base-tree", ^pictures}, {:kept, "change-tree", ^pictures}] = Enum.filter(messages, &(elem(&1, 0) in [:kept, :fetched]))

      assert told.([], %{"change-tree" => {:error, "too large"}}) == "too large"
      assert told.([], %{other_day: true}) == "what they are drawn from changed meanwhile"
      assert told.([run_manifest: Map.delete(raw, "status")], %{}) == "this branch's .symphony/manifest.yml is not in every part the one this pass goes by"
      assert told.([], %{["status", "--porcelain"] => {" M macos/Home.swift\n", 0}}) == "the workspace holds changes that are not in the commit"
      assert told.([], %{["status", "--porcelain"] => {"fatal: no index\n", 128}}) == "whether the workspace is the commit's could not be read: fatal: no index"
      assert told.([], %{"HEAD" => {"", 0}}) == "it has no .symphony/manifest.yml"
      assert told.([base_store: nil], %{}) == "this pass has no store of them"
    end

    test "a picture the same as an earlier pass's design check judged is left out of those to judge", ctx do
      [red, blue] = for pixel <- [<<255, 0, 0, 255>>, <<0, 0, 255, 255>>], do: png(pixel)
      yaml = manifest_drawn_with(@list)
      {:ok, %{raw: raw}} = RepoManifest.parse(yaml)
      git = git_with_base(yaml)
      base_dir = Path.join(ctx.root, "base-evidence")

      command = fn
        "git", ["rev-parse", "--verify", commit], _dir -> {commit <> "\n", 0}
        "git", ["status", "--porcelain"], _dir -> {"", 0}
        "git", ["ls-tree", "--name-only", "judged" | _path], _dir -> {".symphony/manifest.yml\n", 0}
        "git", ["show", "judged:" <> _path], _dir -> {yaml, 0}
        program, arguments, directory -> git.(program, arguments, directory)
      end

      compared = fn base_picture, kept ->
        store = %{
          key: fn %{tree: tree}, _manifest -> {:ok, tree} end,
          fetch: fn
            "judged^{tree}", [^red], _wanted? -> kept
            _base, [], _wanted? -> {:error, "none are kept"}
          end,
          keep: fn _key, _pictures -> :ok end
        }

        open_base = fn _checkout, _manifest -> FakeSessions.start(:base, one_button(base_dir, base_picture), base_dir, by_program: true) end
        options = [product: "mac-app", catalog_draw_args: @list, catalog_needs_no_app?: true]
        options = options ++ [command: command, open_base: open_base, run_manifest: raw]
        driver = driver(ctx, one_button(Path.join(ctx.root, "head-evidence"), red), options ++ [base_store: store, judged_head: "judged"])
        assert {:ok, changes} = QaStepDriver.gallery_changes(driver)
        {Enum.map(changes["files"], &Path.basename/1), changes["judged"]}
      end

      name = "button-default@-1.png"
      assert {[], %{"head" => "judged", "files" => [same]}} = compared.(blue, {:ok, %{name => red}})
      assert Path.basename(same) == "button-default-1.png"
      assert {["button-default-1.png"], %{"files" => []}} = compared.(blue, {:ok, %{name => blue}})
      assert {["button-default-1.png"], %{"files" => []}} = compared.(blue, {:ok, %{}})
      assert compared.(blue, {:error, "none are kept"}) == {["button-default-1.png"], %{"head" => "judged", "why" => "none are kept"}}
      assert compared.(red, {:ok, %{}}) == {[], nil}
    end

    test "each width has a key and a set of its own, whose names say no size: one refused or missing is told by its width", ctx do
      [head_dir, base_dir] = for name <- ["head-evidence", "base-evidence"], do: Path.join(ctx.root, name)
      [red, blue] = for pixel <- [<<255, 0, 0, 255>>, <<0, 0, 255, 255>>], do: png(pixel)
      yaml = manifest_drawn_with(@list)
      {:ok, %{raw: raw}} = RepoManifest.parse(yaml)
      git = git_with_base(yaml)
      test = self()

      command = fn
        "git", ["rev-parse", "--verify", commit], _dir -> {commit <> "\n", 0}
        "git", ["status", "--porcelain"], _dir -> {"", 0}
        program, arguments, directory -> git.(program, arguments, directory)
      end

      key = fn drawing, _manifest -> {:ok, {String.replace(drawing.tree, "^{tree}", ""), drawing.width}} end
      # What an earlier pass kept of the base at 1440 px: a name is the same however many sizes a pass draws.
      kept_names = ["button-default@-dark-1.png", "button-default@-light-1.png", "entries.json"]
      entries = ~s([{"component":"Button","states":["default"]}])

      fetch = fn
        {"abc", 1440}, _held, wanted? -> {:ok, kept_names |> Enum.filter(wanted?) |> Map.new(&{&1, if(&1 == "entries.json", do: entries, else: red)})}
        {"abc", 390}, _held, _wanted? -> {:error, "none are kept"}
        {"abc", _width}, _held, _wanted? -> {:error, "damaged"}
      end

      keep = fn {_tree, width} = key, pictures ->
        send(test, {:kept, key, pictures |> Map.keys() |> Enum.sort()})
        if width == 390, do: {:error, "too large"}, else: :ok
      end

      two = fn directory, bytes -> drawing(directory, [{"dark.png", bytes}, {"light.png", red}]) end
      button = {:ok, %{"entries" => [%{"component" => "Button"}]}}
      base = %{"ui_catalog_list" => button, "ui_catalog_draw" => two.(base_dir, red)}
      head = %{"ui_catalog_list" => button, "ui_catalog_draw" => two.(head_dir, blue)}

      windows = for {name, width} <- [{"wide", 1920}, {"desktop", 1440}, {"phone", 390}], do: %{name: name, width: width, height: 900}
      options = [product: "mac-app", catalog_draw_args: @list, catalog_needs_no_app?: true]
      options = options ++ [catalog_appearances: ["dark", "light"], run_manifest: raw]
      options = options ++ [command: command, base_store: %{key: key, fetch: fetch, keep: keep}]
      options = options ++ [open_base: fn _checkout, _manifest -> FakeSessions.start(:base, base, base_dir, by_program: true) end]
      assert {:ok, changes} = QaStepDriver.gallery_changes(driver(ctx, head, options ++ [gallery_windows: windows]))

      assert changes["changed"] == for(size <- ~w(desktop phone wide), do: "button-default-#{size}-dark-1.png")
      assert changes["same"] == for(size <- ~w(desktop phone wide), do: "button-default-#{size}-light-1.png")
      assert changes["change_not_kept"] == "those 390 px wide: too large"

      assert changes["base_pictures"] == %{
               "read" => %{"pictures" => 2, "seconds" => 0},
               "drawn" => %{
                 "pictures" => 4,
                 "seconds" => 0,
                 "missed" => "base abc at 1920 px wide: damaged; base abc at 390 px wide: none are kept",
                 "not_kept" => "those 390 px wide: too large"
               }
             }

      # The base is drawn at the widths it has none of, in one start of its gallery.
      assert [1920, 390] = for({:base, false, "ui_catalog_draw", %{"width" => width}} <- calls(), do: width) |> Enum.sort(:desc)
      assert_received {:kept, {"HEAD", 1440}, ^kept_names}
      one_size = driver(ctx, head, options ++ [gallery_windows: [%{width: 1440, height: 900}]])
      assert {:ok, %{"changed" => ["button-default-dark-1.png"], "same" => ["button-default-light-1.png"]}} = QaStepDriver.gallery_changes(one_size)
      assert_received {:kept, {"HEAD", 1440}, ^kept_names}
    end

    # A Storybook's list: each component with the letter its sources are told by.
    defp storybook(components), do: {:ok, %{"entries" => for({name, letter} <- components, do: %{"component" => name, "states" => ["on", "off"], "sources_sha256" => letter})}}

    test "of a gallery that tells what its entries are drawn from, only those drawn from something else are drawn, on both sides", ctx do
      [head_dir, base_dir] = for name <- ["head-evidence", "base-evidence"], do: Path.join(ctx.root, name)
      [red, blue] = for pixel <- [<<255, 0, 0, 255>>, <<0, 0, 255, 255>>], do: png(pixel)
      test = self()
      {:ok, sets} = Agent.start_link(fn -> %{} end)

      git = git_with_base(manifest_drawn_with([]))

      command = fn
        "git", ["rev-parse", "--verify", tree], _dir -> {tree <> "\n", 0}
        "git", ["status", "--porcelain"], _dir -> {"", 0}
        program, arguments, directory -> git.(program, arguments, directory)
      end

      # A store that keeps what it is given, as Symphony's does.
      store = %{
        key: fn %{tree: tree}, _manifest -> {:ok, tree} end,
        keep: fn key, pictures -> Agent.update(sets, &Map.put(&1, key, pictures)) end,
        fetch: fn key, _held, wanted? ->
          case Agent.get(sets, & &1[key]) do
            nil -> {:error, "none are kept"}
            set -> {:ok, Map.filter(set, fn {name, _bytes} -> wanted?.(name) end)}
          end
        end
      }

      compared = fn head, head_pictures, base_pictures ->
        base = %{"ui_catalog_list" => storybook(Card: "a", Gone: "b", Label: "c", Menu: "d"), "ui_catalog_draw" => drawing(base_dir, base_pictures)}
        open_base = fn _checkout, _manifest -> send(test, :base_opened) && FakeSessions.start(:base, base, base_dir, by_program: true) end
        answers = %{"ui_catalog_list" => storybook(head), "ui_catalog_draw" => drawing(head_dir, head_pictures)}
        {:ok, %{raw: raw}} = RepoManifest.parse(manifest_drawn_with([]))
        options = [product: "mac-app", catalog_needs_no_app?: true, command: command, open_base: open_base]
        options = options ++ [base_store: store, run_manifest: raw]
        assert {:ok, changes} = QaStepDriver.gallery_changes(driver(ctx, answers, options))
        recorded = calls()
        asked = for {label, false, "ui_catalog_draw", %{"entries" => entries}} <- recorded, do: {label, entries |> Enum.map(& &1["component"]) |> Enum.uniq()}
        send(test, {:stops, Enum.count(recorded, &match?({:head, false, "ui_stop_app", _arguments}, &1))})
        opened? = receive(do: (:base_opened -> true), after: (0 -> false))
        {Map.take(changes, ~w(changed new removed same left_out)), asked, opened?, changes["base_pictures"]}
      end

      # Menu is new to the change's list by its sources alone, Fresh by its name; Card and Label are the base's.
      head = [Card: "a", Fresh: "e", Label: "c", Menu: "other"]
      drawn_head = [{"f1.png", red}, {"f2.png", red}, {"m1.png", red}, {"m2.png", blue}]
      drawn_base = [{"g1.png", red}, {"g2.png", red}, {"bm1.png", red}, {"bm2.png", red}]

      assert {changes, asked, true, %{"drawn" => %{"pictures" => 4, "missed" => "base abc at 1400 px wide: none are kept"}}} = compared.(head, drawn_head, drawn_base)
      assert asked == [base: ["Gone", "Menu"], head: ["Fresh", "Menu"]]
      assert_received {:stops, 4}

      assert changes == %{
               "changed" => ["menu-off-1.png"],
               "new" => ["fresh-off-1.png", "fresh-on-1.png"],
               "removed" => ["gone-off-1.png", "gone-on-1.png"],
               "same" => ["menu-on-1.png"],
               "left_out" => 4
             }

      # The next pass on that base reads what it lists, and the same entries' pictures, and never opens it: the change's
      # gallery is listed and drawn in one start.
      assert {^changes, [head: ["Fresh", "Menu"]], false, %{"read" => %{"pictures" => 4}}} = compared.(head, drawn_head, drawn_base)
      assert_received {:stops, 2}

      # A change of another entry has the base drawn for that one, kept beside the ones there.
      other = [Card: "a", Gone: "b", Label: "other", Menu: "d"]
      two = [{"l1.png", red}, {"l2.png", red}]
      assert {%{"changed" => [], "same" => ["label-off-1.png", "label-on-1.png"], "left_out" => 6}, asked, true, told} = compared.(other, two, two)
      assert asked == [head: ["Label"], base: ["Label"]]
      assert %{"drawn" => %{"pictures" => 2, "missed" => "base abc at 1400 px wide: the ones kept are of other entries"}} = told
      kept = Agent.get(sets, &Map.keys(&1["abc^{tree}"]))
      assert kept == for(name <- ~w(entries.json gone-off@-1.png gone-on@-1.png label-off@-1.png label-on@-1.png menu-off@-1.png menu-on@-1.png), do: name)

      # One that compares an entry kept and one that is not has only that one drawn of the base.
      both = [Card: "other", Gone: "b", Label: "other", Menu: "d"]
      assert {%{"same" => [_, _, _, _]}, asked, true, told} = compared.(both, for(n <- 1..4, do: {"b#{n}.png", red}), two)
      assert asked == [head: ["Card", "Label"], base: ["Card"]]
      assert %{"read" => %{"pictures" => 2}, "drawn" => %{"pictures" => 2, "missed" => "base abc at 1400 px wide: of those to compare it keeps 2"}} = told

      # One whose gallery is drawn from the same as the base's draws nothing.
      nothing = %{"changed" => [], "new" => [], "removed" => [], "same" => [], "left_out" => 8}
      assert {^nothing, [], false, %{"read" => %{"pictures" => 0}}} = compared.([Card: "a", Gone: "b", Label: "c", Menu: "d"], [], [])
      assert %{"entries.json" => _entries} = kept_for_head = Agent.get(sets, & &1["HEAD^{tree}"])
      assert map_size(kept_for_head) == 1
    end

    test "a base whose gallery takes no list is never started: every picture of the change is new, and the answer says why", ctx do
      directory = Path.join(ctx.root, "head-evidence")

      for {manifest, why} <- [
            {manifest_drawn_with(["--shot", "{out}"]), ~s|its .symphony/manifest.yml draws its gallery one entry a run (["--shot", "{out}"])|},
            {manifest_drawn_with([]), "its .symphony/manifest.yml names no arguments that draw its gallery"},
            {manifest_drawn_with(nil), "its .symphony/manifest.yml declares no gallery"},
            {nil, "it has no .symphony/manifest.yml"},
            {"version: 99", "Symphony refuses its .symphony/manifest.yml: "}
          ] do
        options = [product: "mac-app", catalog_draw_args: @list, command: git_with_base(manifest)]
        driver = driver(ctx, one_button(directory, png(<<255, 0, 0, 255>>)), options)
        assert {:ok, %{"no_base" => told}} = QaStepDriver.call_tool(driver, "qa_gallery", %{})
        assert {:ok, %{"changed" => [], "new" => ["button-default-1.png"], "files" => [file], "no_base" => ^told}} = QaStepDriver.gallery_changes(driver)
        assert String.starts_with?(told, why)
        assert File.exists?(file)
      end
    end

    test "a Storybook's base is drawn when its manifest declares one, and never started when it declares none", ctx do
      [head_dir, base_dir] = for name <- ["head-evidence", "base-evidence"], do: Path.join(ctx.root, name)
      red = png(<<255, 0, 0, 255>>)
      open_base = fn _checkout, _manifest -> FakeSessions.start(:base, one_button(base_dir, red), base_dir, by_program: true) end
      options = [product: "mac-app", catalog_needs_no_app?: true, open_base: open_base]
      gallery = fn manifest -> driver(ctx, one_button(head_dir, red), options ++ [command: git_with_base(manifest)]) end

      assert {:ok, %{"same" => ["button-default-1.png"], "new" => []}} = QaStepDriver.gallery_changes(gallery.(manifest_drawn_with([])))
      assert [:base, :head] = for({label, false, "ui_catalog_draw", _arguments} <- calls(), do: label)

      # The change that brings the gallery: all of it is new, and its base has nothing to open.
      first = gallery.(manifest_drawn_with(nil))
      assert {:ok, %{"no_base" => "its .symphony/manifest.yml declares no gallery"}} = QaStepDriver.call_tool(first, "qa_gallery", %{})
      assert {:ok, %{"same" => [], "new" => ["button-default-1.png"]}} = QaStepDriver.gallery_changes(first)
      assert [:head] = for({label, false, "ui_catalog_draw", _arguments} <- calls(), do: label)
    end

    test "a base whose manifest git cannot read fails the comparison by name, never as a base with none", ctx do
      for {failing, unread} <- [{"ls-tree", "the base abc's manifest"}, {"show", "the base abc's manifest"}, {"merge-base", "the merge-base of origin/main and HEAD"}] do
        command = fn
          "git", [^failing | _], _dir -> {"fatal: bad object\n", 128}
          "git", arguments, directory -> git_with_base("").("git", arguments, directory)
        end

        driver = driver(ctx, %{"ui_catalog_list" => {:ok, %{"entries" => []}}}, product: "mac-app", catalog_draw_args: @list, command: command)
        assert QaStepDriver.call_tool(driver, "qa_gallery", %{}) == {:ok, %{"entries" => []}}
        assert {:error, {:qa_tool, "qa_gallery_failed", detail}} = QaStepDriver.gallery_changes(driver)
        assert detail =~ "#{unread} could not be read: fatal: bad object"
      end
    end

    test "a change whose gallery draws one entry a run is refused before anything starts, told what to do", ctx do
      refusal = fn command ->
        driver = driver(ctx, %{}, product: "mac-app", catalog_draw_args: ["--shot", "{out}"], command: command)
        assert {:error, {:qa_tool, "qa_gallery_failed", detail}} = QaStepDriver.gallery_changes(driver)
        assert calls() == []
        detail
      end

      assert refusal.(git_with_base(manifest_drawn_with(@list))) =~ "Merge main into this branch and push"
      assert refusal.(git_with_base(manifest_drawn_with(["--shot", "{out}"]))) =~ "Merging main does not bring that: change the manifest itself."
      unread = fn "git", ["ls-tree" | _], _dir -> {"fatal: bad object\n", 128} end
      assert refusal.(unread) =~ "Whether merging main brings that could not be read: fatal: bad object"
    end

    test "with no width to name, nothing is drawn and the step says why", ctx do
      driver = driver(ctx, %{}, target: nil, left_to_app: [:window])
      assert {:error, {:qa_tool, "qa_gallery_failed", detail}} = QaStepDriver.gallery_changes(driver)
      assert detail =~ "no check of the plan names a window size and the app declares none"
      assert detail =~ "declare the sizes its window is made for in .symphony/manifest.yml (its part's `ui.<platform>.window_sizes`"
      assert calls() == []
    end

    test "an app that does not start fails the comparison with its own words", ctx do
      command = fn "git", ["merge-base" | _], _dir -> {"abc\n", 0} end
      driver = driver(ctx, %{"ui_start_app" => {:error, "build_failed", "exit 65"}}, command: command)
      assert QaStepDriver.gallery_changes(driver) == {:error, {:qa_tool, "build_failed", "exit 65"}}
    end

    test "a base that cannot be found, checked out, started or drawn fails the comparison naming why", ctx do
      no_base = fn
        "git", ["merge-base" | _], _dir -> {"fatal: no merge base\n", 1}
      end

      assert QaStepDriver.gallery_changes(driver(ctx, %{}, command: no_base)) ==
               {:error, {:qa_tool, "qa_gallery_failed", "The Component Gallery could not be compared: the merge-base of origin/main and HEAD could not be read: fatal: no merge base."}}

      catalog = %{"ui_catalog_list" => {:ok, %{"entries" => []}}}

      no_checkout = fn
        "git", ["merge-base" | _], _dir -> {"abc\n", 0}
        "git", ["worktree", "add" | _], _dir -> {"fatal: bad object\n", 128}
        "git", ["worktree", "remove" | _], _dir -> {"", 1}
      end

      assert {:error, {:qa_tool, "qa_gallery_failed", detail}} = QaStepDriver.gallery_changes(driver(ctx, catalog, command: no_checkout))
      assert detail =~ "the base abc could not be checked out: fatal: bad object"

      checks_out = fn
        "git", ["merge-base" | _], _dir -> {"abc\n", 0}
        "git", ["worktree" | _], _dir -> {"", 0}
      end

      assert {:error, {:qa_tool, "qa_gallery_failed", detail}} = QaStepDriver.gallery_changes(driver(ctx, catalog, command: checks_out))
      assert detail =~ "the base's app could not be started: no base"

      not_installed = {:not_prepared, "install", "no lockfile\n`pnpm install` exited with status 1"}
      open_base = fn _checkout, _manifest -> {:error, not_installed} end
      unprepared = driver(ctx, catalog, command: checks_out, open_base: open_base)
      assert {:error, {:qa_tool, "qa_gallery_failed", detail}} = QaStepDriver.gallery_changes(unprepared)
      assert detail =~ "the base's checkout could not be prepared (install):\nno lockfile\n`pnpm install` exited with status 1"

      broken_base = fn _checkout, _manifest -> FakeSessions.start(:base, %{"ui_start_app" => {:error, "app_not_started", "exit 65"}}, ctx.root) end
      broken = driver(ctx, catalog, command: checks_out, open_base: broken_base)
      assert {:error, {:qa_tool, "qa_gallery_failed", detail}} = QaStepDriver.gallery_changes(broken)
      assert detail =~ "the base's catalog could not be drawn (app_not_started: exit 65)"

      # A base whose gallery does not take the arguments: never "no change".
      list = {:ok, %{"entries" => [%{"component" => "Button"}]}}
      refusing = %{"ui_catalog_list" => list, "ui_catalog_draw" => {:error, "adapter_fault", "--width takes laptop or desktop"}}
      older_base = fn _checkout, _manifest -> FakeSessions.start(:base, refusing, ctx.root) end
      older = driver(ctx, %{"ui_catalog_list" => list, "ui_catalog_draw" => drawing(Path.join(ctx.root, "head-evidence"), [{"a.png", "a"}])}, command: checks_out, open_base: older_base)
      assert {:error, {:qa_tool, "qa_gallery_failed", detail}} = QaStepDriver.gallery_changes(older)
      assert detail =~ "the base's catalog could not be drawn (adapter_fault: --width takes laptop or desktop)"
    end

    test "a gallery that fails, or entries it did not draw, each named with its own reason, fail the comparison on either side", ctx do
      checks_out = fn
        "git", ["merge-base" | _], _dir -> {"abc\n", 0}
        "git", ["worktree" | _], _dir -> {"", 0}
      end

      list = {:ok, %{"entries" => [%{"component" => "Button", "states" => ["a", "b", "c"]}]}}
      drawn = %{"ui_catalog_list" => list, "ui_catalog_draw" => drawing(Path.join(ctx.root, "head-evidence"), [{"a.png", "a"}, {"b.png", "b"}, {"c.png", "c"}])}
      open_base = fn _checkout, _manifest -> FakeSessions.start(:base, drawn, ctx.root |> Path.join("head-evidence")) end
      failing = driver(ctx, %{"ui_catalog_list" => list, "ui_catalog_draw" => {:error, "adapter_fault", "crashed on Button/b"}}, command: checks_out, open_base: open_base)
      assert QaStepDriver.gallery_changes(failing) == {:error, {:qa_tool, "adapter_fault", "crashed on Button/b"}}

      error = &%{"error" => %{"code" => "adapter_fault", "detail" => &1}}
      two_undrawn = %{"ui_catalog_list" => list, "ui_catalog_draw" => {:ok, %{"drawn" => [error.("too tall"), %{"pictures" => ["b.png"]}, error.("no image")]}}}
      undrawn = "1 (Button/c in dark): no image\n1 (Button/a in dark): too tall\n2 of 3 entries were not drawn"
      undrawn_head = driver(ctx, two_undrawn, command: checks_out, open_base: open_base)
      assert QaStepDriver.gallery_changes(undrawn_head) == {:error, {:qa_tool, "catalog_not_drawn", undrawn}}

      base = fn _checkout, _manifest -> FakeSessions.start(:base, two_undrawn, ctx.root) end
      undrawn_base = driver(ctx, drawn, command: checks_out, open_base: base)
      assert {:error, {:qa_tool, "qa_gallery_failed", detail}} = QaStepDriver.gallery_changes(undrawn_base)
      assert detail =~ "the base's catalog could not be drawn (catalog_not_drawn: #{undrawn})"
    end

    test "many undrawn entries are counted under their reasons, within what a failed step keeps of its output", ctx do
      checks_out = fn
        "git", ["merge-base" | _], _dir -> {"abc\n", 0}
        "git", ["worktree" | _], _dir -> {"", 0}
      end

      states = for n <- 1..680, do: "state-#{n}"
      error = &%{"error" => %{"code" => "adapter_fault", "detail" => &1}}
      drawn = List.duplicate(error.("the fonts did not load"), 670) ++ for(n <- 1..10, do: error.("too tall by #{n} " <> String.duplicate("x", 500)))
      answers = %{"ui_catalog_list" => {:ok, %{"entries" => [%{"component" => "Button", "states" => states}]}}, "ui_catalog_draw" => {:ok, %{"drawn" => drawn}}}

      no_entries = fn _checkout, _manifest -> FakeSessions.start(:base, %{"ui_catalog_list" => {:ok, %{"entries" => []}}}, ctx.root) end
      driver = driver(ctx, answers, command: checks_out, open_base: no_entries)
      assert {:error, {:qa_tool, "catalog_not_drawn", detail}} = QaStepDriver.gallery_changes(driver)
      assert detail =~ "670 (Button/state-1 in dark, Button/state-2 in dark, Button/state-3 in dark and 667 more): the fonts did not load\n"
      assert String.ends_with?(detail, "\n8 for 8 other reasons\n680 of 680 entries were not drawn")
      assert String.length(detail) < 1_900
    end

    test "pictures that are not PNGs and differ are changed, and one drawn and lost on either side fails the comparison by name", ctx do
      head_dir = Path.join(ctx.root, "head-evidence")
      base_dir = Path.join(ctx.root, "base-evidence")
      list = {:ok, %{"entries" => [%{"component" => "A"}, %{"component" => "B"}, %{"component" => "C"}]}}

      checks_out = fn
        "git", ["merge-base" | _], _dir -> {"abc\n", 0}
        "git", ["worktree" | _], _dir -> {"", 0}
      end

      compared = fn head_pictures, base_pictures ->
        base_draws = drawing(base_dir, base_pictures)
        open_base = fn _checkout, _manifest -> FakeSessions.start(:base, %{"ui_catalog_list" => list, "ui_catalog_draw" => base_draws}, base_dir) end
        head_draws = drawing(head_dir, head_pictures)
        answers = %{"ui_catalog_list" => list, "ui_catalog_draw" => head_draws}
        ctx |> driver(answers, command: checks_out, open_base: open_base) |> QaStepDriver.gallery_changes()
      end

      blue = png(<<1, 2, 3, 255>>)
      head = [{"a.png", "other bytes"}, {"b.png", blue}, {"c.png", "same bytes"}]
      base = [{"a.png", "not a png"}, {"b.png", blue}, {"c.png", "same bytes"}]
      assert {:ok, %{"changed" => ["a-default-1.png"], "same" => ["b-default-1.png", "c-default-1.png"]}} = compared.(head, base)

      # A picture that never came back from the host is never taken for one that did not change.
      lost = [{"a.png", "other bytes"}, {"lost.png", nil}, {"c.png", "same bytes"}]
      words = "pictures were drawn and could not be read or kept (no such file or directory): b-default-1.png."
      assert {:error, {:qa_tool, "qa_gallery_failed", detail}} = compared.(lost, base)
      assert detail =~ "1 of the change's #{words}"
      assert {:error, {:qa_tool, "qa_gallery_failed", detail}} = compared.(head, lost)
      assert detail =~ "1 of the base's #{words}"

      # Nor is one that could not be kept as evidence.
      kept = Path.join([ctx.root, "head-evidence", "gallery", "a-default-1.png"])
      File.rm_rf!(kept)
      File.mkdir_p!(kept)
      assert {:error, {:qa_tool, "qa_gallery_failed", detail}} = compared.(head, base)
      assert detail =~ "1 of the change's pictures were drawn and could not be read or kept (illegal operation on a directory): a-default-1.png."
    end

    test "git runs in the workspace when no command is given: a workspace with no base fails the comparison", ctx do
      assert {:error, {:qa_tool, "qa_gallery_failed", detail}} = QaStepDriver.gallery_changes(driver(ctx, %{}))
      assert detail =~ "the merge-base of origin/main and HEAD could not be read"
    end
  end

  describe "qa_desktop_controlled" do
    test "asks the host agent whether a person held the desktop since the step's start; no socket or no desktop is no", ctx do
      socket = Path.join(System.tmp_dir!(), "qa-held-#{System.unique_integer([:positive])}.sock")
      on_exit(fn -> File.rm(socket) end)
      since = "2026-12-17T12:00:00Z"
      asked = fn options -> ctx |> driver(%{}, options) |> QaStepDriver.call_tool("qa_desktop_controlled", %{"since" => since}) end

      assert asked.([]) == {:ok, %{"controlled" => false}}

      for {answer, result} <- [
            {"HTTP/1.1 200 OK\r\nContent-Length: 19\r\n\r\n{\"controlled\":true}", {:ok, %{"controlled" => true}}},
            {"HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\n\r\n", {:ok, %{"controlled" => false}}},
            {"HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\n{}", {:error, {:qa_tool, "desktop_unreadable", "the host agent's answer is not one Symphony reads: {}"}}},
            {"HTTP/1.1 400 Bad Request\r\nContent-Length: 4\r\n\r\nno\n", {:error, {:qa_tool, "desktop_unreadable", "the host agent answered 400: no"}}}
          ] do
        serve(socket, answer)
        assert asked.(agent_socket: socket) == result
        assert_receive {:request, "GET /run/desktop/controlled?since=2026-12-17T12%3A00%3A00Z HTTP/1.1"}
      end

      File.rm(socket)
      assert {:error, {:qa_tool, "desktop_unreadable", _unreachable}} = asked.(agent_socket: socket)
    end
  end

  # A host agent on `socket` that answers one request with `answer`, telling the test its line.
  defp serve(socket, answer) do
    File.rm(socket)
    {:ok, listener} = :gen_tcp.listen(0, [:binary, ifaddr: {:local, socket}, active: false])
    test = self()

    acceptor =
      spawn_link(fn ->
        {:ok, connection} = :gen_tcp.accept(listener)
        {:ok, request} = :gen_tcp.recv(connection, 0)
        send(test, {:request, request |> String.split("\r\n") |> hd()})
        :ok = :gen_tcp.send(connection, answer)
        :gen_tcp.close(connection)
        :gen_tcp.close(listener)
      end)

    :ok = :gen_tcp.controlling_process(listener, acceptor)
  end
end
