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

  test "the fixture app passes the core verbs and the test id attribute case" do
    context = context()
    assert :ok = Cases.core_verbs(context)
    Cases.test_id_attribute(context)
    assert :ok = Cases.test_id_attribute(%{context | platform: "macos"})
  end

  test "the fixture app passes every group, its unsupported ones answering gap" do
    context = context()
    for group <- Cases.groups(), do: Cases.group(context, group)
  end

  test "the fixture app passes each tool's own case; a request or catalog entry it lacks fails it" do
    context = context()
    for tool <- Cases.tool_cases(), do: assert(:ok = Cases.tool_case(context, tool))

    fixture = Map.merge(context.fixture, %{"request" => %{"method" => "POST", "path" => "/api/items"}, "catalog_entry" => %{"component" => "Card", "state" => "default"}})
    assert_raise ExUnit.AssertionError, fn -> Cases.tool_case(%{context | fixture: fixture}, "ui_requests") end
    assert_raise ExUnit.AssertionError, fn -> Cases.tool_case(%{context | fixture: fixture}, "ui_catalog_list") end

    assert_raise ExUnit.AssertionError, fn -> Cases.tool_case(%{context | fixture: fixture}, "ui_catalog_draw") end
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

  test "the fixture app passes the error semantics" do
    context = context()
    Cases.stale_handle(context)
    Cases.declared_gaps(context)
    Cases.bounded_timeout(context)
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
