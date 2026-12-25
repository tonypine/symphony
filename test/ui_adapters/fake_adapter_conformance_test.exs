defmodule SymphonyElixir.UiAdapters.FakeAdapterConformanceTest do
  # The conformance suite runs with no real adapter: against the fake adapter's fixture app,
  # through the same `Session` the QA tools use. A broken fake proves the cases fail.
  use ExUnit.Case, async: true

  alias SymphonyElixir.UiAdapterConformance, as: Cases
  alias SymphonyElixir.UiDriver.{Capabilities, FakeAdapter}
  alias SymphonyElixir.UiDriver.FakeAdapter.FixtureApp

  @unsupported %{
    "ui_menu_bar" => %{"status" => "unsupported", "reason" => "a web page has no menu bar"},
    "ui_sample" => %{"status" => "unsupported", "reason" => "no process to sample"},
    "ui_look.app_report" => %{"status" => "unsupported", "reason" => "the page has no element report"},
    "ui_resize" => %{"status" => "limited", "limit" => "via AppleScript"}
  }

  defp context(opts \\ []) do
    evidence_directory = Path.join(System.tmp_dir!(), "ui-fake-evidence-#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf(evidence_directory) end)
    document = Keyword.get(opts, :capabilities, FakeAdapter.capabilities(@unsupported))
    fake = FixtureApp.start(Keyword.merge([capabilities: document, evidence_directory: evidence_directory], opts))
    {:ok, capabilities} = Capabilities.parse(document)

    %{
      adapter: "web-fake",
      platform: "web",
      connect: fake.connect,
      fixture: FixtureApp.fixture(),
      capabilities: capabilities,
      evidence_directory: evidence_directory
    }
  end

  test "a start that times out shows the last lines of the newest adapter process's logs" do
    evidence = Path.join(System.tmp_dir!(), "ui-adapter-logs-#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf(evidence) end)

    assert Cases.adapter_log_tails(evidence) == ["the adapter kept no logs under #{evidence}/adapter-logs"]

    older = Path.join(evidence, "adapter-logs/2026-12-08T081900.000Z-a")
    newer = Path.join(evidence, "adapter-logs/2026-12-08T082000.000Z-b")
    File.mkdir_p!(older)
    File.mkdir_p!(Path.join(newer, "wda-1.xcresult/Staging"))
    File.write!(Path.join(older, "stage.log"), "an earlier adapter\n")
    File.write!(Path.join(newer, "stage.log"), Enum.map_join(1..30, &"stage #{&1}\n"))
    File.write!(Path.join(newer, "wda-1.xcresult/Staging/StandardOutputAndStandardError.txt"), "ServerURLHere->http://127.0.0.1:54321<-ServerURLHere\n")
    File.write!(Path.join(newer, "runner.xctestrun"), "not a log")

    tails = Enum.join(Cases.adapter_log_tails(evidence), "\n")

    assert tails =~ "--- adapter-logs/2026-12-08T082000.000Z-b/stage.log (last 25 lines)\nstage 6\n"
    assert tails =~ "stage 30"
    refute tails =~ "stage 5\n"
    assert tails =~ "StandardOutputAndStandardError.txt (last 1 lines)\nServerURLHere->http://127.0.0.1:54321<-ServerURLHere"
    refute tails =~ "an earlier adapter"
    refute tails =~ "not a log"
  end

  test "the fixture app passes the core verbs and the test id attribute case" do
    context = context()
    assert :ok = Cases.core_verbs(context)
    Cases.test_id_attribute(context)
  end

  test "the fixture app's crowd button is found within the crowd and clicked, and a find matches exactly" do
    context = context()
    assert :ok = Cases.crowd(context)
    assert :ok = Cases.exact_match(context)
  end

  test "a find of every line in the crowd describes the find limit's first and says more" do
    assert :ok = Cases.find_limit(context())
  end

  test "an adapter that describes every element a broad find matched fails" do
    assert_raise ExUnit.AssertionError, ~r/a find of the crowd's lines failed/, fn -> Cases.find_limit(context(find_limit: nil)) end
  end

  test "an adapter that names a text box by what was typed into it fails the core verbs" do
    assert_raise ExUnit.AssertionError, ~r/Name was not found by its name once typed into/, fn -> Cases.core_verbs(context(textbox_named_by_value: true)) end
  end

  test "an adapter that misses the crowd's button, or matches a part of a name, fails" do
    assert_raise ExUnit.AssertionError, ~r/find .*Collapse crowd.* failed: .*not_found/, fn -> Cases.crowd(context(crowd_limit: 1_000)) end
    assert_raise ExUnit.AssertionError, ~r/a find matches the whole value/, fn -> Cases.exact_match(context(match: :prefix)) end
  end

  test "a crowd on a window pad is started from that pad" do
    context = context()
    fixture = context.fixture |> Map.put("crowd_pad", "key") |> Map.put("window_pads", %{"key" => context.fixture["target"]})
    assert :ok = Cases.crowd(%{context | fixture: fixture})
  end

  test "the fixture app passes every group, its unsupported ones answering gap" do
    context = context()
    for group <- Cases.groups(), do: Cases.group(context, group)
  end

  test "the fixture app passes each tool's own case; a request or catalog entry it lacks fails it" do
    context = context()
    for tool <- Cases.tool_cases(), do: assert(:ok = Cases.tool_case(context, tool))

    fixture = Map.merge(context.fixture, %{"request" => %{"method" => "POST", "path" => "/api/items"}, "catalog_entry" => %{"component" => "Card", "state" => "default"}})
    assert_raise ExUnit.AssertionError, ~r"POST /api/items is not among its requests", fn -> Cases.tool_case(%{context | fixture: fixture}, "ui_requests") end
    assert_raise ExUnit.AssertionError, ~r/Card in default is not in the catalog/, fn -> Cases.tool_case(%{context | fixture: fixture}, "ui_catalog_list") end

    assert_raise ExUnit.AssertionError, ~r/the catalog has no Card in default/, fn -> Cases.tool_case(%{context | fixture: fixture}, "ui_catalog_draw") end
    assert_raise ExUnit.AssertionError, ~r/names no update/, fn -> Cases.tool_case(%{context | fixture: Map.delete(context.fixture, "update")}, "ui_update_feed") end

    unsupported = FakeAdapter.capabilities(%{"ui_install" => %{"status" => "unsupported", "reason" => "no builds"}})
    assert :ok = Cases.tool_case(context(capabilities: unsupported), "ui_install")
  end

  test "an adapter that declares the update flow unsupported answers gap for each of its tools" do
    flow = Map.new(~w(ui_update_feed ui_install.feed ui_relaunch.follow_update), &{&1, %{"status" => "unsupported", "reason" => "no updater"}})
    context = context(capabilities: FakeAdapter.capabilities(flow))
    assert :ok = Cases.tool_case(context, "ui_update_feed")
    Cases.group(context, "lifecycle")
    Cases.declared_gaps(context)
  end

  test "a shared adapter process serves every case, each with its own app session, and a failed case gets a new one" do
    context = Cases.share_adapter(context())
    on_exit(fn -> Cases.close_adapter(context) end)

    first = Cases.with_session(context, &Function.identity/1)
    assert :ok = Cases.core_verbs(context)
    assert :ok = Cases.exact_match(context)
    assert Cases.with_session(context, &Function.identity/1) == first, "the cases opened a new adapter process"

    assert_raise ExUnit.AssertionError, fn -> Cases.with_session(context, fn _session -> flunk("a failed case") end) end
    refute Process.alive?(first), "the failed case's adapter process was kept"
    assert Cases.with_session(context, &Function.identity/1) != first

    Cases.bounded_timeout(context)
    refute Cases.with_session(context, &Function.identity/1) == first
  end

  test "the fixture app passes the error semantics" do
    context = context()
    Cases.stale_handle(context)
    Cases.pixels(context)
    Cases.rebuilt_element(context)
    Cases.click_opens(context)
    Cases.chosen_value(context)
    Cases.declared_gaps(context)
    Cases.bounded_timeout(context)
  end

  test "the fixture app's places open and prove themselves, and an action says whether the screen changed" do
    context = context()
    assert :ok = Cases.places(context)
    assert :ok = Cases.place_not_shown(context)
    assert :ok = Cases.nearest_names(context)
    assert :ok = Cases.tells_changes(context)
  end

  test "the fixture app's link says where it goes, and an adapter that leaves that out fails" do
    assert :ok = Cases.optional_fields(context())
    assert_raise ExUnit.AssertionError, ~r/find describes .*other-tab/, fn -> Cases.optional_fields(context(link_fields: %{})) end
  end

  test "the fixture app's long page scrolls with no target, and an adapter that leaves it where it was fails" do
    assert :ok = Cases.page_scroll(context())
    assert_raise ExUnit.AssertionError, ~r/the end of the page does not show/, fn -> Cases.page_scroll(context(scrolls_page: false)) end
  end

  test "the fixture app's failing link says where it leads, and an adapter that leaves that out fails" do
    assert :ok = Cases.page_led_to(context())
    assert_raise ExUnit.AssertionError, ~r/a click on a link that fails to load answered/, fn -> Cases.page_led_to(context(tells_page: false)) end
  end

  test "an adapter that does not say whether an action changed the screen fails" do
    assert_raise ExUnit.AssertionError, fn -> Cases.tells_changes(context(tells_changes: false)) end
  end

  test "an adapter that does not tell which place shows fails the places case" do
    fixture = put_in(FixtureApp.fixture(), ["places", "other", "proof"], %{"test_id" => "title", "report" => %{"path" => "/elsewhere"}})
    assert_raise ExUnit.AssertionError, fn -> Cases.places(Map.merge(context(), %{fixture: fixture, place_shown_within_ms: 300})) end
  end

  test "an adapter that answers a click it did not do on a button built again fails the rebuilt element case" do
    assert_raise ExUnit.AssertionError, ~r/click 2 answered and did not reach/, fn -> Cases.rebuilt_element(context(clicks_rebuilt: false)) end
  end

  test "an adapter whose old handles keep working fails the stale handle case" do
    assert_raise ExUnit.AssertionError, ~r/was not stale/, fn -> Cases.stale_handle(context(stale_handles: false)) end
  end

  test "an adapter that runs a tool it declares unsupported fails its group and the declared gaps" do
    context = context(honour_gaps: false)
    assert_raise ExUnit.AssertionError, ~r/ui_menu_bar is declared unsupported but did not answer gap/, fn -> Cases.group(context, "system") end
    assert_raise ExUnit.AssertionError, ~r/declared unsupported but did not answer gap/, fn -> Cases.declared_gaps(context) end
  end

  test "an adapter that cannot open the fixture's home view fails" do
    context = context()
    context = %{context | fixture: put_in(context.fixture, ["views", "home"], "/nowhere")}
    assert_raise ExUnit.AssertionError, ~r/open .* failed: .*not_found/, fn -> Cases.group(context, "pointer") end
  end
end
