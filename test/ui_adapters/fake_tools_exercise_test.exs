defmodule SymphonyElixir.UiAdapters.FakeToolsExerciseTest do
  # Every QA tool as an agent calls it, through a QA run's MCP session, on the fake adapter's fixture
  # app: what `mix ui_adapters.conformance <adapter> --product <product>` runs on a real one.
  use ExUnit.Case, async: false

  import ExUnit.CaptureIO

  alias SymphonyElixir.McpServer
  alias SymphonyElixir.RepoManifest
  alias SymphonyElixir.RepoManifest.{Places, Product}
  alias SymphonyElixir.RepoManifest.Product.{App, Catalog, Ui}
  alias SymphonyElixir.UiDriver.{Capabilities, FakeAdapter, Session}
  alias SymphonyElixir.UiDriver.FakeAdapter.FixtureApp
  alias SymphonyElixir.UiToolsExercise

  @subject %{
    product: "web",
    settings: %{},
    element: %{"test_id" => "save"},
    menu: %{target: %{"test_id" => "save"}, item: "Copy"},
    other: %{"test_id" => "status"},
    row: %{"test_id" => "items"},
    drag: {%{"test_id" => "save"}, %{"test_id" => "items"}},
    field: %{"test_id" => "name"},
    opens_at: {%{"width" => 1280, "height" => 800}, {1280, 800}},
    sizes: "web declares no sizes",
    window: {1280, 800},
    catalog: %{component: "Button", state: "default"},
    builds: %{build: "pair", feed: "feed"},
    places: {"other", "home"},
    routes: ["/", "/other"],
    uploads: [%{"test_id" => "attach"}],
    dialog: %{"test_id" => "delete"},
    select: %{target: %{"test_id" => "size"}, option: "Large"}
  }

  setup do
    root = Path.join(System.tmp_dir!(), "ui-tools-exercise-#{System.unique_integer([:positive])}")
    workspace = Path.join(root, "workspace")
    File.mkdir_p!(workspace)
    on_exit(fn -> File.rm_rf(root) end)
    server = :"ui_tools_exercise_#{System.unique_integer([:positive])}"
    start_supervised!({McpServer, name: server})
    %{server: server, workspace: workspace, evidence: Path.join(root, "evidence")}
  end

  defp exercise(context, capabilities, skip \\ []) do
    fake = FixtureApp.start(evidence_directory: context.evidence, capabilities: capabilities)

    open_session = fn _product ->
      {:ok, session} = Session.open(fake.connect)
      {:ok, %{session: session, adapter: "web-fake", capabilities: Session.hello(session).capabilities}}
    end

    builds = for name <- ["pair", "feed"], do: %{name: name, run: "true", artifact: "build/#{name}"}
    places = for name <- ["home", "other"], into: %{}, do: {name, Places.from_document(name, FixtureApp.fixture()["places"][name])}
    ui = %Ui{target: %{base_url: "http://fixture.test", test_id_attribute: "data-cy"}, places: places}
    app = %App{builds: builds}
    web = %Product{name: "web", kind: :client, platform: :web, ui: ui, app: app, catalogs: [%Catalog{kind: :storybook}]}
    {:ok, loaded} = Capabilities.parse(capabilities)

    with_io(fn ->
      UiToolsExercise.run(@subject, %{
        server: context.server,
        manifest: %RepoManifest{version: 7, products: [web]},
        workspace: context.workspace,
        evidence_directory: context.evidence,
        open_session: open_session,
        capabilities: loaded,
        skip: skip,
        # The fake app acts out no drag, scroll, size or colour.
        check_effects: false,
        head_tree: fn _workspace -> {:ok, "tree"} end
      })
    end)
  end

  test "every tool and variant answers right calls, and refuses wrong ones in words an agent can act on", context do
    {result, printed} = exercise(context, FakeAdapter.capabilities())
    assert result == %{failed: [], uncovered: []}, printed

    assert printed =~ ~r/^PASS  ui_look \{"target":"window"\}  \d+ ms$/m
    assert printed =~ ~r/^      picture: window, 1280x800 pixels, \d+ bytes, look-\d+\.png$/m
    assert printed =~ ~s(problem) == false
    assert printed =~ "Tools and variants not called: none."
    # What the pass wrote in the workspace went with it.
    assert File.ls!(context.workspace) == []
  end

  test "a tool the adapter does not offer must answer its gap, and one left out is said", context do
    unsupported = %{"status" => "unsupported", "reason" => "not on this platform"}
    capabilities = FakeAdapter.capabilities(Map.new(~w(ui_device ui_tabs ui_look.screen ui_open.back), &{&1, unsupported}))
    {result, printed} = exercise(context, capabilities, ["ui_install"])

    assert printed =~ "SKIP  ui_install: left out by --skip"
    assert printed =~ ~r/^PASS  ui_device .*\n      \{"gap":"ui_device"|^PASS  ui_device/m
    # With no update installed, the feed has nothing to answer: the run says so rather than pass.
    assert Enum.any?(result.failed, &String.starts_with?(&1, "ui_update_feed {}"))
    assert Enum.all?(result.failed, &String.starts_with?(&1, "ui_update_feed"))
    assert result.uncovered == []
  end
end
