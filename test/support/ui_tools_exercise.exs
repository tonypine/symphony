defmodule SymphonyElixir.UiToolsExercise do
  @moduledoc """
  Calls every QA tool as an agent does, with arguments it takes and arguments it refuses, on one app:
  through the MCP session of a QA run (`SymphonyElixir.Harnesses.ToolSession`, over its socket), the
  pass's sessions (`SymphonyElixir.Runner.UiSessions`, its tools' checks, the pixels, the files kept)
  and the adapter. The conformance cases (`SymphonyElixir.UiAdapterConformance`) prove the adapter
  behind the protocol; this proves what an agent reads.

  `mix ui_adapters.conformance <adapter> --product <product>` runs it on a product of this
  repository's manifest with the real adapter (`test/ui_adapters/conformance/tools_test.exs`); the
  ordinary test run runs it on the fake adapter's fixture app.

  It prints, for each call, the tool, its arguments, PASS, FAIL or SKIP, the time it took and the
  start of its answer; for each picture what it was asked to show, its size and bytes; and a summary.
  A call passes when it answers as it must: an answer, a refusal in words that name what is wrong, or
  the gap the adapter declares. Every tool and variant of the adapter's `capabilities.json` is called,
  or the run says which was not. A call that acts is also held to its effect (`effect/2`): the window
  has the size asked, the picture is darker in dark, the field holds the text, the list moved.

  A subject says what to act on (`t:subject/0`); `subject/1` gives the manifest products' own.
  """

  alias SymphonyElixir.Artifacts
  alias SymphonyElixir.Harnesses.ToolSession
  alias SymphonyElixir.Runner.{AppEnvironment, Mcp, UiSessions}
  alias SymphonyElixir.UiDriver.Capabilities

  @answer_characters 220
  # How long the app has to show what a call did, and how often it is asked.
  @settle_ms 5_000
  @settle_poll_ms 250
  @png_signature <<137, 80, 78, 71, 13, 10, 26, 10>>
  # The pass's folder in the workspace, removed at the end.
  @folder "ui-tools-exercise"

  # What Symphony asks of an app itself, to open a place: no call of an agent names it.
  @symphonys_own ["ui_open.request"]

  @typedoc """
  What the exercise acts on. Locators (`ui_find`'s fields): `element` and `other`, two elements the
  app shows once started; `row`, one inside a scroll area longer than it shows, with no context menu;
  `drag`, two elements of a list, the first dropped on the second's top edge, before it, and `dropped`, what the first's name then starts with, when it says its place; `menu`, an
  element with a context menu, an `item` of it, and the launch `settings` that show it when not the first ones; `field`, a text field, on the view `field_page` opens
  when clicked. `opens_at` is what the first start names as its `window` and the size that is, in px, `sizes` the
  sizes a refusal must list, and `window` the size the rest runs at, nil for an app with no window of its own; `catalog` an entry, with the size it is opened at (`opens_at`) where the adapter opens catalogs; `builds` the build to install and
  its feed; `places`, two of the app's places by name, the second the first view. Only for an app that has them: `update` (how a person
  takes an update it offers: the start of its status item's name, the `offer` in that item's menu, the
  `confirm` button, and the file that says the `versions` of both releases, under the workspace), `routes` (the home view first), `uploads` (a file input, a
  drop zone), `dialog` (what opens a confirm that, accepted, opens an alert), `select`, `tab_link` (what
  opens a second tab), `reveal` (an element out of view), `scroll_by` (the px to scroll its list by, when 200 is more than it shows) and `hover` (what looks different under the
  pointer, when `row` does not).
  """
  @type subject :: %{
          required(:product) => String.t(),
          required(:settings) => map(),
          required(:element) => map(),
          required(:other) => map(),
          required(:row) => map(),
          required(:drag) => {map(), map()},
          required(:field) => map(),
          required(:menu) => %{required(:target) => map(), required(:item) => String.t(), optional(:settings) => map()},
          required(:opens_at) => {String.t() | map(), {pos_integer(), pos_integer()}} | {nil, nil},
          required(:sizes) => String.t(),
          required(:window) => {pos_integer(), pos_integer()} | nil,
          required(:catalog) => %{
            required(:component) => String.t(),
            required(:state) => String.t(),
            optional(:opens_at) => {pos_integer(), pos_integer()}
          },
          required(:builds) => %{build: String.t(), feed: String.t()},
          required(:places) => {String.t(), String.t()},
          optional(:dropped) => String.t(),
          optional(:update) => %{status_item: String.t(), offer: map(), confirm: map(), versions: Path.t()},
          optional(:field_page) => map(),
          optional(:routes) => [String.t()],
          optional(:uploads) => [map()],
          optional(:tab_link) => map(),
          optional(:hover) => map(),
          optional(:reveal) => map(),
          optional(:scroll_by) => pos_integer(),
          optional(:dialog) => map(),
          optional(:select) => %{target: map(), option: String.t()}
        }

  @typedoc "The run: the MCP server, the manifest, the folders, how a session opens, the adapter's capabilities and the tools to leave out."
  @type context :: %{
          required(:server) => GenServer.server(),
          required(:manifest) => SymphonyElixir.RepoManifest.t(),
          required(:workspace) => Path.t(),
          required(:evidence_directory) => Path.t(),
          required(:open_session) => (term() -> term()),
          required(:capabilities) => Capabilities.t(),
          optional(:skip) => [String.t()],
          optional(:check_effects) => boolean(),
          optional(:head_tree) => (Path.t() -> {:ok, String.t()})
        }

  @doc "What the exercise acts on in a product of this repository's manifest."
  @spec subject(String.t()) :: subject()
  def subject("mac-app") do
    %{
      product: "mac-app",
      # The queue the end-to-end tests drag in (HomeTests.swift), at the QA target.
      settings: %{"environment" => "fixture", "api_fixtures" => "home-queue-drag", "appearance" => "dark", "page" => "overview"},
      element: %{"test_id" => "sidebar-home"},
      other: %{"test_id" => "sidebar-journal"},
      row: %{"test_id" => "queue-row-TP-1590"},
      drag: {%{"test_id" => "queue-row-TP-1605"}, %{"test_id" => "queue-row-TP-1592"}},
      # Its place in the queue, as its row says it: 4 before the drop.
      dropped: "Number 2, TP-1605",
      field: %{"role" => "textbox"},
      field_page: %{"test_id" => "sidebar-settings"},
      menu: %{
        settings: %{"environment" => "fixture", "api_fixtures" => "home-queue-drag", "appearance" => "dark", "page" => "tickets"},
        target: %{"test_id" => "tickets-row-TP-1590"},
        item: "Open Ticket"
      },
      opens_at: {"minimum", {1440, 900}},
      sizes: "`minimum` (1440x900 px)",
      # The whole 2560 by 1440 screen does not fit a window: the menu bar takes its top.
      window: {2400, 1350},
      # A size that is no screen's, so a gallery that fills its screen shows.
      catalog: %{component: "button", state: "button-primary", opens_at: {1300, 850}},
      builds: %{build: "release pair", feed: "update feed"},
      places: {"tickets", "home"},
      update: %{
        status_item: "Symphony: ",
        offer: %{"test_id" => "installUpdate:"},
        confirm: %{"test_id" => "action-button-1"},
        versions: "macos/build/release-pair/manifest.json"
      }
    }
  end

  # The web conformance fixture (test/ui_adapters/fixtures/web), as `fixture_manifest/0` starts it.
  def subject("fixture") do
    %{
      product: "fixture",
      settings: %{},
      element: %{"test_id" => "save"},
      other: %{"test_id" => "status"},
      row: %{"test_id" => "item-2"},
      menu: %{target: %{"test_id" => "save"}, item: "Copy"},
      hover: %{"test_id" => "hang"},
      drag: {%{"test_id" => "item-1"}, %{"test_id" => "item-4"}},
      field: %{"test_id" => "name"},
      # Neither is the adapter's own first size, so a start or a resize that does nothing shows.
      opens_at: {"minimum", {1200, 700}},
      sizes: "`minimum` (1200x700 px)",
      window: {1440, 900},
      catalog: %{component: "button", state: "default"},
      builds: %{build: "release pair", feed: "update feed"},
      places: {"other", "home"},
      routes: ["/", "/other"],
      uploads: [%{"test_id" => "attach"}, %{"test_id" => "drop"}],
      dialog: %{"test_id" => "delete"},
      select: %{target: %{"test_id" => "size"}, option: "Large"},
      tab_link: %{"test_id" => "other-tab"},
      reveal: %{"test_id" => "item-30"}
    }
  end

  # The Android conformance fixture (test/ui_adapters/fixtures/android), as `android_fixture_manifest/0`
  # names it: a phone's app has no window to size and this one declares no appearance.
  def subject("android-fixture") do
    %{
      product: "android-fixture",
      settings: %{},
      element: %{"test_id" => "save"},
      other: %{"test_id" => "status"},
      # In the list's five rows before the drag and after it, with room to scroll.
      row: %{"text" => "Item 5"},
      scroll_by: 100,
      menu: %{target: %{"test_id" => "save"}, item: "Copy"},
      # A finger dragged on a list scrolls it.
      drag: {%{"text" => "Item 3"}, %{"text" => "Item 2"}},
      # It takes a file from the system picker alone, so none is handed to an element.
      uploads: [],
      field: %{"test_id" => "name"},
      opens_at: {nil, nil},
      sizes: "",
      window: nil,
      catalog: %{component: "button", state: "default"},
      builds: %{build: "qa", feed: "update feed"},
      places: {"other", "home"},
      routes: ["qa-fixture://home", "qa-fixture://other"],
      reveal: %{"text" => "Item 30"}
    }
  end

  @doc """
  The manifest of the Android conformance fixture, one Android product `android-fixture` built by its
  own script with the SDK's tools. As the web one, it is no product of this repository's manifest.
  """
  @spec android_fixture_manifest() :: SymphonyElixir.RepoManifest.t()
  def android_fixture_manifest do
    {:ok, manifest} =
      SymphonyElixir.RepoManifest.parse("""
      version: 7
      status: empty
      parts:
        - id: android-fixture
          kind: client
          platforms: [android]
          paths: [test/ui_adapters/fixtures/android]
          delivery: none
          source: "test/ui_adapters/fixtures/android/build.sh"
          app:
            builds:
              - {name: qa, run: "sh test/ui_adapters/fixtures/android/build.sh _build/android-fixture", artifact: _build/android-fixture/qa-fixture.apk, source: "test/ui_adapters/fixtures/android/build.sh"}
              - {name: update feed, run: "true", artifact: build/feed, source: "none: an Android app has no feed"}
          ui:
            android:
              adapter: android-appium
              app_id: com.tonypine.symphony.qafixture
              target: {build: qa}
              places:
                home: {description: The home view, open: {deep_link: "qa-fixture://home"}, proof: {test_id: save}}
                other: {description: The other view, open: {deep_link: "qa-fixture://other"}, proof: {test_id: other}}
      """)

    manifest
  end

  @doc """
  The manifest of the web conformance fixture, one web product `fixture`: its server started as a QA
  pass starts a product's, on a port of its own. The fixture is no product of this repository's manifest.
  """
  @spec fixture_manifest() :: SymphonyElixir.RepoManifest.t()
  def fixture_manifest do
    {:ok, manifest} =
      SymphonyElixir.RepoManifest.parse("""
      version: 7
      status: empty
      parts:
        - id: fixture
          kind: client
          platforms: [web]
          paths: [test/ui_adapters/fixtures/web]
          delivery: none
          source: "test/ui_adapters/fixtures/web/server.mjs"
          app:
            start:
              run: node test/ui_adapters/fixtures/web/server.mjs 4174
              source: "test/ui_adapters/fixtures/web/server.mjs"
            foreground: true
            ready: "http://127.0.0.1:4174/"
            builds:
              - {name: release pair, run: "true", artifact: build/pair, source: "none: a web app has no builds"}
              - {name: update feed, run: "true", artifact: build/feed, source: "none: a web app has no builds"}
          ui:
            web:
              adapter: web-playwright
              app_id: "http://127.0.0.1:4174"
              target: {test_id_attribute: data-cy}
              window_sizes: {minimum: {width: 1200, height: 700}}
              places:
                home: {description: The home view, open: {url: /}, proof: {test_id: save}}
                other: {description: The other view, open: {url: /other}, proof: {test_id: title, report: {path: /other}}}
      """)

    manifest
  end

  @doc """
  Runs every call on `subject`, printing each, and answers the calls that failed and the tools and
  variants no call covered.
  """
  @spec run(subject(), context()) :: %{failed: [String.t()], uncovered: [String.t()]}
  def run(subject, context) do
    test = self()

    {:ok, pass} =
      UiSessions.start_link(
        [
          manifest: context.manifest,
          workspace: context.workspace,
          evidence_directory: context.evidence_directory,
          open_session: context.open_session,
          # An exercise killed before its end leaves the app's server on its port: the next stops it.
          app_options: [records_dir: AppEnvironment.default_records_dir()],
          keep_evidence: fn evidence ->
            send(test, {:kept, evidence})
            []
          end
        ] ++ if(context[:head_tree], do: [head_tree: context.head_tree], else: [])
      )

    run_spec = %{"run_id" => "ui-tools-exercise", "ticket" => %{"issue_id" => "ui-tools-exercise"}, "manifest" => %{"version" => 5}}
    options = Mcp.session_options(run_spec, "qa", ui_sessions: pass) ++ [mcp_server: context.server, mcp_shim_path: "/nonexistent/shim"]
    {:ok, session} = ToolSession.start(context.workspace, nil, "claude", options)
    socket = connect!(session)

    try do
      run = %{socket: socket, context: context, skip: Map.get(context, :skip, []), found: %{}, kept: %{}, outcomes: []}
      subject |> calls() |> Enum.reduce(run, &exercise/2) |> summarize()
    after
      :socket.close(socket)
      SymphonyElixir.McpServer.stop_session(session, server: context.server)
      GenServer.stop(pass, :normal, :infinity)
      File.rm_rf!(Path.join(context.workspace, @folder))
    end
  end

  ## The calls

  # Each: the tool, its arguments (or a function of what earlier calls found), what must come back
  # (`:answer`, or `{:refused, [words]}`), and `find:`, the name a found element is kept under, or
  # `covers:`, the variants it proves.
  defp calls(subject) do
    List.flatten([
      before_start(),
      start(subject),
      waits(subject),
      looks(subject),
      elements(subject),
      pointer(subject),
      scrolls(subject),
      menu(subject),
      keyboard(subject),
      files(),
      forms(subject),
      environment(subject),
      catalog(subject),
      updates(subject),
      [call("ui_stop_app", %{}), call("ui_look", %{"target" => "window"}, {:refused, ["call mcp__symphony__ui_start_app first"]})]
    ])
  end

  defp call(tool, arguments, expected \\ :answer, options \\ []),
    do: %{tool: tool, arguments: arguments, expected: expected, find: options[:find], keep: options[:keep], effect: options[:effect], covers: [tool | List.wrap(options[:covers])]}

  defp before_start, do: [call("ui_find", %{"role" => "button"}, {:refused, ["call mcp__symphony__ui_start_app first"]})]

  # A phone's app has no window to size: a start that names one is refused.
  defp start(%{window: nil} = subject) do
    opening = opening(subject, nil, subject.settings)

    [
      call("ui_start_app", Map.put(opening, "window", size({1440, 900})), {:refused, ["has no window of its own", "Nothing was started"]}),
      call("ui_start_app", %{"product" => "no-such-product"}, {:refused, ["no-such-product"]}),
      call("ui_start_app", %{"product" => subject.product, "settings" => "dark"}, {:refused, ["settings is an object"]}),
      call("ui_start_app", opening),
      call("ui_wait_for", Map.put(subject.element, "timeout_ms", 60_000)),
      call("ui_look", %{"target" => "window"}, :answer, covers: "ui_look.window"),
      call("ui_app_status", %{}),
      call("ui_resize", %{"width" => 1440, "height" => 900})
    ]
  end

  defp start(subject) do
    {width, height} = subject.window
    {opens_at, opened} = subject.opens_at
    opening = %{"product" => subject.product, "window" => opens_at, "settings" => subject.settings}

    [
      call("ui_start_app", Map.delete(opening, "window"), {:refused, ["`window` is missing", "Nothing was started", subject.sizes, "For example mcp__symphony__ui_start_app"]}),
      call("ui_start_app", %{opening | "window" => "no-such-size"}, {:refused, ["no-such-size", "Nothing was started", subject.sizes]}),
      call("ui_start_app", %{opening | "window" => %{"width" => 10}}, {:refused, ["not a size", "Nothing was started"]}),
      if(subject.settings["appearance"],
        do: call("ui_start_app", %{opening | "settings" => Map.delete(subject.settings, "appearance")}, {:refused, ["names no `appearance`", "Nothing was started", "light"]}),
        else: []
      ),
      call("ui_start_app", %{"product" => "no-such-product"}, {:refused, ["no-such-product"]}),
      call("ui_start_app", %{"product" => subject.product, "settings" => "dark"}, {:refused, ["settings is an object"]}),
      call("ui_start_app", opening, :answer, effect: {:opened, opened}),
      call("ui_wait_for", Map.put(subject.element, "timeout_ms", 60_000)),
      call("ui_look", %{"target" => "window"}, :answer, covers: "ui_look.window", effect: {:picture_size, opened}),
      call("ui_app_status", %{}),
      call("ui_resize", %{"width" => width, "height" => height}, :answer, effect: {:size, subject.window}),
      call("ui_look", %{"target" => "window"}, :answer, covers: "ui_look.window", effect: {:picture_size, subject.window}),
      call("ui_resize", %{"width" => width}, {:refused, ["height"]}),
      call("ui_resize", %{}, {:refused, ["width"]})
    ]
  end

  defp waits(subject) do
    [
      call("ui_wait_for", Map.put(subject.element, "state", "visible")),
      call("ui_wait_for", %{"test_id" => "no-such-element", "absent" => true}),
      call("ui_wait_for", %{"test_id" => "no-such-element", "timeout_ms" => 1_000}, {:refused, ["no-such-element", "within 1000 ms"]}),
      call("ui_wait_for", %{}, {:refused, ["was not told which element", "test_id", "For example mcp__symphony__ui_wait_for"]}),
      call("ui_wait_for", %{"seconds" => 10}, {:refused, ["takes no `seconds`", "never for a time to pass", "For example mcp__symphony__ui_wait_for"]}),
      call("ui_wait_for", Map.put(subject.element, "state", "ready"), {:refused, ["`state` is \"ready\"", "enabled"]})
    ]
  end

  defp looks(subject) do
    region = fn found -> region_around(found.element["frame"]) end

    [
      call("ui_look", %{}, {:refused, ["`target` is missing", "`window`", "`crop`", "`screen`", "For example mcp__symphony__ui_look"]}),
      call("ui_look", %{"target" => "page"}, {:refused, ["\"page\"", "`window`", "For example mcp__symphony__ui_look"]}),
      call("ui_look", %{"target" => "crop"}, {:refused, ["`crop` is missing", "For example mcp__symphony__ui_look"]}),
      call("ui_look", %{"target" => "crop", "crop" => %{"x" => 1}}, {:refused, ["not a region"]}),
      call("ui_look", %{"target" => "window", "crop" => %{"x" => 0, "y" => 0, "width" => 10, "height" => 10}}, {:refused, ["takes none"]}),
      call("ui_look", %{"target" => "window"}, :answer, covers: "ui_look.window"),
      call("ui_look", %{"target" => "screen"}, :answer, covers: "ui_look.screen"),
      call("ui_find", subject.element, :answer, find: :element),
      call("ui_look", &%{"target" => "crop", "crop" => region.(&1)}, :answer, covers: "ui_look.crop"),
      call("ui_look", %{"target" => "window", "app_report" => true}, :answer, covers: "ui_look.app_report"),
      call("ui_find", subject.element, :answer, find: :element),
      call("ui_look", &%{"target" => "window", "within" => &1.element["handle"]}, :answer, covers: "ui_look.window"),
      call("ui_look", %{"target" => "window", "within" => "no-such-handle"}, {:refused, ["no-such-handle"]})
    ]
  end

  defp elements(subject) do
    [
      call("ui_find", %{}, {:refused, ["was not told which element", "For example mcp__symphony__ui_find"]}),
      call("ui_find", %{"label" => "Save"}, {:refused, ["takes no `label`", "For example mcp__symphony__ui_find"]}),
      call("ui_find", %{"test_id" => "no-such-element"}, :answer, effect: {:finds_none, "no-such-element"}),
      call("ui_find", subject.element, :answer, find: :element),
      call("ui_find", subject.other, :answer, find: :other),
      call("ui_read", &%{"handle" => &1.element["handle"]}),
      call("ui_read", %{"handle" => "no-such-handle"}, {:refused, ["no-such-handle"]}),
      call("ui_measure", &%{"handles" => [&1.element["handle"], &1.other["handle"]]}),
      call("ui_measure", %{}, {:refused, ["mcp__symphony__ui_measure takes handles"]})
    ]
  end

  defp pointer(subject) do
    {from, to} = subject.drag
    slow_drag = %{"hold_ms" => 200, "steps" => 20, "look" => "window"}

    [
      call("ui_click", %{"target" => subject.other, "look" => true}, {:refused, ["`look` is true", "For example mcp__symphony__ui_click"]}),
      call("ui_click", %{"target" => subject.other, "look" => "crop"}, {:refused, ["`crop` is missing"]}),
      call("ui_click", %{"target" => subject.other, "look" => "window"}),
      call("ui_click", %{"target" => %{"test_id" => "no-such-element"}}, {:refused, ["no-such-element"]}),
      call("ui_click", %{}, {:refused, ["target"]}),
      call("ui_click", %{"target" => subject.element}),
      call("ui_wait_for", subject.row),
      call("ui_hover", %{"target" => Map.get(subject, :hover, subject.row), "hold_ms" => 300, "look" => "window"}, :answer, effect: :picture_changed),
      call("ui_context_menu", %{"target" => subject.row}, {:refused, ["opened no menu"]}),
      call("ui_find", to, :answer, find: :drop),
      call("ui_drag", &Map.merge(slow_drag, %{"from" => from, "to" => top_edge(&1.drop["frame"])}), :answer, effect: if(says = subject[:dropped], do: {:says, from, says}, else: {:moved, from})),
      call("ui_drag", %{"from" => from}, {:refused, ["to"]}),
      call("ui_find", subject.row, :answer, find: :row)
    ]
  end

  # The element's menu, on the page that shows it: the app is started on it, and back after.
  defp menu(%{menu: menu} = subject) do
    restart = fn settings ->
      [call("ui_stop_app", %{}), call("ui_start_app", opening(subject, subject.window, settings), :answer, effect: {:opened, subject.window})]
    end

    shown = &call("ui_wait_for", Map.put(&1, "timeout_ms", 60_000))
    there = if menu[:settings], do: [restart.(menu.settings), shown.(menu.target)], else: []
    back = if menu[:settings], do: [restart.(subject.settings), shown.(subject.element)], else: []
    opened = call("ui_context_menu", %{"target" => menu.target, "look" => "window"}, :answer, effect: {:item, menu.item})
    [there, opened, call("ui_key", %{"key" => "Escape"}), back]
  end

  # At the row's own place, as it may scroll out of view.
  defp scrolls(subject) do
    at = fn found, arguments -> Map.put(arguments, "target", %{"point" => center(found.row["frame"])}) end

    [
      call("ui_scroll", &at.(&1, %{"lines" => 3}), :answer, covers: "ui_scroll.lines", effect: {:scrolled, subject.row}),
      call("ui_scroll", &at.(&1, %{"by" => %{"x" => 0, "y" => Map.get(subject, :scroll_by, 200)}, "look" => "window"}), :answer, effect: {:scrolled, subject.row}),
      call("ui_scroll", &at.(&1, %{"to" => "bottom"}), :answer, covers: "ui_scroll.edge", effect: :at_edge),
      call("ui_scroll", &at.(&1, %{"to" => "top"}), :answer, covers: "ui_scroll.edge", effect: :at_edge),
      call("ui_scroll", &at.(&1, %{"to" => "middle"}), {:refused, ["`to` is \"middle\"", "For example mcp__symphony__ui_scroll"]}),
      call("ui_scroll", &at.(&1, %{"edge" => "bottom"}), {:refused, ["takes no `edge`", "For example mcp__symphony__ui_scroll"]}),
      call("ui_scroll", &at.(&1, %{}), {:refused, ["not told how far", "For example mcp__symphony__ui_scroll"]})
    ] ++ if(subject[:reveal], do: reveal(subject.reveal), else: [])
  end

  defp reveal(hidden) do
    [
      call("ui_find", hidden, :answer, find: :hidden),
      call("ui_scroll", &%{"reveal" => &1.hidden["handle"], "look" => "window"}, :answer, effect: {:moved, hidden})
    ]
  end

  defp keyboard(subject) do
    page = if target = subject[:field_page], do: [call("ui_click", %{"target" => target}), call("ui_wait_for", subject.field)], else: []

    page ++
      [
        call("ui_find", subject.field, :answer, find: :field),
        call("ui_type", &%{"target" => %{"handle" => &1.field["handle"]}, "text" => "made-up text", "replace" => true, "look" => "window"}, :answer, effect: {:value, subject.field, "made-up text"}),
        call("ui_type", %{}, {:refused, ["text"]}),
        call("ui_key", %{"key" => "ArrowLeft", "modifiers" => ["shift"]}),
        call("ui_key", %{}, {:refused, ["key"]})
      ]
  end

  defp files do
    note = Path.join(@folder, "note.txt")

    [
      call("ui_write_workspace_file", %{"path" => note, "content" => "made-up text\n"}),
      call("ui_write_workspace_file", %{"path" => Path.join(@folder, "copy.txt"), "from" => note}),
      call("ui_write_workspace_file", %{"path" => "../outside.txt", "content" => "x"}, {:refused, ["inside the pass's evidence folder"]}),
      call("ui_keep_file", %{"path" => note}),
      call("ui_keep_file", %{}, {:refused, ["mcp__symphony__ui_keep_file takes a path"]}),
      call("ui_keep_file", %{"path" => "/etc/hosts"}, {:refused, ["outside the workspace"]})
    ]
  end

  # What a web page or a device has; an app without them gets the adapter's gap.
  defp forms(subject) do
    note = Path.join(@folder, "note.txt")
    select = Map.get(subject, :select, %{target: subject.element, option: "Large"})
    uploads = Map.get(subject, :uploads, [subject.element])

    [
      # Each its own file, so the picture after tells the last one was taken.
      for({target, name} <- Enum.zip(uploads, ~w(note.txt copy.txt)), do: call("ui_upload", %{"target" => target, "from" => [Path.join(@folder, name)]})),
      if(subject[:uploads], do: call("ui_look", %{"target" => "window"}), else: []),
      call("ui_upload", %{"from" => [note]}, :answer, covers: "ui_upload.downloads"),
      call("ui_upload", %{}, {:refused, ["mcp__symphony__ui_upload takes from"]}),
      dialogs(subject[:dialog]),
      call("ui_find", select.target, :answer, find: :select),
      call("ui_select", &%{"target" => %{"handle" => &1.select["handle"]}, "values" => [select.option], "look" => "window"}),
      tabs(subject[:tab_link], subject.window),
      for(route <- Map.get(subject, :routes, []), do: call("ui_open", %{"route" => route})),
      call("ui_open", %{"back" => true}, :answer, covers: "ui_open.back"),
      for(route <- subject |> Map.get(:routes, []) |> Enum.take(1), do: call("ui_open", %{"route" => route})),
      places(subject.places),
      call("ui_open", %{}, {:refused, ["mcp__symphony__ui_open takes a place, a route"]})
    ]
  end

  # The app's places: one opened by name and back, and one it does not declare refused with those it does.
  defp places({there, back}) do
    [
      call("ui_places", %{}),
      call("ui_open", %{"place" => there}),
      call("ui_open", %{"place" => back}),
      call("ui_open", %{"place" => "no-such-place"}, {:refused, ["no-such-place", there, back]})
    ]
  end

  defp dialogs(nil), do: [call("ui_dialog", %{"accept" => false})]

  defp dialogs(opens) do
    [
      call("ui_dialog", %{}, {:refused, ["no dialog is open"]}),
      call("ui_click", %{"target" => opens}),
      call("ui_look", %{"target" => "window"}, {:refused, ["dialog is open", "answer it"]}),
      call("ui_dialog", %{}),
      call("ui_dialog", %{"accept" => false, "look" => "window"}),
      call("ui_click", %{"target" => opens}),
      call("ui_dialog", %{"accept" => true}),
      call("ui_dialog", %{"accept" => true, "look" => "window"})
    ]
  end

  defp tabs(nil, _window), do: [call("ui_tabs", %{})]

  # Every tab has the window's size.
  defp tabs(link, window) do
    [
      call("ui_click", %{"target" => link}),
      call("ui_tabs", %{}),
      call("ui_tabs", %{"action" => "select", "index" => 1, "look" => "window"}, :answer, effect: {:picture_size, window}),
      call("ui_tabs", %{"action" => "select", "index" => 9}, {:refused, ["no tab 9"]}),
      call("ui_tabs", %{"action" => "close", "look" => "window"}),
      call("ui_tabs", %{"action" => "close"}, {:refused, ["last tab"]}),
      call("ui_tabs", %{"action" => "new", "url" => "/other", "look" => "window"}, :answer, effect: {:picture_size, window}),
      call("ui_tabs", %{"action" => "close", "index" => 1})
    ]
  end

  defp environment(subject) do
    [
      call("ui_appearance", %{"mode" => "light", "look" => "window"}, :answer, keep: :light),
      call("ui_appearance", %{"mode" => "light", "reduced_motion" => true, "look" => "window"}, :answer, covers: "ui_appearance.reduced_motion"),
      call("ui_appearance", %{"mode" => "dark", "look" => "window"}, :answer, effect: {:darker_than, :light}),
      # Switched as it runs, the app keeps the size it had.
      call("ui_look", %{"target" => "window"}, :answer, covers: "ui_look.window", effect: {:picture_size, subject.window}),
      call("ui_appearance", %{"mode" => "sepia"}, {:refused, ["mode"]}),
      call("ui_wait_for", Map.put(subject.element, "timeout_ms", 30_000)),
      call("ui_device", %{"rotation" => "portrait"}),
      call("ui_menu_bar", %{}),
      call("ui_requests", %{}),
      call("ui_requests", %{"method" => "GET"}),
      call("ui_logs", %{}),
      call("ui_sample", %{"seconds" => 1}),
      call("ui_sample", %{}, {:refused, ["seconds"]}),
      call("ui_relaunch", %{}),
      call("ui_wait_for", Map.put(subject.element, "timeout_ms", 30_000)),
      # It has the size the pass asked for before it was started again.
      call("ui_look", %{"target" => "window"}, :answer, covers: "ui_look.window", effect: {:picture_size, subject.window})
    ]
  end

  defp catalog(%{catalog: %{component: component, state: state} = catalog, window: window}) do
    entry = %{"component" => component, "state" => state}
    size = catalog[:opens_at]
    # A phone's app has no window to size.
    opened = if window, do: %{"window" => size(size || window)}, else: %{}
    open = fn appearance -> entry |> Map.merge(opened) |> Map.put("appearance", appearance) end

    [
      call("ui_catalog_list", %{}),
      catalog_refusals(entry, opened),
      call("ui_catalog_draw", Map.merge(entry, %{"width" => 1300, "appearance" => "light"}), :answer, keep: :drawn_light),
      call("ui_catalog_draw", Map.merge(entry, %{"width" => 1300, "appearance" => "dark"}), :answer, effect: size && {:darker_than, :drawn_light}),
      call("ui_catalog_draw", %{"component" => "no-such-component", "state" => "none", "width" => 1300, "appearance" => "dark"}, {:refused, ["no-such-component"]}),
      call("ui_open", open.("light"), :answer, covers: "ui_open.catalog", effect: {:opened, size}),
      call("ui_look", %{"target" => "window"}, :answer, covers: "ui_look.window", keep: :entry_light, effect: {:picture_size, size}),
      call("ui_open", open.("dark"), :answer, covers: "ui_open.catalog", effect: {:opened, size}),
      call("ui_look", %{"target" => "window"}, :answer, covers: "ui_look.window", effect: {:picture_size, size}),
      call("ui_look", %{"target" => "window"}, :answer, covers: "ui_look.window", effect: size && {:darker_than, :entry_light})
    ]
  end

  defp catalog_refusals(entry, opened) do
    [
      call("ui_catalog_draw", Map.put(entry, "appearance", "dark"), {:refused, ["`width` is missing", "Nothing was drawn"]}),
      call("ui_catalog_draw", Map.put(entry, "width", 1300), {:refused, ["`appearance` is missing", "Nothing was drawn"]}),
      call("ui_open", Map.merge(entry, opened), {:refused, ["`appearance` is missing", "Nothing was opened", "For example mcp__symphony__ui_open"]}, covers: "ui_open.catalog"),
      if(opened == %{}, do: [], else: call("ui_open", Map.put(entry, "appearance", "dark"), {:refused, ["`window` is missing", "Nothing was opened"]}, covers: "ui_open.catalog"))
    ]
  end

  # The app is started afresh: a catalog's app may be the current one, and the install replaces the app.
  defp updates(%{builds: %{build: build, feed: feed}} = subject) do
    [
      call("ui_stop_app", %{}),
      call("ui_start_app", opening(subject, subject.window, subject.settings), :answer, effect: {:opened, subject.window}),
      call("ui_install", %{"build" => "no-such-build"}, {:refused, ["no-such-build"]}),
      call("ui_install", %{"build" => build, "feed" => feed}, :answer, covers: "ui_install.feed"),
      call("ui_update_feed", %{}),
      # No one asked the app to update, so its updater asks for no relaunch within the wait.
      call("ui_relaunch", %{"follow_update" => true, "wait_seconds" => 2}, {:refused, []}, covers: "ui_relaunch.follow_update"),
      taken(subject[:update]),
      call("ui_update_feed", %{"mode" => "none"})
    ]
  end

  # The update as a person takes it: the app downloads it by itself, then offers it in its status
  # item's menu. The app quits on the confirmation, so nothing looks at it until its updater's relaunch.
  defp taken(nil), do: []

  defp taken(update) do
    [
      # An item of a closed menu is never visible: it is enabled once the download is ready.
      call("ui_wait_for", Map.merge(update.offer, %{"state" => "enabled", "timeout_ms" => 60_000})),
      call("ui_menu_bar", %{}, :answer, find: {:status_item, update.status_item}),
      call("ui_click", &%{"target" => %{"handle" => &1.status_item["handle"]}}),
      call("ui_click", %{"target" => update.offer}),
      call("ui_wait_for", update.confirm),
      call("ui_click", %{"target" => update.confirm}),
      call("ui_relaunch", %{"follow_update" => true, "wait_seconds" => 30}, :answer, covers: "ui_relaunch.follow_update", effect: {:updated, update.versions})
    ]
  end

  defp opening(%{product: product}, nil, settings), do: %{"product" => product, "settings" => settings}
  defp opening(%{product: product}, window, settings), do: %{"product" => product, "window" => size(window), "settings" => settings}

  defp size({width, height}), do: %{"width" => width, "height" => height}

  defp center(%{"x" => x, "y" => y, "width" => width, "height" => height}), do: %{"x" => x + width / 2, "y" => y + height / 2}

  defp top_edge(%{"x" => x, "y" => y, "width" => width}), do: %{"point" => %{"x" => x + width / 2, "y" => y + 2}}

  # The element with some room around it, on the screen.
  defp region_around(%{"x" => x, "y" => y, "width" => width, "height" => height}) do
    {left, top} = {max(x - 20, 0), max(y - 20, 0)}
    %{"x" => left, "y" => top, "width" => x + width + 20 - left, "height" => y + height + 20 - top}
  end

  ## One call

  defp exercise(%{tool: tool, covers: covers} = call, run) do
    if Enum.any?(covers, &(&1 in run.skip)) do
      IO.puts("SKIP  #{tool}: left out by --skip")
      %{run | outcomes: [%{status: :skip, line: tool, covers: covers} | run.outcomes]}
    else
      case arguments(call.arguments, run.found) do
        {:ok, arguments} -> make(call, arguments, run)
        {:missing, name} -> record(run, call, "#{tool}", ["not called: no earlier call found the #{name} it acts on"], nil)
      end
    end
  end

  defp arguments(build, found) when is_function(build) do
    {:ok, build.(found)}
  rescue
    error in KeyError -> {:missing, error.key}
  end

  defp arguments(arguments, _found), do: {:ok, arguments}

  defp make(call, arguments, run) do
    answers? = expected(call, run.context.capabilities) == :answer
    effect = if answers? and Map.get(run.context, :check_effects, true), do: call.effect
    before = before(effect, run)
    started = System.monotonic_time(:millisecond)
    {refused?, text} = request!(run.socket, length(run.outcomes) + 1, call.tool, arguments)
    elapsed = System.monotonic_time(:millisecond) - started
    answer = decode(text)
    pictures = pictures(answer, arguments, run.context.evidence_directory)
    answered = problems(expected(call, run.context.capabilities), refused?, answer, text)
    seen = %{answer: answer, pictures: pictures, before: before, run: run}
    unseen = if answered == [], do: effect(effect, seen), else: []
    problems = answered ++ unseen ++ Enum.flat_map(pictures, & &1.problems) ++ kept_problems()
    detail = ["      #{first_line(text)}" | Enum.map(pictures, &("      picture: " <> &1.line))]
    run = record(run, call, "#{call.tool} #{Jason.encode!(arguments)}  #{elapsed} ms", problems, detail)
    run = if call.keep && match?([%{bytes: _bytes}], pictures), do: %{run | kept: Map.put(run.kept, call.keep, hd(pictures))}, else: run
    if call.find, do: remember(run, call.find, answer), else: run
  end

  ## What a call must have done

  # What the app shows before the call, for an effect told by the difference.
  defp before({way, locator}, run) when way in [:moved, :scrolled], do: frame_of(run, locator)

  defp before(:picture_changed, run) do
    {false, text} = request!(run.socket, "before", "ui_look", %{"target" => "window"})
    File.read!(Path.join(run.context.evidence_directory, decode(text)["picture"]))
  end

  defp before(_effect, _run), do: nil

  defp effect(nil, _call), do: []
  # An app with no window of its own opens at no size.
  defp effect({sized, nil}, _call) when sized in [:opened, :picture_size], do: []

  defp effect({:size, {width, height}}, %{answer: answer}) do
    if {answer["width"], answer["height"]} == {width, height}, do: [], else: ["asked #{width}x#{height}, and it is #{answer["width"]}x#{answer["height"]}"]
  end

  defp effect({:opened, {width, height}}, %{answer: %{"window" => window}}) do
    if window == %{"width" => width, "height" => height}, do: [], else: ["it opens at #{width}x#{height}, and its window is #{inspect(window)}"]
  end

  defp effect({:picture_size, {width, height} = size}, %{pictures: [%{shows: shown}]}),
    do: if(shown == size, do: [], else: ["the window was made #{width}x#{height}, and its picture shows #{inspect(shown)}"])

  defp effect(:picture_changed, %{pictures: [%{bytes: bytes}], before: before}), do: if(bytes == before, do: ["nothing in the window changed"], else: [])

  defp effect({:moved, locator}, %{before: before, run: run}) do
    seen = settled(run, locator, &(&1["frame"] != before))

    cond do
      before == nil -> ["#{Jason.encode!(locator)} was not found before the call"]
      seen == %{} -> ["#{Jason.encode!(locator)} was not found after the call"]
      seen["frame"] == before -> ["#{Jason.encode!(locator)} did not move: #{inspect(before)}"]
      true -> []
    end
  end

  # What the scroll says it moved is what its row moved.
  defp effect({:scrolled, locator}, %{before: before, answer: %{"moved" => %{"y" => told}}, run: run} = call) do
    with [] <- effect({:moved, locator}, call) do
      moved = before["y"] - frame_of(run, locator)["y"]
      if abs(moved - told) <= 2, do: [], else: ["it says the content moved #{told} px, and #{Jason.encode!(locator)} moved #{moved}"]
    end
  end

  defp effect(:at_edge, %{answer: %{"at_edge" => at_edge} = answer}), do: if(at_edge, do: [], else: ["it stopped before the edge: #{inspect(answer)}"])

  defp effect({:says, locator, start}, %{run: run}) do
    says = &to_string(&1["name"] || &1["text"])
    seen = settled(run, locator, &String.starts_with?(says.(&1), start))

    cond do
      seen == %{} -> ["#{Jason.encode!(locator)} was not found after the call"]
      String.starts_with?(says.(seen), start) -> []
      true -> ["#{Jason.encode!(locator)} says #{inspect(says.(seen))}, not #{inspect(start)}"]
    end
  end

  defp effect({:value, locator, text}, %{run: run}) do
    held = element_of(run, locator)
    if text in [held["value"], held["text"]], do: [], else: ["the field holds #{inspect(held["value"] || held["text"])}, not #{inspect(text)}"]
  end

  # That nothing matches is an empty list, and the words name what was asked for.
  defp effect({:finds_none, asked}, %{answer: answer}) do
    if answer["elements"] == [] and String.contains?(answer["none"] || "", asked), do: [], else: ["it does not say that nothing matches #{asked}: #{inspect(answer)}"]
  end

  # The app that runs is the feed's release, and it was not before.
  defp effect({:updated, versions}, %{answer: answer, run: run}) do
    %{"n" => %{"version" => before}, "n1" => %{"version" => offered}} = run.context.workspace |> Path.join(versions) |> File.read!() |> Jason.decode!()

    cond do
      answer["version"] == before -> ["it runs #{before} still, the release that was installed"]
      answer["version"] != offered -> ["it runs #{inspect(answer["version"])}, and the update is #{offered}"]
      true -> []
    end
  end

  defp effect({:item, name}, %{answer: %{"items" => items}}) do
    names = Enum.map(items, & &1["name"])
    if name in names, do: [], else: ["the menu has no #{inspect(name)}: #{inspect(names)}"]
  end

  defp effect({:darker_than, name}, %{pictures: [%{bytes: _bytes} = picture], run: run}) do
    case run.kept do
      %{^name => lighter} ->
        {light, dark} = {brightness(lighter), brightness(picture)}
        if dark < light - 40, do: [], else: ["its mean brightness is #{dark} of 255, and the #{name} picture's is #{light}"]

      _none ->
        ["no #{name} picture to compare with"]
    end
  end

  defp effect(effect, _call), do: ["no picture or answer to see #{inspect(effect)} in"]

  defp frame_of(run, locator), do: element_of(run, locator)["frame"]

  # The element once it is as due, for the app may settle after a call answers, or as it is at the end.
  defp settled(run, locator, due?, waited \\ 0) do
    seen = element_of(run, locator)

    if (seen != %{} and due?.(seen)) or waited >= @settle_ms do
      seen
    else
      Process.sleep(@settle_poll_ms)
      settled(run, locator, due?, waited + @settle_poll_ms)
    end
  end

  # The element as the app shows it now; an empty map when it shows none.
  defp element_of(run, locator) do
    case request!(run.socket, "effect", "ui_find", locator) do
      {false, text} -> text |> decode() |> Map.get("elements", []) |> List.first(%{})
      {true, _refusal} -> %{}
    end
  end

  # The mean of the picture's red, green and blue, over one pixel in 97.
  defp brightness(%{bytes: bytes}) do
    {:ok, %{rgba: rgba}} = SymphonyElixir.Png.decode(bytes)
    offsets = 0..(div(byte_size(rgba), 4) - 1)//97
    sampled = for offset <- offsets, <<red, green, blue>> = binary_part(rgba, offset * 4, 3), do: red + green + blue
    div(Enum.sum(sampled), 3 * length(sampled))
  end

  # A variant the adapter declares unsupported must answer its gap, whatever the call is for.
  defp expected(%{expected: :answer, covers: covers}, capabilities) do
    if Enum.any?(covers, &match?({:unsupported, _reason}, Capabilities.status(capabilities, &1))), do: :gap, else: :answer
  end

  defp expected(%{expected: {:refused, _words} = refused, covers: [_tool | [_ | _] = variants]}, capabilities) do
    if Enum.any?(variants, &match?({:unsupported, _reason}, Capabilities.status(capabilities, &1))), do: :gap, else: refused
  end

  # A tool that is no use here answers its gap before it reads what is wrong with the call.
  defp expected(%{expected: {:refused, _words} = refused, tool: tool}, capabilities) do
    if match?({:unsupported, _reason}, Capabilities.status(capabilities, tool)), do: {:gap_or, refused}, else: refused
  end

  defp problems(:gap, false, %{"gap" => _tool, "reason" => reason}, _text) when reason != "", do: []
  defp problems(:gap, _refused?, _answer, _text), do: ["the adapter declares it unsupported, and it answered no gap"]
  defp problems({:gap_or, _refused}, false, %{"gap" => _tool}, _text), do: []
  defp problems({:gap_or, refused}, refused?, answer, text), do: problems(refused, refused?, answer, text)
  defp problems(:answer, true, _answer, _text), do: ["it was refused"]
  defp problems(:answer, false, %{"environment_fault" => _fault}, _text), do: ["the host lacks what it needs"]
  defp problems(:answer, false, %{"gap" => _tool}, _text), do: ["it answered a gap the adapter does not declare"]
  defp problems(:answer, false, _answer, _text), do: []
  defp problems({:refused, _words}, false, _answer, _text), do: ["a wrong call was accepted"]

  defp problems({:refused, words}, true, %{"error" => %{"detail" => detail}}, _text) do
    for word <- words, not String.contains?(detail, word), do: "the refusal does not say #{inspect(word)}"
  end

  defp problems({:refused, _words}, true, _answer, text), do: ["the refusal is not a readable message: #{first_line(text)}"]

  defp remember(run, name, %{"elements" => [_ | _] = elements}) do
    element = Enum.find(elements, hd(elements), &("visible" in Map.get(&1, "states", [])))
    %{run | found: Map.put(run.found, name, element)}
  end

  # The menu bar's item whose name starts so: what follows says how the app is.
  defp remember(run, {name, start}, %{"items" => items}) do
    case Enum.find(items, &String.starts_with?(&1["name"] || "", start)) do
      nil -> remember(run, name, %{})
      item -> %{run | found: Map.put(run.found, name, item)}
    end
  end

  defp remember(run, {name, _start}, answer), do: remember(run, name, answer)

  # Not found (its call already failed): a later call that needs it says so.
  defp remember(run, name, _answer), do: %{run | found: Map.delete(run.found, name)}

  defp record(run, call, line, problems, detail) do
    status = if problems == [], do: :pass, else: :fail
    IO.puts(Enum.join(["#{status |> Atom.to_string() |> String.upcase()}  #{line}" | List.wrap(detail) ++ Enum.map(problems, &"      problem: #{&1}")], "\n"))
    %{run | outcomes: [%{status: status, line: Enum.join([line | problems], "; "), covers: call.covers} | run.outcomes]}
  end

  ## Pictures and what the pass keeps

  defp pictures(answer, arguments, directory) when is_map(answer) do
    look = if answer["picture"], do: [{answer, arguments["target"]}], else: []
    view = if picture = get_in(answer, ["view"]), do: [{picture, arguments["look"]}], else: []
    drawn = for path <- List.wrap(answer["pictures"]), do: {%{"picture" => path}, "catalog entry"}
    Enum.map(look ++ view ++ drawn, fn {picture, target} -> picture(picture, target, directory) end)
  end

  defp pictures(_answer, _arguments, _directory), do: []

  defp picture(%{"picture" => path} = answered, target, directory) do
    case File.read(Path.join(directory, path)) do
      {:ok, <<@png_signature, _length::32, "IHDR", width::32, height::32, _rest::binary>> = bytes} ->
        left_out = if answered["not_shown"] in [nil, []], do: "", else: ", leaving out #{Enum.map_join(answered["not_shown"], ", ", &"#{&1["role"]} #{&1["name"]}")}"
        %{line: "#{target}, #{width}x#{height} pixels, #{byte_size(bytes)} bytes, #{path}#{left_out}", problems: size_problems(answered, {width, height}), shows: shows(answered), bytes: bytes}

      {:ok, _bytes} ->
        %{line: "#{target}, #{path}", problems: ["#{path} is no PNG"]}

      {:error, reason} ->
        %{line: "#{target}, #{path}", problems: ["#{path} could not be read: #{:file.format_error(reason)}"]}
    end
  end

  defp picture(answered, target, _directory), do: %{line: "#{target}", problems: ["no picture: #{answered |> Jason.encode!() |> first_line()}"]}

  # The size, in px, of the region a look's picture shows.
  defp shows(%{"frame" => %{"width" => width, "height" => height}}), do: {round(width), round(height)}
  defp shows(_answered), do: nil

  # A look's file holds what its frame and the screen's density say, and its answer says that size.
  defp size_problems(%{"frame" => frame, "pixel_density" => density} = answered, {width, height}) do
    stated = answered["picture_size"]
    due = {frame["width"] * density, frame["height"] * density}
    fits? = abs(elem(due, 0) - width) <= 1 and abs(elem(due, 1) - height) <= 1

    if(stated == size({width, height}), do: [], else: ["the file is #{width}x#{height} pixels, and its answer says #{inspect(stated)}"]) ++
      if fits?, do: [], else: ["the file is #{width}x#{height} pixels, not its frame times the density, #{inspect(due)}"]
  end

  # A catalog entry's picture is drawn with no screen, and says no size.
  defp size_problems(%{"tree" => _tree}, _size), do: ["the look says no frame or no pixel_density"]
  defp size_problems(_drawn, _size), do: []

  # Each picture the call kept must be one Symphony takes onto the ticket: within the ledger's size
  # and a picture's type, as `SymphonyElixir.PhaseSteps.RemoteSink` checks it.
  defp kept_problems do
    receive do
      {:kept, evidence} ->
        for(%{kind: :picture} = kept <- evidence, problem <- kept_problem(kept), do: problem) ++ kept_problems()
    after
      0 -> []
    end
  end

  defp kept_problem(%{path: path, label: label}) do
    with {:ok, bytes} <- File.read(path),
         :ok <- Artifacts.check_bytes("screenshot", bytes, Path.extname(label)) do
      []
    else
      {:error, reason} -> ["the ticket would not keep #{label}: #{inspect(reason)}"]
    end
  end

  ## The summary

  defp summarize(%{outcomes: outcomes, context: context}) do
    by_status = Enum.group_by(outcomes, & &1.status)
    failed = by_status |> Map.get(:fail, []) |> Enum.reverse() |> Enum.map(& &1.line)
    called = outcomes |> Enum.flat_map(& &1.covers) |> MapSet.new()
    uncovered = Enum.reject(Capabilities.declared_tools() -- @symphonys_own, &(&1 in called))
    left_out = by_status |> Map.get(:skip, []) |> Enum.flat_map(& &1.covers) |> Enum.uniq()

    IO.puts("""

    #{length(Map.get(by_status, :pass, []))} passed, #{length(failed)} failed, #{length(Map.get(by_status, :skip, []))} skipped, on the adapter #{context.capabilities.adapter}.
    Tools and variants not called: #{if uncovered == [], do: "none", else: Enum.join(uncovered, ", ")}.
    Left out by --skip: #{if left_out == [], do: "none", else: Enum.join(left_out, ", ")}.
    Pictures, trees and reports: #{context.evidence_directory}
    #{Enum.map_join(failed, "\n", &"FAIL  #{&1}")}
    """)

    %{failed: failed, uncovered: uncovered}
  end

  defp first_line(text) do
    line = text |> String.split("\n", parts: 2) |> hd()
    if String.length(line) > @answer_characters, do: String.slice(line, 0, @answer_characters) <> "…", else: line
  end

  defp decode(text) do
    case Jason.decode(text) do
      {:ok, answer} -> answer
      {:error, _reason} -> nil
    end
  end

  ## The agent's side of the MCP socket

  defp connect!(%{transport: :tcp, tcp_port: port, token: token}) do
    {:ok, socket} = :socket.open(:inet, :stream)
    :ok = :socket.connect(socket, %{family: :inet, addr: {127, 0, 0, 1}, port: port})
    handshake!(socket, token)
  end

  defp connect!(%{transport: :unix, socket_path: path, token: token}) do
    {:ok, socket} = :socket.open(:local, :stream)
    :ok = :socket.connect(socket, %{family: :local, path: path})
    handshake!(socket, token)
  end

  defp handshake!(socket, token) do
    :ok = :socket.send(socket, "symphony-session-token: #{token}\r\n\r\n")
    socket
  end

  defp request!(socket, id, tool, arguments) do
    request = %{"jsonrpc" => "2.0", "id" => id, "method" => "tools/call", "params" => %{"name" => tool, "arguments" => arguments}}
    :ok = :socket.send(socket, Jason.encode!(request) <> "\n")
    %{"result" => %{"content" => [%{"text" => text} | _rest], "isError" => refused?}} = socket |> read_line!([]) |> Jason.decode!()
    {refused?, text}
  end

  defp read_line!(socket, parts) do
    {:ok, data} = :socket.recv(socket)
    parts = [parts | [data]]
    if String.ends_with?(data, "\n"), do: IO.iodata_to_binary(parts), else: read_line!(socket, parts)
  end
end
