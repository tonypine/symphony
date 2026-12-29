defmodule SymphonyElixir.Runner.UiToolsTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog, only: [capture_log: 1]

  alias SymphonyElixir.RepoManifest
  alias SymphonyElixir.RepoManifest.{Places, Product, Toolchain}
  alias SymphonyElixir.RepoManifest.Product.{App, Catalog, Ui}
  alias SymphonyElixir.Runner.AppEnvironment.Keeper
  alias SymphonyElixir.Runner.{QaSteps, UiTools}
  alias SymphonyElixir.TicketEvents.Types
  alias SymphonyElixir.UiDriver.{Capabilities, FakeAdapter, NearestNames, Protocol, Session}
  alias SymphonyElixir.UiDriver.FakeAdapter.FixtureApp

  @tool_names ~w(ui_start_app ui_stop_app ui_app_status ui_open ui_places ui_look ui_find ui_click ui_type ui_key ui_scroll ui_read
                 ui_wait_for ui_measure ui_drag ui_hover ui_context_menu ui_resize ui_appearance ui_catalog_list
                 ui_catalog_draw ui_requests ui_logs ui_relaunch ui_install ui_update_feed ui_menu_bar ui_write_workspace_file
                 ui_device ui_sample ui_keep_file ui_upload ui_dialog ui_select ui_tabs)

  # How a call opens a catalog entry: neither has a default.
  @opened %{"window" => %{"width" => 1300, "height" => 850}, "appearance" => "dark"}

  setup do
    root = Path.join(System.tmp_dir!(), "ui-tools-#{System.unique_integer([:positive])}")
    workspace = Path.join(root, "workspace")
    File.mkdir_p!(workspace)
    on_exit(fn -> File.rm_rf(root) end)
    %{workspace: workspace, evidence: Path.join(root, "evidence")}
  end

  defp web(name, extra \\ []) do
    ui = %Ui{target: %{base_url: "http://fixture.test", test_id_attribute: "data-cy"}}
    struct!(%Product{name: name, kind: :frontend, platform: :web, ui: ui}, with_catalogs(extra))
  end

  defp desktop(name, extra) do
    ui = %Ui{target: %{bundle_id: "dev.symphony.#{name}"}}
    struct!(%Product{name: name, kind: :frontend, platform: :macos, ui: ui}, with_catalogs(extra))
  end

  # A product's one catalog, as most tests give it.
  defp with_catalogs(extra) do
    case Keyword.pop(extra, :catalog) do
      {nil, extra} -> extra
      {catalog, extra} -> Keyword.put(extra, :catalogs, [catalog])
    end
  end

  defp manifest(products), do: %RepoManifest{version: 6, toolchains: [%Toolchain{host: :linux}], products: products}

  # A pass whose sessions open on the fake adapters `fakes` (by product name), opened in this process.
  defp new_state(context, products, fakes, options \\ []) do
    test = self()

    open_session = fn product ->
      send(test, {:opened, product.name})

      case Map.fetch!(fakes, product.name) do
        {:error, _reason} = refused ->
          refused

        fake ->
          {:ok, session} = Session.open(fake.connect)
          {:ok, %{session: session, adapter: "web-fake", capabilities: Session.hello(session).capabilities}}
      end
    end

    UiTools.new([manifest: manifest(products), workspace: context.workspace, evidence_directory: context.evidence, open_session: open_session, wait_poll_ms: 20] ++ options)
  end

  defp fixture(context, options \\ []), do: FixtureApp.start([evidence_directory: context.evidence] ++ options)

  # A start names its window's size, unless the test says it does not (`"window" => nil`).
  defp call!(state, name, arguments \\ %{}) do
    arguments = if name == "ui_start_app", do: opened_at(state, arguments), else: arguments
    {%{"output" => output, "success" => success}, state} = UiTools.call(name, arguments, state)
    {Jason.decode!(output), success, state}
  end

  defp opened_at(_state, %{"window" => nil} = arguments), do: Map.delete(arguments, "window")

  defp opened_at(state, arguments) do
    product = Enum.find(state.manifest.products, List.first(state.manifest.products), &(&1.name == arguments["product"]))
    if product.platform in [:web, :macos], do: Map.put_new(arguments, "window", %{"width" => 1280, "height" => 800}), else: arguments
  end

  defp started(context, product \\ web("Web"), options \\ []) do
    fake = fixture(context, options)
    state = new_state(context, [product], %{product.name => fake})
    {%{"state" => "running"}, true, state} = call!(state, "ui_start_app")
    {fake, state}
  end

  defp wait_until(condition) do
    if condition.() do
      :ok
    else
      Process.sleep(10)
      wait_until(condition)
    end
  end

  defp methods(fake), do: fake |> FakeAdapter.calls() |> Enum.map(&elem(&1, 0))

  test "the tools are the design's table, each an MCP tool with an object schema" do
    assert Enum.map(UiTools.tools("/evidence"), & &1["name"]) == @tool_names
    assert UiTools.tool_names() == @tool_names
    assert Enum.all?(UiTools.tools("/evidence"), &(&1["inputSchema"]["type"] == "object" and is_binary(&1["description"])))

    look = Enum.find(UiTools.tools("/evidence"), &(&1["name"] == "ui_look"))
    # The agent is told where the pictures are.
    assert look["description"] =~ "The picture comes with the answer"
    assert look["description"] =~ "read /evidence/<path>"
    assert Map.keys(look["inputSchema"]["properties"]) |> Enum.sort() == ~w(app_report crop full target within)
  end

  test "an unsupported tool answers its gap without calling the adapter, and the gap list grows once", context do
    capabilities = FakeAdapter.capabilities(%{"ui_resize" => %{"status" => "unsupported", "reason" => "Mac2 has no window rect"}})
    {fake, state} = started(context, web("Web"), capabilities: capabilities, honour_gaps: false)

    {gap, true, state} = call!(state, "ui_resize", %{"width" => 800, "height" => 600})
    assert gap == %{"gap" => "ui_resize", "adapter" => "web-fake", "reason" => "Mac2 has no window rect"}
    refute "resize" in methods(fake)

    {^gap, true, state} = call!(state, "ui_resize", %{"width" => 900, "height" => 600})
    assert UiTools.gaps(state) == [gap]
    {evidence, state} = UiTools.take_evidence(state)
    assert [%{kind: :gaps, label: "gaps.json", bytes: bytes}] = evidence
    assert Jason.decode!(bytes) == [gap]
    assert {[], _state} = UiTools.take_evidence(state)
  end

  test "an adapter answering gap is a gap too; a variant the adapter declares unsupported is one before the call", context do
    # The adapter declares every tool supported, then answers gap.
    fake =
      FakeAdapter.scripted([
        {"hello", {:result, FakeAdapter.hello()}},
        {"start", {:result, %{"state" => "running"}}},
        {"resize", {:result, %{"width" => 1280, "height" => 800}}},
        {"menu_bar", {:error, :gap, "web has no menu bar"}}
      ])

    state = new_state(context, [web("Web")], %{"Web" => fake})
    {_status, true, state} = call!(state, "ui_start_app")
    {%{"gap" => "ui_menu_bar", "reason" => "web has no menu bar"}, true, state} = call!(state, "ui_menu_bar")
    assert [%{"gap" => "ui_menu_bar"}] = UiTools.gaps(state)

    capabilities = FakeAdapter.capabilities(%{"ui_look.crop" => %{"status" => "unsupported", "reason" => "no crop"}})
    {fake, state} = started(context, web("Web"), capabilities: capabilities, honour_gaps: false)
    {%{"gap" => "ui_look.crop", "reason" => "no crop"}, true, _state} = call!(state, "ui_look", %{"target" => "crop", "crop" => %{"x" => 0, "y" => 0, "width" => 10, "height" => 10}})
    refute "look" in methods(fake)
  end

  test "a gap the adapter answers is the variant's the call asks for and the adapter limits; a false param asks for none", context do
    capabilities = FakeAdapter.capabilities(%{"ui_appearance.reduced_motion" => %{"status" => "limited", "limit" => "Chromium only"}})

    fake =
      FakeAdapter.scripted([
        {"hello", {:result, FakeAdapter.hello(capabilities)}},
        {"start", {:result, %{"state" => "running"}}},
        {"resize", {:result, %{"width" => 1280, "height" => 800}}},
        window_look(context, "one.png"),
        {"appearance", {:error, :gap, "this browser cannot reduce motion"}},
        window_look(context, "two.png"),
        {"appearance", {:error, :gap, "the app cannot be dark"}}
      ])

    state = new_state(context, [web("Web")], %{"Web" => fake})
    {_status, true, state} = call!(state, "ui_start_app")
    {%{"gap" => "ui_appearance.reduced_motion"}, true, state} = call!(state, "ui_appearance", %{"mode" => "dark", "reduced_motion" => true})
    {%{"gap" => "ui_appearance"}, true, _state} = call!(state, "ui_appearance", %{"mode" => "dark", "reduced_motion" => false})
  end

  test "ui_wait_for gives up at its bound with timeout", context do
    {_fake, state} = started(context)
    started_at = System.monotonic_time(:millisecond)

    {%{"error" => %{"code" => "timeout", "detail" => detail}}, false, _state} = call!(state, "ui_wait_for", %{"test_id" => "nothing", "timeout_ms" => 300})

    elapsed = System.monotonic_time(:millisecond) - started_at
    assert elapsed >= 300 and elapsed < 2_000
    assert detail =~ ~s(nothing matching {"test_id":"nothing"} was visible within 300 ms)
  end

  test "a wait in vain says the page it waited on and one that failed to load by name, and an app with no page none", context do
    {_fake, state} = started(context, web("Web"))
    wait = %{"test_id" => "nothing", "timeout_ms" => 50}
    {%{"error" => %{"code" => "timeout", "page" => page}}, false, state} = call!(state, "ui_wait_for", wait)
    assert page == %{"url" => "http://app.test/", "title" => "Fixture"}

    {_left, true, state} = call!(state, "ui_click", %{"target" => %{"test_id" => "outside"}})
    {%{"error" => %{"code" => "timeout", "page" => page, "detail" => detail}}, false, _state} = call!(state, "ui_wait_for", wait)
    assert page == %{"url" => "http://outside.invalid/", "outside_app" => true, "error" => "net::ERR_NAME_NOT_RESOLVED"}
    assert detail =~ "was visible within 50 ms"
    assert String.ends_with?(detail, "The tab is on a page that failed to load: http://outside.invalid/, net::ERR_NAME_NOT_RESOLVED")

    {_fake, state} = started(context, web("Web"), tells_page: false)
    {%{"error" => told}, false, _state} = call!(state, "ui_wait_for", wait)
    assert Map.keys(told) == ["code", "detail"]
  end

  test "ui_open answers the page it opened, and with `look` what it shows, in the one call", context do
    {fake, state} = started(context, web("Web"))
    {%{"page" => %{"url" => _url}, "view" => %{"picture" => _picture}}, true, state} = call!(state, "ui_open", %{"route" => "/other", "look" => "window"})
    assert ["open", "look"] == fake |> methods() |> Enum.take(-2)

    {%{"view" => %{"picture" => _crop}}, true, state} =
      call!(state, "ui_open", %{"back" => true, "look" => "crop", "crop" => %{"x" => 0, "y" => 0, "width" => 50, "height" => 40}})

    {opened, true, state} = call!(state, "ui_open", %{"route" => "/", "look" => false})
    refute is_map_key(opened, "view")
    {%{"error" => %{"code" => "not_found"}}, false, state} = call!(state, "ui_open", %{"route" => "/gone", "look" => "window"})
    asked = length(methods(fake))
    {%{"error" => %{"code" => "invalid_params", "detail" => detail}}, false, _state} = call!(state, "ui_open", %{"route" => "/", "look" => "page"})
    assert detail =~ ~s(`look` is "page")
    assert length(methods(fake)) == asked
  end

  test "ui_wait_for answers the element once it is in the state, an absent one once it is gone, and an adapter's other errors at once", context do
    {fake, state} = started(context)

    {%{"element" => %{"test_id" => "save"}}, true, state} = call!(state, "ui_wait_for", %{"test_id" => "save", "state" => "enabled"})
    {%{}, true, state} = call!(state, "ui_wait_for", %{"test_id" => "gone", "absent" => true})
    {%{"error" => %{"code" => "timeout"}}, false, state} = call!(state, "ui_wait_for", %{"test_id" => "save", "absent" => true, "timeout_ms" => 100})
    # Item 20 is in the tree but not visible.
    {%{"error" => %{"code" => "timeout"}}, false, state} = call!(state, "ui_wait_for", %{"test_id" => "item-20", "timeout_ms" => 100})
    {%{"error" => %{"code" => "invalid_params"}}, false, state} = call!(state, "ui_wait_for", %{"timeout_ms" => "soon"})

    for {tool, arguments} <- [{"ui_wait_for", %{"role" => "pane"}}, {"ui_find", %{"role" => "pane"}}, {"ui_click", %{"target" => %{"role" => "pane"}}}] do
      {%{"error" => %{"code" => "invalid_params", "detail" => refusal}}, false, _state} = call!(state, tool, arguments)
      assert refusal =~ ~s|#/role: "pane" is not one of button, link, |
      assert refusal =~ "A landmark (banner, navigation, main, "
    end

    # A web page's own role name reaches the adapter as the listed role its elements are shown under.
    before = length(FakeAdapter.calls(fake))
    {_found, _success, state} = call!(state, "ui_find", %{"role" => "radio", "name" => "Share"})
    {_clicked, _success, _state} = call!(state, "ui_click", %{"target" => %{"role" => "banner"}})
    finds = for {"find", locator} <- fake |> FakeAdapter.calls() |> Enum.drop(before), do: locator
    assert finds == [%{"role" => "other", "name" => "Share"}, %{"role" => "group"}]

    {%{"element" => %{"test_id" => "save"}}, true, _state} = call!(state, "ui_wait_for", %{"test_id" => "save", "timeout_ms" => "soon"})

    replies = [{"hello", {:result, FakeAdapter.hello()}}, {"start", {:result, %{"state" => "running"}}}, {"find", {:error, :app_crashed, "it quit"}}]
    phone = %Product{name: "phone", kind: :client, platform: :android, ui: %Ui{target: %{app_package: "dev.phone"}}}
    {_started, true, state} = call!(new_state(context, [phone], %{"phone" => FakeAdapter.scripted(replies)}), "ui_start_app")
    {%{"error" => %{"code" => "app_crashed"}}, false, _state} = call!(state, "ui_wait_for", %{"test_id" => "save"})
  end

  test "ui_wait_for answers what is there under another role than `other` or `text`, saying its role, and waits for a role that says a kind", context do
    {_fake, state} = started(context)

    for {arguments, test_id, note} <- [
          {%{"role" => "other", "name" => "Drop files"}, "drop", "Its role is group, not other."},
          {%{"role" => "text", "text" => "Save", "state" => "enabled"}, "save", "Its role is button, not text."}
        ] do
      {%{"element" => %{"test_id" => ^test_id}, "note" => ^note}, true, _state} = call!(state, "ui_wait_for", arguments)
    end

    # The role asked for is taken when it is there, and nothing is said of it.
    {found, true, state} = call!(state, "ui_wait_for", %{"role" => "other", "name" => "Attach"})
    refute Map.has_key?(found, "note")

    for arguments <- [
          %{"role" => "heading", "name" => "Save"},
          # A web page's own role is a kind, though its elements are shown as `other`.
          %{"role" => "radio", "name" => "Save"},
          # Item 20 is in the tree but not visible.
          %{"role" => "text", "name" => "Item 20"},
          %{"role" => "text", "text" => "Not there yet"},
          %{"role" => "text", "within" => "1:save"}
        ] do
      {%{"error" => %{"code" => "timeout"}}, false, _state} = call!(state, "ui_wait_for", Map.put(arguments, "timeout_ms", 100))
    end
  end

  test "ui_wait_for takes what was asked for as `other` or `text` as gone once it is under no role, and names what is left", context do
    {_fake, state} = started(context)
    wait = &call!(state, "ui_wait_for", Map.merge(%{"absent" => true, "timeout_ms" => 100}, &1))

    for {arguments, left} <- [
          {%{"role" => "text", "text" => "Save"}, ~s|{"name":"Save","role":"button","test_id":"save","text":"Save"}|},
          {%{"role" => "other", "name" => "Drop files"}, ~s|{"name":"Drop files","role":"group","test_id":"drop"}|}
        ] do
      {%{"error" => %{"code" => "timeout", "detail" => detail}}, false, _state} = wait.(arguments)
      assert String.ends_with?(detail, "was gone within 100 ms. Still on the screen: " <> left), detail
    end

    # Hidden is gone, and an element of another kind than the one asked is another element.
    for arguments <- [%{"role" => "text", "name" => "Item 20"}, %{"role" => "other", "name" => "Nowhere"}, %{"role" => "heading", "name" => "Save"}] do
      assert {%{}, true, _state} = wait.(arguments)
    end
  end

  test "ui_wait_for takes an element below the fold as there, as ui_find does, and never as gone", context do
    {_fake, state} = started(context)
    {%{}, true, state} = call!(state, "ui_open", %{"route" => "/other"})
    {%{"elements" => [%{"states" => states}]}, true, state} = call!(state, "ui_find", %{"test_id" => "end"})
    assert states == ["enabled", "out_of_view"]
    {%{"element" => %{"test_id" => "end", "states" => ^states}}, true, state} = call!(state, "ui_wait_for", %{"test_id" => "end"})
    {%{"error" => %{"code" => "timeout", "detail" => detail}}, false, _state} = call!(state, "ui_wait_for", %{"test_id" => "end", "absent" => true, "timeout_ms" => 50})
    assert detail =~ "Still on the screen"
  end

  test "a wait in vain says what a find does: the element under another role, the nearest names, or that it is there and not in the state", context do
    {_fake, state} = started(context)

    wait = fn state, arguments ->
      {%{"error" => %{"code" => "timeout", "detail" => detail}}, false, state} = call!(state, "ui_wait_for", Map.put(arguments, "timeout_ms", 50))
      {detail, state}
    end

    {detail, state} = wait.(state, %{"role" => "heading", "name" => "Save"})
    {%{"elements" => [], "none" => found_none}, true, state} = call!(state, "ui_find", %{"role" => "heading", "name" => "Save"})
    said = ~s|Nearest on the screen: {"name":"Save","role":"button","test_id":"save"}. It is there as role button: ask for it with that role, or with none.|
    assert String.contains?(detail, said) and String.contains?(found_none, said), detail

    {detail, state} = wait.(state, %{"test_id" => "item-20"})
    assert String.ends_with?(detail, ~s|It is there, hidden: {"name":"Item 20","role":"listitem","test_id":"item-20"}|)
    {detail, state} = wait.(state, %{"test_id" => "save", "state" => "checked"})
    assert String.ends_with?(detail, ~s|It is there, not checked, but enabled, visible: {"name":"Save","role":"button","test_id":"save"}|)

    # Below the fold, under another role.
    {%{}, true, state} = call!(state, "ui_open", %{"route" => "/other"})
    {detail, _state} = wait.(state, %{"role" => "heading", "name" => "The end"})
    assert detail =~ "It is there as role text"
  end

  test "a navigation's link to the open page is waited for as current, and a wait for another state says it is current", context do
    link = fn states -> {"find", {:result, %{"elements" => [Map.merge(element("1:data"), %{"role" => "link", "name" => "Data", "states" => states})]}}} end
    current = link.(["enabled", "current", "visible"])

    fake =
      FakeAdapter.scripted([
        {"hello", {:result, FakeAdapter.hello()}},
        {"start", {:result, %{"state" => "running"}}},
        {"resize", {:result, %{"width" => 1280, "height" => 800}}},
        current,
        current,
        current,
        {"status", {:result, %{"state" => "running"}}},
        link.([]),
        link.([])
      ])

    state = new_state(context, [web("Web")], %{"Web" => fake})
    {_status, true, state} = call!(state, "ui_start_app")
    {%{"element" => %{"name" => "Data"}}, true, state} = call!(state, "ui_wait_for", %{"name" => "Data", "state" => "current"})

    # Each wait asks once, sleeps to its bound and asks what is there.
    in_vain = fn state ->
      arguments = %{"name" => "Data", "state" => "selected", "timeout_ms" => 50}
      {%{"error" => %{"code" => "timeout", "detail" => detail}}, false, state} = call!(put_in(state.waits.poll_ms, 1_000), "ui_wait_for", arguments)
      {detail, state}
    end

    {detail, state} = in_vain.(state)
    assert detail =~ "It is there, not selected, but enabled, current, visible: "
    {detail, _state} = in_vain.(state)
    assert detail =~ "It is there, not selected, and in no state: "
  end

  test "a wait in vain on an app that then answers no find says why, and a fault is the fault", context do
    for {last, check} <- [
          {{:error, :timeout, "the page did not answer"},
           fn %{"error" => %{"code" => "timeout", "detail" => detail}} -> assert detail =~ "What is on the screen could not be read: timeout: the page did not answer" end},
          {{:error, :environment_fault, "no display server"}, fn answer -> assert %{"environment_fault" => %{"detail" => "no display server"}} = answer end}
        ] do
      fake =
        FakeAdapter.scripted([
          {"hello", {:result, FakeAdapter.hello()}},
          {"start", {:result, %{"state" => "running"}}},
          {"resize", {:result, %{"width" => 1280, "height" => 800}}},
          {"find", {:error, :not_found, "nothing matches"}},
          {"find", last},
          {"status", {:result, %{"state" => "running"}}}
        ])

      state = new_state(context, [web("Web")], %{"Web" => fake})
      {_status, true, state} = call!(state, "ui_start_app")
      # The wait asks once, sleeps to its bound and asks what is there.
      {answer, _success, _state} = call!(put_in(state.waits.poll_ms, 1_000), "ui_wait_for", %{"name" => "Ready", "timeout_ms" => 50})
      check.(answer)
    end
  end

  test "ui_wait_for counts a match still in the tree but hidden as gone", context do
    {_fake, state} = started(context)

    # Item 20 is in the tree but not visible; Item 1 is visible.
    {%{}, true, state} = call!(state, "ui_wait_for", %{"test_id" => "item-20", "absent" => true})
    {%{"error" => %{"code" => "timeout"}}, false, _state} = call!(state, "ui_wait_for", %{"test_id" => "item-1", "absent" => true, "timeout_ms" => 100})
  end

  test "ui_wait_for asks for a more specific query when a find matches more than it describes and none it describes is in the state", context do
    {_fake, state} = started(context)
    started_at = System.monotonic_time(:millisecond)

    # The crowd's 1,800 lines are found; none of the first 20 is selected.
    {%{"error" => %{"code" => "invalid_params", "detail" => detail}}, false, state} = call!(state, "ui_wait_for", %{"role" => "text", "state" => "selected"})
    assert detail =~ "the query must be more specific"
    assert System.monotonic_time(:millisecond) - started_at < 2_000, "it answers at once, not at the bound"

    # A state one of the first 20 is in is answered as ever.
    {%{"element" => %{"role" => "text"}}, true, _state} = call!(state, "ui_wait_for", %{"role" => "text"})

    hidden = Map.update!(element("1:hidden"), "states", &List.delete(&1, "visible"))

    fake =
      FakeAdapter.scripted([
        {"hello", {:result, FakeAdapter.hello()}},
        {"start", {:result, %{"state" => "running"}}},
        {"resize", {:result, %{"width" => 1280, "height" => 800}}},
        {"find", {:result, %{"elements" => List.duplicate(hidden, Protocol.find_limit()), "more" => true}}}
      ])

    state = new_state(context, [web("Web")], %{"Web" => fake})
    {_status, true, state} = call!(state, "ui_start_app")
    {%{"error" => %{"code" => "invalid_params", "detail" => detail}}, false, _state} = call!(state, "ui_wait_for", %{"role" => "button", "absent" => true})
    assert detail =~ "none of those is visible: the query must be more specific"
  end

  test "ui_wait_for keeps waiting through the adapter's own timeouts, within its bound", context do
    fake =
      FakeAdapter.start(
        fn
          "hello", _params, state -> {{:result, FakeAdapter.hello()}, state}
          "start", _params, state -> {{:result, %{"state" => "running"}}, state}
          "resize", size, state -> {{:result, size}, state}
          "find", _params, 0 -> {{:error, :timeout, "busy"}, 1}
          "find", _params, 1 -> {{:result, %{"elements" => [element("1:ready")]}}, 2}
        end,
        0
      )

    state = new_state(context, [web("Web")], %{"Web" => fake})
    {_status, true, state} = call!(state, "ui_start_app")
    {%{"element" => %{"handle" => "1:ready"}}, true, _state} = call!(state, "ui_wait_for", %{"name" => "Ready"})
  end

  test "ui_wait_for names what was still on the screen when its last finds gave no answer", context do
    fake =
      FakeAdapter.start(
        fn
          "hello", _params, state -> {{:result, FakeAdapter.hello()}, state}
          "start", _params, state -> {{:result, %{"state" => "running"}}, state}
          "resize", size, state -> {{:result, size}, state}
          "find", _params, 0 -> {{:result, %{"elements" => [element("1:save")]}}, 1}
          "find", _params, 1 -> {{:error, :timeout, "busy"}, 1}
          "status", _params, state -> {{:result, %{"state" => "running"}}, state}
        end,
        0
      )

    state = new_state(context, [web("Web")], %{"Web" => fake})
    {_status, true, state} = call!(state, "ui_start_app")
    wait = %{"test_id" => "save", "absent" => true, "timeout_ms" => 60}
    {%{"error" => %{"code" => "timeout", "detail" => detail}}, false, _state} = call!(put_in(state.waits.poll_ms, 1), "ui_wait_for", wait)
    assert detail =~ "was gone within 60 ms. Still on the screen: "
  end

  defp element(handle), do: %{"role" => "button", "states" => ["visible"], "frame" => %{"x" => 0, "y" => 0, "width" => 1, "height" => 1}, "handle" => handle}

  test "ui_open {component, state} opens on the catalog's product and ui_open {route} returns to the primary", context do
    app = desktop("Symphony.app", catalog: %Catalog{kind: :gallery, product: "SymphonyGallery", launch_args: ["--gallery"]}, app: %App{env: %{"SYMPHONY_FIXTURE" => "1"}})
    gallery = desktop("SymphonyGallery", [])
    {app_fake, gallery_fake} = {fixture(context), fixture(context)}
    state = new_state(context, [app, gallery], %{"Symphony.app" => app_fake, "SymphonyGallery" => gallery_fake})

    {_status, true, state} = call!(state, "ui_start_app", %{"product" => "Symphony.app"})
    assert [{"hello", _}, {"start", %{"target" => %{"bundle_id" => "dev.symphony.Symphony.app", "environment" => %{"SYMPHONY_FIXTURE" => "1"}}}}, {"resize", _}] = FakeAdapter.calls(app_fake)

    {%{}, true, state} = call!(state, "ui_open", Map.merge(@opened, %{"component" => "QueueRow", "state" => "dragging"}))
    assert [{"hello", _}, {"start", %{"target" => gallery_target}}, {"open", opened}, {"resize", size}] = FakeAdapter.calls(gallery_fake)
    assert opened == Map.merge(@opened, %{"component" => "QueueRow", "state" => "dragging"}) and size == @opened["window"]
    # The adapter fills the catalog's launch arguments for each entry.
    assert gallery_target["catalog"] == %{"kind" => "gallery", "launch_arguments" => ["--gallery"]}
    refute Map.has_key?(gallery_target, "launch_arguments")
    assert state.current == "SymphonyGallery"

    {_look, true, state} = call!(state, "ui_look", %{"target" => "window"})
    assert "look" in methods(gallery_fake)
    refute "look" in methods(app_fake)

    {%{}, true, state} = call!(state, "ui_open", %{"route" => "/"})
    assert List.last(FakeAdapter.calls(app_fake)) == {"open", %{"location" => "/"}}
    assert state.current == "Symphony.app"

    # The catalog lists on its own product; the current product stays.
    {%{"entries" => _entries}, true, state} = call!(state, "ui_catalog_list")
    assert state.current == "Symphony.app"
    refute "catalog_list" in methods(app_fake)

    # The catalog's session is open: a second entry reuses it.
    {%{}, true, _state} = call!(state, "ui_open", Map.merge(@opened, %{"component" => "Button", "state" => "default"}))
    assert ["hello", "start", "open", "resize", "look", "status", "catalog_list", "status", "open", "resize"] = methods(gallery_fake)
  end

  describe "the app's named places" do
    @fixture_places FixtureApp.fixture()["places"]

    # The fixture app with its places, and one only a start in `data: busy` can open.
    defp placed_app(extra \\ %{}) do
      nowhere = %{"description" => "Nowhere", "open" => %{"url" => "/other"}, "proof" => %{"test_id" => "gone"}}
      busy = %{"description" => "The other view, busy", "launch_settings" => %{"data" => "busy"}, "open" => %{"url" => "/other"}, "proof" => %{"test_id" => "title", "report" => %{"path" => "/other"}}}
      documents = @fixture_places |> Map.take(["home", "other"]) |> Map.merge(%{"nowhere" => nowhere, "busy" => busy}) |> Map.merge(extra)
      places = for {name, document} <- documents, into: %{}, do: {name, Places.from_document(name, document)}
      data = %{description: "Its data", values: Map.new(["busy", "quiet"], &{&1, %{env: %{"DATA" => &1}, arguments: [], route: nil, local_storage: %{}}}), pattern: nil, directory: nil, effect: nil}
      web("Web", ui: %Ui{target: %{base_url: "http://fixture.test", test_id_attribute: "data-cy"}, places: places, launch_settings: %{"data" => data}})
    end

    defp placed(context, settings \\ %{}, product \\ placed_app()) do
      fake = fixture(context)
      state = new_state(context, [product], %{"Web" => fake}, place_shown_ms: 60)
      {%{"app" => app}, true, state} = call!(state, "ui_start_app", %{"settings" => settings})
      {fake, state, app}
    end

    defp starts(fake), do: Enum.count(methods(fake), &(&1 == "start"))

    test "are told when it starts and listed with the one showing, and open by name with no start", context do
      {fake, state, app} = placed(context)
      assert %{"product" => "Web", "platform" => "web", "adapter" => "web-fake", "places" => listed} = app
      assert Enum.map(listed, & &1["place"]) == ["busy", "home", "nowhere", "other"]

      assert {%{"places" => ^listed, "showing" => [%{"place" => "home"}], "start" => start}, true, state} = call!(state, "ui_places")
      assert [%{"name" => "data", "required" => false}] = start["settings"]
      assert {%{"place" => "other"} = opened, true, state} = call!(state, "ui_open", %{"place" => "other"})
      refute Map.has_key?(opened, "restarted")
      assert {%{"showing" => shown}, true, _state} = call!(state, "ui_places")
      assert "other" in Enum.map(shown, & &1["place"])
      assert starts(fake) == 1
    end

    test "are refused before anything opens when the name, a param or the call is wrong, and one opens only in an app started", context do
      {fake, state, _app} = placed(context)
      opens = fn -> Enum.count(methods(fake), &(&1 == "open")) end
      before = opens.()
      assert {%{"error" => %{"code" => "invalid_params", "detail" => unknown}}, false, state} = call!(state, "ui_open", %{"place" => "cart"})
      assert unknown =~ ~s("cart" is not a place of Web) and unknown =~ "`home`" and unknown =~ "Nothing was opened."
      assert {%{"error" => %{"detail" => both}}, false, state} = call!(state, "ui_open", %{"place" => "home", "route" => "/"})
      assert both =~ "{{tool:ui_open}} takes `place` with `params` alone, not `route`"
      assert {%{"error" => %{"detail" => param}}, false, _state} = call!(state, "ui_open", %{"place" => "home", "params" => %{"id" => "1"}})
      assert param =~ "id"
      assert opens.() == before

      stopped = new_state(context, [placed_app()], %{"Web" => fake})
      assert {%{"error" => %{"code" => "no_session"}}, false, _state} = call!(stopped, "ui_open", %{"place" => "home"})
    end

    test "are listed before any app starts, for each product the pass drives, as the workspace's manifest names them now", context do
      other = web("Other", ui: %Ui{target: %{base_url: "http://other.test"}})
      stopped = new_state(context, [placed_app(), other], %{}, subjects: ["Web"])
      assert {%{"products" => [%{"product" => "Web", "places" => places}], "app" => "not started", "next" => next}, true, _state} = call!(stopped, "ui_places")
      assert Enum.map(places, & &1["place"]) == ["busy", "home", "nowhere", "other"]
      assert next =~ "{{tool:ui_start_app}}"

      # A coding run's agent added a product; a manifest that is refused is the answer.
      added = fn _workspace -> {:ok, %{manifest: manifest([placed_app(), other]), subjects: ["Web", "Other"]}} end
      coding = new_state(context, [placed_app()], %{}, rebuild_on_change: true, read_software: added)
      assert {%{"products" => [%{"product" => "Web"}, %{"product" => "Other", "places" => []}]}, true, _state} = call!(coding, "ui_places")
      no_parts = fn _workspace -> {:error, "parts is missing"} end
      refused = new_state(context, [placed_app()], %{}, rebuild_on_change: true, read_software: no_parts)
      assert {%{"error" => %{"code" => "invalid_params", "detail" => "parts is missing"}}, false, _state} = call!(refused, "ui_places")
    end

    test "come with what a start of each product takes, and its example is a first start that is right", context do
      effect = %{env: %{}, arguments: [], route: nil, local_storage: %{}}
      appearance = %{description: "Light or dark", values: %{"light" => effect, "dark" => effect}, pattern: nil, directory: nil, effect: nil}
      target = %{base_url: "http://fixture.test", test_id_attribute: "data-cy"}
      site = web("site", ui: %Ui{target: target, launch_settings: %{"appearance" => appearance}, window_sizes: %{"desktop" => {1440, 900}}})
      phone = %Product{name: "droid", kind: :client, platform: :android, ui: %Ui{target: %{}}}
      state = new_state(context, [site, phone], %{"site" => fixture(context)})

      {%{"products" => [%{"product" => "site", "start" => start}, %{"product" => "droid", "start" => plain}], "next" => next}, true, state} = call!(state, "ui_places")

      assert start == %{
               "window" => %{"required" => true, "takes" => "site declares `desktop` (1440x900 px); or give {width, height} in px."},
               "settings" => [%{"name" => "appearance", "description" => "Light or dark", "takes" => "one of `dark`, `light`", "required" => true}],
               "example" => %{"product" => "site", "window" => "desktop", "settings" => %{"appearance" => "light"}}
             }

      assert plain == %{"settings" => [], "example" => %{"product" => "droid"}}
      assert next =~ "with what its `start` says it takes"

      {result, _state} = UiTools.call("ui_start_app", start["example"], state)
      assert %{"success" => true, "output" => output} = result
      assert Jason.decode!(output)["window"] == %{"width" => 1440, "height" => 900}
    end

    test "one that needs a launch setting the app runs without starts it again in it, and says so, once", context do
      {fake, state, _app} = placed(context, %{"data" => "quiet"})
      assert {%{"place" => "busy", "restarted" => why}, true, state} = call!(state, "ui_open", %{"place" => "busy"})
      assert why == "it ran without data busy, which the place needs"
      assert starts(fake) == 2
      assert ["quiet", "busy"] == for({"start", params} <- FakeAdapter.calls(fake), do: params["target"]["environment"]["DATA"])

      assert {opened, true, _state} = call!(state, "ui_open", %{"place" => "busy"})
      refute Map.has_key?(opened, "restarted")
      assert starts(fake) == 2
    end

    test "one that needs a setting the product refuses, or whose app does not stop, says why", context do
      wrong = put_in(@fixture_places["home"], ["launch_settings"], %{"data" => "none"})
      {_fake, state, _app} = placed(context, %{}, placed_app(%{"wrong" => wrong}))
      assert {%{"error" => %{"code" => "invalid_params", "detail" => "data takes " <> _values}}, false, _state} = call!(state, "ui_open", %{"place" => "wrong"})

      {_fake, state, _app} = placed(context)
      installed = %{state | installed: MapSet.new(["Web"])}
      assert {%{"error" => %{"code" => "app_running", "detail" => detail}}, false, _state} = call!(installed, "ui_open", %{"place" => "busy"})
      assert detail =~ "Web runs a build installed over the one it starts from, and it ran without data busy"
    end

    test "Symphony's own opening answers the place, or what shows with its picture, the pass's fault until that place opens", context do
      {fake, state, _app} = placed(context)
      open = fn place, state -> with({%{"output" => output, "success" => true}, state} <- UiTools.open_place(%{"place" => place, "params" => %{}}, state), do: {Jason.decode!(output), state}) end

      assert {%{"failed" => %{"code" => "place_not_shown", "detail" => detail, "picture" => picture}}, state} = open.("nowhere", state)
      assert detail =~ "nowhere"
      assert File.exists?(Path.join(context.evidence, Path.basename(picture)))
      # No agent is shown that picture: only its path is said.
      assert [_look | _more] = looks = for({"look", params} <- FakeAdapter.calls(fake), do: params)
      refute Enum.any?(looks, &is_map_key(&1, "preview"))
      assert [%{kind: "place", product: "Web", detail: fault}] = UiTools.faults(state)
      assert fault =~ "place_not_shown: " and fault =~ "Picture of what shows: #{picture}."

      assert {%{"opened" => %{"place" => "other"}}, state} = open.("other", state)
      assert [%{kind: "place"}] = UiTools.faults(state)

      fixed = put_in(state.sessions["Web"].product.ui.places["nowhere"].proof, state.sessions["Web"].product.ui.places["other"].proof)
      assert {%{"opened" => %{"place" => "nowhere"}}, state} = open.("nowhere", fixed)
      assert UiTools.faults(state) == []

      # One record's page that opens says nothing of another's.
      row = %{"description" => "A row", "params" => %{"id" => %{"pattern" => ".+", "example" => "1"}}, "open" => %{"url" => "/"}, "proof" => %{"test_id" => "{id}"}}
      {_fake, rows, _app} = placed(context, %{}, placed_app(%{"row" => row}))
      open_row = fn id, state -> elem(UiTools.open_place(%{"place" => "row", "params" => %{"id" => id}}, state), 1) end
      rows = open_row.("save", open_row.("none-such", rows))
      assert [%{kind: "place", detail: none_such}] = UiTools.faults(rows)
      assert none_such =~ "none-such"

      # With no app to take a picture of, the failure stands without one.
      stopped = new_state(context, [placed_app()], %{})
      assert {%{"failed" => %{"code" => "no_session"} = failed}, _state} = open.("home", stopped)
      refute Map.has_key?(failed, "picture")
    end

    test "Symphony's own check opens each in the settings it needs, one start for those alike, and names what failed", context do
      fake = fixture(context)
      state = new_state(context, [placed_app()], %{"Web" => fake}, place_shown_ms: 60)
      checked = %{"product" => "Web", "window" => %{"width" => 1280, "height" => 800}}
      check = fn names, state -> UiTools.check_places(Map.put(checked, "places", names), state) end
      assert {%{"output" => output, "success" => true}, state} = check.(["home", "nowhere", "other"], state)
      assert [%{"place" => "home"} = home, %{"place" => "nowhere", "problem" => problem}, %{"place" => "other", "problem" => shared}] = Jason.decode!(output)["checked"]
      refute Map.has_key?(home, "problem")
      assert is_integer(home["opened_ms"])
      assert problem =~ "place_not_shown"
      assert shared =~ "the proof of `busy` also holds on it"
      assert starts(fake) == 1

      assert {%{"output" => unknown, "success" => false}, state} = check.(["cart"], state)
      assert unknown =~ "Web has no place named cart"
      assert {%{"success" => false}, _state} = UiTools.check_places(%{"product" => "Shop", "places" => []}, state)

      refused = %{"product" => "Web", "places" => ["home"], "window" => %{"width" => 1280, "height" => 800}, "settings" => %{"data" => "none"}}
      assert {%{"output" => output, "success" => true}, _state} = UiTools.check_places(refused, state)
      assert [%{"problem" => "the app did not start in " <> why} = not_started] = Jason.decode!(output)["checked"]
      assert why =~ "data takes `busy`, `quiet`, not `none`"
      refute Map.has_key?(not_started, "opened_ms")
    end

    test "Symphony's own check starts the app once for places that need no settings beside those that do", context do
      fake = fixture(context)
      state = new_state(context, [placed_app()], %{"Web" => fake}, place_shown_ms: 60)
      checked = %{"product" => "Web", "window" => %{"width" => 1280, "height" => 800}}
      check = fn names, state -> UiTools.check_places(Map.put(checked, "places", names), state) end
      assert {%{"success" => true}, state} = check.(["home", "busy"], state)
      assert starts(fake) == 1
      assert {%{"success" => true}, _state} = check.(["busy"], state)
      assert starts(fake) == 2
    end

    # An adapter that answers `answers` by method, each once and the last again, and else runs the app.
    defp answering(context, answers, product \\ placed_app()) do
      answer = fn method, _params, answers ->
        case answers[method] do
          nil when method == "hello" -> {{:result, FakeAdapter.hello()}, answers}
          nil when method == "status" -> {{:result, %{"state" => "running", "report" => %{"path" => "/"}}}, answers}
          nil when method == "resize" -> {{:result, %{"width" => 1280, "height" => 800}}, answers}
          nil -> {{:result, %{"state" => "running"}}, answers}
          [last] -> {last, answers}
          [first | rest] -> {first, Map.put(answers, method, rest)}
        end
      end

      fake = FakeAdapter.start(answer, answers)
      state = new_state(context, [product], %{"Web" => fake}, place_shown_ms: 60)
      {_started, true, state} = call!(state, "ui_start_app")
      state
    end

    test "an app that does not stop, or not start again, in a place's settings fails its opening with why", context do
      state = answering(context, %{"stop" => [{:error, :adapter_fault, "still running (pid 9)"}]})
      assert {%{"error" => %{"code" => "adapter_fault", "detail" => "still running (pid 9)" <> _rest}}, false, _state} = call!(state, "ui_open", %{"place" => "busy"})
      state = answering(context, %{"start" => [{:result, %{"state" => "running"}}, {:error, :app_crashed, "it quit"}]})
      assert {%{"error" => %{"code" => "app_crashed", "detail" => "it quit" <> _rest}}, false, _state} = call!(state, "ui_open", %{"place" => "busy"})
    end

    test "a host that lacks what opening takes, or an adapter that opens no request, fails Symphony's own opening by name", context do
      state = answering(context, %{"open" => [{:error, :environment_fault, "no display"}]})
      assert {%{"output" => output, "success" => true}, _state} = UiTools.open_place(%{"place" => "other"}, state)
      assert %{"failed" => %{"code" => "environment_fault", "detail" => fault}} = Jason.decode!(output)
      assert fault =~ "no display"

      # A hang is told by when it came: as the place was opened, or as the app was made ready for it.
      failed = fn answers, place ->
        assert {%{"output" => output, "success" => true}, _state} = UiTools.open_place(%{"place" => place}, answering(context, answers))
        Jason.decode!(output)["failed"]
      end

      late = {:error, :timeout, "no answer"}
      assert %{"code" => "timeout", "opening" => true} = failed.(%{"open" => [late]}, "other")
      assert %{"code" => "app_crashed", "opening" => true} = failed.(%{"open" => [{:error, :app_crashed, "it quit"}]}, "other")
      assert %{"code" => "timeout"} = making_ready = failed.(%{"stop" => [late]}, "busy")
      refute is_map_key(making_ready, "opening")

      asked = %{"description" => "By request", "open" => %{"request" => %{"view" => "other"}}, "proof" => %{"test_id" => "title"}}
      capabilities = FakeAdapter.capabilities(%{"ui_open.request" => %{"status" => "unsupported", "reason" => "a page opens by its URL"}})
      product = placed_app(%{"asked" => asked})
      state = new_state(context, [product], %{"Web" => fixture(context, capabilities: capabilities)}, place_shown_ms: 60)
      {_started, true, state} = call!(state, "ui_start_app")
      assert {%{"output" => output, "success" => true}, _state} = UiTools.open_place(%{"place" => "asked"}, state)
      assert %{"failed" => %{"code" => "gap", "detail" => "ui_open.request: a page opens by its URL"}} = Jason.decode!(output)
    end

    test "a name nothing matches keeps the adapter's words when the screen cannot be read", context do
      missing = {:error, :not_found, "nothing is named Pay"}

      state =
        answering(context, %{"click" => [missing], "find" => [missing], "look" => [{:error, :adapter_fault, "no tree"}]})

      assert {%{"error" => %{"code" => "not_found", "detail" => "nothing is named Pay" <> _rest}}, false, _state} = call!(state, "ui_click", %{"target" => %{"role" => "button", "name" => "Pay"}})
    end

    test "a name nothing matches answers the nearest on the screen, and the place it names", context do
      {_fake, state, _app} = placed(context)
      assert {%{"error" => %{"code" => "not_found", "detail" => near}}, false, state} = call!(state, "ui_click", %{"target" => %{"role" => "button", "name" => "Saved"}})
      assert near =~ "Save"
      assert {%{"error" => %{"code" => "not_found", "detail" => place}}, false, _state} = call!(state, "ui_click", %{"target" => %{"test_id" => "title-of-other"}})
      assert is_binary(place)
      assert {%{"changed" => true}, true, _state} = call!(state, "ui_click", %{"target" => %{"test_id" => "save"}})
    end
  end

  test "a reused app that names no appearance is put back in the one it was launched in", context do
    {:ok, desktop} = Agent.start_link(fn -> "dark" end)
    {fake, state} = started(context, web("Web"), desktop: desktop)
    {%{"was" => "dark"}, true, state} = call!(state, "ui_appearance", %{"mode" => "light"})
    {%{"reused" => true}, true, _state} = call!(state, "ui_start_app")
    assert Agent.get(desktop, & &1) == "dark"
    assert Enum.count(methods(fake), &(&1 == "start")) == 1

    # An adapter that cannot switch has an app no one switched.
    fixed = FakeAdapter.capabilities(%{"ui_appearance" => %{"status" => "unsupported", "reason" => "the platform has one"}})
    {fake, state} = started(context, web("Web"), capabilities: fixed)
    {%{"reused" => true}, true, state} = call!(state, "ui_start_app")
    refute "appearance" in methods(fake)

    # Its route opens in the appearance it has, whichever the call names.
    {_opened, true, _state} = call!(state, "ui_open", %{"route" => "/", "appearance" => "dark"})
    refute "appearance" in methods(fake)
    assert List.last(methods(fake)) == "open"
  end

  test "a reused app's logs are this start's alone: what it and its environment logged before are an earlier step's", context do
    server = web("Server", app: %App{start: step("echo up; while [ ! -f go ]; do sleep 0.05; done; echo later; sleep 30"), foreground: true, ready: "true"}, ui: nil)
    fake = fixture(context)
    state = new_state(context, [server, web("App", app: %App{needs: ["Server"]})], %{"App" => fake})
    {_status, true, state} = call!(state, "ui_start_app", %{"product" => "App"})
    texts = fn state -> with {%{"entries" => entries}, true, _state} <- call!(state, "ui_logs"), do: Enum.map(entries, & &1["text"]) end
    wait_until(fn -> texts.(state) == ["fixture ready", "up"] end)

    {%{"reused" => true}, true, state} = call!(state, "ui_start_app", %{"product" => "App"})
    assert texts.(state) == []
    File.write!(Path.join(context.workspace, "go"), "")
    wait_until(fn -> texts.(state) == ["later"] end)

    {_running, true, state} = call!(state, "ui_relaunch")
    assert texts.(state) == ["fixture ready", "later"]
    {_stopped, true, _state} = call!(state, "ui_stop_app")
  end

  test "the logs of an app that prints a lot fit one answer, are narrowed when asked, and are whole with all", context do
    server = web("Server", app: %App{start: step("seq -f 'request %0200g' 1 150; echo up; sleep 30"), foreground: true, ready: "true"}, ui: nil)
    state = new_state(context, [server, web("App", app: %App{needs: ["Server"]})], %{"App" => fixture(context)})
    {_status, true, state} = call!(state, "ui_start_app", %{"product" => "App"})
    wait_until(fn -> match?({%{"entries" => [%{"text" => "up"}]}, true, _state}, call!(state, "ui_logs", %{"text" => "up"})) end)

    {%{"entries" => entries, "left_out" => %{"entries" => left_out}}, true, state} = call!(state, "ui_logs")
    assert hd(entries)["text"] == "fixture ready"
    assert List.last(entries)["text"] == "up"
    assert length(entries) + left_out == 152

    {%{"entries" => whole} = answer, true, state} = call!(state, "ui_logs", %{"all" => true})
    assert length(whole) == 152
    refute Map.has_key?(answer, "left_out")

    {%{"entries" => [%{"text" => "up"}]}, true, state} = call!(state, "ui_logs", %{"source" => "app:Server", "text" => "UP"})
    {%{"error" => %{"code" => "invalid_params", "detail" => detail}}, false, _state} = call!(state, "ui_logs", %{"lines" => 5})
    assert detail =~ "{{tool:ui_logs}} takes no `lines`. It takes `level`"
  end

  test "an app whose adapter reads no logs is reused all the same", context do
    no_logs = FakeAdapter.capabilities(%{"ui_logs" => %{"status" => "unsupported", "reason" => "the platform keeps none"}})
    state = new_state(context, [web("App")], %{"App" => fixture(context, capabilities: no_logs)})
    {_status, true, state} = call!(state, "ui_start_app", %{"product" => "App"})
    assert {%{"reused" => true}, true, _state} = call!(state, "ui_start_app", %{"product" => "App"})
  end

  test "an app that shows one of its own catalog's entries is not the one a start asks for", context do
    {_fake, state} = started(context, web("Web", catalog: %Catalog{kind: :storybook}))
    {%{}, true, state} = call!(state, "ui_open", Map.merge(@opened, %{"component" => "Button", "state" => "default"}))
    {%{"error" => %{"code" => "app_running", "detail" => detail}}, false, _state} = call!(state, "ui_start_app")
    assert detail == "Web is running with a catalog entry opened in it since its launch: stop it with {{tool:ui_stop_app}}, then start it"
  end

  describe "each product's appearance, on the one desktop they share," do
    defp app_and_gallery(context, app_options \\ []) do
      {:ok, desktop} = Agent.start_link(fn -> "light" end)
      gallery = %Catalog{kind: :gallery, product: "Gallery", launch_args: ["--follow", "{request}"]}
      fakes = %{"App" => fixture(context, [desktop: desktop] ++ app_options), "Gallery" => fixture(context, desktop: desktop)}
      state = new_state(context, [desktop("App", catalog: gallery), desktop("Gallery", kind: :catalog)], fakes)
      {%{"state" => "running"}, true, state} = call!(put_in(state.waits.redraw_ms, 60), "ui_start_app", %{"product" => "App"})
      {%{}, true, state} = call!(state, "ui_open", Map.merge(@opened, %{"component" => "Button", "state" => "default"}))
      assert Agent.get(desktop, & &1) == "dark"
      {desktop, fakes["App"], state}
    end

    test "is put back when the app is the current one again, before its route opens", context do
      {desktop, app, state} = app_and_gallery(context)
      {%{}, true, state} = call!(state, "ui_open", %{"route" => "/other"})
      assert Agent.get(desktop, & &1) == "light"
      size = %{"width" => 1280, "height" => 800}
      calls = app |> FakeAdapter.calls() |> Enum.drop(3)
      assert [{"resize", ^size}, {"look", _}, {"appearance", %{"mode" => "light"}}, {"look", _} | _] = calls
      assert List.last(calls) == {"open", %{"location" => "/other"}}

      # The app's own switch is the one it comes back to.
      {_switched, true, state} = call!(state, "ui_appearance", %{"mode" => "dark"})
      {%{}, true, state} = call!(state, "ui_open", Map.merge(@opened, %{"component" => "Button", "state" => "default", "appearance" => "light"}))
      {%{}, true, _state} = call!(state, "ui_open", %{"route" => "/"})
      assert Agent.get(desktop, & &1) == "dark"
    end

    test "that the app does not draw again fails each return to it, and the gallery stays the current one", context do
      {_desktop, _app, state} = app_and_gallery(context)
      # The app's window no longer changes with the desktop.
      state = put_in(state.waits.redraw_ms, 0)

      for _return <- 1..2, reduce: state do
        state ->
          {%{"error" => %{"code" => "app_not_redrawn"}}, false, state} = call!(state, "ui_open", %{"route" => "/"})
          assert state.current == "Gallery"
          state
      end
    end
  end

  describe "a catalog entry whose address carries its appearance" do
    # The story draws the appearance its address names, and no switch of the browser's colour scheme.
    defp storybook(context, address \\ "/iframe.html?id={component}--{state}&globals=theme:{appearance}", start \\ &FixtureApp.start/1) do
      server = %App{start: step("sleep 300"), foreground: true, ready: "true"}
      site = web("Site", app: server, catalog: %Catalog{kind: :storybook, product: "Stories", url_template: address})
      stories = %{web("Stories") | kind: :catalog, app: server}
      fake = start.(evidence_directory: context.evidence, follows_appearance: false)
      records = Path.join(Path.dirname(context.workspace), "records")
      state = new_state(context, [site, stories], %{"Stories" => fake}, app_options: [records_dir: records])
      on_exit(fn -> UiTools.close(state) end)
      {%{"state" => "running"}, true, state} = call!(put_in(state.waits.redraw_ms, 60), "ui_start_app", %{"product" => "Stories"})
      {fake, state}
    end

    defp open_button(state), do: call!(state, "ui_open", Map.merge(@opened, %{"component" => "Button", "state" => "default", "appearance" => "light"}))
    defp calls_after(fake, count), do: fake |> FakeAdapter.calls() |> Enum.drop(count)

    test "is opened again in the one asked for, in the window as it is, with no redraw awaited", context do
      {fake, state} = storybook(context)
      {%{}, true, state} = open_button(state)
      {_resized, true, state} = call!(state, "ui_resize", %{"width" => 500, "height" => 700})
      before = length(FakeAdapter.calls(fake))

      {answer, true, state} = call!(state, "ui_appearance", %{"mode" => "dark"})
      assert %{"mode" => "dark", "was" => "light", "opened_again" => "Button/default, whose address" <> _} = answer
      assert [{"appearance", %{"mode" => "dark"}}, {"open", entry}] = calls_after(fake, before)
      assert entry == %{"component" => "Button", "state" => "default", "appearance" => "dark"}

      # In the one it shows, nothing is opened: what was done in it stays.
      before = length(FakeAdapter.calls(fake))
      {same, true, state} = call!(state, "ui_appearance", %{"mode" => "dark"})
      assert same == %{"mode" => "dark", "was" => "dark"}
      assert [{"appearance", _dark}] = calls_after(fake, before)

      {%{"view" => %{"tree" => _tree}}, true, _state} = call!(state, "ui_appearance", %{"mode" => "light", "look" => "window"})
      assert ["appearance", "open", "look"] = fake |> calls_after(before + 1) |> Enum.map(&elem(&1, 0)) |> Enum.take(3)
    end

    test "never holds back the next step's start: the app is reused, and the entry's next switch opens it again", context do
      {fake, state} = storybook(context)
      {%{}, true, state} = open_button(state)
      {_switched, true, state} = call!(state, "ui_appearance", %{"mode" => "dark"})
      {%{"reused" => true}, true, state} = call!(state, "ui_start_app", %{"product" => "Stories"})
      assert Enum.count(methods(fake), &(&1 == "start")) == 1

      before = length(FakeAdapter.calls(fake))
      {%{"was" => "dark", "opened_again" => _again}, true, _state} = call!(state, "ui_appearance", %{"mode" => "light"})
      assert [{"appearance", _light}, {"open", %{"appearance" => "light"}}] = calls_after(fake, before)
    end

    test "is no longer the view once a route, an earlier page, another tab or a fresh start opened, so a page that ignores the switch fails", context do
      {_fake, state} = storybook(context)

      leaves = [
        {"ui_open", %{"route" => "/other"}},
        {"ui_open", %{"back" => true}},
        {"ui_tabs", %{"action" => "new", "url" => "/other"}},
        {"ui_relaunch", %{}}
      ]

      for {tool, arguments} <- leaves, reduce: state do
        state ->
          {%{}, true, state} = call!(state, "ui_open", %{"route" => "/"})
          {%{}, true, state} = open_button(state)
          assert %{params: %{"component" => "Button"}} = state.appearances["Stories"].catalog_entry
          {_left, true, state} = call!(state, tool, arguments)
          assert state.appearances["Stories"].catalog_entry == nil
          state = put_in(state.waits.redraw_ms, 0)
          {%{"error" => %{"code" => "app_not_redrawn"}}, false, state} = call!(state, "ui_appearance", %{"mode" => "dark"})
          state
      end
    end

    test "is the view again once the tab it was left in is, closed back to or selected, and no other tab shows it", context do
      {fake, state} = storybook(context)
      {%{}, true, state} = open_button(state)
      shown = fn state -> state.appearances["Stories"].catalog_entry end
      entry = shown.(state)

      {%{"tabs" => [_story, _new]}, true, state} = call!(state, "ui_tabs", %{"action" => "new", "url" => "/other"})
      assert shown.(state) == nil
      {%{"tabs" => [_story]}, true, state} = call!(state, "ui_tabs", %{"action" => "close"})
      before = length(FakeAdapter.calls(fake))
      {%{"opened_again" => _again}, true, state} = call!(state, "ui_appearance", %{"mode" => "dark"})
      assert [{"appearance", _dark}, {"open", _entry}] = calls_after(fake, before)

      # Each tab keeps its own, and closing one that is not shown leaves the others theirs.
      {_new, true, state} = call!(state, "ui_tabs", %{"action" => "new", "url" => "/other"})
      {%{}, true, state} = open_button(state)
      {_new, true, state} = call!(state, "ui_tabs", %{"action" => "new", "url" => "/other"})
      {_selected, true, state} = call!(state, "ui_tabs", %{"action" => "select", "index" => 0})
      assert shown.(state) == %{entry | appearance: "dark"}
      {_selected, true, state} = call!(state, "ui_tabs", %{"action" => "select", "index" => 1})
      assert shown.(state) == entry
      {_closed, true, state} = call!(state, "ui_tabs", %{"action" => "close", "index" => 2})
      assert shown.(state) == entry
      {_closed, true, state} = call!(state, "ui_tabs", %{"action" => "close", "index" => 0})
      assert shown.(state) == entry
    end

    test "is told from a tab the page opened itself, which shows none, and is the view again after it", context do
      {_fake, state} = storybook(context)
      {%{}, true, state} = open_button(state)
      entry = state.appearances["Stories"].catalog_entry
      # The page opens a tab as its link is clicked.
      {%{}, true, state} = call!(state, "ui_open", %{"route" => "/"})
      {_clicked, true, state} = call!(state, "ui_click", %{"target" => %{"test_id" => "other-tab"}})
      {%{}, true, state} = open_button(state)

      {%{"tabs" => [_story, _linked]}, true, state} = call!(state, "ui_tabs")
      assert state.appearances["Stories"].catalog_entry == entry
      {_selected, true, state} = call!(state, "ui_tabs", %{"action" => "select", "index" => 1})
      assert state.appearances["Stories"].catalog_entry == nil
      {_closed, true, state} = call!(state, "ui_tabs", %{"action" => "close"})
      assert state.appearances["Stories"].catalog_entry == entry
    end

    test "is forgotten in every tab but the shown one once the tabs are not the ones the pass knows, and in all once a change of tab failed", context do
      tabs = fn count, current ->
        tabs = for index <- 0..(count - 1), do: %{"index" => index, "url" => "/", "title" => "", "current" => index == current}
        {:result, %{"tabs" => tabs}}
      end

      answers = fn replies ->
        {:ok, left} = Agent.start_link(fn -> replies end)

        fn options ->
          FakeAdapter.start(
            fn
              "tabs", _params, state -> {Agent.get_and_update(left, fn [next | later] -> {next, later} end), state}
              method, params, state -> FixtureApp.handle(method, params, state)
            end,
            FixtureApp.initial_state(options)
          )
        end
      end

      # The tabs' answers in turn, the calls made, and whether the entry opened first is known to show after each.
      for {replies, calls} <- [
            # The page closed the tab the pass opened.
            {[tabs.(2, 1), tabs.(2, 0), tabs.(1, 0)], [{"new", false}, {"select", true}, {"list", true}]},
            {[tabs.(2, 1), tabs.(1, 0)], [{"new", false}, {"select", false}]},
            # The page closed the entry's tab, and the new one is the only one.
            {[tabs.(1, 0)], [{"new", false}]},
            # Another tab is shown than the one the pass knows, or none is.
            {[tabs.(2, 1), tabs.(2, 0), tabs.(2, 0)], [{"new", false}, {"list", false}, {"select", false}]},
            {[tabs.(1, 5)], [{"list", false}]},
            {[{:error, :not_found, "it did not open"}, tabs.(1, 0)], [{"new", false}, {"select", false}]},
            {[{:error, :timeout, "the page did not answer"}, tabs.(1, 0)], [{"list", true}, {"list", true}]}
          ] do
        {_fake, state} = storybook(context, "/iframe.html?id={component}--{state}&globals=theme:{appearance}", answers.(replies))
        {%{}, true, state} = open_button(state)

        for {action, known?} <- calls, reduce: state do
          state ->
            {_answer, _success, state} = call!(state, "ui_tabs", %{"action" => action, "url" => "/other", "index" => 0})
            assert is_map(state.appearances["Stories"].catalog_entry) == known?, inspect({replies, action})
            state
        end
      end
    end

    test "left for another tab and closed back to is not the next step's to wait for: the app is reused in the light it starts in", context do
      {fake, state} = storybook(context)
      {%{}, true, state} = call!(state, "ui_open", Map.merge(@opened, %{"component" => "Button", "state" => "default"}))
      {_new, true, state} = call!(state, "ui_tabs", %{"action" => "new", "url" => "/other"})
      {_closed, true, state} = call!(state, "ui_tabs", %{"action" => "close"})

      {%{"reused" => true}, true, state} = call!(state, "ui_start_app", %{"product" => "Stories"})
      assert Enum.count(methods(fake), &(&1 == "start")) == 1
      assert UiTools.faults(state) == []
    end

    test "stays the view when there is no earlier page and when the tabs are only listed", context do
      {_fake, state} = storybook(context)
      {%{}, true, state} = open_button(state)
      {%{"error" => %{"code" => "not_found"}}, false, state} = call!(state, "ui_open", %{"back" => true})
      {%{"tabs" => _tabs}, true, state} = call!(state, "ui_tabs", %{"action" => "list"})
      {%{"opened_again" => _again}, true, _state} = call!(state, "ui_appearance", %{"mode" => "dark"})
    end

    test "that does not open again fails the switch, and the next one opens it", context do
      refuse_once = fn options ->
        FakeAdapter.start(
          fn
            "open", %{"component" => "Button", "appearance" => "dark"}, %{refused: false} = state ->
              {{:error, :adapter_fault, "the story did not draw"}, %{state | refused: true}}

            "open", %{"component" => "Gone"}, state ->
              {{:error, :not_found, "the catalog has no Gone"}, state}

            method, params, state ->
              FixtureApp.handle(method, params, state)
          end,
          Map.put(FixtureApp.initial_state(options), :refused, false)
        )
      end

      {fake, state} = storybook(context, "/iframe.html?id={component}--{state}&globals=theme:{appearance}", refuse_once)
      {%{}, true, state} = open_button(state)
      # An entry the catalog does not have leaves the one shown.
      {%{"error" => %{"code" => "not_found"}}, false, state} = call!(state, "ui_open", Map.merge(@opened, %{"component" => "Gone", "state" => "default"}))
      {%{"error" => %{"detail" => "the story did not draw"}}, false, state} = call!(state, "ui_appearance", %{"mode" => "dark"})
      {%{"mode" => "dark", "opened_again" => _again}, true, _state} = call!(state, "ui_appearance", %{"mode" => "dark"})
      assert Enum.count(FakeAdapter.calls(fake), &match?({"open", %{"component" => "Button", "appearance" => "dark"}}, &1)) == 2
    end

    test "is told from one whose address does not, which is switched as any page is", context do
      {_fake, state} = storybook(context, "/iframe.html?id={component}--{state}")
      {%{}, true, state} = open_button(state)
      {%{"error" => %{"code" => "app_not_redrawn"}}, false, _state} = call!(put_in(state.waits.redraw_ms, 0), "ui_appearance", %{"mode" => "dark"})
    end
  end

  test "ui_start_app starts the app in the launch settings the product allows, and refuses others", context do
    File.mkdir_p!(Path.join(context.workspace, "fixtures/director/busy"))
    effect = fn fields -> Map.merge(%{env: %{}, arguments: [], route: nil, local_storage: %{}}, fields) end

    settings = %{
      "environment" => %{
        description: "Which API",
        values: %{"fixture" => effect.(%{}), "live" => effect.(%{env: %{"CONTROL_URL" => "http://127.0.0.1:8090"}})},
        pattern: nil,
        directory: nil,
        effect: nil
      },
      "api_fixtures" => %{description: "The fixtures", values: nil, pattern: nil, directory: "fixtures/director", effect: effect.(%{env: %{"API_FIXTURES" => "{value}"}})},
      "appearance" => %{description: "Light or dark", values: nil, pattern: "light|dark", directory: nil, effect: effect.(%{})}
    }

    app = desktop("Symphony.app", app: %App{env: %{"API_FIXTURES" => "base"}}, ui: %Ui{target: %{bundle_id: "dev.symphony.app"}, launch_settings: settings})
    fake = fixture(context)
    state = new_state(context, [app], %{"Symphony.app" => fake})

    picks = %{"environment" => "live", "api_fixtures" => "busy", "appearance" => "dark"}
    {%{"state" => "running"}, true, state} = call!(state, "ui_start_app", %{"settings" => picks})

    assert [{"hello", _}, {"start", %{"target" => target, "appearance" => "dark"}}, {"resize", %{"width" => 1280, "height" => 800}}] = FakeAdapter.calls(fake)
    # The folder a directory setting names rides as an absolute path, as app.env's do; the
    # settings' variables override app.env's.
    assert target["environment"] == %{"API_FIXTURES" => Path.join(context.workspace, "fixtures/director/busy"), "CONTROL_URL" => "http://127.0.0.1:8090"}
    refute Map.has_key?(target, "launch_arguments"), "the appearance is the platform's, never the app's argument"
    refute Map.has_key?(target, "start_route")

    # The same settings are the running app's: it is reused, and says so; other settings are refused until it stops.
    {%{"state" => "running", "reused" => true}, true, state} = call!(state, "ui_start_app", %{"settings" => picks})
    {%{"error" => %{"code" => "app_running"}}, false, state} = call!(state, "ui_start_app", %{"settings" => %{"appearance" => "dark"}})

    # Another appearance is switched under the running app, which is neither stopped nor started for it.
    {%{"mode" => "light"}, true, state} = call!(state, "ui_appearance", %{"mode" => "light"})
    {%{"state" => "running", "reused" => true}, true, state} = call!(state, "ui_start_app", %{"settings" => picks})
    assert 1 == Enum.count(methods(fake), &(&1 == "start"))
    refute "stop" in methods(fake)
    assert [%{"mode" => "light"}, %{"mode" => "dark"}] = for({"appearance", params} <- FakeAdapter.calls(fake), do: params) |> Enum.take(-2)
    {%{"error" => %{"code" => "invalid_params"}}, false, state} = call!(state, "ui_appearance", %{"mode" => "sepia"})
    {%{"error" => %{"code" => "invalid_params"}}, false, state} = call!(state, "ui_appearance", %{"mode" => "dark", "look" => "page"})
    {_stopped, true, state} = call!(state, "ui_stop_app")
    {%{"state" => "running"}, true, state} = call!(state, "ui_start_app", %{"settings" => %{"environment" => "fixture", "appearance" => "dark"}})
    assert {"start", %{"target" => %{"environment" => %{"API_FIXTURES" => "base"}} = plain}} = fake |> FakeAdapter.calls() |> Enum.filter(&(elem(&1, 0) == "start")) |> List.last()
    refute Map.has_key?(plain, "launch_arguments")

    {%{"error" => %{"code" => "invalid_params", "detail" => "speed is not a launch setting of Symphony.app: it takes `api_fixtures`, `appearance`, `environment`"}}, false, state} =
      call!(state, "ui_start_app", %{"settings" => %{"speed" => "fast"}})

    {%{"error" => %{"code" => "invalid_params", "detail" => "settings is an object of launch settings by name"}}, false, _state} =
      call!(state, "ui_start_app", %{"settings" => ["live"]})
  end

  describe "the size an app opens at" do
    @sizes %{"minimum" => {1440, 900}, "desktop" => {2460, 1360}}

    defp sized_app(extra \\ []), do: desktop("app", ui: struct!(%Ui{target: %{bundle_id: "dev.symphony.app"}, window_sizes: @sizes}, extra))

    defp refusal!(state, arguments) do
      {%{"error" => %{"code" => "invalid_params", "detail" => detail}}, false, _state} = call!(state, "ui_start_app", arguments)
      detail
    end

    test "is named by whoever starts it: a size it declares or one in px, set before the start answers", context do
      fake = fixture(context)
      state = new_state(context, [sized_app()], %{"app" => fake})
      {%{"state" => "running", "window" => window} = started, true, state} = call!(state, "ui_start_app", %{"window" => "desktop"})
      assert window == %{"width" => 2460, "height" => 1360}
      refute Map.has_key?(started, "window_note")
      {%{"window" => window}, true, _state} = call!(state, "ui_start_app", %{"window" => %{"width" => 1600, "height" => 1000}})
      assert window == %{"width" => 1600, "height" => 1000}
    end

    test "missing or unknown is refused with the app's sizes and a call that works, and nothing starts", context do
      state = new_state(context, [sized_app()], %{})
      sizes = "app declares `desktop` (2460x1360 px), `minimum` (1440x900 px); or give {width, height} in px."

      assert refusal!(state, %{"window" => nil}) ==
               "`window` is missing: whoever opens the app says at what size, and there is no default. Nothing was started. #{sizes} " <>
                 ~s|For example {{tool:ui_start_app}} {"product":"app","window":"minimum"}.|

      assert refusal!(state, %{"window" => "huge"}) =~ "`window` is \"huge\", which is not a size app declares. Nothing was started. #{sizes}"

      for wrong <- [%{"width" => 1440}, %{"width" => 10, "height" => 900}, %{"width" => 1440.5, "height" => 900}, 1440] do
        assert refusal!(state, %{"window" => wrong}) =~ "not a size: {width, height}, two whole numbers of px from 100 to 16384."
      end

      only = desktop("app", ui: %Ui{window_sizes: %{"wide" => {2000, 1000}}})
      assert refusal!(new_state(context, [only], %{}), %{"window" => nil}) =~ ~s|{"product":"app","window":"wide"}|
      plain = refusal!(new_state(context, [web("Web")], %{}), %{"window" => "minimum"})
      assert plain =~ "Web declares no sizes (ui.window_sizes in .symphony/manifest.yml): give {width, height} in px."
      assert plain =~ ~s|"window":{"height":"<px>","width":"<px>"}|
      refute_received {:opened, _product}
    end

    test "and the appearance, for an app that declares it, are refused together", context do
      appearance = %{description: "Light or dark", values: nil, pattern: "light|dark", directory: nil, effect: nil}
      app = sized_app(launch_settings: %{"appearance" => appearance})
      detail = refusal!(new_state(context, [app], %{}), %{"window" => nil})
      assert detail =~ "`window` is missing"
      assert detail =~ "`settings` names no `appearance`: the app declares it, and there is no default."
      assert detail =~ "Its launch settings: `appearance`: Light or dark"
      assert detail =~ ~s|{"product":"app","settings":{"appearance":"light"},"window":"minimum"}|

      named = refusal!(new_state(context, [app], %{}), %{"window" => "desktop"})
      refute named =~ "declares `desktop`"
      assert named =~ ~s|"window":"desktop"|
      web_dark = web("Web", ui: %Ui{launch_settings: %{"appearance" => appearance}})
      assert refusal!(new_state(context, [web_dark], %{}), %{}) =~ "names no `appearance`"
    end

    test "and the appearance are left to the app in Symphony's own start, which still refuses a wrong size", context do
      appearance = %{description: "Light or dark", values: nil, pattern: "light|dark", directory: nil, effect: nil}
      state = new_state(context, [sized_app(launch_settings: %{"appearance" => appearance})], %{"app" => FixtureApp.start(evidence_directory: context.evidence)})

      {%{"success" => false, "output" => output}, state} = UiTools.start_app(%{"window" => "huge"}, state)
      assert output =~ "not a size app declares. Nothing was started."
      refute_received {:opened, _product}

      {%{"success" => true, "output" => output}, state} = UiTools.start_app(%{}, state)
      assert %{"state" => "running"} = started = Jason.decode!(output)
      refute Map.has_key?(started, "window")

      named = new_state(context, [sized_app(launch_settings: %{"appearance" => appearance})], %{"app" => FixtureApp.start(evidence_directory: context.evidence)})
      {%{"success" => true, "output" => output}, _state} = UiTools.start_app(%{"window" => "minimum"}, named)
      assert Jason.decode!(output)["window"] == %{"width" => 1440, "height" => 900}

      # A page then has the browser's own window, and the answer says so.
      fake = fixture(context)
      {%{"output" => output}, _state} = UiTools.start_app(%{}, new_state(context, [web("Web")], %{"Web" => fake}))
      assert Jason.decode!(output)["window_note"] =~ "the size of the browser's own window"
      refute "resize" in methods(fake) or Map.has_key?(fake |> FakeAdapter.calls() |> List.keyfind("start", 0) |> elem(1), "window")

      # An agent names both, whatever Symphony left open.
      assert refusal!(state, %{"window" => nil}) =~ "`window` is missing"
    end

    test "is not a phone's to take", context do
      ui = %Ui{target: %{app_package: "dev.phone", app_activity: ".Home"}}
      phone = %Product{name: "phone", kind: :client, platform: :android, ui: ui}
      fake = fixture(context)
      detail = refusal!(new_state(context, [phone], %{}), %{"window" => "minimum"})
      assert detail == "phone has no window of its own to size, so it takes no `window`. Nothing was started. For example {{tool:ui_start_app}} {\"product\":\"phone\"}."
      {started, true, _state} = call!(new_state(context, [phone], %{"phone" => fake}), "ui_start_app")
      refute Map.has_key?(started, "window")
      refute "resize" in methods(fake)
    end

    test "is said as it is when the window could not take it, or cannot be sized", context do
      opened = fn resizes ->
        replies = [{"hello", {:result, FakeAdapter.hello()}}, {"start", {:result, %{"state" => "running"}}} | Enum.map(resizes, &{"resize", &1})]
        state = new_state(context, [sized_app()], %{"app" => FakeAdapter.scripted(replies)}, window_wait_ms: 60)
        call!(state, "ui_start_app", %{"window" => "desktop"})
      end

      no_window = {:error, :not_found, "no window yet"}
      # An app may answer before it shows its window: it is asked again.
      {started, true, _state} = opened.([no_window, {:result, %{"width" => 2460, "height" => 1300}}])
      assert started["window"] == %{"width" => 2460, "height" => 1300}
      assert started["window_asked"] == %{"width" => 2460, "height" => 1360}
      assert started["window_note"] == "the window could not take the size asked, 2460x1360 px: it is 2460x1300"

      {%{"error" => %{"code" => "app_crashed", "detail" => detail}}, false, _state} = opened.([{:error, :app_crashed, "it quit"}])
      assert detail == "app started, and its window could not be made 2460x1360 px: it quit"
      {%{"error" => %{"code" => "not_found"}}, false, _state} = opened.(List.duplicate(no_window, 10))
      {%{"gap" => "ui_resize"}, true, _state} = opened.([{:error, :gap, "a fixed window"}])
    end
  end

  test "a web app starts on the route a launch setting picks", context do
    new_survey = %{env: %{}, arguments: [], route: "/surveys/new", local_storage: %{}}
    route = %{description: "Where", values: %{"new" => new_survey}, pattern: nil, directory: nil, effect: nil}
    product = web("Web", ui: %Ui{target: %{base_url: "http://fixture.test"}, launch_settings: %{"page" => route}})
    fake = fixture(context)
    state = new_state(context, [product], %{"Web" => fake})

    {%{"state" => "running"}, true, _state} = call!(state, "ui_start_app", %{"settings" => %{"page" => "new"}})
    assert [{"hello", _}, {"start", %{"target" => %{"start_route" => "/surveys/new", "base_url" => "http://fixture.test"}}}, {"resize", _}] = FakeAdapter.calls(fake)
  end

  test "a catalog on another host is refused cross_host; a catalog the product draws opens on it; no catalog is a gap", context do
    web_app = web("Web", catalog: %Catalog{kind: :gallery, product: "SymphonyGallery"})
    products = [web_app, desktop("SymphonyGallery", [])]
    fakes = fn -> %{"Web" => fixture(context), "SymphonyGallery" => fixture(context)} end
    on_host = &new_state(context, products, fakes.(), host: &1)
    state = on_host.(:linux)
    {_status, true, state} = call!(state, "ui_start_app", %{"product" => "Web"})

    {%{"error" => %{"code" => "cross_host", "detail" => detail}}, false, state} = call!(state, "ui_open", Map.merge(@opened, %{"component" => "Button", "state" => "default"}))
    assert detail =~ "SymphonyGallery runs on a macos host and this pass on a linux one"
    refute_received {:opened, "SymphonyGallery"}
    assert state.current == "Web"

    {storybook_fake, state} = started(context, web("Storybook", catalog: %Catalog{kind: :storybook}))
    {%{}, true, state} = call!(state, "ui_open", Map.merge(@opened, %{"component" => "Button", "state" => "default"}))
    {%{"entries" => _entries}, true, _state} = call!(state, "ui_catalog_list")
    assert [{"hello", _}, {"start", %{"target" => %{"catalog" => %{"kind" => "storybook", "launch_arguments" => []}}}} | _calls] = FakeAdapter.calls(storybook_fake)

    {_fake, state} = started(context)
    {%{"gap" => "ui_open.catalog", "reason" => "Web declares no catalog"}, true, state} = call!(state, "ui_open", Map.merge(@opened, %{"component" => "Button", "state" => "default"}))
    {%{"gap" => "ui_catalog_list", "reason" => "Web declares no catalog"}, true, state} = call!(state, "ui_catalog_list")
    {%{"error" => %{"code" => "invalid_params"}}, false, _state} = call!(state, "ui_open", %{"location" => "/"})

    missing = web("Web", catalog: %Catalog{kind: :gallery, product: "Nowhere"})
    {_fake, state} = started(context, missing)
    {%{"error" => %{"code" => "not_found"}}, false, state} = call!(state, "ui_open", Map.merge(@opened, %{"component" => "Button", "state" => "default"}))
    {%{"error" => %{"code" => "not_found"}}, false, _state} = call!(state, "ui_catalog_list")

    state = on_host.(:linux)
    {_status, true, state} = call!(state, "ui_start_app", %{"product" => "Web"})
    {%{"error" => %{"code" => "cross_host"}}, false, _state} = call!(state, "ui_catalog_list")

    # On a Mac both run where the pass is, whatever host the manifest's toolchain names.
    state = on_host.(:macos)
    {_status, true, state} = call!(state, "ui_start_app", %{"product" => "Web"})
    {%{"entries" => _entries}, true, _state} = call!(state, "ui_catalog_list")
    assert_received {:opened, "SymphonyGallery"}
  end

  test "a scroll that says no one way to scroll is refused with the ways there are, and nothing is sent", context do
    {fake, state} = started(context, web("Web"))
    target = %{"test_id" => "items"}

    for {arguments, why} <- [
          {%{"target" => target, "edge" => "bottom"}, "{{tool:ui_scroll}} takes no `edge`."},
          {%{}, "{{tool:ui_scroll}} was not told how far to scroll."},
          {%{"target" => %{"point" => %{"x" => 1, "y" => 2}}, "by" => %{"x" => 0, "y" => 0}}, "{{tool:ui_scroll}} was not told how far to scroll."},
          {%{"target" => target, "lines" => 3, "to" => "top"}, "{{tool:ui_scroll}} takes one way to scroll a call, and was given 2."},
          {%{"target" => target, "to" => "end"}, "`to` is \"end\", not top or bottom."},
          {%{"target" => target, "reveal" => "1:save", "lines" => 3}, "{{tool:ui_scroll}} takes one way to scroll a call, and was given 2."},
          {%{"to" => "end"}, "`to` is \"end\", not top or bottom."}
        ] do
      assert {%{"error" => %{"code" => "invalid_params", "detail" => detail}}, false, _state} = call!(state, "ui_scroll", arguments)
      assert String.starts_with?(detail, why), detail
      assert detail =~ ~s(For example {{tool:ui_scroll}} {"target":{"test_id":"items"},"lines":5})
    end

    refute "scroll" in methods(fake)
  end

  test "an x and y of a scroll's own are refused with the calls for both things they can mean, and nothing is sent", context do
    {fake, state} = started(context, web("Web"))
    refusal = "{{tool:ui_scroll}} takes no `x` and `y` of its own. "
    place = ~s(To scroll with the pointer there: `target` {"point":{"x":720,"y":500}}, with `lines`, `by` or `to`. )

    for {arguments, detail} <- [
          {%{"lines" => 20, "look" => "window", "x" => 720, "y" => 500}, refusal <> place <> ~s(To scroll that far: `by` {"x":720,"y":500}. Nothing was scrolled.)},
          {%{"y" => 300}, refusal <> ~s(To scroll that far: `by` {"y":300}. Nothing was scrolled.)},
          {%{"target" => %{"test_id" => "items"}, "x" => 0, "y" => 300}, refusal <> ~s(To scroll that far: `by` {"x":0,"y":300}. Nothing was scrolled.)}
        ] do
      assert {%{"error" => %{"code" => "invalid_params", "detail" => ^detail}}, false, _state} = call!(state, "ui_scroll", arguments)
    end

    refute "scroll" in methods(fake)
  end

  test "a scroll with no target scrolls the page, by its edge, px or lines", context do
    {fake, state} = started(context, web("Web"))

    state =
      for arguments <- [%{"to" => "bottom"}, %{"by" => %{"y" => 300}}, %{"lines" => 3}], reduce: state do
        state ->
          {%{}, true, state} = call!(state, "ui_scroll", arguments)
          assert {"scroll", ^arguments} = fake |> FakeAdapter.calls() |> List.last()
          state
      end

    # A target given as null is none.
    {%{"at_edge" => true}, true, _state} = call!(state, "ui_scroll", %{"to" => "top", "target" => nil})
    assert {"scroll", %{"to" => "top"}} == fake |> FakeAdapter.calls() |> List.last()
  end

  test "a scroll's `x`, `y` or `lines` of 0 is no way to scroll: it is neither counted nor sent", context do
    {fake, state} = started(context, web("Web"))
    {%{"elements" => [item | _]}, true, state} = call!(state, "ui_find", %{"test_id" => "item-20"})
    target = %{"handle" => item["handle"]}

    _state =
      for {arguments, sent} <- [
            {%{"reveal" => item["handle"], "by" => %{"x" => 0, "y" => 0}}, %{"reveal" => item["handle"]}},
            {%{"target" => target, "to" => "bottom", "lines" => 0, "by" => %{"y" => 0.0}}, %{"target" => target, "to" => "bottom"}},
            {%{"target" => target, "by" => %{"x" => 0, "y" => 120}}, %{"target" => target, "by" => %{"y" => 120}}}
          ],
          reduce: state do
        state ->
          {%{}, true, state} = call!(state, "ui_scroll", arguments)
          assert {"scroll", ^sent} = fake |> FakeAdapter.calls() |> List.last()
          state
      end
  end

  test "a scroll that names an element and no distance brings it into view, and says what it made of a `target`", context do
    {fake, state} = started(context, web("Web"))
    {%{"elements" => [item | _]}, true, state} = call!(state, "ui_find", %{"test_id" => "item-20"})
    handle = item["handle"]
    not_needed = "`reveal` brings its element into view by itself: `target` was not needed and not used."
    revealed = "No distance was given, so the element was brought into view. To scroll inside it, give `lines`, `by` or `to`."

    state =
      for {arguments, answer} <- [
            {%{"reveal" => handle, "target" => %{"name" => "No such row", "role" => "other"}}, %{"note" => not_needed}},
            {%{"reveal" => Jason.encode!(%{handle: handle}), "target" => %{"handle" => "1:save"}}, %{"note" => not_needed}},
            {%{"reveal" => handle, "target" => handle}, %{}},
            {%{"target" => %{"test_id" => "item-20"}}, %{"note" => revealed}},
            {%{"target" => handle, "by" => %{"x" => 0, "y" => 0}, "lines" => 0}, %{"note" => revealed}}
          ],
          reduce: state do
        state ->
          {^answer, true, state} = call!(state, "ui_scroll", arguments)
          assert {"scroll", %{"reveal" => handle}} == fake |> FakeAdapter.calls() |> List.last()
          state
      end

    {%{"error" => %{"code" => "not_found"}}, false, _state} = call!(state, "ui_scroll", %{"target" => %{"test_id" => "nowhere"}})
  end

  test "ui_install accepts only a build of app.builds, built in the sandbox once per HEAD tree", context do
    {:ok, tree} = Agent.start_link(fn -> "tree-1" end)
    build = %{name: "release-pair", run: "echo built >> builds.log", artifact: "build/release-pair"}
    product = web("Web", app: %App{builds: [build, %{name: "unpacked", run: "true", artifact: nil}]})
    fake = fixture(context)
    state = new_state(context, [product], %{"Web" => fake}, head_tree: fn _workspace -> {:ok, Agent.get(tree, & &1)} end)
    {_status, true, state} = call!(state, "ui_start_app")
    # The adapter is told where each build's artifact is, in the workspace.
    assert [{"hello", _}, {"start", %{"target" => %{"builds" => builds}}}, {"resize", _}] = FakeAdapter.calls(fake)
    assert builds == %{"release-pair" => Path.join(context.workspace, "build/release-pair")}

    {%{"error" => %{"code" => "invalid_params", "detail" => detail}}, false, state} = call!(state, "ui_install", %{"build" => "anything"})
    assert detail == ~s("anything" is not a build of Web; its builds: release-pair, unpacked)
    refute "install" in methods(fake)

    {%{"installed" => "release-pair"}, true, state} = call!(state, "ui_install", %{"build" => "release-pair"})
    {%{"installed" => "release-pair"}, true, state} = call!(state, "ui_install", %{"build" => "release-pair"})
    assert File.read!(Path.join(context.workspace, "builds.log")) == "built\n"

    Agent.update(tree, fn _tree -> "tree-2" end)
    {%{"installed" => "release-pair"}, true, _state} = call!(state, "ui_install", %{"build" => "release-pair"})
    assert File.read!(Path.join(context.workspace, "builds.log")) == "built\nbuilt\n"
  end

  test "ui_install with a feed builds a release pair's line once and serves its feed; the update flow's tools reach the adapter", context do
    pair = %{name: "pair", run: "echo built >> builds.log", artifact: "build/pair"}
    feed = %{name: "feed", run: "echo built >> builds.log", artifact: "build/pair/feed"}
    fake = fixture(context)
    tree = fn _workspace -> {:ok, "tree"} end
    state = new_state(context, [web("Web", app: %App{builds: [pair, feed]})], %{"Web" => fake}, head_tree: tree)
    {_status, true, state} = call!(state, "ui_start_app")

    {%{"error" => %{"code" => "invalid_params"}}, false, state} = call!(state, "ui_install", %{"build" => "pair", "feed" => "nowhere"})
    {%{"installed" => "pair", "feed" => %{"mode" => "publish"}}, true, state} = call!(state, "ui_install", %{"build" => "pair", "feed" => "feed"})
    assert File.read!(Path.join(context.workspace, "builds.log")) == "built\n"
    assert {"install", %{"build" => "pair", "feed" => "feed"}} in FakeAdapter.calls(fake)

    {%{"mode" => "none"}, true, state} = call!(state, "ui_update_feed", %{"mode" => "none"})
    {%{"error" => %{"code" => "timeout"}}, false, state} = call!(state, "ui_relaunch", %{"follow_update" => true, "wait_seconds" => 1})
    {%{"state" => "running"}, true, _state} = call!(state, "ui_relaunch")
    assert {"relaunch", %{"follow_update" => true, "wait_seconds" => 1}} in FakeAdapter.calls(fake)

    flow = Map.new(~w(ui_install.feed ui_relaunch.follow_update), &{&1, %{"status" => "unsupported", "reason" => "no updater"}})
    options = [capabilities: FakeAdapter.capabilities(flow), honour_gaps: false]
    {gapped, state} = started(context, web("Web", app: %App{builds: [pair, feed]}), options)
    {%{"gap" => "ui_relaunch.follow_update"}, true, state} = call!(state, "ui_relaunch", %{"follow_update" => true})
    {%{"gap" => "ui_install.feed"}, true, _state} = call!(state, "ui_install", %{"build" => "pair", "feed" => "feed"})
    refute "relaunch" in methods(gapped) or "install" in methods(gapped)
  end

  test "an app started again has the size asked of it, whatever size it opens at by itself", context do
    entry = %{kind: :gallery, product: nil, launch_args: ["--gallery"]}
    builds = [%{name: "next", run: "true", artifact: "build/next"}]
    app = desktop("App", app: %App{builds: builds}, catalog: struct!(Catalog, entry))
    fake = fixture(context)
    state = new_state(context, [app], %{"App" => fake}, head_tree: fn _workspace -> {:ok, "tree"} end)
    {_status, true, state} = call!(state, "ui_start_app")
    {_size, true, state} = call!(state, "ui_resize", %{"width" => 1440, "height" => 900})
    size = %{"width" => 1440, "height" => 900}

    last = fn count -> fake |> FakeAdapter.calls() |> Enum.take(-count) end
    {%{"state" => "running", "window" => ^size}, true, state} = call!(state, "ui_relaunch")
    assert [{"relaunch", _}, {"resize", ^size}] = last.(2)
    {%{"installed" => "next", "window" => ^size}, true, state} = call!(state, "ui_install", %{"build" => "next"})
    assert [{"install", _}, {"status", _}, {"resize", ^size}] = last.(3)
    {%{"window" => ^size}, true, state} = call!(state, "ui_open", %{"component" => "button", "state" => "default", "window" => size, "appearance" => "light"})
    assert [{"open", _}, {"resize", ^size}] = last.(2)
    {%{"error" => %{"code" => "app_running", "detail" => "App is running a build installed" <> _rest}}, false, _state} = call!(state, "ui_start_app")
  end

  test "an install leaves a stopped app stopped, and what the adapter refuses is answered as it is", context do
    size = %{"width" => 1280, "height" => 800}
    failed = {:error, :adapter_fault, "no such file"}

    fake =
      FakeAdapter.scripted([
        {"hello", {:result, FakeAdapter.hello()}},
        {"start", {:result, %{"state" => "running"}}},
        {"resize", {:result, size}},
        {"install", {:result, %{"installed" => "next"}}},
        {"status", {:result, %{"state" => "stopped"}}},
        {"install", failed},
        {"open", failed}
      ])

    app = desktop("App", app: %App{builds: [%{name: "next", run: "true", artifact: "build/next"}]}, catalog: %Catalog{kind: :gallery})
    state = new_state(context, [app], %{"App" => fake}, head_tree: fn _workspace -> {:ok, "tree"} end)
    {_status, true, state} = call!(state, "ui_start_app")
    {%{"installed" => "next"} = installed, true, state} = call!(state, "ui_install", %{"build" => "next"})
    refute Map.has_key?(installed, "window")
    {%{"error" => %{"detail" => "no such file"}}, false, state} = call!(state, "ui_install", %{"build" => "next"})
    {%{"error" => %{"detail" => "no such file"}}, false, _state} = call!(state, "ui_open", Map.merge(@opened, %{"component" => "Button", "state" => "default"}))
    assert methods(fake) == ["hello", "start", "resize", "install", "status", "install", "open"]
  end

  test "an install whose app does not answer yet sizes it once it does; a crash or an error says the install was done", context do
    size = %{"width" => 1280, "height" => 800}
    late = {:error, :timeout, "no answer"}

    fake =
      FakeAdapter.scripted([
        {"hello", {:result, FakeAdapter.hello()}},
        {"start", {:result, %{"state" => "running"}}},
        {"resize", {:result, size}},
        {"install", {:result, %{"installed" => "next"}}},
        {"status", {:result, %{"state" => "not_responding"}}},
        {"resize", late},
        {"resize", {:result, size}},
        {"install", {:result, %{"installed" => "next"}}},
        {"status", {:result, %{"state" => "crashed", "detail" => "the app is no longer running"}}},
        {"install", {:result, %{"installed" => "next"}}},
        {"status", late}
      ])

    app = desktop("App", app: %App{builds: [%{name: "next", run: "true", artifact: "build/next"}]})
    state = new_state(context, [app], %{"App" => fake}, head_tree: fn _workspace -> {:ok, "tree"} end)
    {_status, true, state} = call!(state, "ui_start_app")
    assert {%{"installed" => "next", "window" => ^size}, true, state} = call!(state, "ui_install", %{"build" => "next"})

    assert {%{"error" => %{"code" => "app_crashed", "detail" => detail}}, false, state} = call!(state, "ui_install", %{"build" => "next"})
    assert detail == "next is installed, and App is not running: the app is no longer running. {{tool:ui_app_status}} gives its crash reports, {{tool:ui_relaunch}} starts it."

    assert {%{"error" => %{"code" => "timeout", "detail" => detail}}, false, _state} = call!(state, "ui_install", %{"build" => "next"})
    assert detail == "next is installed, and then: no answer"
  end

  test "a ui.target build is built once and started as app_path; artifacts stay inside the workspace", context do
    File.mkdir_p!(Path.join(context.workspace, "fixtures/gallery"))
    qa_app = %{name: "qa app", run: "echo built >> builds.log", artifact: "build/App.app"}
    app = %App{builds: [qa_app, %{name: "outside", run: "true", artifact: "../elsewhere.app"}], env: %{"FIXTURES" => "fixtures/gallery", "MODE" => "qa"}}
    product = desktop("Gallery", app: app, ui: %Ui{target: %{bundle_id: "dev.symphony.gallery", build: "qa app"}})
    fake = fixture(context)
    state = new_state(context, [product], %{"Gallery" => fake}, head_tree: fn _workspace -> {:ok, "tree"} end)
    {_status, true, _state} = call!(state, "ui_start_app")

    assert [{"hello", _}, {"start", %{"target" => target}}, {"resize", %{"width" => 1280, "height" => 800}}] = FakeAdapter.calls(fake)
    assert target["app_path"] == Path.join(context.workspace, "build/App.app")
    refute Map.has_key?(target, "build")
    # A value naming a workspace path is made absolute; the build outside the workspace is not offered.
    assert target["environment"] == %{"FIXTURES" => Path.join(context.workspace, "fixtures/gallery"), "MODE" => "qa"}
    assert target["builds"] == %{"qa app" => Path.join(context.workspace, "build/App.app")}
    assert File.read!(Path.join(context.workspace, "builds.log")) == "built\n"

    # One made already from this tree is started as it is; from a tree that can't be read, it is asked for as ever.
    options = [built: [qa_app.run], head_tree: fn _workspace -> {:ok, "tree"} end]
    {_status, true, _state} = context |> new_state([product], %{"Gallery" => fixture(context)}, options) |> call!("ui_start_app")
    assert File.read!(Path.join(context.workspace, "builds.log")) == "built\n"

    options = [built: [qa_app.run], head_tree: fn _workspace -> {:error, "no tree"} end]
    {_error, false, _state} = context |> new_state([product], %{"Gallery" => fixture(context)}, options) |> call!("ui_start_app")

    for {build, detail} <- [{"outside", "outside the workspace"}, {"missing", ~s("missing" is not a build of Gallery)}] do
      refused = desktop("Gallery", app: app, ui: %Ui{target: %{bundle_id: "dev.symphony.gallery", build: build}})
      state = new_state(context, [refused], %{"Gallery" => fixture(context)}, head_tree: fn _workspace -> {:ok, "tree"} end)
      {%{"error" => %{"code" => "invalid_params", "detail" => message}}, false, _state} = call!(state, "ui_start_app")
      assert message =~ detail
    end

    unbuilt = desktop("Gallery", app: %App{builds: [%{qa_app | artifact: nil}]}, ui: %Ui{target: %{bundle_id: "dev.symphony.gallery", build: "qa app"}})
    state = new_state(context, [unbuilt], %{"Gallery" => fixture(context)})
    {%{"error" => %{"detail" => "qa app names no artifact: the session has no app to start"}}, false, _state} = call!(state, "ui_start_app")

    failing = desktop("Gallery", app: %App{builds: [%{qa_app | run: "exit 3"}]}, ui: %Ui{target: %{bundle_id: "dev.symphony.gallery", build: "qa app"}})
    state = new_state(context, [failing], %{"Gallery" => fixture(context)}, head_tree: fn _workspace -> {:ok, "tree"} end)
    {%{"error" => %{"code" => "build_failed"}}, false, state} = call!(state, "ui_start_app")
    # A build that printed nothing reports no output: `run.finished` refuses a blank one.
    assert [%{kind: "build", product: "Gallery", command: "exit 3", exit_status: 3} = fault] = UiTools.faults(state)
    refute Map.has_key?(fault, :output)

    # The run's end carrying it is one Symphony accepts.
    finished = %{run_id: "run-1", outcome: "failed", qa: %{gaps: [], evidence: [], app_started: false, faults: [fault]}}
    assert {:ok, _payload} = Types.validate("run.finished", finished, :machine, nil)
  end

  test "ui_keep_file keeps a file the agent wrote in the evidence folder, the workspace or $TMPDIR, by the path it answers; no other", context do
    state = new_state(context, [web("Web")], %{})
    File.write!(Path.join(context.evidence, "cli-transcript.md"), "$ bin/x\nexit: 0\n")
    File.mkdir_p!(Path.join(context.workspace, "logs"))

    {%{"kept" => "cli-transcript.md", "kind" => "report"}, true, state} =
      call!(state, "ui_keep_file", %{"path" => Path.join(context.evidence, "cli-transcript.md")})

    tmp_picture = Path.join(System.tmp_dir!(), "ui-keep-#{System.unique_integer([:positive])}.png")
    File.write!(tmp_picture, "png")
    on_exit(fn -> File.rm(tmp_picture) end)
    {%{"kept" => kept, "kind" => "picture"}, true, state} = call!(state, "ui_keep_file", %{"path" => tmp_picture})
    assert kept == Path.basename(tmp_picture)

    {kept_files, state} = UiTools.take_evidence(state)
    assert [%{kind: :report, label: "cli-transcript.md", bytes: "$ bin/x\nexit: 0\n"}, %{kind: :picture, bytes: "png"}] = kept_files

    {%{"error" => %{"code" => "invalid_params", "detail" => outside}}, false, state} = call!(state, "ui_keep_file", %{"path" => "/etc/hosts"})
    assert outside =~ "outside the workspace, $TMPDIR and the pass's evidence folder"
    {%{"error" => %{"code" => "invalid_params", "detail" => directory}}, false, state} = call!(state, "ui_keep_file", %{"path" => "logs"})
    assert directory =~ "not a regular file"
    {%{"error" => %{"code" => "not_found"}}, false, state} = call!(state, "ui_keep_file", %{"path" => "missing.log"})
    # A picture of a whole 5120 by 2880 screen: the largest one of a real pass was 16,144,091 bytes.
    File.write!(Path.join(context.workspace, "screen.png"), :binary.copy("x", 16_144_091))
    {%{"kept" => "screen.png", "kind" => "picture"}, true, state} = call!(state, "ui_keep_file", %{"path" => "screen.png"})
    {_kept, state} = UiTools.take_evidence(state)
    File.write!(Path.join(context.workspace, "big.log"), :binary.copy("x", 52_428_801))
    {%{"error" => %{"detail" => big}}, false, state} = call!(state, "ui_keep_file", %{"path" => "big.log"})
    assert big =~ "is 52428801 bytes, more than the 52428800 a file may be"
    {%{"error" => %{"code" => "invalid_params"}}, false, _state} = call!(state, "ui_keep_file", %{})
  end

  test "ui_keep_file refuses a path that goes through a symbolic link, to a file or a directory outside", context do
    state = new_state(context, [web("Web")], %{})
    outside = Path.join(System.tmp_dir!(), "ui-keep-outside-#{System.unique_integer([:positive])}")
    File.mkdir_p!(outside)
    on_exit(fn -> File.rm_rf(outside) end)
    File.write!(Path.join(outside, "secret.txt"), "not evidence")

    File.ln_s!(Path.join(outside, "secret.txt"), Path.join(context.workspace, "linked.txt"))
    {%{"error" => %{"code" => "invalid_params", "detail" => detail}}, false, state} = call!(state, "ui_keep_file", %{"path" => "linked.txt"})
    assert detail == "linked.txt goes through a symbolic link"

    File.ln_s!(outside, Path.join(context.workspace, "linked-dir"))
    {%{"error" => %{"code" => "invalid_params", "detail" => detail}}, false, state} = call!(state, "ui_keep_file", %{"path" => "linked-dir/secret.txt"})
    assert detail == "linked-dir/secret.txt goes through a symbolic link"

    assert {[], _state} = UiTools.take_evidence(state)
  end

  test "ui_keep_file refuses a file with another hard link, which could name a file elsewhere", context do
    state = new_state(context, [web("Web")], %{})
    outside = Path.join(System.tmp_dir!(), "ui-keep-hard-#{System.unique_integer([:positive])}")
    File.write!(outside, "not evidence")
    on_exit(fn -> File.rm(outside) end)
    :ok = File.ln(outside, Path.join(context.workspace, "hard.txt"))

    {%{"error" => %{"code" => "invalid_params", "detail" => detail}}, false, state} = call!(state, "ui_keep_file", %{"path" => "hard.txt"})
    assert detail =~ "other hard links"
    assert {[], _state} = UiTools.take_evidence(state)
  end

  test "a tool the adapter declares slow (max_ms) is waited for that long; a tool it does not is bound by the call timeout", context do
    capabilities = FakeAdapter.capabilities(%{"ui_find" => %{"status" => "supported", "max_ms" => 1_000, "limit" => "one snapshot per read"}})

    fake =
      FakeAdapter.start(
        fn
          "hello", _params, state -> {{:result, FakeAdapter.hello(capabilities)}, state}
          "start", _params, state -> {{:result, %{"state" => "running"}}, state}
          "resize", size, state -> {{:result, size}, state}
          "find", _params, state -> {{:later, 200, {:result, %{"elements" => [element("1.1")]}}}, state}
          "read", _params, state -> {{:later, 200, {:result, %{"element" => %{}}}}, state}
        end,
        nil
      )

    state = new_state(context, [web("Web")], %{"Web" => fake}, call_timeout_ms: 50)
    {_status, true, state} = call!(state, "ui_start_app")
    {_found, true, state} = call!(state, "ui_find", %{"role" => "text"})
    {%{"error" => %{"code" => "timeout"}}, false, _state} = call!(state, "ui_read", %{"handle" => "1.1"})
  end

  test "ui_catalog_draw waits for the gallery's answer past the call timeout, as the adapter does; a list does not", context do
    fake =
      FakeAdapter.start(
        fn
          "hello", _params, state ->
            {{:result, FakeAdapter.hello()}, state}

          "start", _params, state ->
            {{:result, %{"state" => "running"}}, state}

          "resize", size, state ->
            {{:result, size}, state}

          "catalog_draw", %{"width" => 500}, state ->
            {{:error, :adapter_fault, "the gallery ended early (SIGTRAP) after 0 of 1 entries"}, state}

          "catalog_draw", _params, state ->
            error = %{"code" => "not_found", "detail" => "drawn late: no such entry"}
            {{:later, 300, {:result, %{"drawn" => [%{"error" => error}]}}}, state}

          "catalog_list", _params, state ->
            {{:later, 300, {:result, %{"entries" => []}}}, state}
        end,
        nil
      )

    app = desktop("Symphony.app", catalog: %Catalog{kind: :gallery, draw_args: ["--shot-list", "{list}"]})
    state = new_state(context, [app], %{"Symphony.app" => fake}, call_timeout_ms: 50)
    {_status, true, state} = call!(state, "ui_start_app")
    {%{"error" => %{"code" => "not_found"}}, false, state} = call!(state, "ui_catalog_draw", %{"component" => "Button", "state" => "default", "width" => 400, "appearance" => "dark"})

    {%{"error" => %{"code" => "adapter_fault", "detail" => "the gallery ended early" <> _why}}, false, state} =
      call!(state, "ui_catalog_draw", %{"component" => "Button", "state" => "default", "width" => 500, "appearance" => "dark"})

    {%{"error" => %{"code" => "timeout"}}, false, _state} = call!(state, "ui_catalog_list")
  end

  test "on Symphony's 2 UI products, the stepped pass's product starts, and the Gallery's stories are answered by SymphonyGallery", context do
    with_appium = fn product -> %{product | ui: %{product.ui | adapter: "macos-appium"}} end
    app = with_appium.(desktop("Symphony.app", catalog: %Catalog{kind: :gallery, product: "SymphonyGallery"}))
    gallery = %{with_appium.(desktop("SymphonyGallery", [])) | kind: :catalog}
    {app_fake, gallery_fake} = {fixture(context), fixture(context)}
    products = [app, gallery]
    fakes = %{"Symphony.app" => app_fake, "SymphonyGallery" => gallery_fake}

    # With no product named, the app starts: a catalog is never the pass's subject, and naming one is refused.
    {%{"state" => "running"}, true, %{primary: "Symphony.app"}} = call!(new_state(context, products, fakes), "ui_start_app")

    {%{"error" => %{"code" => "invalid_params", "detail" => "SymphonyGallery is a catalog" <> _why}}, false, _state} =
      call!(new_state(context, products, fakes), "ui_start_app", %{"product" => "SymphonyGallery"})

    assert {:ok, product} = QaSteps.pass_product(manifest(products), [])
    assert product == "Symphony.app"
    {%{"state" => "running"}, true, state} = call!(new_state(context, products, fakes), "ui_start_app", %{"product" => product})
    assert state.primary == "Symphony.app"

    {%{"entries" => _entries}, true, state} = call!(state, "ui_catalog_list", %{"product" => product})
    {%{}, true, state} = call!(state, "ui_open", Map.merge(@opened, %{"component" => "QueueRow", "state" => "dragging"}))
    assert state.current == "SymphonyGallery"
    assert ["hello", "start", "catalog_list" | rest] = methods(gallery_fake)
    assert Enum.take(rest, -2) == ["open", "resize"]
    refute "catalog_list" in methods(app_fake)
  end

  test "a catalog entry is opened and drawn only at a size and in an appearance the call names", context do
    ui = %Ui{target: %{bundle_id: "dev.symphony.App"}, window_sizes: %{"minimum" => {1440, 900}, "desktop" => {2460, 1360}}}
    app = desktop("App", ui: ui, catalog: %Catalog{kind: :gallery, product: "Gallery"})
    fakes = %{"App" => fixture(context), "Gallery" => fixture(context)}
    state = new_state(context, [app, desktop("Gallery", kind: :catalog)], fakes)
    {_status, true, state} = call!(state, "ui_start_app")
    entry = %{"component" => "Button", "state" => "default"}

    refused = fn tool, arguments ->
      {%{"error" => %{"code" => "invalid_params", "detail" => detail}}, false, _state} = call!(state, tool, Map.merge(entry, arguments))
      detail
    end

    sizes = "App declares `desktop` (2460x1360 px), `minimum` (1440x900 px)"
    unnamed = refused.("ui_open", %{})
    for said <- ["`window` is missing", "`appearance` is missing", "Nothing was opened.", sizes, ~s("window":"minimum"), ~s("appearance":"light")], do: assert(unnamed =~ said)
    assert refused.("ui_open", %{"window" => "laptop", "appearance" => "dark"}) =~ ~s(`window` is "laptop", which is not a size App declares.)
    assert refused.("ui_open", %{"window" => "minimum", "appearance" => "sepia"}) =~ ~s(`appearance` is "sepia", not `light` or `dark`.)

    undrawn = refused.("ui_catalog_draw", %{})
    for said <- ["`width` is missing", "`appearance` is missing", "Nothing was drawn.", sizes, ~s("width":"minimum")], do: assert(undrawn =~ said)
    assert refused.("ui_catalog_draw", %{"width" => "laptop", "appearance" => "dark"}) =~ ~s(`width` is "laptop", which is not a size App declares.)
    assert refused.("ui_catalog_draw", %{"width" => 10, "appearance" => "dark"}) =~ "`width` is 10, not a whole number of px from 100"

    # Going back keeps the window and the appearance; a route takes the ones its call names, and keeps the others.
    {%{"error" => %{"code" => "invalid_params", "detail" => back}}, false, _state} = call!(state, "ui_open", %{"back" => true, "appearance" => "dark"})
    assert back =~ "`back` keeps the ones the app is open in. Nothing was opened."

    for {arguments, said} <- [{%{"window" => "laptop"}, ~s(`window` is "laptop", which is not a size App declares.)}, {%{"appearance" => "sepia"}, ~s(`appearance` is "sepia", not `light` or `dark`.)}] do
      {%{"error" => %{"code" => "invalid_params", "detail" => detail}}, false, _state} = call!(state, "ui_open", Map.put(arguments, "route", "/"))
      assert detail =~ said and detail =~ "Nothing was opened."
    end

    before = length(FakeAdapter.calls(fakes["App"]))
    {%{"window" => %{"width" => 2460, "height" => 1360}}, true, state} = call!(state, "ui_open", %{"route" => "/other", "window" => "desktop", "appearance" => "dark"})
    route_calls = fakes["App"] |> FakeAdapter.calls() |> Enum.drop(before)
    asked = Enum.reject(route_calls, &(elem(&1, 0) == "look"))
    assert [{"resize", %{"width" => 2460, "height" => 1360}}, {"appearance", %{"mode" => "dark"}}, {"open", %{"location" => "/other"}}] = asked
    # The page the route leaves need not follow the platform's switch: no picture of it is waited on.
    assert [{"appearance", _dark}, {"open", _route}] = Enum.take(route_calls, -2)

    before = length(FakeAdapter.calls(fakes["App"]))
    {opened, true, state} = call!(state, "ui_open", %{"route" => "/"})
    refute Map.has_key?(opened, "window")
    assert fakes["App"] |> FakeAdapter.calls() |> Enum.drop(before) == [{"open", %{"location" => "/"}}]

    assert FakeAdapter.calls(fakes["Gallery"]) == [], "nothing was started"

    {%{"window" => desktop_size}, true, state} = call!(state, "ui_open", Map.merge(entry, %{"window" => "desktop", "appearance" => "dark"}))
    assert desktop_size == %{"width" => 2460, "height" => 1360}
    {%{"pictures" => [_picture]}, true, _state} = call!(state, "ui_catalog_draw", Map.merge(entry, %{"width" => "desktop", "appearance" => "dark"}))
    assert {"catalog_draw", %{"width" => 2460, "entries" => [Map.put(entry, "appearance", "dark")]}} in FakeAdapter.calls(fakes["Gallery"])
  end

  test "a phone's catalog entry takes no window; one that names its width by no size is shown px", context do
    phone = %{web("Phone", catalog: %Catalog{kind: :gallery}) | platform: :android}
    {fake, state} = started(context, phone)
    entry = %{"component" => "Button", "state" => "default"}
    {%{"error" => %{"detail" => detail}}, false, state} = call!(state, "ui_open", Map.merge(entry, @opened))
    assert detail =~ "has no window of its own" and not (detail =~ ~s("window"))
    {%{}, true, state} = call!(state, "ui_open", Map.put(entry, "appearance", "dark"))
    {%{"state" => "running"}, true, state} = call!(state, "ui_relaunch")
    refute "resize" in methods(fake)
    {%{"error" => %{"detail" => detail}}, false, _state} = call!(state, "ui_catalog_draw", entry)
    assert detail =~ ~s("width":"<px>")
  end

  test "an app several catalogs show opens the one named, and refuses to pick one by its order", context do
    app = desktop("App", catalogs: [%Catalog{kind: :gallery, product: "Gallery"}, %Catalog{kind: :gallery, product: "Screens"}])
    fakes = %{"App" => fixture(context), "Gallery" => fixture(context), "Screens" => fixture(context)}
    state = new_state(context, [app, desktop("Gallery", kind: :catalog), desktop("Screens", kind: :catalog)], fakes)
    {_status, true, state} = call!(state, "ui_start_app")

    {%{"error" => %{"code" => "invalid_params", "detail" => detail}}, false, state} = call!(state, "ui_catalog_list")
    assert detail == "App is shown by 2 catalogs (Gallery, Screens): name the one to open (catalog)"
    {%{"error" => %{"code" => "invalid_params"}}, false, state} = call!(state, "ui_open", Map.merge(@opened, %{"component" => "Row", "state" => "a"}))
    {%{"error" => %{"detail" => "Nowhere is not a catalog of App (Gallery, Screens)"}}, false, state} = call!(state, "ui_catalog_list", %{"catalog" => "Nowhere"})
    {%{"error" => %{"code" => "invalid_params"}}, false, state} = call!(state, "ui_catalog_draw", %{"component" => "Row", "state" => "a", "width" => 400, "appearance" => "dark"})

    {%{"entries" => _entries}, true, state} = call!(state, "ui_catalog_list", %{"catalog" => "Screens"})
    {%{}, true, state} = call!(state, "ui_open", Map.merge(@opened, %{"component" => "Row", "state" => "a", "catalog" => "Screens"}))
    assert state.current == "Screens"
    assert "open" in methods(fakes["Screens"])
    refute "catalog_list" in methods(fakes["Gallery"])
  end

  test "a pass the change's reach names drives only its subjects", context do
    fakes = %{"One" => fixture(context), "Two" => fixture(context)}
    products = [web("One"), web("Two")]

    {%{"state" => "running"}, true, %{primary: "Two"}} = call!(new_state(context, products, fakes, subjects: ["Two"]), "ui_start_app")

    {%{"error" => %{"code" => "invalid_params", "detail" => detail}}, false, _state} =
      call!(new_state(context, products, fakes, subjects: ["Two"]), "ui_start_app", %{"product" => "One"})

    assert detail == "This pass drives what the change reaches: Two; One is not one of them."
  end

  describe "the end of a pass whose app did not stop" do
    defp unstoppable(context, opened \\ %{}, refusal \\ {:error, :adapter_fault, "dev.app is still running (pid 9)"}) do
      answer = fn
        "hello", _params, state -> {{:result, FakeAdapter.hello()}, state}
        "resize", size, state -> {{:result, size}, state}
        "stop", _params, state -> {refusal, state}
        _method, _params, state -> {{:result, %{"state" => "running"}}, state}
      end

      fake = FakeAdapter.start(answer, nil)

      open_session = fn _product ->
        {:ok, session} = Session.open(fake.connect)
        {:ok, Map.merge(%{session: session, adapter: "web-fake", capabilities: Session.hello(session).capabilities}, opened)}
      end

      state = %{new_state(context, [web("Web")], %{}) | open_session: open_session}
      {_started, true, state} = call!(state, "ui_start_app")
      state
    end

    @unstopped "its app could not be stopped (adapter_fault): dev.app is still running (pid 9)"

    test "ui_stop_app says so, and an app no one else looked for is a fault of the pass", context do
      {%{"error" => %{"code" => "app_not_stopped", "detail" => detail}}, false, state} = call!(unstoppable(context), "ui_stop_app")
      assert detail == "Web: #{@unstopped}"
      assert UiTools.faults(state) == [], "the pass has not ended"

      state = state |> UiTools.close() |> UiTools.settle_end(:not_asked)
      assert [%{kind: "not_closed", product: "Web", detail: @unstopped}] = UiTools.faults(state)
      assert {[%{kind: :fault, label: "Web: " <> @unstopped}], _state} = UiTools.take_evidence(state)
    end

    @on_host %{fetch_evidence: &__MODULE__.no_evidence/1}
    def no_evidence(_name), do: {:error, :enoent}

    defp notes_and_faults(state) do
      {evidence, _state} = UiTools.take_evidence(state)
      assert Enum.filter(evidence, &(&1.kind == :fault)) |> length() == length(UiTools.faults(state))
      {for(%{kind: :note, label: label} <- evidence, do: label), Enum.map(UiTools.faults(state), & &1.detail)}
    end

    test "a host that looked and found it gone makes it a note; one that names what still runs, a fault with both", context do
      closed = context |> unstoppable(@on_host) |> UiTools.close()
      assert closed.relayed?

      assert closed |> UiTools.settle_end(:closed) |> notes_and_faults() ==
               {["Web did not stop when asked (#{@unstopped}); the host ended it and checked that it is gone"], []}

      assert closed |> UiTools.settle_end({:not_checked, "a person's desktop"}) |> notes_and_faults() ==
               {["whether the app is closed was not checked: a person's desktop"], [@unstopped]}

      assert closed |> UiTools.settle_end({:not_closed, "Symphony (pid 7) still running"}) |> notes_and_faults() ==
               {[], ["#{@unstopped}; Symphony (pid 7) still running"]}
    end

    test "an appearance that was not put back is a fault, whatever processes the host ended", context do
      refusal = {:error, :environment_fault, "the desktop's appearance was not put back to light: it is still dark"}
      closed = context |> unstoppable(@on_host, refusal) |> UiTools.close() |> UiTools.settle_end(:closed)
      assert [%{kind: "not_closed", detail: "its app could not be stopped (environment_fault): the desktop's appearance was not put back to light" <> _}] = UiTools.faults(closed)
    end

    test "an app that did not stop once and did later is not told at the pass's end", context do
      {_error, false, state} = call!(unstoppable(context), "ui_stop_app")
      assert Map.has_key?(state.unstopped, "Web")

      fake = fixture(context)
      open_session = fn _product -> {:ok, %{session: open_fake(fake), adapter: "web-fake", capabilities: Capabilities.parse(FakeAdapter.capabilities()) |> elem(1)}} end
      {_started, true, state} = call!(%{state | open_session: open_session}, "ui_start_app")
      {%{"state" => "stopped"}, true, state} = call!(state, "ui_stop_app")
      assert state |> UiTools.close() |> UiTools.settle_end(:not_asked) |> notes_and_faults() == {[], []}
    end

    defp open_fake(fake), do: fake.connect |> Session.open() |> elem(1)

    test "an adapter that was gone did not say whether its app stopped: only a host that looked closes it", context do
      open = fn opened ->
        answer = fn
          "hello", _params, state -> {{:result, FakeAdapter.hello()}, state}
          "resize", size, state -> {{:result, size}, state}
          _method, _params, state -> {{:result, %{"state" => "running"}}, state}
        end

        fake = FakeAdapter.start(answer, nil)
        {:ok, session} = Session.open(fake.connect)
        entry = Map.merge(%{session: session, adapter: "web-fake", capabilities: Session.hello(session).capabilities}, opened)
        state = %{new_state(context, [web("Web")], %{}) | open_session: fn _product -> {:ok, entry} end}
        {_started, true, state} = call!(state, "ui_start_app")
        Session.close(session)
        state
      end

      gone = "its app could not be stopped (adapter_gone): the adapter's session has ended"
      relayed = @on_host |> open.() |> UiTools.close()
      assert {["Web did not stop when asked (" <> _why], []} = relayed |> UiTools.settle_end(:closed) |> notes_and_faults()

      assert relayed |> UiTools.settle_end({:not_checked, "the host agent restarted"}) |> notes_and_faults() ==
               {["whether the app is closed was not checked: Web: #{gone}; the host agent restarted"], []}

      assert %{} |> open.() |> UiTools.close() |> UiTools.settle_end(:not_asked) |> notes_and_faults() == {["whether the app is closed was not checked: Web: #{gone}"], []}

      # A session replaced because its adapter had ended leaves the app it had started as unknown.
      {_started, false, state} = call!(%{open.(%{}) | open_session: fn _product -> {:error, {"gone", "no adapter"}} end}, "ui_start_app")

      assert state |> UiTools.close() |> UiTools.settle_end(:not_asked) |> notes_and_faults() ==
               {["whether the app is closed was not checked: Web: its adapter ended before it stopped the app"], []}
    end

    test "a pass ended in the middle of its work knows of no app that stopped", context do
      open = unstoppable(context)
      assert {["whether the app is closed was not checked: Web: cut"], []} = open |> UiTools.abandon("cut") |> UiTools.settle_end(:not_asked) |> notes_and_faults()
      none = new_state(context, [web("Web")], %{})
      assert {["whether the app is closed was not checked: the pass: cut"], []} = none |> UiTools.abandon("cut") |> UiTools.settle_end(:not_asked) |> notes_and_faults()
    end

    test "an app that stopped leaves nothing to say", context do
      {_fake, state} = started(context)
      state = state |> UiTools.close() |> UiTools.settle_end(:closed)
      assert notes_and_faults(state) == {[], []}
    end
  end

  test "a draw of a list is given time for each of its entries", context do
    catalog = %Catalog{kind: :gallery, launch_args: ["--open"], draw_args: ["--shot-list", "{list}"]}

    answer = fn
      "hello", _params, state ->
        {{:result, FakeAdapter.hello()}, state}

      "resize", size, state ->
        {{:result, size}, state}

      "catalog_draw", %{"entries" => entries}, state ->
        {{:later, 400, {:result, %{"drawn" => Enum.map(entries, fn _entry -> %{"error" => %{"code" => "not_found", "detail" => "no such entry"}} end)}}}, state}

      _method, _params, state ->
        {{:result, %{"state" => "running"}}, state}
    end

    draw = fn count ->
      state = new_state(context, [desktop("App", catalog: catalog)], %{"App" => FakeAdapter.start(answer, nil)}, catalog_draw_timeout_ms: {50, 200}, call_timeout_ms: 50)
      {_status, true, state} = call!(state, "ui_start_app")
      entries = for n <- 1..count, do: %{"component" => "Button", "state" => "s#{n}", "appearance" => "dark"}
      {%{"output" => output}, _state} = UiTools.draw_entries(%{"width" => 400, "entries" => entries}, state)
      Jason.decode!(output)
    end

    assert %{"error" => %{"code" => "timeout", "detail" => "the adapter did not answer catalog_draw within 250 ms"}} = draw.(1)
    assert %{"drawn" => [_one, _two, _three, _four]} = draw.(4)
  end

  test "ui_catalog_draw draws on the catalog's product and keeps its pictures; a variant the adapter lacks is a gap", context do
    catalog = %Catalog{kind: :gallery, product: "SymphonyGallery", launch_args: ["--open"], draw_args: ["--shot-list", "{list}"]}
    {app_fake, gallery_fake} = {fixture(context), fixture(context)}
    state = new_state(context, [desktop("Symphony.app", catalog: catalog), desktop("SymphonyGallery", [])], %{"Symphony.app" => app_fake, "SymphonyGallery" => gallery_fake})
    {_status, true, state} = call!(state, "ui_start_app", %{"product" => "Symphony.app"})

    {%{"pictures" => [picture]}, true, state} = call!(state, "ui_catalog_draw", %{"component" => "Button", "state" => "default", "width" => 400, "appearance" => "dark"})
    assert state.current == "Symphony.app"
    assert [{"hello", _}, {"start", %{"target" => %{"catalog" => %{"draw_arguments" => ["--shot-list", "{list}"]}}}} | _calls] = FakeAdapter.calls(gallery_fake)
    {evidence, state} = UiTools.take_evidence(state)
    assert Enum.any?(evidence, &(&1.label == picture))
    {%{"error" => %{"code" => "not_found"}}, false, _state} = call!(state, "ui_catalog_draw", %{"component" => "Card", "state" => "default", "width" => 400, "appearance" => "dark"})

    # What an entry is drawn from is for Symphony's own list alone, never an agent's.
    {%{"entries" => [listed]}, true, state} = call!(state, "ui_catalog_list")
    assert listed == %{"component" => "Button", "states" => ["default", "pressed"]}
    {%{"success" => true, "output" => output}, state} = UiTools.list_entries(%{}, state)
    assert Jason.decode!(output) == %{"entries" => [Map.put(listed, "sources_sha256", String.duplicate("a", 64))]}

    # Symphony's own draw is of a whole list: each entry answers its pictures or its own error.
    entries = for component <- ~w(Button Card Button), do: %{"component" => component, "state" => "default", "appearance" => "light"}
    {%{"success" => true, "output" => output}, state} = UiTools.draw_entries(%{"width" => 400, "entries" => entries}, state)
    assert %{"drawn" => [%{"pictures" => [_first]}, %{"error" => %{"code" => "not_found"}}, %{"pictures" => [third]}]} = Jason.decode!(output)
    {evidence, _state} = UiTools.take_evidence(state)
    assert Enum.any?(evidence, &(&1.label == third))

    not_started = new_state(context, [web("Web")], %{})
    {%{"success" => false, "output" => output}, _state} = UiTools.draw_entries(%{"width" => 400, "entries" => entries}, not_started)
    assert output =~ "no_session"

    {_fake, state} = started(context)

    {%{"gap" => "ui_catalog_draw", "reason" => "Web declares no catalog"}, true, _state} =
      call!(state, "ui_catalog_draw", %{"component" => "Button", "state" => "default", "width" => 400, "appearance" => "dark"})

    {%{"error" => %{"code" => "no_session"}}, false, _state} =
      call!(new_state(context, [web("Web")], %{}), "ui_catalog_draw", %{"component" => "a", "state" => "b", "width" => 400, "appearance" => "dark"})

    capabilities = FakeAdapter.capabilities(%{"ui_scroll.edge" => %{"status" => "unsupported", "reason" => "no edge"}})
    {fake, state} = started(context, web("Web"), capabilities: capabilities, honour_gaps: false)
    {%{"elements" => [items | _rest]}, true, state} = call!(state, "ui_find", %{"test_id" => "items"})
    {%{"gap" => "ui_scroll.edge"}, true, state} = call!(state, "ui_scroll", %{"target" => %{"handle" => items["handle"]}, "to" => "bottom"})
    refute "scroll" in methods(fake)
    {%{"moved" => %{"y" => 48}}, true, state} = call!(state, "ui_scroll", %{"target" => %{"handle" => items["handle"]}, "lines" => 3})
    {%{"requests" => [%{"method" => "GET"}], "root" => 1}, true, _state} = call!(state, "ui_requests", %{"method" => "get", "path" => "/api/items"})
  end

  describe "a catalog entry named as the code names it" do
    # A Storybook whose ids are lower case, and which draws and opens nothing by another name.
    setup context do
      listed = %{"component" => "pageband", "states" => ["default", "with-lead"]}

      answer = fn
        "catalog_list", _params, state ->
          {{:result, %{"entries" => [listed]}}, state}

        "open", %{"component" => component, "state" => entry} = params, state ->
          if component == "pageband" and entry in listed["states"],
            do: FixtureApp.handle("open", params, state),
            else: {{:error, :not_found, "the catalog has no #{component} in #{entry}"}, state}

        "catalog_draw", %{"entries" => entries}, state ->
          drawn =
            for %{"component" => component, "state" => entry} <- entries do
              if component == "pageband" and entry in listed["states"],
                do: %{"pictures" => ["#{component}-#{entry}.png"]},
                else: %{"error" => %{"code" => "not_found", "detail" => "the catalog has no #{component} in #{entry}"}}
            end

          {{:result, %{"drawn" => drawn}}, state}

        method, params, state ->
          FixtureApp.handle(method, params, state)
      end

      fake = FakeAdapter.start(answer, FixtureApp.initial_state(evidence_directory: context.evidence))
      catalog = %Catalog{kind: :storybook, url_template: "/iframe.html?id={component}--{state}&globals=theme:{appearance}"}
      {_started, true, state} = context |> new_state([web("Web", catalog: catalog)], %{"Web" => fake}) |> call!("ui_start_app")
      %{fake: fake, state: state}
    end

    test "is opened by the catalog's own name, which the answer says, and again by it in the other appearance", %{fake: fake, state: state} do
      {opened, true, state} = call!(state, "ui_open", Map.merge(@opened, %{"component" => "PageBand", "state" => "Default"}))
      assert %{"component" => "pageband", "state" => "default"} = opened

      {%{"opened_again" => "pageband/default" <> _why}, true, state} = call!(state, "ui_appearance", %{"mode" => "light"})

      {%{"error" => %{"code" => "not_found", "detail" => detail}}, false, state} = call!(state, "ui_open", Map.merge(@opened, %{"component" => "PageBand", "state" => "Gone"}))
      assert detail == "the catalog has no pageband in Gone"
      {%{"error" => %{"detail" => detail}}, false, _state} = call!(state, "ui_open", Map.merge(@opened, %{"component" => "Card", "state" => "Default"}))
      assert detail == "the catalog has no Card in Default"

      {named, true, _state} = call!(state, "ui_open", Map.merge(@opened, %{"component" => "pageband", "state" => "with-lead"}))
      refute Map.has_key?(named, "component")
      assert Enum.count(methods(fake), &(&1 == "catalog_list")) == 3
    end

    test "is drawn by it, alone and in a list, beside the entries the catalog lacks", %{fake: fake, state: state} do
      {drawn, true, state} = call!(state, "ui_catalog_draw", %{"component" => "PageBand", "state" => "WithLead", "width" => 400, "appearance" => "dark"})
      assert drawn == %{"component" => "pageband", "state" => "with-lead", "pictures" => ["pageband-with-lead.png"]}

      entries = for {component, name} <- [{"pageband", "default"}, {"Card", "Default"}, {"PageBand", "Default"}], do: %{"component" => component, "state" => name, "appearance" => "dark"}
      {%{"drawn" => [first, second, third]}, true, state} = call!(state, "ui_catalog_draw", %{"width" => 400, "entries" => entries})
      assert %{"component" => "pageband", "pictures" => [_picture]} = first
      assert %{"component" => "Card", "state" => "Default", "error" => %{"code" => "not_found"}} = second
      assert third == %{"component" => "pageband", "state" => "default", "appearance" => "dark", "pictures" => ["pageband-default.png"]}

      {%{"error" => %{"code" => "not_found"}}, false, _state} = call!(state, "ui_catalog_draw", %{"component" => "Card", "state" => "Default", "width" => 400, "appearance" => "dark"})
      assert {"catalog_draw", %{"width" => 400, "entries" => [%{"component" => "pageband", "state" => "default", "appearance" => "dark"}]}} in FakeAdapter.calls(fake)
    end

    test "that a second draw fails is answered as the first draw answered it", context do
      card = %{"component" => "Button", "states" => ["default"]}
      missing = %{"drawn" => [%{"error" => %{"code" => "not_found", "detail" => "no button"}}]}

      replies = [
        {"hello", {:result, FakeAdapter.hello()}},
        {"start", {:result, %{"state" => "running"}}},
        {"resize", {:result, %{"width" => 1280, "height" => 800}}},
        {"catalog_draw", {:result, missing}},
        {"catalog_list", {:result, %{"entries" => [card]}}},
        {"catalog_draw", {:error, :timeout, "busy"}}
      ]

      state = new_state(context, [web("Web", catalog: %Catalog{kind: :storybook})], %{"Web" => FakeAdapter.scripted(replies)})
      {_started, true, state} = call!(state, "ui_start_app")
      {%{"error" => error}, false, _state} = call!(state, "ui_catalog_draw", %{"component" => "button", "state" => "default", "width" => 400, "appearance" => "dark"})
      assert error == %{"code" => "not_found", "detail" => "no button"}
    end

    test "on a page that lists nothing is refused as the page refuses it, with no gap", context do
      replies = [
        {"hello", {:result, FakeAdapter.hello()}},
        {"start", {:result, %{"state" => "running"}}},
        {"resize", {:result, %{"width" => 1280, "height" => 800}}},
        {"open", {:error, :not_found, "no page at /parts/PageBand"}},
        {"catalog_list", {:error, :gap, "a page lists no components"}}
      ]

      catalog = %Catalog{kind: :url, url_template: "/parts/{component}?state={state}"}
      state = new_state(context, [web("Web", catalog: catalog)], %{"Web" => FakeAdapter.scripted(replies)})
      {_started, true, state} = call!(state, "ui_start_app")
      {%{"error" => %{"detail" => detail}}, false, state} = call!(state, "ui_open", Map.merge(@opened, %{"component" => "PageBand", "state" => "Default"}))
      assert detail == "no page at /parts/PageBand"
      assert UiTools.gaps(state) == []
    end
  end

  test "a catalog its built program draws is listed and drawn with no app started, and the gallery is started only to be opened", context do
    catalog = %Catalog{kind: :gallery, product: "Gallery", launch_args: ["--follow", "{request}"], draw_args: ["--shot-list", "{list}"]}
    built = %App{builds: [%{name: "gallery app", run: "touch built", artifact: "build/Gallery.app"}]}
    gallery = desktop("Gallery", app: built, ui: %Ui{target: %{bundle_id: "dev.symphony.gallery", build: "gallery app"}})
    fake = fixture(context)
    products = [desktop("App", catalog: catalog), %{gallery | kind: :catalog}]
    fakes = %{"App" => fixture(context), "Gallery" => fake}
    state = new_state(context, products, fakes, head_tree: fn _workspace -> {:ok, "tree"} end)
    assert UiTools.catalog_needs_no_app?(state.manifest, "App")
    refute UiTools.catalog_needs_no_app?(state.manifest, "Gallery")

    {%{"entries" => [_entry | _entries]}, true, state} = call!(state, "ui_catalog_list")
    entries = [%{"component" => "Button", "state" => "default", "appearance" => "light"}]
    {%{"success" => true}, state} = UiTools.draw_entries(%{"product" => "App", "width" => 400, "entries" => entries}, state)
    {%{"pictures" => [_picture]}, true, state} = call!(state, "ui_catalog_draw", %{"component" => "Button", "state" => "default", "width" => 400, "appearance" => "dark"})

    assert [{"hello", _}, {"catalog_list", %{"target" => target}}, {"catalog_draw", drawn}, {"catalog_draw", %{"target" => target}}] = FakeAdapter.calls(fake)
    assert target["app_path"] == Path.join(Path.expand(context.workspace), "build/Gallery.app")
    assert target["catalog"]["draw_arguments"] == ["--shot-list", "{list}"]
    assert drawn == %{"target" => target, "width" => 400, "entries" => entries}
    assert File.exists?(Path.join(context.workspace, "built"))
    assert_received {:opened, "Gallery"}
    refute_received {:opened, "App"}

    # Opened and not started, it is started once an entry is opened; then it runs on.
    {%{"state" => "running"}, true, state} = call!(state, "ui_start_app")

    for state_name <- ~w(default pressed), reduce: state do
      state ->
        {%{}, true, state} = call!(state, "ui_open", Map.merge(@opened, %{"component" => "Button", "state" => state_name}))
        state
    end

    assert ["start", "open", "resize", "status", "open", "resize"] = fake |> methods() |> Enum.drop(4)
    refute_received {:opened, "Gallery"}
  end

  test "a site's Storybook is listed, drawn and opened with the site never started", context do
    site =
      web("Site",
        app: %App{start: step("sleep 300"), foreground: true, ready: "true"},
        catalog: %Catalog{kind: :storybook, product: "Stories", url_template: "/iframe.html?id={component}--{state}"}
      )

    stories = %{web("Stories") | kind: :catalog, app: %App{prepare: [step("touch built")], start: step("sleep 300"), foreground: true, ready: "true"}}
    fake = fixture(context)
    records = Path.join(Path.dirname(context.workspace), "records")
    state = new_state(context, [site, stories], %{"Stories" => fake}, app_options: [records_dir: records])
    assert UiTools.catalog_needs_no_app?(state.manifest, "Site")
    refute UiTools.catalog_needs_no_app?(state.manifest, "Stories")
    two_catalogs = %{site | catalogs: site.catalogs ++ [%Catalog{kind: :url, product: "Site", url_template: "/parts/{component}"}]}
    refute UiTools.catalog_needs_no_app?(%{state.manifest | products: [two_catalogs, stories]}, "Site")

    {%{"entries" => [_entry | _entries]}, true, state} = call!(state, "ui_catalog_list")
    assert File.exists?(Path.join(context.workspace, "built"))
    assert [{"hello", _}, {"start", %{"target" => %{"catalog" => %{"url_template" => "/iframe.html?id={component}--{state}"}}}} | _calls] = FakeAdapter.calls(fake)

    # Several at once: each answered beside its name, with its pictures or why it has none.
    asked = [{"Button", "light"}, {"Card", "light"}, {"Button", "dark"}]
    entries = for {component, appearance} <- asked, do: %{"component" => component, "state" => "default", "appearance" => appearance}
    {%{"drawn" => drawn}, true, state} = call!(state, "ui_catalog_draw", %{"width" => 600, "entries" => entries})

    assert [
             %{"component" => "Button", "appearance" => "light", "pictures" => [picture]},
             %{"component" => "Card", "error" => %{"code" => "not_found"}},
             %{"appearance" => "dark", "pictures" => [_dark]}
           ] = drawn

    assert {"catalog_draw", %{"width" => 600, "entries" => entries}} in FakeAdapter.calls(fake)
    {evidence, state} = UiTools.take_evidence(state)
    assert Enum.any?(evidence, &(&1.label == picture))

    {%{}, true, state} = call!(state, "ui_open", Map.merge(@opened, %{"component" => "Button", "state" => "default"}))
    assert state.current == "Stories"
    {%{"tree" => _tree}, true, state} = call!(state, "ui_look", %{"target" => "window"})
    assert_received {:opened, "Stories"}
    refute_received {:opened, "Site"}
    UiTools.close(state)
  end

  test "a site's Storybook is started as the page it is, in the site's place once that is stopped, and the site again after it", context do
    server = %App{start: step("sleep 300"), foreground: true, ready: "true"}
    site = web("Site", app: server, catalog: %Catalog{kind: :storybook, product: "Stories", url_template: "/iframe.html?id={component}--{state}"})
    stories = %{web("Stories") | kind: :catalog, app: server}
    fakes = %{"Site" => fixture(context), "Stories" => fixture(context)}
    records = Path.join(Path.dirname(context.workspace), "records")
    products = [site, stories, web("Other"), %{web("Drawn") | kind: :catalog}]
    state = new_state(context, products, fakes, subjects: ["Site"], app_options: [records_dir: records])
    assert ["Stories"] = for(%{name: name} <- UiTools.served_catalogs(state.manifest, "Site"), do: name)
    assert UiTools.served_catalogs(state.manifest, "Stories") == []

    {%{"state" => "running"}, true, state} = call!(state, "ui_start_app", %{"product" => "Site"})
    {%{"error" => %{"code" => "app_running", "detail" => told}}, false, state} = call!(state, "ui_start_app", %{"product" => "Stories"})
    assert told == "Site is running: stop it with {{tool:ui_stop_app}}, then start Stories"
    {_stopped, true, state} = call!(state, "ui_stop_app")
    {%{"error" => %{"code" => "primary_target_set"}}, false, state} = call!(state, "ui_start_app", %{"product" => "Other"})
    {%{"error" => %{"code" => "primary_target_set"}}, false, state} = call!(state, "ui_start_app", %{"product" => "Drawn"})

    {%{"state" => "running"}, true, state} = call!(state, "ui_start_app", %{"product" => "Stories"})
    assert {state.primary, state.current} == {"Stories", "Stories"}
    assert [{"hello", _}, {"start", %{"target" => %{"catalog" => %{"url_template" => "/iframe.html?id={component}--{state}"}}}} | _calls] = FakeAdapter.calls(fakes["Stories"])
    # Its entries are still the site's to list and to open, in the Storybook that runs.
    {%{"entries" => [_entry | _entries]}, true, state} = call!(state, "ui_catalog_list")
    {%{}, true, state} = call!(state, "ui_open", Map.merge(@opened, %{"component" => "Button", "state" => "default"}))
    assert Map.keys(state.sessions) == ["Stories"]

    {_stopped, true, state} = call!(state, "ui_stop_app")
    {%{"state" => "running"}, true, state} = call!(state, "ui_start_app", %{"product" => "Site"})
    assert state.primary == "Site"
    UiTools.close(state)

    # Named first, with the site never started; one no app serves is still refused.
    state = new_state(context, products, %{"Stories" => fixture(context)}, app_options: [records_dir: records])
    {%{"error" => %{"code" => "invalid_params", "detail" => "Drawn is a catalog" <> _}}, false, state} = call!(state, "ui_start_app", %{"product" => "Drawn"})
    {%{"state" => "running"}, true, state} = call!(state, "ui_start_app", %{"product" => "Stories"})
    UiTools.close(state)
  end

  test "ui_catalog_draw refuses a list with nothing to draw, a nameless entry, an unnamed appearance and no width, and draws nothing", context do
    {fake, state} = started(context, web("Storybook", catalog: %Catalog{kind: :storybook}))
    entry = %{"component" => "Button", "state" => "default", "appearance" => "light"}

    for {arguments, told} <- [
          {%{"width" => 400, "entries" => []}, "`entries` is a list of {component, state, appearance}"},
          {%{"width" => 400, "entries" => [Map.delete(entry, "state")]}, "`entries` is a list of {component, state, appearance}"},
          {%{"width" => 400, "entries" => [entry, Map.delete(entry, "appearance")]}, "`appearance` is missing"},
          {%{"entries" => [entry]}, "width"},
          {%{"width" => 400}, "takes `component`, `state` and `appearance`, or `entries`"}
        ] do
      {%{"error" => %{"code" => "invalid_params", "detail" => detail}}, false, _state} = call!(state, "ui_catalog_draw", arguments)
      assert detail =~ told
      assert detail =~ "Nothing was drawn."
    end

    refute "catalog_draw" in methods(fake)
    {%{"gap" => "ui_catalog_draw"}, true, _state} = context |> started() |> elem(1) |> call!("ui_catalog_draw", %{"width" => 400, "entries" => [entry]})
  end

  test "ui_install of a product with no builds, a build that fails, and a tree that cannot be read", context do
    {_fake, state} = started(context)
    {%{"error" => %{"detail" => ~s("x" is not a build of Web; its builds: none)}}, false, _state} = call!(state, "ui_install", %{"build" => "x"})

    failing = web("Web", app: %App{builds: [%{name: "broken", run: "exit 7", artifact: nil}, %{name: "slow", run: "sleep 5", artifact: nil}]})
    {_fake, state} = started(context, failing)
    read_from_git = state.head_tree
    state = %{state | head_tree: fn _workspace -> {:ok, "tree"} end}
    {%{"error" => %{"code" => "build_failed", "detail" => "Web: broken `exit 7` exited with status 7: "}}, false, state} = call!(state, "ui_install", %{"build" => "broken"})
    # The change's own build failed: the pass keeps it as a build fault, with what the run needs to report it.
    assert [%{kind: "build", product: "Web", command: "exit 7", exit_status: 7} = fault] = UiTools.faults(state)
    refute Map.has_key?(fault, :output)

    state = %{state | app_options: Keyword.put(state.app_options, :command_timeout_ms, 50)}
    {%{"error" => %{"code" => "build_failed", "detail" => "slow (`sleep 5`) did not end within 50 ms"}}, false, _state} = call!(state, "ui_install", %{"build" => "slow"})

    # The workspace here is no git repository.
    {%{"error" => %{"code" => "build_failed", "detail" => detail}}, false, _state} = call!(%{state | head_tree: read_from_git}, "ui_install", %{"build" => "broken"})
    assert detail =~ "the workspace's HEAD tree could not be read"
  end

  # A look a scripted adapter answers with a picture of one colour, kept in the pass's evidence folder.
  defp window_look(context, name, shade \\ 0, {width, height} \\ {40, 40}) do
    File.mkdir_p!(context.evidence)
    pixels = :binary.copy(<<shade, shade, shade, 255>>, width * height)
    File.write!(Path.join(context.evidence, name), SymphonyElixir.PngFixture.encode(width, height, pixels, 1))
    look_at(name, {width, height})
  end

  defp look_at(name, {width, height} \\ {40, 40}) do
    frame = %{"x" => 0, "y" => 0, "width" => width, "height" => height}
    tree = %{"role" => "window", "states" => [], "frame" => frame, "handle" => "w"}
    {"look", {:result, %{"picture" => name, "picture_size" => %{"width" => width, "height" => height}, "pixel_density" => 1, "frame" => frame, "tree" => tree}}}
  end

  describe "ui_appearance" do
    defp switched(context, looks, options \\ []) do
      opening = [{"hello", {:result, FakeAdapter.hello()}}, {"start", {:result, %{"state" => "running"}}}, {"resize", {:result, %{"width" => 1280, "height" => 800}}}]
      [before | after_it] = looks
      switch = {"appearance", {:result, %{"mode" => "dark", "was" => "light"}}}
      fake = FakeAdapter.scripted(opening ++ [before, switch] ++ after_it)
      state = new_state(context, [web("Web")], %{"Web" => fake}, Keyword.merge([wait_poll_ms: 1, redraw_wait_ms: 2_000], options))
      {_started, true, state} = call!(state, "ui_start_app")
      {answer, _success, state} = call!(state, "ui_appearance", %{"mode" => "dark"})
      {answer, fake, state}
    end

    test "answers once the app's window is drawn anew and holds still, and keeps the same process", context do
      looks = for {shade, at} <- Enum.with_index([250, 250, 120, 10, 10]), do: window_look(context, "look-#{at}.png", shade)
      {answer, fake, state} = switched(context, looks)
      assert answer == %{"mode" => "dark", "was" => "light"}
      assert Enum.drop(methods(fake), 3) == ["look", "appearance", "look", "look", "look", "look"]
      assert File.ls!(context.evidence) == [], "the pictures compared are no evidence"
      refute Enum.any?(elem(UiTools.take_evidence(state), 0), &(&1.kind == :picture))
    end

    test "fails by name when the app's window stays as it was, or never holds still", context do
      same = for at <- 1..400, do: window_look(context, "same-#{at}.png", 250)
      {%{"error" => %{"code" => "app_not_redrawn", "detail" => detail}}, _fake, _state} = switched(context, same, redraw_wait_ms: 30)
      assert detail =~ "Web was switched to dark, and 30 ms later its window looks as it did in light: it does not follow the system's appearance"

      moving = for at <- 1..400, do: window_look(context, "moving-#{at}.png", if(at == 1, do: 250, else: rem(at, 2) * 100))
      {%{"error" => %{"code" => "app_not_redrawn", "detail" => detail}}, _fake, _state} = switched(context, moving, redraw_wait_ms: 30)
      assert detail =~ "its window was still changing"
    end

    test "is put back when the app does not draw it, so a second switch fails as the first did", context do
      {fake, state} = started(context, web("Web"), follows_appearance: false)
      state = put_in(state.waits.redraw_ms, 30)

      state =
        for _switch <- 1..2, reduce: state do
          state ->
            {%{"error" => %{"code" => "app_not_redrawn", "detail" => detail}}, false, state} = call!(state, "ui_appearance", %{"mode" => "dark"})

            assert detail =~
                     "keeps another. Its manifest declares no `appearance` launch setting, so nothing says it has a light and a dark. If its own theme switch was used, {{tool:ui_relaunch}} opens the app with nothing stored (signed out too), and it can be switched then. It was put back to light."

            state
        end

      assert for({"appearance", %{"mode" => mode}} <- FakeAdapter.calls(fake), do: mode) == ~w(dark light dark light)
      {%{"mode" => "light", "was" => "light"}, true, _state} = call!(state, "ui_appearance", %{"mode" => "light"})
    end

    test "names no relaunch for an app that keeps its settings through one", context do
      {_fake, state} = started(context, desktop("Desk", []), follows_appearance: false)
      state = put_in(state.waits.redraw_ms, 30)
      {%{"error" => %{"code" => "app_not_redrawn", "detail" => detail}}, false, _state} = call!(state, "ui_appearance", %{"mode" => "dark"})
      refute detail =~ "ui_relaunch"
    end

    test "that could not be put back says so, and a put back that faults is the fault", context do
      same = fn count -> for at <- 1..count, do: window_look(context, "same-#{at}.png", 250) end
      options = [redraw_wait_ms: 0]
      unanswered = {"appearance", {:error, :timeout, "no answer"}}
      {%{"error" => %{"code" => "app_not_redrawn", "detail" => detail}}, _fake, _state} = switched(context, same.(2) ++ [unanswered], options)
      assert detail =~ "It could not be put back to light: no answer"
      stuck = {"appearance", {:error, :environment_fault, "the desktop stays dark"}}
      {%{"environment_fault" => %{"detail" => "the desktop stays dark"}}, _fake, _state} = switched(context, same.(2) ++ [stuck], options)
      unseen = {"look", {:error, :environment_fault, "no desktop"}}
      {%{"environment_fault" => %{"detail" => "no desktop"}}, _fake, _state} = switched(context, same.(1) ++ [unseen], options)
    end

    test "says a picture that cannot be read, and an app that ended", context do
      File.mkdir_p!(context.evidence)
      File.write!(Path.join(context.evidence, "broken.png"), "no picture")
      broken = look_at("broken.png")
      absent = look_at("absent.png")

      for {looks, why} <- [{[broken, absent], "could not be read"}, {[absent], "no such file"}, {[window_look(context, "a.png"), absent], "no such file"}] do
        {%{"error" => %{"code" => "adapter_fault", "detail" => detail}}, _fake, _state} = switched(context, looks)
        assert detail =~ why
      end

      looks = [window_look(context, "b.png"), {"look", {:error, :app_crashed, "it quit"}}]
      {%{"error" => %{"code" => "app_crashed"}}, _fake, _state} = switched(context, looks)
    end

    test "with a look answers the picture in the new appearance", context do
      {_fake, state} = started(context)
      {%{"mode" => "dark", "view" => %{"picture" => picture}}, true, state} = call!(state, "ui_appearance", %{"mode" => "dark", "look" => "window"})
      {:ok, %{rgba: <<0, 0, 0, 255, _rest::binary>>}} = context.evidence |> Path.join(picture) |> File.read!() |> SymphonyElixir.Png.decode()
      # The one it has already: nothing to wait for.
      {%{"mode" => "dark"}, true, _state} = call!(state, "ui_appearance", %{"mode" => "dark"})
    end
  end

  describe "an appearance the app keeps in its page's local storage" do
    @stored_dark %{"site-theme" => "dark"}

    defp storing_app do
      effect = %{env: %{}, arguments: [], route: nil, local_storage: %{}}
      values = %{"light" => effect, "dark" => %{effect | local_storage: @stored_dark}}
      appearance = %{description: "Light or dark", values: values, pattern: nil, directory: nil, effect: nil}
      web("Site", ui: %Ui{target: %{base_url: "http://site.test"}, launch_settings: %{"appearance" => appearance}})
    end

    defp storing(context, mode, options \\ []) do
      fake = fixture(context, Keyword.put_new(options, :theme_key, "site-theme"))
      state = put_in(new_state(context, [storing_app()], %{"Site" => fake}).waits.redraw_ms, 60)
      {started, true, state} = call!(state, "ui_start_app", %{"settings" => %{"appearance" => mode}})
      {fake, started, state}
    end

    defp switches(fake), do: for({"appearance", params} <- FakeAdapter.calls(fake), do: params)

    test "is stored before the app's first page loads, and the browser's own is left alone", context do
      {fake, %{"appearance" => "dark"}, _state} = storing(context, "dark")
      assert {"start", %{"target" => %{"local_storage" => @stored_dark}} = params} = List.keyfind(FakeAdapter.calls(fake), "start", 0)
      refute Map.has_key?(params, "appearance")

      {fake, %{"appearance" => "light"}, _state} = storing(context, "light")
      assert {"start", %{"target" => target}} = List.keyfind(FakeAdapter.calls(fake), "start", 0)
      refute Map.has_key?(target, "local_storage")
    end

    test "is switched by storing what the manifest declares and loading the page again, and light removes dark's key", context do
      {fake, _started, state} = storing(context, "light")
      {answer, true, state} = call!(state, "ui_appearance", %{"mode" => "dark", "look" => "window"})
      assert %{"mode" => "dark", "was" => "light", "reloaded" => _why, "view" => %{"picture" => picture}} = answer
      refute Map.has_key?(answer, "stored_before")
      {:ok, %{rgba: <<0, 0, 0, 255, _rest::binary>>}} = context.evidence |> Path.join(picture) |> File.read!() |> SymphonyElixir.Png.decode()

      # The one it has already: nothing is loaded again.
      assert {%{"mode" => "dark", "was" => "dark"} = same, true, state} = call!(state, "ui_appearance", %{"mode" => "dark"})
      refute Map.has_key?(same, "reloaded")
      {%{"mode" => "light", "was" => "dark"}, true, state} = call!(state, "ui_appearance", %{"mode" => "light"})
      light = %{"mode" => "light", "local_storage" => %{"site-theme" => nil}}
      dark = %{"mode" => "dark", "local_storage" => @stored_dark}
      assert switches(fake) == [dark, light, dark, dark, light, dark, light]

      # A start that asks for the other one, and a route that names it, switch it the same way.
      {%{"reused" => true}, true, state} = call!(state, "ui_start_app", %{"settings" => %{"appearance" => "dark"}})
      {_opened, true, _state} = call!(state, "ui_open", %{"route" => "/other", "appearance" => "light"})
      assert Enum.drop(switches(fake), 7) == [dark, light, dark, light]
    end

    test "that the page does not draw fails with what was stored, and is put back", context do
      {fake, _started, state} = storing(context, "light", follows_appearance: false)
      {%{"error" => %{"code" => "app_not_redrawn", "detail" => detail}}, false, state} = call!(state, "ui_appearance", %{"mode" => "dark"})

      assert detail ==
               "Site was switched to dark, and 60 ms later its page looks as it does loaded in light, with what its manifest declares for dark: `site-theme` = `dark` in its local storage. It was put back to light."

      assert List.last(switches(fake)) == %{"mode" => "light", "local_storage" => %{"site-theme" => nil}}

      {_fake, _started, dark} = storing(context, "dark", follows_appearance: false)
      {%{"error" => %{"detail" => detail}}, false, _state} = call!(dark, "ui_appearance", %{"mode" => "light"})
      assert detail =~ "for light: no `site-theme` in its local storage. It was put back to dark."
      {%{"error" => %{"code" => "invalid_params"}}, false, _state} = call!(state, "ui_appearance", %{"mode" => "sepia"})
      {%{"error" => %{"code" => "invalid_params"}}, false, _state} = call!(state, "ui_appearance")
    end

    test "is the manifest's to say, never the pass's", context do
      {fake, _started, state} = storing(context, "light")
      {%{"error" => %{"code" => "invalid_params", "detail" => detail}}, false, _state} = call!(state, "ui_appearance", %{"mode" => "dark", "local_storage" => %{"token" => "x"}})
      assert detail =~ "takes no `local_storage`"
      assert switches(fake) == []
    end

    test "is not switched by the load alone: a scrolled page that reads another key than the one declared fails, and is put back", context do
      {fake, _started, state} = storing(context, "light", theme_key: "another-key")
      {_scrolled, true, state} = call!(state, "ui_scroll", %{"by" => %{"y" => 300}})
      {%{"error" => %{"code" => "app_not_redrawn", "detail" => detail}}, false, _state} = call!(state, "ui_appearance", %{"mode" => "dark"})
      assert detail =~ "`site-theme` = `dark` in its local storage. It was put back to light."
      light = %{"mode" => "light", "local_storage" => %{"site-theme" => nil}}
      dark = %{"mode" => "dark", "local_storage" => @stored_dark}
      assert switches(fake) == [dark, light, dark, light]

      # The page that reads it is switched, scrolled as it was.
      {_fake, _started, state} = storing(context, "light")
      {_scrolled, true, state} = call!(state, "ui_scroll", %{"by" => %{"y" => 300}})
      {%{"mode" => "dark", "was" => "light"}, true, _state} = call!(state, "ui_appearance", %{"mode" => "dark"})
    end

    defp switched_to_light(context, looks, put_back) do
      opening = [{"hello", {:result, FakeAdapter.hello()}}, {"start", {:result, %{"state" => "running"}}}, {"resize", {:result, %{"width" => 1280, "height" => 800}}}]
      stored = fn mode, before -> {"appearance", {:result, %{"mode" => mode, "stored_before" => %{"site-theme" => before}}}} end
      {in_dark, in_light} = looks |> Enum.with_index() |> Enum.map(fn {shade, at} -> window_look(context, "stored-#{at}.png", shade) end) |> Enum.split(2)
      loads = [stored.("light", "sepia"), stored.("dark", nil)] ++ in_dark ++ [stored.("light", "dark")] ++ in_light
      redraw_wait_ms = if put_back, do: 0, else: 2_000
      fake = FakeAdapter.scripted(opening ++ if(put_back, do: Enum.take(loads, 4) ++ [stored.("light", "dark")], else: loads))
      state = new_state(context, [storing_app()], %{"Site" => fake}, wait_poll_ms: 1, redraw_wait_ms: redraw_wait_ms)
      {_started, true, state} = call!(state, "ui_start_app", %{"settings" => %{"appearance" => "light"}})
      {answer, _success, _state} = call!(state, "ui_appearance", %{"mode" => "light"})
      {answer, fake}
    end

    test "with neither stored before is compared with the other one declared, and what was stored is put back on a failure", context do
      assert {%{"mode" => "light", "was" => nil, "reloaded" => _why}, fake} = switched_to_light(context, [10, 10, 250, 250], false)
      light = %{"mode" => "light", "local_storage" => %{"site-theme" => nil}}
      assert switches(fake) == [light, %{"mode" => "dark", "local_storage" => @stored_dark}, light]

      # A page still changing as it is loaded is compared with nothing.
      assert {%{"error" => %{"code" => "app_not_redrawn", "detail" => detail}}, fake} = switched_to_light(context, [10, 200], true)
      assert detail =~ "was still changing 0 ms later, so whether it follows the switch is not known. It was put back to what its page stored before."
      assert List.last(switches(fake)) == %{"mode" => "light", "local_storage" => %{"site-theme" => "sepia"}}
    end

    test "is compared once the page holds still in the other one", context do
      stored = fn mode, before -> {"appearance", {:result, %{"mode" => mode, "stored_before" => %{"site-theme" => before}}}} end
      look = fn name, shade -> window_look(context, "still-#{name}.png", shade) end
      opening = [{"hello", {:result, FakeAdapter.hello()}}, {"start", {:result, %{"state" => "running"}}}, {"resize", {:result, %{"width" => 1280, "height" => 800}}}]
      in_light = [look.(1, 90), look.(2, 250), look.(3, 250)]
      in_dark = [look.(4, 10), look.(5, 10)]
      loads = [stored.("dark", nil), stored.("light", "dark")] ++ in_light ++ [stored.("dark", nil)] ++ in_dark
      fake = FakeAdapter.scripted(opening ++ loads)
      state = new_state(context, [storing_app()], %{"Site" => fake}, wait_poll_ms: 1, redraw_wait_ms: 2_000)
      {_started, true, state} = call!(state, "ui_start_app", %{"settings" => %{"appearance" => "light"}})
      assert {%{"mode" => "dark", "was" => "light"}, true, _state} = call!(state, "ui_appearance", %{"mode" => "dark"})
    end

    test "is the catalog's own too, when a catalog that declares it opens beside the app", context do
      catalog = %{storing_app() | name: "Stories", kind: :catalog}
      app = web("Web", catalog: %Catalog{kind: :storybook, product: "Stories"})
      state = new_state(context, [app, catalog], %{"Web" => fixture(context), "Stories" => fixture(context, theme_key: "site-theme")})
      {_started, true, state} = call!(state, "ui_start_app", %{"product" => "Web"})
      {_opened, true, _state} = call!(state, "ui_open", Map.merge(@opened, %{"component" => "Button", "state" => "default"}))
    end
  end

  test "a tool result never carries a key outside the protocol schema", context do
    {fake, state} = started(context, web("Web", catalog: %Catalog{kind: :storybook}))
    {%{"elements" => [save | _]}, true, state} = call!(state, "ui_find", %{"test_id" => "save"})
    {%{"elements" => [item | _]}, true, state} = call!(state, "ui_find", %{"test_id" => "item-20"})
    {%{"elements" => [size]}, true, state} = call!(state, "ui_find", %{"test_id" => "size"})
    target = %{"handle" => save["handle"]}

    calls = [
      {"ui_select", %{"target" => %{"handle" => size["handle"]}, "values" => ["Large"]}},
      {"ui_app_status", %{}},
      {"ui_find", %{"test_id" => "save"}},
      {"ui_look", %{"target" => "window"}},
      {"ui_look", %{"target" => "crop", "full" => true, "crop" => %{"x" => 0, "y" => 0, "width" => 50, "height" => 40}}},
      {"ui_click", %{"target" => target}},
      {"ui_type", %{"target" => target, "text" => "hi"}},
      {"ui_key", %{"key" => "Enter", "modifiers" => ["shift"]}},
      {"ui_scroll", %{"reveal" => item["handle"]}},
      {"ui_read", %{"handle" => save["handle"]}},
      {"ui_drag", %{"from" => target, "to" => %{"point" => %{"x" => 1, "y" => 2}}}},
      {"ui_hover", %{"target" => target, "hold_ms" => 10}},
      {"ui_context_menu", %{"target" => target}},
      {"ui_resize", %{"width" => 800, "height" => 600}},
      {"ui_appearance", %{"mode" => "dark"}},
      {"ui_appearance", %{"mode" => "light", "reduced_motion" => true}},
      {"ui_catalog_list", %{}},
      {"ui_requests", %{}},
      {"ui_logs", %{}},
      {"ui_menu_bar", %{}},
      {"ui_device", %{"rotation" => "landscape"}},
      {"ui_sample", %{"seconds" => 1}},
      {"ui_open", %{"route" => "/"}},
      {"ui_open", %{"back" => true}},
      {"ui_tabs", %{}},
      {"ui_relaunch", %{}}
    ]

    state =
      Enum.reduce(calls, state, fn {tool, arguments}, state ->
        {output, success, state} = call!(state, tool, arguments)
        assert success, "#{tool} failed: #{inspect(output)}"
        method = Enum.find(Protocol.methods(), &(Protocol.tool(&1) == tool))
        # The size an app started again was given is Symphony's own to say, beside the adapter's answer.
        assert Protocol.validate_result(method, Map.delete(output, "window")) == :ok, "#{tool} answered #{inspect(output)}"
        state
      end)

    assert "relaunch" in methods(fake)
    {%{"state" => "stopped"}, true, _state} = call!(state, "ui_stop_app")
  end

  test "a link says where it goes and that it opens a new tab, whichever tool answers it", context do
    {_fake, state} = started(context)
    says = &(Map.take(&1, ~w(url opens_new_tab)) == %{"url" => "http://app.test/other", "opens_new_tab" => true})

    {%{"elements" => [link]}, true, state} = call!(state, "ui_find", %{"test_id" => "other-tab"})
    {%{"element" => read}, true, state} = call!(state, "ui_read", %{"handle" => link["handle"]})
    {%{"element" => waited_for}, true, state} = call!(state, "ui_wait_for", %{"test_id" => "other-tab"})
    {%{"tree" => looked}, true, _state} = call!(state, "ui_look", %{"target" => "window", "within" => link["handle"]})
    assert Enum.all?([link, read, waited_for, looked], says)
  end

  test "ui_look is scoped to the view or a handle, its tree shallow unless full; its picture and tree are evidence", context do
    {fake, state} = started(context)
    {_look, true, state} = call!(state, "ui_look", %{"target" => "window"})
    {_look, true, state} = call!(state, "ui_look", %{"target" => "window", "within" => "1:items", "full" => true})
    {%{"error" => %{"code" => "stale"}}, false, state} = call!(state, "ui_look", %{"target" => "window", "within" => "0:items"})

    assert [
             %{"target" => "window", "depth" => 4, "preview" => true},
             %{"target" => "window", "within" => "1:items", "preview" => true},
             %{"target" => "window", "within" => "0:items", "depth" => 4, "preview" => true}
           ] == for({"look", params} <- FakeAdapter.calls(fake), do: params)

    {evidence, _state} = UiTools.take_evidence(state)
    assert [%{kind: :picture, label: picture, path: path}, %{kind: :tree} = tree_evidence | _more] = evidence
    %{label: tree_label, bytes: tree} = tree_evidence
    assert path == Path.join(context.evidence, picture) and File.exists?(path)
    assert tree_label == Path.rootname(picture) <> ".tree.json"
    assert %{"role" => "window"} = Jason.decode!(tree)
  end

  describe "the tree of a look" do
    # An element at {x, y, width, height}, with every field the protocol lets an adapter answer empty.
    defp node_at(handle, {x, y, width, height}, fields \\ %{}) do
      frame = %{"x" => x, "y" => y, "width" => width, "height" => height}
      empty = %{"name" => nil, "test_id" => nil, "text" => nil, "value" => nil}
      %{"role" => "group", "states" => [], "handle" => handle, "frame" => frame} |> Map.merge(empty) |> Map.merge(fields)
    end

    # What `tool` answers when the adapter's look holds `tree`, and the state after it.
    defp looked(context, tree, arguments, tool \\ "ui_look") do
      {"look", {:result, look}} = look_at("look.png")
      look = %{look | "tree" => tree, "frame" => arguments["crop"] || look["frame"]}
      size = {:result, %{"width" => 1280, "height" => 800}}
      acted = if tool == "ui_look", do: [], else: [{"key", {:result, %{}}}]
      opening = [{"hello", {:result, FakeAdapter.hello()}}, {"start", {:result, %{"state" => "running"}}}, {"resize", size}]
      state = new_state(context, [web("Web")], %{"Web" => FakeAdapter.scripted(opening ++ acted ++ [{"look", {:result, look}}])})
      {_started, true, state} = call!(state, "ui_start_app")
      {answer, true, state} = call!(state, tool, arguments)
      {answer, state}
    end

    test "holds only what is shown, whole or not, with no empty field, and is the one kept as evidence", context do
      unshown = node_at("2", {0, 0, 0, 0}, %{"children" => [node_at("3", {0, 0, 0, 0}, %{"name" => "Hidden"})]})
      label = %{"role" => "text", "name" => "Save", "text" => "Save", "states" => ["enabled"], "children" => []}
      shown = node_at("5", {8.04, 8.25, 10.55, 0}, label)
      switch = node_at("6", {900, 900, 5, 5}, %{"text" => "Off", "name" => "No", "value" => false})
      parent = node_at("4", {0, 0, 0, 0}, %{"children" => [shown, switch]})
      tree = node_at("1", {0, 0, 40, 40}, %{"role" => "window", "value" => "", "children" => [unshown, parent]})

      for arguments <- [%{"target" => "window"}, %{"target" => "window", "full" => true}] do
        {%{"tree" => answered}, state} = looked(context, tree, arguments)

        assert answered == %{
                 "role" => "window",
                 "states" => [],
                 "handle" => "1",
                 "frame" => %{"x" => 0, "y" => 0, "width" => 40, "height" => 40},
                 "children" => [
                   %{
                     "role" => "group",
                     "states" => [],
                     "handle" => "4",
                     "frame" => %{"x" => 0, "y" => 0, "width" => 0, "height" => 0},
                     "children" => [
                       %{"role" => "text", "name" => "Save", "states" => ["enabled"], "handle" => "5", "frame" => %{"x" => 8.0, "y" => 8.3, "width" => 10.6, "height" => 0}},
                       %{
                         "role" => "group",
                         "name" => "No",
                         "text" => "Off",
                         "value" => false,
                         "states" => [],
                         "handle" => "6",
                         "frame" => %{"x" => 900, "y" => 900, "width" => 5, "height" => 5}
                       }
                     ]
                   }
                 ]
               }

        {evidence, _state} = UiTools.take_evidence(state)
        assert [%{bytes: kept}] = Enum.filter(evidence, &(&1.kind == :tree))
        assert Jason.decode!(kept) == answered
      end

      {%{"view" => %{"tree" => %{"children" => [%{"handle" => "4"}]}}}, _state} = looked(context, tree, %{"key" => "a", "look" => "window"}, "ui_key")
    end

    test "of a crop holds what is inside the region, and its parents", context do
      outside = node_at("2", {0, 0, 100, 100}, %{"name" => "Beside"})
      inside = node_at("4", {90, 90, 100, 100}, %{"name" => "Partly inside"})
      parent = node_at("3", {300, 300, 10, 10}, %{"children" => [inside, node_at("5", {150, 0, 10, 100})]})
      tree = node_at("1", {0, 0, 400, 400}, %{"children" => [outside, parent]})
      crop = %{"x" => 100, "y" => 100, "width" => 50, "height" => 50}

      {%{"tree" => answered}, _state} = looked(context, tree, %{"target" => "crop", "crop" => crop})
      assert %{"handle" => "1", "children" => [%{"handle" => "3", "children" => [%{"handle" => "4"}]}]} = answered

      # The element asked for is answered even when none of it shows.
      {%{"tree" => answered}, _state} = looked(context, node_at("1", {0, 0, 0, 0}), %{"target" => "crop", "crop" => crop})
      assert %{"handle" => "1"} = answered
      {%{"view" => %{"tree" => answered}}, _state} = looked(context, tree, %{"key" => "a", "look" => "crop", "crop" => crop}, "ui_key")
      assert [%{"handle" => "3"}] = answered["children"]
    end
  end

  describe "the picture that comes with a look" do
    # A look whose files the adapter wrote: a picture of `size`, and `preview` when it has one.
    defp look_of(context, {width, height}, preview) do
      File.mkdir_p!(context.evidence)
      for name <- ["look.png" | List.wrap(preview)], do: File.write!(Path.join(context.evidence, name), name)
      {"look", {:result, look}} = look_at("look.png", {width, height})
      {"look", {:result, if(preview, do: Map.put(look, "preview", preview), else: look)}}
    end

    defp state_answering(context, answers) do
      size = {:result, %{"width" => 1280, "height" => 800}}
      opening = [{"hello", {:result, FakeAdapter.hello()}}, {"start", {:result, %{"state" => "running"}}}, {"resize", size}]
      state = new_state(context, [web("Web")], %{"Web" => FakeAdapter.scripted(opening ++ answers)})
      {_started, true, state} = call!(state, "ui_start_app")
      state
    end

    test "is its preview, else the picture when it is small, else none; the text names the picture alone", context do
      preview = Path.join(context.evidence, "preview.png")
      picture = Path.join(context.evidence, "look.png")

      for {size, preview_name, pictures} <- [
            {{2880, 1800}, "preview.png", [preview]},
            {{1568, 900}, nil, [picture]},
            {{900, 1569}, nil, nil}
          ] do
        state = state_answering(context, [look_of(context, size, preview_name)])
        {%{"output" => output, "success" => true} = result, state} = UiTools.call("ui_look", %{"target" => "window"}, state)
        assert result["pictures"] == pictures
        answer = Jason.decode!(output)
        assert answer["picture"] == "look.png"
        refute is_map_key(answer, "preview")

        # The preview is a file of the evidence folder, and no evidence of its own.
        if preview_name, do: assert(File.exists?(preview))
        assert {[%{label: "look.png"}, %{label: "look.tree.json"}], _state} = UiTools.take_evidence(state)
      end
    end

    test "comes with the view of an action too, and with no other answer", context do
      state = state_answering(context, [{"key", {:result, %{}}}, look_of(context, {2880, 1800}, "preview.png"), {"key", {:result, %{}}}])
      {result, state} = UiTools.call("ui_key", %{"key" => "a", "look" => "window"}, state)
      assert result["pictures"] == [Path.join(context.evidence, "preview.png")]
      assert %{"view" => %{"picture" => "look.png"} = view} = Jason.decode!(result["output"])
      refute is_map_key(view, "preview")

      {result, _state} = UiTools.call("ui_key", %{"key" => "a"}, state)
      assert Map.keys(result) == ["output", "success"]
    end

    test "is brought back from the host its adapter wrote it on", context do
      host = context.evidence <> "-host"
      fake = FakeAdapter.scripted([{"hello", {:result, FakeAdapter.hello()}}, {"start", {:result, %{"state" => "running"}}}, look_of(%{evidence: host}, {2880, 1800}, "preview.png")])

      open_session = fn _product ->
        {:ok, session} = Session.open(fake.connect)
        fetch = &File.read(Path.join(host, &1))
        {:ok, %{session: session, adapter: "web-fake", capabilities: Session.hello(session).capabilities, fetch_evidence: fetch}}
      end

      state = UiTools.new(manifest: manifest([web("Web")]), workspace: context.workspace, evidence_directory: context.evidence, open_session: open_session)
      {_started, state} = UiTools.start_app(%{}, state)
      {%{"pictures" => [path]}, _state} = UiTools.call("ui_look", %{"target" => "window"}, state)
      assert File.read!(path) == "preview.png"
    end

    test "is asked for by a look an agent is shown alone, never by one of Symphony's own", context do
      asked = fn fake, tool, arguments, state ->
        before = length(FakeAdapter.calls(fake))
        {_answer, _success, _state} = call!(state, tool, arguments)
        for {"look", params} <- fake |> FakeAdapter.calls() |> Enum.drop(before), do: Map.get(params, "preview", false)
      end

      {fake, state} = started(context)
      assert asked.(fake, "ui_look", %{"target" => "window"}, state) == [true]
      assert asked.(fake, "ui_key", %{"key" => "Tab", "look" => "window"}, state) == [true]

      # The names on the screen, read for a name nothing matches, and the window compared while its appearance changes.
      assert asked.(fake, "ui_find", %{"name" => "No such thing"}, state) == [false]
      assert [false | _] = compared = asked.(fake, "ui_appearance", %{"mode" => "dark"}, state)
      refute Enum.any?(compared)
    end
  end

  test "a target may be a locator: the one element it finds, else the one visible; more is ambiguous, none not_found", context do
    {fake, state} = started(context)
    {%{}, true, state} = call!(state, "ui_click", %{"target" => %{"test_id" => "save"}})
    assert {"click", %{"target" => %{"handle" => "1:save"}}} = fake |> FakeAdapter.calls() |> List.last()

    {%{"error" => %{"code" => "invalid_params", "detail" => detail}}, false, state} = call!(state, "ui_click", %{"target" => %{"role" => "button"}})
    assert detail =~ "7 elements match" and detail =~ "narrow the locator or use a handle. The visible ones first: "
    # Each match is named with its handle, so the next call can take the one meant: five of them, then "and others".
    assert detail =~ ~s|{"name":"Save","role":"button","test_id":"save"} (handle 1:save), {"name":"Hang","role":"button","test_id":"hang"} (handle 1:hang)|
    assert String.ends_with?(detail, ~s|(handle 1:options) and others|)
    {%{"error" => %{"code" => "not_found"}}, false, state} = call!(state, "ui_click", %{"target" => %{"name" => "No such thing"}})
    {%{"error" => %{"code" => "invalid_params"}}, false, state} = call!(state, "ui_click", %{"target" => %{}})

    {_prefix_fake, prefixed} = started(context, web("Web"), match: :prefix)
    {%{}, true, _state} = call!(prefixed, "ui_click", %{"target" => %{"name" => "Item 3"}})

    {_dragged, true, _state} = call!(state, "ui_drag", %{"from" => %{"test_id" => "save"}, "to" => %{"point" => %{"x" => 5, "y" => 5}}})
    assert {"drag", %{"from" => %{"handle" => "1:save"}, "to" => %{"point" => %{"x" => 5, "y" => 5}}}} = fake |> FakeAdapter.calls() |> List.last()
  end

  test "a target's text is the element whose whole text it is, else the one that contains it, whose text is then said", context do
    {fake, state} = started(context)
    clicked = fn -> fake |> FakeAdapter.calls() |> List.last() end

    {answer, true, state} = call!(state, "ui_click", %{"target" => %{"text" => "Save"}})
    refute Map.has_key?(answer, "matched_names")
    assert {"click", %{"target" => %{"handle" => "1:save"}}} = clicked.()

    {answer, true, state} = call!(state, "ui_click", %{"target" => %{"text" => "COLLAPSE"}})
    assert answer["matched_names"] == %{"COLLAPSE" => "Collapse crowd"}
    assert {"click", %{"target" => %{"handle" => "1:crowd-button"}}} = clicked.()

    {%{"error" => %{"code" => "invalid_params", "detail" => detail}}, false, state} = call!(state, "ui_click", %{"target" => %{"text" => "line 17"}})
    assert detail =~ "More than 20 elements match" and String.ends_with?(detail, "and others")

    {%{"error" => %{"code" => "invalid_params", "detail" => detail}}, false, state} = call!(state, "ui_click", %{"target" => %{"text" => "ine 180"}})

    assert detail ==
             ~s|2 elements match {"text":"ine 180"}: narrow the locator or use a handle. The visible ones first: | <>
               ~s|{"role":"text","test_id":"line-180","text":"Line 180"} (handle 1:line-180), {"role":"text","test_id":"line-1800","text":"Line 1800"} (handle 1:line-1800)|

    {%{"error" => %{"code" => "not_found"}}, false, state} = call!(state, "ui_click", %{"target" => %{"text" => "Nowhere"}})

    # A field has a name and no text: its words are its name's.
    {%{"matched_names" => %{"nam" => "Name"}}, true, state} = call!(state, "ui_click", %{"target" => %{"role" => "textbox", "text" => "nam"}})
    assert {"click", %{"target" => %{"handle" => "1:name"}}} = clicked.()
    {%{"elements" => [%{"name" => "Name"}]}, true, state} = call!(state, "ui_find", %{"role" => "textbox", "text" => "nam"})
    {%{"error" => %{"code" => "timeout"}}, false, state} = call!(state, "ui_wait_for", %{"role" => "textbox", "text" => "nam", "absent" => true, "timeout_ms" => 50})

    # A find says every element that contains it, the whole ones first; it takes no way of matching.
    {%{"elements" => [%{"text" => "Line 17"} | _longer], "more" => true}, true, state} = call!(state, "ui_find", %{"text" => "line 17"})
    {%{"error" => %{"code" => "invalid_params"}}, false, _state} = call!(state, "ui_find", %{"text" => "line 17", "whole_text_only" => true})
  end

  test "a plain text asked for by name is the one with that text, to a click, a find and a wait, and is not gone while it shows", context do
    {fake, state} = started(context)
    plain_text = %{"role" => "text", "name" => "Line 5"}

    {%{}, true, state} = call!(state, "ui_click", %{"target" => plain_text})
    assert {"click", %{"target" => %{"handle" => "1:line-5"}}} = fake |> FakeAdapter.calls() |> List.last()

    {%{"elements" => [%{"test_id" => "line-5"} | _longer]}, true, state} = call!(state, "ui_find", plain_text)
    {%{"element" => %{"test_id" => "line-5"}}, true, state} = call!(state, "ui_wait_for", plain_text)
    {%{"error" => %{"code" => "timeout"}}, false, _state} = call!(state, "ui_wait_for", Map.merge(plain_text, %{"absent" => true, "timeout_ms" => 50}))
  end

  test "a handle is told how it is written when it is given as a number, and taken as the target it is when given alone", context do
    {fake, state} = started(context)
    before = methods(fake)

    {%{"error" => %{"code" => "invalid_params", "detail" => detail}}, false, state} = call!(state, "ui_scroll", %{"target" => 9.51, "by" => %{"x" => 200, "y" => 0}})
    assert detail =~ ~s|`target` is a number. A target is one of: {"handle":"9.51"}, a string|
    {%{"error" => %{"code" => "invalid_params", "detail" => detail}}, false, state} = call!(state, "ui_look", %{"target" => "window", "within" => 9.51})
    assert detail =~ "`within` is a number. A handle is a string"
    {%{"error" => %{"code" => "invalid_params"}}, false, state} = call!(state, "ui_upload", %{"target" => 9.51, "from" => ["rows.csv"]})
    assert methods(fake) == before

    {%{}, true, _state} = call!(state, "ui_click", %{"target" => "1:save"})
    assert {"click", %{"target" => %{"handle" => "1:save"}}} = fake |> FakeAdapter.calls() |> List.last()
  end

  test "a find nothing matches answers an empty list and says so, and fails only when nothing was searched", context do
    {fake, state} = started(context)

    {found, true, state} = call!(state, "ui_find", %{"role" => "image"})
    assert found == %{"elements" => [], "none" => "No element of the role image is on the screen."}

    {%{"elements" => [], "none" => none}, true, state} = call!(state, "ui_find", %{"role" => "image", "within" => "1:items"})
    assert none == ~s|No element of the role image. Only 1:items was searched, which is {"name":"Items","role":"list","test_id":"items"}: leave `within` out to search the whole screen.|
    refute "look" in methods(fake)

    # What was never searched holds nobody's none.
    for named <- [%{}, %{"name" => "Map"}] do
      {%{"error" => %{"code" => "not_found", "detail" => detail}}, false, _state} = call!(state, "ui_find", Map.merge(%{"role" => "image", "within" => "nothing"}, named))
      assert detail == "nothing is not a handle"
    end

    for locator <- [%{"role" => "image", "name" => "Map"}, %{"test_id" => "gone"}, %{"text" => "Nowhere to be seen"}] do
      {answer, true, _state} = call!(state, "ui_find", locator)
      assert %{"elements" => [], "none" => none} = answer
      assert map_size(answer) == 2
      assert none =~ ~r/\ANothing matches .+\. (No name on the screen is like it|Nearest on the screen: )/, none
    end

    # Whoever acts on one that is not there, or waits for it, is refused still.
    {%{"error" => %{"code" => "not_found"}}, false, state} = call!(state, "ui_click", %{"target" => %{"role" => "image"}})
    {%{"error" => %{"code" => "timeout"}}, false, _state} = call!(state, "ui_wait_for", %{"test_id" => "gone", "timeout_ms" => 50})
  end

  test "a name nothing within an element has is told which element was searched, and the names nearest in it", context do
    {_fake, state} = started(context)

    # Save is on the screen, in no list: the answer says where it was looked for.
    {%{"elements" => [], "none" => detail}, true, state} = call!(state, "ui_find", %{"role" => "listitem", "name" => "Saved", "within" => "1:items"})
    assert detail =~ ~s|No name in 1:items is like it. Its listitem elements: "Item 1", |
    assert String.ends_with?(detail, ~s|Only 1:items was searched, which is {"name":"Items","role":"list","test_id":"items"}: leave `within` out to search the whole screen.|)

    {%{"error" => %{"detail" => detail}}, false, _state} = call!(state, "ui_click", %{"target" => %{"name" => "Itme 1", "within" => "1:items"}})
    assert detail =~ ~s|Nearest in 1:items: {"name":"Item 1",|
    assert detail =~ "Only 1:items was searched"
  end

  describe "an element named by a part of its name" do
    # Labels a page has beside the fixture's: one list with a long name, two that share a word.
    setup context do
      frame = %{"x" => 0, "y" => 0, "width" => 9, "height" => 9}
      label = fn handle, role, name -> %{"handle" => handle, "role" => role, "name" => name, "states" => ["visible"], "frame" => frame} end
      labels = [label.("1:map", "image", "Vila Aurora. 865 unidades"), label.("1:mini", "other", "minimap--default"), label.("1:y1", "button", "Expand 2024"), label.("1:y2", "button", "Expand 2025")]

      answer = fn
        "find", params, state ->
          case Enum.filter(labels, fn label -> params |> Map.delete("within") |> Enum.all?(fn {field, value} -> label[field] == value end) end) do
            [] -> {{:error, :not_found, "nothing matches"}, state}
            found -> {{:result, %{"elements" => found}}, state}
          end

        "look", params, state ->
          {{:result, look}, state} = FixtureApp.handle("look", params, state)
          {{:result, put_in(look["tree"]["children"], labels)}, state}

        "click", _params, state ->
          {{:result, %{"changed" => true}}, state}

        method, params, state ->
          FixtureApp.handle(method, params, state)
      end

      fake = FakeAdapter.start(answer, FixtureApp.initial_state(evidence_directory: context.evidence))
      {_started, true, state} = context |> new_state([web("Web")], %{"Web" => fake}) |> call!("ui_start_app")
      %{fake: fake, state: state}
    end

    test "is that element, and the answer says its whole name", %{fake: fake, state: state} do
      {found, true, state} = call!(state, "ui_find", %{"role" => "image", "name" => "Vila Aurora"})
      assert %{"elements" => [%{"handle" => "1:map"}], "matched_names" => %{"Vila Aurora" => "Vila Aurora. 865 unidades"}} = found

      {clicked, true, state} = call!(state, "ui_click", %{"target" => %{"name" => "MiniMap"}})
      assert clicked == %{"changed" => true, "matched_names" => %{"MiniMap" => "minimap--default"}}
      assert {"click", %{"target" => %{"handle" => "1:mini"}}} = fake |> FakeAdapter.calls() |> List.last()

      {exact, true, _state} = call!(state, "ui_find", %{"name" => "Expand 2024"})
      refute Map.has_key?(exact, "matched_names")
    end

    test "is told at once with the names when several hold it, and by its nearest when none does", %{state: state} do
      several = ~s|No element is named "expand", and 2 names hold it: "Expand 2024", "Expand 2025". Give one of them whole.|
      {%{"elements" => [], "none" => ^several}, true, state} = call!(state, "ui_find", %{"role" => "button", "name" => "expand"})
      {%{"error" => %{"code" => "not_found", "detail" => ^several}}, false, state} = call!(state, "ui_click", %{"target" => %{"role" => "button", "name" => "expand"}})

      {%{"elements" => [], "none" => detail}, true, _state} = call!(state, "ui_find", %{"role" => "button", "name" => "Vila Aurora"})
      assert detail =~ "Nearest on the screen: "
    end

    test "does not end a wait, which proves the name it was given", %{state: state} do
      {%{"error" => %{"code" => "timeout", "detail" => detail}}, false, _state} = call!(state, "ui_wait_for", %{"name" => "Vila Aurora", "timeout_ms" => 60})
      assert detail =~ "Vila Aurora. 865 unidades"
    end

    test "is not gone while it is on the screen, and is once nothing can be it", %{fake: fake, state: state} do
      wait = &call!(state, "ui_wait_for", Map.merge(%{"absent" => true, "timeout_ms" => 80}, &1))

      for {name, left} <- [{"MiniMap", ~s|"minimap--default"|}, {"Vila Aurora", ~s|"Vila Aurora. 865 unidades"|}, {"expand", ~s|"Expand 2024", "Expand 2025"|}] do
        {%{"error" => %{"code" => "timeout", "detail" => detail}}, false, _state} = wait.(%{"name" => name})
        assert detail =~ ~s|was gone within 80 ms. Still on the screen, and "#{name}" can stand for it: #{left}. Give the whole name|
      end

      assert {%{}, true, _state} = wait.(%{"name" => "Loading"})
      # Of another role than the one asked, or no more than letters of a longer word, it is another element.
      assert {gone, true, _state} = wait.(%{"name" => "MiniMap", "role" => "button"})
      assert gone == %{}
      assert {%{}, true, _state} = wait.(%{"name" => "Auro"})
      assert "look" in methods(fake)
    end

    test "is gone once the element of that name in another case leaves, and never by a screen that can't be read", context do
      gone = {:error, :not_found, "nothing matches"}
      picture = %{"picture" => "look.png", "picture_size" => %{"width" => 9, "height" => 9}, "pixel_density" => 1, "frame" => %{"x" => 0, "y" => 0, "width" => 9, "height" => 9}}
      shown = fn names -> {:result, Map.put(picture, "tree", labelled_window(names))} end

      waited = fn replies, timeout_ms ->
        opened = [{"hello", {:result, FakeAdapter.hello()}}, {"start", {:result, %{"state" => "running"}}}, {"resize", {:result, %{"width" => 1280, "height" => 800}}}]
        state = new_state(context, [web("Web")], %{"Web" => FakeAdapter.scripted(opened ++ replies)})
        {_started, true, state} = call!(state, "ui_start_app")
        {answer, success?, _state} = call!(state, "ui_wait_for", %{"name" => "loading", "absent" => true, "timeout_ms" => timeout_ms})
        {answer, success?}
      end

      assert waited.([{"find", gone}, {"look", shown.(["Loading"])}, {"find", gone}, {"look", shown.(["Ready"])}], 5_000) == {%{}, true}

      unread = List.duplicate([{"find", gone}, {"look", {:error, :adapter_fault, "no tree"}}], 50)
      assert {%{"error" => %{"code" => "timeout", "detail" => detail}}, false} = waited.(List.flatten(unread), 60)
      assert detail =~ "the screen could not be read for one like it"

      # A find that never answers says nothing of what is left.
      assert {%{"error" => %{"code" => "timeout", "detail" => detail}}, false} = waited.(List.duplicate({"find", {:error, :timeout, "busy"}}, 50), 60)
      assert String.ends_with?(detail, "was gone within 60 ms")
    end

    test "is not there when it left the screen before it was found by its whole name, and a find that fails then fails", context do
      frame = %{"x" => 0, "y" => 0, "width" => 9, "height" => 9}
      tree = labelled_window(["Save a copy"])
      gone = {:error, :not_found, "nothing matches"}

      find_save = fn found_by_whole_name ->
        fake =
          FakeAdapter.scripted([
            {"hello", {:result, FakeAdapter.hello()}},
            {"start", {:result, %{"state" => "running"}}},
            {"resize", {:result, %{"width" => 1280, "height" => 800}}},
            {"find", gone},
            {"look", {:result, %{"picture" => "look.png", "picture_size" => %{"width" => 9, "height" => 9}, "pixel_density" => 1, "frame" => frame, "tree" => tree}}},
            {"find", found_by_whole_name}
          ])

        {_started, true, state} = context |> new_state([web("Web")], %{"Web" => fake}) |> call!("ui_start_app")
        {answer, success?, _state} = call!(state, "ui_find", %{"name" => "Save"})
        {answer, success?}
      end

      assert {%{"elements" => [], "none" => none}, true} = find_save.(gone)
      assert none =~ ~s|Nothing matches. Nearest on the screen: {"name":"Save a copy","role":"button"}|
      assert {%{"error" => %{"code" => "app_crashed"}}, false} = find_save.({:error, :app_crashed, "the app ended"})
    end
  end

  # A window as a look answers it, holding a button of each name.
  defp labelled_window(names) do
    element = fn handle, role, name, children ->
      %{"handle" => handle, "role" => role, "name" => name, "states" => ["visible"], "children" => children, "frame" => %{"x" => 0, "y" => 0, "width" => 9, "height" => 9}}
    end

    element.("1:window", "window", "Web", for(name <- names, do: element.("1:#{name}", "button", name, [])))
  end

  test "an action or an open answers the view it left when asked (look: what its picture shows), kept as evidence; a find never takes look", context do
    {fake, state} = started(context)
    {%{"view" => %{"picture" => picture, "tree" => %{"role" => "window"}}}, true, state} = call!(state, "ui_click", %{"target" => %{"test_id" => "save"}, "look" => "window"})
    assert ["click", "look"] == fake |> methods() |> Enum.take(-2)
    assert {"look", %{"target" => "window", "depth" => 4}} = fake |> FakeAdapter.calls() |> List.last()
    {evidence, state} = UiTools.take_evidence(state)
    assert Enum.any?(evidence, &(&1.label == picture))

    {result, true, state} = call!(state, "ui_click", %{"target" => %{"test_id" => "save"}})
    refute Map.has_key?(result, "view")
    {%{"view" => %{"error" => %{"code" => "timeout"}}}, true, _state} = call!(state, "ui_click", %{"target" => %{"test_id" => "hang"}, "look" => "window"})

    assert Enum.all?(
             UiTools.tools("/evidence"),
             &(Map.has_key?(&1["inputSchema"]["properties"], "look") ==
                 &1["name"] in ~w(ui_open ui_click ui_type ui_key ui_scroll ui_drag ui_hover ui_context_menu ui_resize ui_appearance ui_device ui_dialog ui_select ui_tabs))
           )
  end

  test "a picture with no target, or a wrong one, is refused in words before the app is touched, on ui_look and on every action", context do
    {fake, state} = started(context)
    before = methods(fake)
    region = %{"x" => 1, "y" => 2, "width" => 30, "height" => 40}

    for {arguments, problem} <- [
          {%{}, "`target` is missing"},
          {%{"crop" => region}, "`target` is missing"},
          {%{"target" => "page"}, ~s(`target` is "page", which is not what a picture can show)},
          {%{"target" => "crop"}, "`crop` is missing: it is the region to show"},
          {%{"target" => "crop", "crop" => %{"x" => 1}}, ~s(`crop` is {"x":1}, not a region)},
          {%{"target" => "crop", "crop" => %{region | "width" => 0}}, "a width and a height above 0"},
          {%{"target" => "window", "crop" => region}, "`target` is `window`, which takes none"}
        ] do
      {%{"error" => %{"code" => "invalid_params", "detail" => detail}}, false, _state} = call!(state, "ui_look", arguments)
      assert detail =~ problem
      for choice <- ["`window`: the app as a user sees it", "`crop`: one detail", "`screen`: everything on the screen"], do: assert(detail =~ choice)
      assert detail =~ ~s(For example {{tool:ui_look}} {"target":"window"})
    end

    {%{"error" => %{"detail" => detail}}, false, _state} = call!(state, "ui_scroll", %{"target" => %{"test_id" => "items"}, "by" => %{"y" => 40}, "look" => true})
    assert detail =~ "`look` is true, which is not what a picture can show. No picture was taken and nothing was done."
    assert detail =~ ~s(For example {{tool:ui_scroll}} {"by":{"y":40},"look":"window","target":{"test_id":"items"}})
    {%{"error" => %{"detail" => detail}}, false, _state} = call!(state, "ui_key", %{"key" => "Tab", "crop" => region})
    assert detail =~ "`look` is missing"
    assert methods(fake) == before, "nothing reached the adapter"

    {result, true, state} = call!(state, "ui_key", %{"key" => "Tab", "look" => false})
    refute Map.has_key?(result, "view")
    {%{"view" => %{"picture_size" => %{"width" => 30, "height" => 40}}}, true, _state} = call!(state, "ui_key", %{"key" => "Tab", "look" => "crop", "crop" => region})
    assert [{"key", %{"key" => "Tab"}}, {"look", %{"target" => "crop", "crop" => ^region, "depth" => 4}}] = fake |> FakeAdapter.calls() |> Enum.take(-2)
  end

  test "a key is taken as an agent writes it and sent by the protocol's name; one that is no key never reaches the adapter", context do
    {fake, state} = started(context)
    {_result, true, state} = call!(state, "ui_key", %{"key" => "space", "look" => "window"})
    assert [{"key", %{"key" => "Space"}}, {"look", _params}] = fake |> FakeAdapter.calls() |> Enum.take(-2)
    {_result, true, state} = call!(state, "ui_key", %{"key" => "Shift+Tab"})
    assert List.last(FakeAdapter.calls(fake)) == {"key", %{"key" => "Tab", "modifiers" => ["shift"]}}

    before = methods(fake)
    {%{"error" => %{"code" => "invalid_params", "detail" => detail}}, false, _state} = call!(state, "ui_key", %{"key" => "escpae"})
    assert detail =~ "names no key. Nearest: Escape"
    assert methods(fake) == before
  end

  test "a small crop is asked for with enough pixels a px to be read, and answered as the adapter could draw it", context do
    {fake, state} = started(context)

    density = fn width, height, tool, arguments ->
      crop = %{"x" => 176, "y" => 6, "width" => width, "height" => height}
      {answer, true, _state} = call!(state, tool, Map.put(arguments, "crop", crop))
      # This adapter magnifies nothing: its picture is answered with the density it has.
      assert %{"pixel_density" => 1, "frame" => ^crop} = answer["view"] || answer
      fake |> FakeAdapter.calls() |> List.last() |> elem(1) |> Map.fetch!("least_pixel_density")
    end

    look = &density.(&1, &2, "ui_look", %{"target" => "crop"})
    assert look.(24, 30) == 14
    assert look.(40, 24) == 10
    assert look.(5.1, 12) == 16
    assert look.(400, 100) == 1
    assert look.(1000, 700) == 1
    assert density.(24, 30, "ui_key", %{"key" => "Tab", "look" => "crop"}) == 14

    {_look, true, _state} = call!(state, "ui_look", %{"target" => "window"})
    refute fake |> FakeAdapter.calls() |> List.last() |> elem(1) |> is_map_key("least_pixel_density")
  end

  test "ui_wait_for and ui_find called with nothing to look for name the calls that work", context do
    {fake, state} = started(context)
    before = methods(fake)

    for {arguments, problem} <- [
          {%{"seconds" => "10", "page" => "overview"}, "{{tool:ui_wait_for}} takes no `page`, `seconds`."},
          {%{"timeout_ms" => 100}, "{{tool:ui_wait_for}} was not told which element."},
          {%{"test_id" => "", "within" => "1:items"}, "{{tool:ui_wait_for}} was not told which element."},
          {%{"test_id" => "save", "state" => "loaded"}, ~s(`state` is "loaded", not one of enabled)}
        ] do
      {%{"error" => %{"code" => "invalid_params", "detail" => detail}}, false, _state} = call!(state, "ui_wait_for", arguments)
      assert detail =~ problem
      assert detail =~ "at least one of `role`, `name`, `test_id` and `text`" and detail =~ "never for a time to pass"
      assert detail =~ ~s(For example {{tool:ui_wait_for}} {"test_id":"save","state":"enabled"})
    end

    {%{"error" => %{"detail" => detail}}, false, _state} = call!(state, "ui_find", %{"within" => "1:items", "name" => ""})
    assert detail =~ "{{tool:ui_find}} was not told which element." and detail =~ ~s({{tool:ui_find}} {"test_id":"save"})
    assert methods(fake) == before
  end

  test "ui_find with within alone tells what the element holds, and keeps no picture of it", context do
    {_fake, state} = started(context)
    {%{"tree" => list}, true, state} = call!(state, "ui_look", %{"target" => "window", "within" => "1:items", "full" => true})
    pictures = File.ls!(context.evidence)

    {%{"elements" => inside} = told, true, state} = call!(state, "ui_find", %{"within" => "1:items"})
    held = list |> NearestNames.every_element() |> tl() |> Enum.map(& &1["handle"])
    assert Enum.map(inside, & &1["handle"]) == Enum.take(held, Protocol.find_limit())
    assert told["more"] == true and length(held) > Protocol.find_limit()
    refute Enum.any?(inside, &is_map_key(&1, "children")) or is_map_key(told, "none")
    assert File.ls!(context.evidence) == pictures

    assert {%{"elements" => [], "none" => none}, true, state} = call!(state, "ui_find", %{"within" => List.last(inside)["handle"]})
    assert none =~ "holds no element."
    assert {%{"error" => _gone}, false, _state} = call!(state, "ui_find", %{"within" => "1:nothing"})
  end

  test "a picture the adapter wrote on the host is brought into the evidence directory before it is kept", context do
    host = context.evidence <> "-host"
    fake = FixtureApp.start(evidence_directory: host)
    test = self()

    open_session = fn _product ->
      {:ok, session} = Session.open(fake.connect)

      fetch = fn name ->
        send(test, {:fetched, name})
        Process.get(:host_gives) || File.read(Path.join(host, name))
      end

      {:ok, %{session: session, adapter: "macos-fake", capabilities: Session.hello(session).capabilities, fetch_evidence: fetch}}
    end

    state = UiTools.new(manifest: manifest([web("Web")]), workspace: context.workspace, evidence_directory: context.evidence, open_session: open_session)
    {_started, true, state} = call!(state, "ui_start_app")
    {%{"picture" => picture}, true, state} = call!(state, "ui_look", %{"target" => "window"})

    assert_received {:fetched, ^picture}
    {[%{kind: :picture, path: path} | _tree], _state} = UiTools.take_evidence(state)
    assert path == Path.join(context.evidence, picture)
    assert File.read!(path) == File.read!(Path.join(host, picture))

    # One the host does not give is logged with its reason.
    Process.put(:host_gives, {:error, :enoent})
    {{_answer, true, state}, log} = ExUnit.CaptureLog.with_log(fn -> call!(state, "ui_look", %{"target" => "window"}) end)
    assert log =~ "was not brought back: file=" and log =~ "reason={:error, :enoent}"
    assert {[_first, _first_tree, %{lost: "it was not brought back from the host: no such file or directory"} | _tree], _state} = UiTools.take_evidence(state)
  end

  test "an environment fault is answered once from the adapter, then from the pass, never as a failure", context do
    fake =
      FakeAdapter.scripted([
        {"hello", {:result, FakeAdapter.hello()}},
        {"start", {:result, %{"state" => "running"}}},
        {"resize", {:result, %{"width" => 1280, "height" => 800}}},
        {"status", {:error, :environment_fault, "the desktop session is locked", "desktop-session"}}
      ])

    state = new_state(context, [web("Web")], %{"Web" => fake})
    {_status, true, state} = call!(state, "ui_start_app")

    fault = %{"environment_fault" => %{"detail" => "the desktop session is locked", "grant" => "desktop-session"}}
    {^fault, true, state} = call!(state, "ui_app_status")
    {^fault, true, state} = call!(state, "ui_app_status")
    {^fault, true, state} = call!(state, "ui_click", %{"target" => %{"point" => %{"x" => 1, "y" => 1}}})
    assert methods(fake) == ["hello", "start", "resize", "status"]
    assert UiTools.faults(state) == [%{kind: "grant", product: "Web", detail: "the desktop session is locked", grant: "desktop-session"}]

    {[%{kind: :fault, label: "Web: the desktop session is locked (missing desktop-session)"}], _state} = UiTools.take_evidence(state)
  end

  test "the pass reports every kind of fault a product met, so an app failure never hides a grant" do
    grant = %{"kind" => "grant", "detail" => "no Accessibility grant", "grant" => "accessibility-grant"}
    app = %{"kind" => "app", "detail" => "Web: prepare `make` exited with status 2: "}
    state = %UiTools{faults: %{"Web" => [grant]}, app_failures: %{"Web" => app, "Api" => %{"kind" => "secret", "detail" => "Api: no", "secrets" => ["KEY"]}}}

    assert UiTools.faults(state) == [
             %{kind: "secret", product: "Api", detail: "Api: no", secrets: ["KEY"]},
             %{kind: "grant", product: "Web", detail: "no Accessibility grant", grant: "accessibility-grant"},
             %{kind: "app", product: "Web", detail: "Web: prepare `make` exited with status 2: "}
           ]
  end

  test "a session that cannot open for want of a grant is a fault, asked once; other open failures are errors", context do
    refused = {:error, {:environment_fault, %{code: :environment_fault, detail: "no Accessibility grant", grant: "accessibility-grant"}}}
    state = new_state(context, [web("Web")], %{"Web" => refused})

    {%{"environment_fault" => %{"detail" => "no Accessibility grant", "grant" => "accessibility-grant"}}, true, state} = call!(state, "ui_start_app")
    assert_received {:opened, "Web"}
    {%{"environment_fault" => _fault}, true, state} = call!(state, "ui_start_app")
    refute_received {:opened, "Web"}
    assert [%{kind: "grant", grant: "accessibility-grant"}] = UiTools.faults(state)

    # The adapter's own environment, with no grant to name.
    unready = {:error, {:environment_fault, %{code: :environment_fault, detail: "no display server"}}}
    state = new_state(context, [web("Web")], %{"Web" => unready})
    {%{"environment_fault" => %{"detail" => "no display server"}}, true, state} = call!(state, "ui_start_app")
    assert UiTools.faults(state) == [%{kind: "adapter", product: "Web", detail: "no display server"}]

    state = new_state(context, [web("Web")], %{"Web" => {:error, {"no_adapter", "Web has no adapter"}}})
    {%{"error" => %{"code" => "no_adapter"}}, false, _state} = call!(state, "ui_start_app")
  end

  test "ui_start_app picks the primary product, and a started one answers its status", context do
    fakes = %{"One" => fixture(context), "Two" => fixture(context)}
    state = new_state(context, [web("One"), web("Two")], fakes)

    {%{"error" => %{"code" => "invalid_params", "detail" => "Name the product to start: one of One, Two."}}, false, state} = call!(state, "ui_start_app")
    {%{"error" => %{"code" => "not_found"}}, false, state} = call!(state, "ui_start_app", %{"product" => "Three"})
    {%{"error" => %{"code" => "no_session"}}, false, state} = call!(state, "ui_find", %{"test_id" => "save"})
    {%{"error" => %{"code" => "no_session"}}, false, state} = call!(state, "ui_open", %{"route" => "/"})
    {%{"error" => %{"code" => "no_session"}}, false, state} = call!(state, "ui_open", Map.merge(@opened, %{"component" => "a", "state" => "b"}))
    {%{"error" => %{"code" => "no_session"}}, false, state} = call!(state, "ui_catalog_list")
    {%{"state" => "running"}, true, state} = call!(state, "ui_start_app", %{"product" => "One"})
    {%{"error" => %{"code" => "primary_target_set"}}, false, state} = call!(state, "ui_start_app", %{"product" => "Two"})
    {%{"state" => "running"}, true, state} = call!(state, "ui_start_app")
    assert methods(fakes["One"]) == ["hello", "start", "resize", "status", "resize", "look", "appearance", "requests", "logs"]

    {%{"state" => "stopped"}, true, state} = call!(state, "ui_stop_app")
    {%{"error" => %{"code" => "no_session"}}, false, state} = call!(state, "ui_find", %{"test_id" => "save"})
    {%{"state" => "running"}, true, _state} = call!(state, "ui_start_app")

    {%{"error" => %{"code" => "not_found", "detail" => "ui_teleport is not a QA tool"}}, false, _state} = call!(state, "ui_teleport")
  end

  test "ui_start_app after the adapter ended closes the ended session and opens a new one", context do
    {fake, state} = started(context)
    assert_received {:opened, "Web"}
    old = state.sessions["Web"].session
    FakeAdapter.close(fake)
    wait_until(fn -> Session.ended?(old) end)
    assert Process.alive?(old), "an ended session stays, answering how it ended, until closed"

    {%{"state" => "running"}, true, state} = call!(state, "ui_start_app")
    assert_received {:opened, "Web"}
    refute Process.alive?(old)
    assert state.sessions["Web"].session != old
    refute Session.ended?(state.sessions["Web"].session)
  end

  test "the app environment starts before the session, once; its failures, a cycle in app.needs and its crashes are reported", context do
    server = web("Server", app: %App{start: step("echo server up; echo token=$TOKEN; sleep 30"), foreground: true, ready: "true", secrets: ["TOKEN"]}, ui: nil)
    app = web("App", app: %App{needs: ["Server"], env: %{"A" => "1"}})
    fake = fixture(context)
    state = new_state(context, [server, app], %{"App" => fake}, secrets: fn "TOKEN" -> "tok-123" end)

    {_status, true, state} = call!(state, "ui_start_app", %{"product" => "App"})
    # The target of a web app carries no environment.
    assert [{"hello", _}, {"start", %{"target" => %{"base_url" => "http://fixture.test", "test_id_attribute" => "data-cy"}}}, {"resize", _}] = FakeAdapter.calls(fake)
    {%{"state" => "running"}, true, state} = call!(state, "ui_app_status")

    {%{"entries" => entries}, true, state} = call!(state, "ui_logs")
    assert %{"level" => "info", "text" => "server up", "source" => "app:Server"} in entries
    # The app printed its secret: neither its log lines nor its crash report carry it.
    assert %{"level" => "info", "text" => "token=[redact", "source" => "app:Server"} in entries

    [environment] = Map.values(state.environments)
    started = Enum.find(environment.started, &(&1.product == "Server"))
    Keeper.stop(started.keeper)
    crashed_environment = %{environment | started: [%{started | keeper: crashed_keeper()}]}
    state = %{state | environments: %{"App" => crashed_environment}}

    {status, true, state} = call!(state, "ui_app_status")
    assert %{"state" => "crashed", "detail" => "Server exited with status 9", "crash_reports" => ["app-Server.log"]} = status
    {evidence, _state} = UiTools.take_evidence(state)
    assert %{kind: :report, bytes: "server up\ntoken=[redact\n"} = Enum.find(evidence, &(&1.label == "app-Server.log"))

    broken = web("App", app: %App{prepare: [step("exit 1")]})
    state = new_state(context, [broken], %{"App" => fixture(context)})
    {%{"error" => %{"code" => "build_failed", "detail" => "App: prepare `exit 1` exited with status 1: "}}, false, state} = call!(state, "ui_start_app")

    assert UiTools.faults(state) == [
             %{kind: "build", product: "App", detail: "App: prepare `exit 1` exited with status 1: ", command: "exit 1", exit_status: 1}
           ]

    # A long command and a long log are cut to what `run.finished` accepts.
    long = ": #{String.duplicate("a", 2_100)}; head -c 9000 /dev/zero | tr '\\0' x; exit 2"
    noisy = web("App", app: %App{prepare: [step(long)]})
    state = new_state(context, [noisy], %{"App" => fixture(context)})
    {%{"error" => %{"code" => "build_failed"}}, false, state} = call!(state, "ui_start_app")
    assert [%{kind: "build", command: command, detail: detail} = fault] = UiTools.faults(state)
    assert command == String.slice(long, 0, 2_000)
    assert String.length(detail) <= 8_000
    assert String.length(Map.get(fault, :output, "")) <= 8_000

    # An app that builds but does not start is the app's fault, not the change's build.
    quitter = web("App", app: %App{start: step("exit 4")})
    state = new_state(context, [quitter], %{"App" => fixture(context)})
    {%{"error" => %{"code" => "app_not_started", "detail" => "App: start `exit 4` exited with status 4: "}}, false, state} = call!(state, "ui_start_app")
    assert UiTools.faults(state) == [%{kind: "app", product: "App", detail: "App: start `exit 4` exited with status 4: "}]

    # An app that starts on the agent's next try is no fault of the pass's.
    flaky = web("App", app: %App{start: step("[ -f tried ] || { touch tried; exit 1; }")})
    state = new_state(context, [flaky], %{"App" => fixture(context)})
    {%{"error" => %{"code" => "app_not_started"}}, false, state} = call!(state, "ui_start_app")
    assert [%{kind: "app"}] = UiTools.faults(state)
    {%{"state" => "running"}, true, state} = call!(state, "ui_start_app")
    assert UiTools.faults(state) == []

    looping = [web("A", app: %App{needs: ["B"]}), web("B", app: %App{needs: ["A"]}, ui: nil)]
    state = new_state(context, looping, %{"A" => fixture(context)})
    {%{"error" => %{"code" => "app_not_started", "detail" => "the app environments the apps connect to come back round: A → B → A"}}, false, _state} = call!(state, "ui_start_app")
  end

  test "an app whose secret the run lacks, an adapter that cannot start the app, a catalog that cannot start, a log the adapter cannot give", context do
    keyed = web("Web", app: %App{secrets: ["API_KEY"]})
    state = new_state(context, [keyed], %{"Web" => fixture(context)})
    {%{"error" => %{"code" => "app_not_started", "detail" => "Web: the run holds no value for the secrets API_KEY"}}, false, state} = call!(state, "ui_start_app")
    # Only a person gives a secret: the pass keeps it by name, apart from an app that failed.
    assert UiTools.faults(state) == [%{kind: "secret", product: "Web", detail: "Web: the run holds no value for the secrets API_KEY", secrets: ["API_KEY"]}]

    refusing = FakeAdapter.scripted([{"hello", {:result, FakeAdapter.hello()}}, {"start", {:error, :app_crashed, "the app quit at launch"}}])
    state = new_state(context, [web("Web")], %{"Web" => refusing})
    {%{"error" => %{"code" => "app_crashed", "detail" => "the app quit at launch"}}, false, _state} = call!(state, "ui_start_app")

    gallery_fake = FakeAdapter.scripted([{"hello", {:result, FakeAdapter.hello()}}, {"start", {:error, :app_crashed, "the gallery quit"}}])
    app = desktop("Symphony.app", catalog: %Catalog{kind: :gallery, product: "SymphonyGallery"})

    app_fake =
      FakeAdapter.scripted([
        {"hello", {:result, FakeAdapter.hello()}},
        {"start", {:result, %{"state" => "running"}}},
        {"resize", {:result, %{"width" => 1280, "height" => 800}}},
        {"logs", {:error, :adapter_fault, "no log stream"}}
      ])

    state = new_state(context, [app, desktop("SymphonyGallery", [])], %{"Symphony.app" => app_fake, "SymphonyGallery" => gallery_fake})
    {_status, true, state} = call!(state, "ui_start_app", %{"product" => "Symphony.app"})
    {%{"error" => %{"code" => "app_crashed"}}, false, state} = call!(state, "ui_open", Map.merge(@opened, %{"component" => "QueueRow", "state" => "dragging"}))
    assert state.current == "Symphony.app"
    # The catalog's session that failed to start answers no status either.
    {%{"error" => %{"code" => "adapter_fault"}}, false, state} = call!(state, "ui_catalog_list")
    {%{"error" => %{"code" => "adapter_fault", "detail" => "no log stream"}}, false, _state} = call!(state, "ui_logs")
  end

  test "builds are keyed by the workspace's HEAD tree, read from git", context do
    System.cmd("git", ["init", "-q", context.workspace])
    System.cmd("git", ["-C", context.workspace, "-c", "user.email=t@t", "-c", "user.name=t", "commit", "-q", "--allow-empty", "-m", "start"])
    {_fake, state} = started(context, web("Web", app: %App{builds: [%{name: "debug", run: "true", artifact: nil}]}))
    {%{"installed" => "debug"}, true, state} = call!(state, "ui_install", %{"build" => "debug"})
    assert [{"true", tree}] = MapSet.to_list(state.built)
    assert tree =~ ~r/\A[0-9a-f]{40}\z/
  end

  test "a tool that raises or exits answers a failed call, and the pass goes on", context do
    test = self()
    on_crash = fn tool, reference, error -> send(test, {:crashed, tool, reference, error}) end
    state = new_state(context, [web("Web")], %{"Web" => fixture(context)}, on_crash: on_crash)

    {%{"error" => refused}, false, _state} = call!(state, "ui_start_app", %{"product" => %{}})
    assert refused == %{"code" => "invalid_params", "detail" => "`product` must be one string, and you sent an object."}
    raising = %{state | open_session: fn _product -> raise "relay broke" end}

    log =
      capture_log(fn ->
        {%{"error" => %{"code" => "tool_failed", "detail" => detail}}, false, _state} = call!(raising, "ui_start_app")
        assert detail =~ "Symphony itself failed while it ran `{{tool:ui_start_app}}`. Check that the arguments have the shape"
        assert [_whole, reference] = Regex.run(~r/reference ([0-9A-F]{8})/, detail)
        send(self(), {:reference, reference})
      end)

    assert_received {:reference, reference}
    assert log =~ "runner.ui_tool_crashed tool=ui_start_app reference=#{reference} ** ("
    assert_received {:crashed, "ui_start_app", ^reference, "** (RuntimeError) relay broke\n" <> _trace}

    # A pass nobody told where a crash goes answers the same.
    untold = %{new_state(context, [web("Web")], %{"Web" => fixture(context)}) | open_session: raising.open_session}
    capture_log(fn -> assert {%{"error" => %{"code" => "tool_failed"}}, false, _state} = call!(untold, "ui_start_app") end)

    {%{"state" => "running"}, true, state} = call!(state, "ui_start_app")

    {%{"elements" => [_save]}, true, _state} = call!(state, "ui_find", %{"test_id" => "save"})

    exiting = %{state | sessions: %{}, primary: nil, current: nil, open_session: fn _product -> exit(:relay_gone) end}

    log =
      capture_log(fn ->
        {%{"error" => %{"code" => "tool_failed", "detail" => detail}}, false, _state} = call!(exiting, "ui_start_app")
        refute detail =~ "relay_gone"
      end)

    assert log =~ "relay_gone"

    # So does Symphony's own check of the places.
    log =
      capture_log(fn ->
        assert {%{"success" => false, "output" => output}, _state} = UiTools.check_places(%{"product" => "Web", "places" => 1}, exiting)
        assert output =~ "Symphony itself failed while it ran `check_places`"
      end)

    assert log =~ "runner.ui_tool_crashed tool=check_places reference="
  end

  test "a product whose services the host could not start, or a desktop app with secrets, is refused with an environment fault", context do
    database = web("Database", app: %App{services: ["postgres"]}, ui: nil)
    products = [database, web("Web", app: %App{needs: ["Database"]})]

    # The host started them: the products that need them start.
    state = new_state(context, products, %{"Web" => fixture(context)})
    {%{"state" => "running"}, true, _state} = call!(state, "ui_start_app", %{"product" => "Web"})
    assert_received {:opened, "Web"}

    state = new_state(context, products, %{"Web" => fixture(context)}, services_faults: %{"postgres" => "no such image", "redis" => "no Linux host"})
    fault = %{"environment_fault" => %{"detail" => "Database needs the service postgres, which the host did not start: no such image"}}
    {^fault, true, state} = call!(state, "ui_start_app", %{"product" => "Web"})
    {^fault, true, state} = call!(state, "ui_start_app", %{"product" => "Web"})
    refute_received {:opened, "Web"}
    assert [%{kind: "services", product: "Web"}] = UiTools.faults(state)

    # A service none of its products needs keeps no product from starting.
    state = new_state(context, products, %{"Web" => fixture(context)}, services_faults: %{"redis" => "no Linux host"})
    {%{"state" => "running"}, true, _state} = call!(state, "ui_start_app", %{"product" => "Web"})
    assert_received {:opened, "Web"}

    keyed = desktop("Symphony.app", app: %App{secrets: ["API_KEY"]})
    state = new_state(context, [keyed], %{"Symphony.app" => fixture(context)}, secrets: fn "API_KEY" -> "k" end)
    {%{"environment_fault" => %{"detail" => detail}}, true, state} = call!(state, "ui_start_app")
    assert [%{kind: "host", product: "Symphony.app"}] = UiTools.faults(state)
    assert detail == "Symphony.app declares app.secrets (API_KEY), and a desktop app gets none: symphony-desktop holds no secret"
    refute_received {:opened, "Symphony.app"}
  end

  describe "an app environment a start began" do
    setup context do
      %{records: Path.join(Path.dirname(context.workspace), "records")}
    end

    test "goes when the session cannot open (the adapter closed its stream at hello), and when the target's build fails", context do
      server = web("Server", app: %App{start: step("echo $$ > server.pid; sleep 300"), foreground: true, ready: "test -f server.pid"}, ui: nil)
      app = web("App", app: %App{needs: ["Server"]})
      gone = {:error, {"adapter_fault", "the adapter ended before it answered hello: the adapter exited with status 1: Error: EACCES"}}
      state = new_state(context, [server, app], %{"App" => gone}, app_options: [records_dir: context.records])

      {%{"error" => %{"code" => "adapter_fault"}}, false, state} = call!(state, "ui_start_app", %{"product" => "App"})
      assert state.environments == %{}
      pid = context.workspace |> Path.join("server.pid") |> File.read!() |> String.trim()
      refute match?({_output, 0}, System.cmd("kill", ["-0", pid], stderr_to_stdout: true))
      assert File.ls(context.records) in [{:ok, []}, {:error, :enoent}]

      failing =
        desktop("Gallery",
          app: %App{builds: [%{name: "qa app", run: "exit 3", artifact: "build/App.app"}], start: step("sleep 300"), foreground: true},
          ui: %Ui{target: %{bundle_id: "dev.symphony.gallery", build: "qa app"}}
        )

      tree = fn _workspace -> {:ok, "tree"} end
      options = [head_tree: tree, app_options: [records_dir: context.records]]
      state = new_state(context, [failing], %{"Gallery" => fixture(context)}, options)
      {%{"error" => %{"code" => "build_failed"}}, false, state} = call!(state, "ui_start_app")
      assert state.environments == %{}
      assert File.ls!(context.records) == []
    end

    test "a port another process holds is a port fault naming the port and the holder, cleared once the product starts cleanly", context do
      {:ok, listener} = :gen_tcp.listen(0, ip: {127, 0, 0, 1})
      {:ok, port} = :inet.port(listener)
      holder = %{pid: 60_263, pgid: 60_263, user: "symphony-run-symphony-SY-46", command: "beam.smp"}
      server = web("Server", app: %App{start: step("sleep 300"), foreground: true, ready: "http://127.0.0.1:#{port}/"}, ui: nil)
      app = web("App", app: %App{needs: ["Server"]})
      fake = fixture(context)
      named = fn ^port -> {:ok, holder} end
      options = [app_options: [records_dir: context.records, ready_timeout_ms: 2_000, port_holder: named]]
      state = new_state(context, [server, app], %{"App" => fake}, options)

      {%{"environment_fault" => %{"detail" => detail}}, true, state} = call!(state, "ui_start_app", %{"product" => "App"})
      assert detail =~ "port #{port}, which its server needs, is held by beam.smp, pid 60263"
      assert [%{kind: "port", product: "App", detail: ^detail}] = UiTools.faults(state)
      refute_received {:opened, "App"}

      # The port freed, the next start is clean: the fault goes.
      :gen_tcp.close(listener)
      free = web("Server", app: %App{start: step("sleep 300"), foreground: true, ready: "true"}, ui: nil)
      state = %{state | manifest: manifest([free, app])}
      {%{"state" => "running"}, true, state} = call!(state, "ui_start_app", %{"product" => "App"})
      assert UiTools.faults(state) == []
      UiTools.close(state)
    end
  end

  describe "a coding run's app" do
    setup context do
      {:ok, tree} = Agent.start_link(fn -> "tree-1" end)
      root = Path.dirname(context.workspace)
      %{tree: tree, prepares: Path.join(root, "prepares"), records: Path.join(root, "records")}
    end

    defp coding_app(context, extra \\ []) do
      app = struct!(%App{prepare: [step("echo run:$WHO >> #{context.prepares}")], start: step("sleep 300"), foreground: true, ready: "true"}, extra)
      web("Web", app: app)
    end

    defp prepares(context), do: context.prepares |> File.read!() |> String.split("\n", trim: true)

    defp coding_state(context, product, options) do
      tree = fn _workspace ->
        case Agent.get(context.tree, & &1) do
          :unread -> {:error, "git answered nothing"}
          tree -> {:ok, tree}
        end
      end

      options = [head_tree: tree, app_options: [records_dir: context.records]] ++ options
      new_state(context, [product], %{"Web" => fixture(context)}, options)
    end

    test "starts the services its manifest says before each app start, and builds the app again once the workspace changed since it started", context do
      test = self()

      start_services = fn manifest, product ->
        send(test, {:services_started, Enum.map(manifest.products, & &1.name), product})
        {:ok, %{"WHO" => "service-env"}}
      end

      state = coding_state(context, coding_app(context), rebuild_on_change: true, start_services: start_services)
      refute_received {:services_started, _products, _product}

      {%{"state" => "running"}, true, state} = call!(state, "ui_start_app")
      assert_received {:services_started, ["Web"], "Web"}
      assert prepares(context) == ["run:service-env"]

      # Nothing changed: the running app is used as it is.
      {opened, true, state} = call!(state, "ui_open", %{"route" => "/"})
      refute Map.has_key?(opened, "rebuilt")
      assert prepares(context) == ["run:service-env"]
      refute_received {:services_started, _products, _product}

      # An edit: the next open stops the app and its environment, builds and starts it again, then opens.
      Agent.update(context.tree, fn _tree -> "tree-2" end)
      {%{"rebuilt" => rebuilt}, true, state} = call!(state, "ui_open", %{"route" => "/other"})
      assert rebuilt =~ "the workspace changed since the app started"
      assert prepares(context) == ["run:service-env", "run:service-env"]
      assert_received {:services_started, ["Web"], "Web"}

      {%{"state" => "running", "reused" => true}, true, state} = call!(state, "ui_start_app")
      assert length(prepares(context)) == 2

      Agent.update(context.tree, fn _tree -> "tree-3" end)
      {%{"state" => "running", "rebuilt" => _rebuilt}, true, state} = call!(state, "ui_start_app")
      assert length(prepares(context)) == 3

      # A workspace git cannot read for once counts as changed, so what opens is never an old build.
      Agent.update(context.tree, fn _tree -> :unread end)
      {%{"rebuilt" => _rebuilt}, true, state} = call!(state, "ui_open", %{"route" => "/"})
      assert length(prepares(context)) == 4

      # A stop forgets the tree: the next start is a plain one.
      {_stopped, true, state} = call!(state, "ui_stop_app")
      assert state.rebuild.tree == nil
      Agent.update(context.tree, fn _tree -> "tree-4" end)
      {%{"state" => "running"} = started, true, state} = call!(state, "ui_start_app")
      refute Map.has_key?(started, "rebuilt")
      UiTools.close(state)
    end

    test "opens the app its workspace's manifest describes now, and a manifest that is refused is the tool's answer", context do
      {:ok, software} = Agent.start_link(fn -> :unchanged end)
      read = fn _workspace -> Agent.get(software, & &1) end
      state = coding_state(context, coding_app(context), rebuild_on_change: true, read_software: read)
      {%{"state" => "running"}, true, state} = call!(state, "ui_start_app")
      assert prepares(context) == ["run:"]

      # The agent changed how the app is built, in the manifest of its own branch.
      changed = manifest([coding_app(context, prepare: [step("echo changed >> #{context.prepares}")])])
      Agent.update(software, fn _unchanged -> {:ok, %{manifest: changed, subjects: ["Web"]}} end)
      Agent.update(context.tree, fn _tree -> "tree-2" end)
      {%{"rebuilt" => _why}, true, state} = call!(state, "ui_open", %{"route" => "/"})
      assert prepares(context) == ["run:", "changed"]

      Agent.update(software, fn _software -> {:error, "the manifest is refused: parts is missing"} end)
      {%{"error" => %{"code" => "invalid_params", "detail" => "the manifest is refused: parts is missing"}}, false, state} = call!(state, "ui_open", %{"route" => "/"})
      # The app that runs is still the agent's to stop.
      {_stopped, true, _state} = call!(state, "ui_stop_app")
    end

    test "a Storybook opened with no app started is built again once the workspace changed", context do
      stories = %{coding_app(context) | name: "Stories", kind: :catalog}
      site = web("Site", app: %App{start: step("exit 9"), ready: "false"}, catalog: %Catalog{kind: :storybook, product: "Stories"})
      tree = fn _workspace -> {:ok, Agent.get(context.tree, & &1)} end
      options = [head_tree: tree, rebuild_on_change: true, app_options: [records_dir: context.records]]
      state = new_state(context, [site, stories], %{"Stories" => fixture(context)}, options)

      {%{"entries" => _entries} = listed, true, state} = call!(state, "ui_catalog_list")
      refute Map.has_key?(listed, "rebuilt")
      {_listed, true, state} = call!(state, "ui_catalog_list")
      assert length(prepares(context)) == 1

      Agent.update(context.tree, fn _tree -> "tree-2" end)
      {%{"rebuilt" => _why}, true, state} = call!(state, "ui_catalog_list")
      assert length(prepares(context)) == 2
      UiTools.close(state)
    end

    test "a build that fails after an edit is the tool's answer, and the next start after a fix builds again", context do
      Agent.update(context.tree, fn _tree -> "tree-1" end)
      state = coding_state(context, coding_app(context), rebuild_on_change: true)
      {%{"state" => "running"}, true, state} = call!(state, "ui_start_app")

      broken = coding_app(context, prepare: [step("echo broken; exit 4")])
      state = %{state | manifest: manifest([broken])}
      Agent.update(context.tree, fn _tree -> "tree-2" end)
      {%{"error" => %{"code" => "build_failed", "detail" => detail}}, false, state} = call!(state, "ui_open", %{"route" => "/"})
      assert detail =~ "exited with status 4: broken"
      assert state.environments == %{}

      state = %{state | manifest: manifest([coding_app(context)])}
      {%{"state" => "running"}, true, state} = call!(state, "ui_start_app")
      UiTools.close(state)
    end

    test "an open with no app started yet answers that none is, though the workspace changed", context do
      state = coding_state(context, coding_app(context), rebuild_on_change: true)
      {%{"state" => "running"}, true, state} = call!(state, "ui_start_app")
      Agent.update(context.tree, fn _tree -> "tree-2" end)
      state = %{state | rebuild: %{state.rebuild | start: nil}}
      {%{"error" => %{"code" => "no_session"}}, false, state} = call!(state, "ui_open", %{"route" => "/"})

      # A tree that cannot be read is no change, and a stop after an edit stops as any stop does.
      {%{"state" => "running"}, true, state} = call!(state, "ui_start_app")
      Agent.update(context.tree, fn _tree -> "tree-3" end)
      {%{"state" => "stopped"}, true, state} = call!(state, "ui_stop_app")
      UiTools.close(state)
    end

    test "a service that did not start is the answer, in its own words, until a start brings it up", context do
      why = "the service postgres, which the app of Web needs, did not start, so Web was not started: no runtime"
      {:ok, host} = Agent.start_link(fn -> {:error, why} end)
      product = coding_app(context, services: ["postgres"])
      state = coding_state(context, product, rebuild_on_change: true, start_services: fn _manifest, "Web" -> Agent.get(host, & &1) end)
      {%{"environment_fault" => %{"detail" => ^why}}, true, state} = call!(state, "ui_start_app")
      assert [%{kind: "services", product: "Web"}] = UiTools.faults(state)
      refute File.exists?(context.prepares)

      Agent.update(host, fn _refused -> {:ok, %{"WHO" => "postgres"}} end)
      {%{"state" => "running"}, true, state} = call!(state, "ui_start_app")
      assert prepares(context) == ["run:postgres"]
      assert UiTools.faults(state) == []
      UiTools.close(state)
    end

    test "a QA pass's app is used as it is after the workspace changed", context do
      state = coding_state(context, coding_app(context), [])
      {%{"state" => "running"}, true, state} = call!(state, "ui_start_app")
      Agent.update(context.tree, fn _tree -> "tree-2" end)
      {opened, true, state} = call!(state, "ui_open", %{"route" => "/"})
      refute Map.has_key?(opened, "rebuilt")
      assert length(prepares(context)) == 1
      UiTools.close(state)
    end
  end

  defp step(run), do: %{"run" => run, "source" => "test"}

  # A keeper whose command already exited with status 9.
  defp crashed_keeper do
    {:ok, keeper} = Keeper.start_link([:binary, :exit_status, args: ["-c", "exit 9"]], "/dev/null")
    await_exit(keeper)
  end

  defp await_exit(keeper) do
    if Keeper.state(keeper) == :running, do: await_exit(keeper), else: keeper
  end

  test "ui_measure answers frames and the space between them; ui_write_workspace_file writes in the evidence folder, never in the clone", context do
    fake =
      FakeAdapter.start(
        fn
          "hello", _params, state -> {{:result, FakeAdapter.hello()}, state}
          "start", _params, state -> {{:result, %{"state" => "running"}}, state}
          "resize", size, state -> {{:result, size}, state}
          "read", %{"handle" => "a"}, state -> {{:result, %{"element" => frame("a", 0, 0, 100, 20)}}, state}
          "read", %{"handle" => "b"}, state -> {{:result, %{"element" => frame("b", 0, 30, 100, 20)}}, state}
          "read", %{"handle" => _other}, state -> {{:error, :stale, "the view changed"}, state}
        end,
        nil
      )

    state = new_state(context, [web("Web")], %{"Web" => fake})
    {_status, true, state} = call!(state, "ui_start_app")

    {measured, true, state} = call!(state, "ui_measure", %{"handles" => ["a", "b"]})

    assert measured["frames"] == [
             %{"handle" => "a", "frame" => %{"x" => 0, "y" => 0, "width" => 100, "height" => 20}},
             %{"handle" => "b", "frame" => %{"x" => 0, "y" => 30, "width" => 100, "height" => 20}}
           ]

    assert measured["distances"] == [%{"from" => "a", "to" => "b", "horizontal" => -100, "vertical" => 10}]
    {%{"error" => %{"code" => "stale"}}, false, state} = call!(state, "ui_measure", %{"handles" => ["a", "c"]})
    {%{"error" => %{"code" => "invalid_params"}}, false, state} = call!(state, "ui_measure", %{"handles" => []})

    File.mkdir_p!(Path.join(context.workspace, "fixtures"))
    File.write!(Path.join(context.workspace, "fixtures/symphony.yml"), "a: 1\n")
    seed = Path.join(context.evidence, "seed/state.json")
    {%{"written" => ^seed}, true, state} = call!(state, "ui_write_workspace_file", %{"path" => "seed/state.json", "content" => "{}"})

    # From a file of the repository, of the folder (by its path there or its whole path) or of $TMPDIR.
    temporary = Path.join(System.tmp_dir!(), "ui-write-#{System.unique_integer([:positive])}.txt")
    File.write!(temporary, "t")
    on_exit(fn -> File.rm(temporary) end)

    state =
      for {from, contents} <- [{"fixtures/symphony.yml", "a: 1\n"}, {"seed/state.json", "{}"}, {seed, "{}"}, {temporary, "t"}], reduce: state do
        state ->
          copy = Path.join(context.evidence, "copy")
          {%{"written" => ^copy}, true, state} = call!(state, "ui_write_workspace_file", %{"path" => copy, "from" => from})
          assert File.read!(copy) == contents
          state
      end

    assert File.ls!(context.workspace) == ["fixtures"]

    {%{"error" => %{"code" => "invalid_params"}}, false, state} = call!(state, "ui_write_workspace_file", %{"path" => "../escape", "content" => "x"})
    {%{"error" => %{"code" => "invalid_params"}}, false, state} = call!(state, "ui_write_workspace_file", %{"path" => "/etc/x", "content" => "x"})
    {%{"error" => %{"code" => "invalid_params"}}, false, state} = call!(state, "ui_write_workspace_file", %{"content" => "x"})
    {%{"error" => %{"code" => "invalid_params"}}, false, state} = call!(state, "ui_write_workspace_file", %{"path" => "x"})
    {%{"error" => %{"code" => "not_found"}}, false, state} = call!(state, "ui_write_workspace_file", %{"path" => "x", "from" => "missing"})
    File.ln_s!("/etc", Path.join(context.workspace, "etc-link"))
    {%{"error" => %{"code" => "invalid_params"}}, false, state} = call!(state, "ui_write_workspace_file", %{"path" => "x", "from" => "etc-link/hosts"})
    File.write!(Path.join(context.evidence, "file"), "")
    {%{"error" => %{"code" => "write_failed"}}, false, _state} = call!(state, "ui_write_workspace_file", %{"path" => "file/inside", "content" => "x"})
  end

  defp frame(handle, x, y, width, height), do: %{"role" => "row", "states" => ["visible"], "frame" => %{"x" => x, "y" => y, "width" => width, "height" => height}, "handle" => handle}

  test "ui_upload sends a file's bytes and type, to a target or else to Downloads; one outside the workspace and the evidence folder, through a link, not a regular file or over 1 MB is refused",
       context do
    {fake, state} = started(context)
    File.mkdir_p!(Path.join(context.workspace, "folder"))
    File.mkdir_p!(Path.join(context.evidence, "import"))
    rows = Path.join(context.evidence, "import/rows.csv")
    File.write!(rows, "a,b\n")
    File.write!(Path.join(context.workspace, "seed.csv"), "a,b\n")

    {%{"uploaded" => [%{"name" => "rows.csv", "size" => 4, "path" => "Download/rows.csv"}]}, true, state} = call!(state, "ui_upload", %{"from" => [rows]})
    assert {"upload", %{"to" => "downloads", "files" => [%{"name" => "rows.csv", "content_base64" => "YSxiCg=="}]}} = FakeAdapter.calls(fake) |> List.last()

    {%{"elements" => [attach]}, true, state} = call!(state, "ui_find", %{"test_id" => "attach"})
    upload = fn state, from -> call!(state, "ui_upload", %{"target" => %{"handle" => attach["handle"]}, "from" => from}) end
    {%{"uploaded" => [%{"name" => "rows.csv", "size" => 4}]}, true, state} = upload.(state, ["import/rows.csv"])
    {%{"elements" => [attached]}, true, state} = call!(state, "ui_find", %{"test_id" => "attached"})
    assert attached["text"] == "Attached: rows.csv (4 bytes)"
    assert Enum.any?(FakeAdapter.calls(fake), &match?({"upload", %{"files" => [%{"name" => "rows.csv", "mime_type" => "text/csv"}]}}, &1))

    outside = Path.join(Path.dirname(context.workspace), "outside-#{System.unique_integer([:positive])}")
    File.mkdir_p!(outside)
    File.write!(Path.join(outside, "secret.txt"), "secret")
    File.write!(Path.join(context.workspace, "large.bin"), :binary.copy("x", 1_048_577))
    File.ln_s!(Path.join(context.workspace, "seed.csv"), Path.join(context.workspace, "link.csv"))
    File.ln_s!(outside, Path.join(context.workspace, "linked"))
    File.ln!(Path.join(outside, "secret.txt"), Path.join(context.workspace, "hard.txt"))

    for from <- [["../outside.csv"], ["/etc/hosts"], ["large.bin"], ["link.csv"], ["linked/secret.txt"], ["hard.txt"], ["folder"], [], List.duplicate("import/rows.csv", 11)] do
      assert {%{"error" => %{"code" => "invalid_params"}}, false, _state} = upload.(state, from), "#{inspect(from)} was uploaded"
    end

    {%{"error" => %{"code" => "not_found"}}, false, state} = upload.(state, ["missing.csv"])
    File.write!(Path.join(context.workspace, "bad name.csv"), "a")
    {%{"error" => %{"code" => "invalid_params", "detail" => named}}, false, state} = call!(state, "ui_upload", %{"from" => ["bad name.csv"]})
    assert named =~ "is not a file name"
    {%{"error" => %{"code" => "invalid_params", "detail" => detail}}, false, _state} = call!(state, "ui_upload", %{"from" => ["large.bin"]})
    assert detail =~ "1048577 bytes"
    {%{"error" => %{"code" => "invalid_params"}}, false, _state} = call!(state, "ui_upload", %{"from" => ["linked/secret.txt"]})
    refute Enum.any?(FakeAdapter.calls(fake), fn {_method, params} -> inspect(params) =~ Base.encode64("secret") end)
  end

  test "ui_dialog reads and answers the dialog a click opened; ui_tabs and ui_open back reach the adapter", context do
    {_fake, state} = started(context)
    {%{"error" => %{"code" => "not_found"}}, false, state} = call!(state, "ui_dialog")

    {%{"elements" => [delete]}, true, state} = call!(state, "ui_find", %{"test_id" => "delete"})
    {%{}, true, state} = call!(state, "ui_click", %{"target" => %{"handle" => delete["handle"]}})
    {%{"type" => "confirm", "message" => "Delete the draft?"}, true, state} = call!(state, "ui_dialog")
    {%{"handled" => "accepted"}, true, state} = call!(state, "ui_dialog", %{"accept" => true})

    {%{"elements" => [link]}, true, state} = call!(state, "ui_find", %{"test_id" => "other-tab"})
    {%{}, true, state} = call!(state, "ui_click", %{"target" => %{"handle" => link["handle"]}})
    {%{"tabs" => [_home, %{"current" => true}]}, true, state} = call!(state, "ui_tabs", %{"action" => "select", "index" => 1})

    {%{"error" => %{"code" => "not_found"}}, false, state} = call!(state, "ui_open", %{"back" => true})
    {%{}, true, state} = call!(state, "ui_open", %{"route" => "/"})
    {%{}, true, _state} = call!(state, "ui_open", %{"back" => true})
  end

  test "a click that takes the tab out of the app answers the page, its address and why it failed, and back the page it landed on", context do
    {_fake, state} = started(context, web("Web"))
    {answer, true, state} = call!(state, "ui_click", %{"target" => %{"test_id" => "outside"}})
    assert %{"changed" => true, "page" => %{"url" => "http://outside.invalid/", "outside_app" => true, "error" => "net::ERR_NAME_NOT_RESOLVED"}} = answer
    {%{"page" => %{"url" => "http://app.test/", "title" => "Fixture"}}, true, _state} = call!(state, "ui_open", %{"back" => true})
  end

  test "close stops every session and app" do
    root = Path.join(System.tmp_dir!(), "ui-tools-close-#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf(root) end)
    context = %{workspace: root, evidence: Path.join(root, "evidence")}
    File.mkdir_p!(root)
    {fake, state} = started(context)

    state = UiTools.close(state)
    assert state.sessions == %{}
    assert List.last(methods(fake)) == "stop"
  end
end
