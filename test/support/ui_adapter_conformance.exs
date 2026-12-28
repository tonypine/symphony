defmodule SymphonyElixir.UiAdapterConformance do
  @moduledoc """
  The UI driver conformance cases, written against the protocol through
  `SymphonyElixir.UiDriver.Session`, the client the QA tools use. `test/ui_adapters/conformance`
  runs them against a real adapter (`mix ui_adapters.conformance <adapter>`); the ordinary test
  run runs them against the fake adapter's fixture app.

  Every adapter's fixture provides the same app (see
  `SymphonyElixir.UiDriver.FakeAdapter.FixtureApp`): at the `home` view a button Save (test id
  `save`), a textbox Name (`name`), a text `status` reading Ready, then Saved once Save is
  clicked, a list `items` of Item 1 to Item 30 taller than the view, and a button Hang (`hang`)
  that blocks the app for longer than two seconds; and an `other` view. A web fixture marks its
  elements with `data-cy`. A fixture whose adapter declares `ui_install` names a `build`, and one
  whose adapter declares `ui_open.catalog` names a `catalog_entry` (`component`, `state`). A
  fixture may also name a `request` its app makes once started (`method`, `path`), which
  `ui_requests` must list, a `move` it makes once started (`method`, `path`, the `body` it sends),
  which `ui_requests` must list with that body, and the test id the catalog entry shows
  (`catalog_shows`).

  A fixture whose adapter declares `ui_install.feed` names an `update`: the `build` installed (the
  release N, version `from`), the `feed` build served to its updater (N+1, version `to`), and the
  test ids of the button that checks for updates (`check`), the text that tells what the check
  found (`status`: `Update: up to date`, `Update: forbidden`) and the text showing the version
  (`version`).

  A fixture whose adapter declares the web's tools names them on its home view: `files`, the test
  ids of a file input (`input`), optionally of a drop zone (`drop`), and of the text naming the
  files last given (`shows`: `Attached: <name> (<size> bytes)`, comma separated); `dialog`, the
  test ids of a button that opens a confirm dialog (`opens`), which once accepted opens an alert,
  and of the text telling the confirm's answer
  (`shows`: `Answer: confirmed` or `Answer: cancelled`); `select`, the test id of a select
  (`target`), the label of one of its options (`option`) and that option's `value`; and
  `tab_link`, the test id of a link that opens the `other` view in a new tab; and `motion`, the
  test id of a text reading `Motion: reduced` while the page is asked for reduced motion and
  `Motion: full` otherwise.

  A fixture may name a `rebuilt` button, the test id of one the app builds again at each click,
  named `Rebuilt 0`, then `Rebuilt 1` and so on; and what a click `opens`: a `menu` (the `button`
  that opens it, and the `item` picked, which `status` then reads) and a `modal`
  dialog that keeps the app to itself (the `button` that opens it, and the button that
  `answers` it).

  Every fixture names its `choices`: controls that hold a choice, each with its locator (`control`), what
  it `shows` at the start, and, for one that takes another, how it is picked (`select`, an option's
  label, or the `clicks` in order) and what it reads `then`.

  A fixture names its `optional_fields`: elements of its home view, each with its locator (`element`) and
  what it `says` of the element model's optional fields (`url`, `opens_new_tab`, `placeholder`), none of
  the others.

  A fixture whose app has a page longer than its window names it, `long_page`: its `location`, and the test
  id of the text at its `end`.

  A browser's fixture names a link of its home view to a page outside the app that does not load,
  `failing_link`: the `link`'s test id, and the `url` it leads to.

  Every fixture names `places`, as a product's manifest does (`ui.<platform>.places`): `home`, `other`
  proved by what only it shows, and `saved`, recorded steps that open `home` and click Save. A fixture
  whose app reads its requests from a file (`target.qa_root.open_request`) names two it knows: an
  `open_request` that shows the `other` view and a `missing_request` it refuses.

  Every fixture holds a crowd: a container (test id `crowd`) of more than 1,000 lines, flat or
  in a group of their own (macOS: XCTest keeps 1,000 children of one element), and a button
  Collapse crowd that reads Expand crowd once clicked. A fixture names `crowd_pad` when the
  crowd is on one of its `window_pads` rather than its home view.

  Each case raises `ExUnit.AssertionError` when the adapter does not conform.
  """

  import ExUnit.Assertions

  alias SymphonyElixir.RepoManifest.Places
  alias SymphonyElixir.UiDriver.{Adapter, Capabilities, Element, NearestNames, PlaceCheck, PlaceOpening}
  alias SymphonyElixir.UiDriver.{Protocol, Session}

  @call_timeout_ms 30_000
  @bounded_timeout_ms 2_000
  @place_shown_within_ms 15_000
  # The web fixture's hang starts on the page's next task, so a look right after the click can beat it.
  @hang_start_ms 300
  @find_bound_ms div(@call_timeout_ms, 6)
  @settle_ms 5_000
  @follow_timeout_ms 90_000
  @drag_steps 10

  # Driven through the update flow in ui_update_feed's own case, not one by one in a group run.
  @flow_tools ~w(ui_update_feed ui_install.feed ui_relaunch.follow_update)
  # Tools a lone request cannot show working (a dialog must be opened first, a tab or a page in
  # the history made): a group run drives their own case.
  @driven_in_group ~w(ui_dialog ui_tabs ui_open.back ui_appearance.reduced_motion)
  @file_content "conformance file\n"

  @type context :: %{
          required(:adapter) => String.t(),
          required(:platform) => String.t(),
          required(:connect) => Session.connect(),
          required(:fixture) => map(),
          required(:capabilities) => Capabilities.t(),
          required(:evidence_directory) => Path.t(),
          optional(:adapter_holder) => pid(),
          # How long `places/1` waits for a place's proof, for a case whose adapter never shows it.
          optional(:place_shown_within_ms) => pos_integer()
        }

  @doc "The context `mix ui_adapters.conformance` hands the suite through the environment."
  def context_from_environment do
    adapter = System.get_env("UI_ADAPTER") || raise "run the conformance suite with mix ui_adapters.conformance <adapter>"
    folder = System.fetch_env!("UI_ADAPTER_DIRECTORY")
    {:ok, fixture} = Adapter.fixture(folder, System.get_env("UI_ADAPTER_FIXTURE", Adapter.default_fixture()))
    {:ok, capabilities} = Capabilities.load(Adapter.capabilities_path(folder))
    # The adapter's temporary folder is the one the suite was started with, as in production: what it makes there
    # is its own to remove, and what it left is looked for after the suite (adapters/macos-appium/bin/leftovers.mjs).
    kept_tmp_dir = Application.fetch_env!(:symphony_elixir, :kept_tmp_dir)
    evidence_directory = Path.join(kept_tmp_dir, "ui-conformance-#{adapter}-#{System.pid()}-#{System.unique_integer([:positive])}")
    # An adapter keeps its own logs only when adapter-logs is there (adapters/README.md).
    File.mkdir_p!(Path.join(evidence_directory, "adapter-logs"))

    %{
      adapter: adapter,
      platform: Adapter.platform(adapter),
      connect: Adapter.connect(folder, evidence_directory, kept_tmp_dir),
      fixture: fixture,
      capabilities: capabilities,
      evidence_directory: evidence_directory
    }
  end

  @doc """
  The context with one adapter process its cases share: `with_session/2` hands each case that
  process, so the servers the adapter starts (WebDriverAgentMac and Appium, an emulator's Appium)
  start once a module, not once a case, while each case starts its own app session on it (`start`
  and `stop`). A case that fails, or whose `stop` fails, closes the process, and the next case gets a
  new one, so a case's failure never reaches the next. `close_adapter/1` closes it.
  """
  @spec share_adapter(context()) :: context()
  def share_adapter(context) do
    {:ok, holder} = Agent.start(fn -> nil end)
    Map.put(context, :adapter_holder, holder)
  end

  @doc "Closes the adapter process `share_adapter/1` shared, if one is open."
  @spec close_adapter(context()) :: :ok
  def close_adapter(%{adapter_holder: holder}) do
    discard(%{adapter_holder: holder})
    Agent.stop(holder)
  end

  @doc """
  Runs `fun` with a session on the context's adapter: the shared one (`share_adapter/1`), or a new
  one closed after. The app is stopped after `fun`, whatever it did.
  """
  @spec with_session(context(), (pid() -> term())) :: term()
  def with_session(context, fun) do
    session = checkout(context)

    try do
      fun.(session)
    rescue
      exception ->
        discard(context)
        reraise exception, __STACKTRACE__
    after
      if Process.alive?(session), do: stop_or_discard(context, session)
      release(context, session)
    end
  end

  # The shared session, opened in the holder (its owner, which outlives every case), or a new one.
  defp checkout(%{adapter_holder: holder} = context) do
    opened!(context, Agent.get_and_update(holder, &live_or_opened(&1, context.connect), :infinity))
  end

  defp checkout(context), do: opened!(context, Session.open(context.connect))

  defp live_or_opened(session, connect) do
    if session && Process.alive?(session) do
      {{:ok, session}, session}
    else
      case Session.open(connect) do
        {:ok, opened} -> {{:ok, opened}, opened}
        error -> {error, nil}
      end
    end
  end

  defp opened!(context, opened) do
    assert {:ok, session} = opened, "the adapter did not open a session"
    assert Session.hello(session).adapter == context.adapter
    session
  end

  defp release(%{adapter_holder: _holder}, _session), do: :ok
  defp release(_context, session), do: Session.close(session)

  defp discard(%{adapter_holder: holder}) do
    Agent.update(holder, fn session -> session && Session.close(session) && nil end, :infinity)
  end

  defp discard(_context), do: :ok

  defp stop_or_discard(context, session) do
    case Session.call(session, "stop", %{}, @call_timeout_ms) do
      {:ok, _stopped} -> :ok
      _failed -> discard(context)
    end
  end

  @doc """
  A find within one container reaches the element after more than 1,000 siblings, through the
  platform's own query, and a click on it lands: the crowd's button is found by role and name
  within the crowd, clicked, and then found reading Expand crowd. It guards a platform whose
  query sees a bounded number of one element's children: Android, and the fake with
  `crowd_limit`. The web's query has no such bound, and macOS's lines sit in a group of their
  own, under XCTest's 1,000 children (adapters/macos-appium/README.md).
  """
  def crowd(context) do
    in_crowd_app(context, fn session ->
      crowd = settle_value!(fn -> found_one(session, %{"test_id" => "crowd"}) end, "the fixture shows no crowd")
      button = find!(session, %{"role" => "button", "name" => "Collapse crowd", "within" => crowd.handle})
      call!(session, "click", %{"target" => %{"handle" => button.handle}})

      settle!(
        fn -> found_one(session, %{"role" => "button", "name" => "Expand crowd", "within" => crowd.handle}) != nil end,
        "the crowd's button still reads Collapse crowd"
      )
    end)
  end

  @doc """
  A broad find is bounded: every text in the crowd matches, and the find describes the first
  `Protocol.find_limit/0` of them, says `more`, and answers within a sixth of a call's bound, so
  `ui_wait_for` polls a broad locator many times before its deadline; an adapter that declares
  `ui_find` slow (its `max_ms`, a gap) is held to that instead. The time is the one find call
  alone, printed for the run's log; the adapter's stage log has its calls (macOS).
  """
  def find_limit(context) do
    bound_ms = Capabilities.max_ms(context.capabilities, "ui_find") || @find_bound_ms

    in_crowd_app(context, fn session ->
      crowd = settle_value!(fn -> found_one(session, %{"test_id" => "crowd"}) end, "the fixture shows no crowd")
      started = System.monotonic_time(:millisecond)
      result = Session.call(session, "find", %{"role" => "text", "within" => crowd.handle}, max(@call_timeout_ms, bound_ms + @find_bound_ms))
      elapsed = System.monotonic_time(:millisecond) - started
      described = if match?({:ok, %{"elements" => _elements}}, result), do: length(elem(result, 1)["elements"]), else: 0
      per_element = if described > 0, do: "#{div(elapsed, described)} ms per element", else: "no element described"
      IO.puts("find_limit: a find of the crowd's lines answered in #{elapsed} ms, #{per_element} (bound #{bound_ms} ms)")
      assert match?({:ok, %{"elements" => _elements}}, result), "a find of the crowd's lines failed: #{inspect(result)}"
      {:ok, %{"elements" => elements} = found} = result
      assert length(elements) == Protocol.find_limit(), "a find of the crowd's lines described #{length(elements)} of them"
      assert found["more"] == true, "a find of the crowd's lines did not say more matched"
      assert elapsed < bound_ms, "a find of the crowd's lines took #{elapsed} ms"
    end)
  end

  defp in_crowd_app(%{fixture: %{"crowd_pad" => pad}} = context, fun) do
    with_session(context, fn session ->
      start!(session, context, context.fixture["window_pads"][pad])
      fun.(session)
      :ok
    end)
  end

  defp in_crowd_app(context, fun), do: with_app(context, fun)

  @doc """
  A find matches a name and a test id exactly: the whole one, case-sensitive. A text is contained in the element's,
  in any case, and only with `whole_text_only` the whole one; one no element has is looked for in the names: Save is found by its name and never by a part of it,
  status by its text and by a part of it.
  """
  def exact_match(context) do
    with_app(context, fn session ->
      assert find!(session, %{"role" => "button", "name" => "Save"}).test_id == "save"
      assert find!(session, %{"text" => "Ready"}).test_id == "status"
      # A button's words are its name and its text.
      assert find!(session, %{"role" => "button", "text" => "Save"}).test_id == "save"

      for part <- ["Read", "ready", " EAD "] do
        assert find!(session, %{"text" => part}).test_id == "status", "status, which says Ready, was not found by the text #{inspect(part)}"
        assert find!(session, %{"role" => "text", "text" => part}).test_id == "status"
      end

      # A field has a name and no text: its words, asked for as a text, are its name's.
      for part <- ["Name", "nam"], do: assert(find!(session, %{"role" => "textbox", "text" => part}).test_id == "name", "Name was not found by the text #{inspect(part)}")

      # The whole text comes before the longer ones that contain it (Item 10).
      assert find!(session, %{"text" => "item 1"}) |> text_or_name() == "Item 1"
      assert find!(session, %{"text" => "Ready", "whole_text_only" => true}).test_id == "status"

      for locator <- [
            %{"text" => "Read", "whole_text_only" => true},
            %{"text" => "ready", "whole_text_only" => true},
            %{"role" => "textbox", "text" => "Name", "whole_text_only" => true},
            %{"name" => "save"},
            %{"name" => "Sav"},
            %{"role" => "button", "name" => "SAVE"},
            %{"test_id" => "sav"}
          ] do
        assert match?({:error, %{code: :not_found}}, Session.call(session, "find", locator, @call_timeout_ms)),
               "find #{inspect(locator)} matched: a find matches the whole value, case-sensitive"
      end
    end)
  end

  @doc """
  Every place of the fixture opens by name, from another one, and its proof is its own: by a location,
  a request or recorded steps, the answer is the place's name once it shows, and `showing` tells which
  one is open.
  """
  def places(context) do
    with_app(context, fn session ->
      places = fixture_places(context)
      shown_within_ms = Map.get(context, :place_shown_within_ms, @place_shown_within_ms)

      app = %{
        open: &PlaceOpening.open(&1, driven(session, places, nil, shown_within_ms), &2),
        holding: &PlaceOpening.holding(driven(session, places, &1, shown_within_ms), &2)
      }

      {outcomes, nil} = PlaceCheck.run(~w(home other saved), places, app, nil)
      assert Enum.map(outcomes, &{&1.place, &1.problem}) == for(name <- ~w(home other saved), do: {name, nil})

      for name <- ~w(other home) do
        destination = Places.example(places[name])
        assert {{:ok, %{"place" => ^name}}, nil} = PlaceOpening.open(destination, driven(session, places), nil)
      end

      assert {{:ok, %{"place" => "other"}}, nil} = PlaceOpening.open(Places.example(places["other"]), driven(session, places), nil)
      assert {{:ok, [%{"place" => "other"}]}, nil} = PlaceOpening.showing(driven(session, places), nil)
    end)

    :ok
  end

  @doc """
  A place whose way worked and whose proof never shows is `place_not_shown`, naming what was expected
  and the place that shows; one whose steps click what is not there fails as that step did.
  """
  def place_not_shown(context) do
    with_app(context, fn session ->
      places = fixture_places(context)
      proof = %{"test_id" => "nowhere"}
      nowhere = %{places["other"] | name: "nowhere", proof: proof}
      places = Map.put(places, "nowhere", nowhere)

      assert {{:error, "place_not_shown", detail}, nil} = PlaceOpening.open(Places.example(nowhere), driven(session, places, nil, 1_000), nil)
      assert detail =~ ~s(expected the element {"test_id":"nowhere"}) and detail =~ "The app is on `other`", "the failure does not say what was expected and what shows: #{detail}"

      unreachable = %{places["saved"] | name: "unreachable", open: %{"steps" => [%{"open" => "other"}, %{"click" => proof}]}}
      assert {{:error, "not_found", detail}, nil} = PlaceOpening.open(Places.example(unreachable), driven(session, places, nil, 1_000), nil)
      assert detail =~ "step 2" and detail =~ "nowhere", "the failure does not name its step: #{detail}"
    end)

    :ok
  end

  @doc """
  A name nothing matches is answered with the names on the screen most like it, from the tree `look`
  gives: the fixture's Save for a name one letter off, with its role and its test id.
  """
  def nearest_names(context) do
    with_app(context, fn session ->
      tree = call!(session, "look", %{"target" => "window"})["tree"]
      nearest = NearestNames.nearest(%{"name" => "Savee"}, tree)
      assert %{"role" => "button", "name" => "Save", "test_id" => "save"} in nearest, "Save is not among the names nearest to Savee: #{inspect(nearest)}"
      assert length(nearest) <= 5
      assert NearestNames.describe(%{"name" => "other"}, tree, fixture_places(context)) =~ "It names the place `other`"
    end)

    :ok
  end

  @doc """
  An action says whether the screen changed after it: a click on Save, which sets the status, and the
  same click again, which sets it to what it was; typing in the field that has the focus; and a click on
  each control whose change the app's structure does not hold (the fixture's `unsaid`).
  """
  def tells_changes(context) do
    with_app(context, fn session ->
      save = %{"target" => %{"handle" => find!(session, %{"test_id" => "save"}).handle}}
      assert call!(session, "click", save) == %{"changed" => true}
      # What the click set goes on being drawn a moment.
      settle!(fn -> call!(session, "click", save) == %{"changed" => false} end, "a click that changes nothing never answered that nothing changed")
      name = find!(session, %{"test_id" => "name"})
      assert call!(session, "type", %{"target" => %{"handle" => name.handle}, "text" => "Ada"}) == %{"changed" => true}
      assert call!(session, "type", %{"text" => "b"}) == %{"changed" => true}, "typing in the focused field"
      # The field's caret blinks on: what changes by itself is no change the click made.
      click = fn test_id -> call!(session, "click", %{"target" => %{"handle" => find!(session, %{"test_id" => test_id}).handle}}) end
      # Out of the field, where the click on Save takes the focus.
      click.("save")
      refute click.("save") == %{"changed" => true}, "a click that changes nothing beside a blinking caret answered that the screen changed"

      for test_id <- List.wrap(context.fixture["unsaid"]) do
        assert click.(test_id) == %{"changed" => true}, "a click on #{test_id}"
      end
    end)

    :ok
  end

  @doc """
  An element says each optional field it has, and no other, whichever call describes it: a find, a read and
  a look (the fixture's `optional_fields`).
  """
  def optional_fields(context) do
    with_app(context, fn session ->
      Enum.each(context.fixture["optional_fields"] || [], &assert_optional_fields(session, &1))
    end)

    :ok
  end

  defp assert_optional_fields(session, %{"element" => locator, "says" => said}) do
    %{"elements" => [found]} = call!(session, "find", locator)
    %{"element" => read} = call!(session, "read", %{"handle" => found["handle"]})
    %{"tree" => looked} = call!(session, "look", %{"target" => "window", "within" => found["handle"], "depth" => 1})

    for {answered_by, element} <- [find: found, read: read, look: looked],
        do: assert(Map.take(element, ~w(url opens_new_tab placeholder)) == said, "#{answered_by} describes #{inspect(locator)} as #{inspect(element)}")
  end

  @doc """
  A click that takes a browser's tab out of the app, to a page that fails to load, says so with the address
  (the fixture's `failing_link`), and back says the app's page it returns to.
  """
  def page_led_to(context) do
    with_app(context, fn session ->
      if failing = context.fixture["failing_link"] do
        link = find!(session, %{"test_id" => failing["link"]})
        answer = call!(session, "click", %{"target" => %{"handle" => link.handle}})
        led_to = answer["page"] || %{}
        assert led_to["url"] == failing["url"] and led_to["outside_app"] == true and is_binary(led_to["error"]), "a click on a link that fails to load answered #{inspect(answer)}"
        shown = call!(session, "status", %{})["page"]
        assert Map.take(shown || %{}, ~w(url error)) == Map.take(led_to, ~w(url error)), "status on the page that failed to load answered the page #{inspect(shown)}"
        back = call!(session, "open", %{"back" => true})
        landed_on = back["page"] || %{}
        assert is_binary(landed_on["url"]) and not is_map_key(landed_on, "error") and not is_map_key(landed_on, "outside_app"), "back from a page that failed answered #{inspect(back)}"
        find!(session, %{"test_id" => failing["link"]})
      end
    end)

    :ok
  end

  @doc "A scroll with no target scrolls the page: to its bottom, where the end of the fixture's `long_page` shows, to its top, and by px."
  def page_scroll(context) do
    with_app(context, fn session ->
      if long_page = context.fixture["long_page"], do: assert_page_scrolls(session, long_page)
    end)

    :ok
  end

  defp assert_page_scrolls(session, %{"location" => location, "end" => page_end}) do
    call!(session, "open", %{"location" => location})
    end_states = fn -> find!(session, %{"test_id" => page_end}).states end
    end_shows? = fn -> :visible in end_states.() end
    assert :out_of_view in end_states.(), "the end of the long page, below the fold, is not out_of_view: #{inspect(end_states.())}"
    refute end_shows?.(), "the end of the long page shows before any scroll"
    assert %{"at_edge" => true} = call!(session, "scroll", %{"to" => "bottom"})
    assert end_shows?.(), "the end of the page does not show after a scroll of the page to its bottom"
    call!(session, "scroll", %{"to" => "top"})
    refute end_shows?.(), "the end of the page still shows after a scroll of the page to its top"
    assert %{"moved" => %{"y" => 100}} = call!(session, "scroll", %{"by" => %{"y" => 100}})
  end

  defp fixture_places(context), do: Map.new(context.fixture["places"], fn {name, place} -> {name, Places.from_document(name, place)} end)

  defp driven(session, places, known \\ nil, shown_within_ms \\ @place_shown_within_ms) do
    request = fn method, params, state ->
      case Session.call(session, method, params, @call_timeout_ms) do
        {:ok, result} -> {{:ok, result}, state}
        {:error, error} -> {{:error, Atom.to_string(error.code), error.detail}, state}
      end
    end

    %{places: places, request: request, known: known, shown_within_ms: shown_within_ms}
  end

  @doc "The groups after core, in the order the suite runs them."
  def groups, do: Protocol.groups() -- ["core"]

  @doc "The core verbs on the home view, from `start` to `stop`."
  def core_verbs(context) do
    with_session(context, fn session ->
      assert Session.hello(session).capabilities == context.capabilities, "hello's capabilities differ from capabilities.json"
      assert %{"state" => "running"} = start!(session, context, context.fixture["target"])
      call!(session, "open", %{"location" => context.fixture["views"]["home"]})

      look = call!(session, "look", %{"target" => "window"})
      assert File.regular?(Path.join(context.evidence_directory, look["picture"])), "look's picture is not under UI_EVIDENCE_DIR"
      element!(look["tree"])

      save = find!(session, %{"test_id" => "save"})
      assert {save.role, save.name, save.test_id} == {:button, "Save", "save"}
      assert find!(session, %{"role" => "button", "name" => "Save"}).role == :button

      status = find!(session, %{"test_id" => "status"})
      assert read!(session, status).text == "Ready"
      call!(session, "click", %{"target" => %{"handle" => save.handle}})

      settle!(fn -> read!(session, status).text == "Saved" end, "status never read Saved after Save was clicked", fn ->
        click_diagnosis(session, context, save, status)
      end)

      name = find!(session, %{"test_id" => "name"})
      call!(session, "type", %{"target" => %{"handle" => name.handle}, "text" => "Ada", "replace" => true})
      settle!(fn -> read!(session, name).value == "Ada" end, "Name never held the typed text")
      assert found_one(session, %{"role" => "textbox", "name" => "Name"}), "Name was not found by its name once typed into"
      assert found_one(session, %{"role" => "textbox", "name" => "Ada"}) == nil, "Name was found by its typed text as its name"

      # An adapter that answers what has the focus names the element that has it.
      with %{"focused" => focused} <- call!(session, "key", %{"key" => "Tab"}) do
        assert %{"handle" => handle, "states" => states} = focused, "Tab in Name left the focus on nothing"
        assert "focused" in states and handle != name.handle, "Tab in Name left the focus on #{inspect(focused)}"
      end

      items = find!(session, %{"test_id" => "items"})
      # Gone is no visible match (ui_wait_for absent): a row in the tree, scrolled out of the list's
      # view, is found and not visible.
      refute :visible in find!(session, %{"name" => "Item 30"}).states, "Item 30, below the list's view, was found visible"
      assert_find_and_look_agree(session, items, "Item 1")
      assert_find_and_look_agree(session, items, "Item 30")
      scrolled = call!(session, "scroll", %{"target" => %{"handle" => items.handle}, "by" => %{"y" => 200}})
      assert get_in(scrolled, ["moved", "y"]) > 0, "a scroll of the list down answered no distance moved: #{inspect(scrolled)}"
      last = find!(session, %{"name" => "Item 30"})
      call!(session, "scroll", %{"reveal" => last.handle})
      settle!(fn -> :visible in read!(session, last).states end, "Item 30 was not shown after scrolling to it")
      assert element!(call!(session, "look", %{"target" => "window", "within" => items.handle})["tree"]).role == :list
      assert find!(session, %{"name" => "Item 30", "within" => items.handle}).name == "Item 30"

      assert {:error, %{code: :not_found}} = Session.call(session, "find", %{"name" => "Save", "within" => items.handle}, @call_timeout_ms),
             "a find within the list matched Save, outside it"

      assert %{"state" => "running"} = call!(session, "status", %{})
      assert %{"state" => "stopped"} = call!(session, "stop", %{})
      :ok
    end)
  end

  @doc """
  A web adapter reads test ids from the target's `test_id_attribute`: with `data-cy` it finds the
  fixture's Save by test id; with the default attribute it finds nothing. Other platforms have one
  test id attribute, checked by the core verbs.
  """
  def test_id_attribute(%{platform: "web"} = context) do
    target = Map.put(context.fixture["target"], "test_id_attribute", "data-cy")

    with_app(context, target, fn session ->
      assert find!(session, %{"test_id" => "save"}).test_id == "save"
    end)

    with_app(context, Map.delete(target, "test_id_attribute"), fn session ->
      assert {:error, %{code: :not_found}} = Session.call(session, "find", %{"test_id" => "save"}, @call_timeout_ms)
    end)
  end

  def test_id_attribute(_context), do: :ok

  @doc "Every tool of one group: what the adapter supports works, what it declares unsupported answers `gap`."
  def group(context, group) do
    with_app(context, fn session ->
      for tool <- Capabilities.group_tools(group), do: exercise_in_group(session, context, tool)
    end)
  end

  defp conform(session, context, tool) do
    result = exercise(session, context, tool)

    case Capabilities.status(context.capabilities, tool) do
      {:unsupported, _reason} -> assert_gap(tool, result)
      status -> check(tool, status, ok!(tool, result), context)
    end
  end

  defp exercise_in_group(session, context, tool) do
    if supported?(context, tool), do: exercise_supported(session, context, tool), else: conform(session, context, tool)
  end

  defp exercise_supported(_session, _context, tool) when tool in @flow_tools, do: :ok
  defp exercise_supported(session, context, tool) when tool in @driven_in_group, do: tool_works(session, context, tool)

  # A menu item, once its menu closed, is gone from the same view: stale, as a handle of an earlier
  # view is, on every platform.
  defp exercise_supported(session, context, "ui_context_menu") do
    result = ok!("ui_context_menu", exercise(session, context, "ui_context_menu"))
    check("ui_context_menu", Capabilities.status(context.capabilities, "ui_context_menu"), result, context)
    close_menu(session)
    [item | _others] = result["items"]
    # A menu closes on its own time after Escape.
    settle!(
      fn -> match?({:error, %{code: :stale}}, Session.call(session, "read", %{"handle" => item["handle"]}, @call_timeout_ms)) end,
      "a menu item read after its menu closed was never stale"
    )
  end

  defp exercise_supported(session, context, "ui_upload"), do: tool_works(session, context, "ui_upload")

  defp exercise_supported(session, context, "ui_scroll.edge") do
    conform(session, context, "ui_scroll.edge")
    scroll_to_top(session)
  end

  defp exercise_supported(session, context, tool), do: conform(session, context, tool)

  defp supported?(context, tool), do: not match?({:unsupported, _reason}, Capabilities.status(context.capabilities, tool))

  # The menu context_menu opens stays open for an item to be pressed; it is closed as a person
  # closes it, so the group's next tool finds the view and not the menu, which on Android hides
  # the window behind it.
  defp close_menu(session), do: call!(session, "key", %{"key" => "Escape"})

  # An edge scroll leaves the list at its bottom, where a scroll by lines down moves nothing; it is
  # scrolled back up, so the group's next tool finds the list as its own case does.
  defp scroll_to_top(session) do
    result = call!(session, "scroll", %{"target" => items_target(session), "to" => "top"})
    assert result["at_edge"] == true, "the scroll to the top never reached it: #{inspect(result)}"
    assert get_in(result, ["visible", "first"]) == "Item 1", "the list's first row shown is not Item 1: #{inspect(result)}"
  end

  @doc "The tools whose adapters answer them since the QA tools of the old drivers retired: each has its own case."
  def tool_cases do
    ~w(ui_install ui_update_feed ui_requests ui_catalog_list ui_catalog_draw ui_open.catalog ui_open.request ui_look.window ui_look.screen ui_look.crop ui_scroll.edge ui_scroll.lines ui_drag
       ui_upload ui_upload.downloads ui_dialog ui_select ui_tabs ui_open.back ui_appearance.reduced_motion)
  end

  @doc """
  One tool's own case: declared unsupported, it answers `gap`; otherwise it does what the tool
  says, beyond answering in shape.
  """
  def tool_case(context, tool) do
    with_app(context, fn session ->
      case Capabilities.status(context.capabilities, tool) do
        {:unsupported, _reason} -> assert_gap(tool, exercise(session, context, tool))
        _supported_or_limited -> tool_works(session, context, tool)
      end
    end)
  end

  defp tool_works(session, context, "ui_install") do
    assert ok!("ui_install", exercise(session, context, "ui_install"))["installed"] == context.fixture["build"]
    assert %{"state" => "running"} = call!(session, "status", %{})
    call!(session, "open", %{"location" => context.fixture["views"]["home"]})
    assert find!(session, %{"test_id" => "save"}).name == "Save", "the installed build does not show the fixture app"
  end

  defp tool_works(session, context, "ui_update_feed") do
    update = context.fixture["update"] || flunk("the fixture names no update, so the update flow cannot run")
    installed = call!(session, "install", %{"build" => update["build"], "feed" => update["feed"]})
    assert installed["installed"] == update["build"] and installed["feed"]["url"] =~ "http", "install with a feed did not answer the feed: #{inspect(installed)}"
    assert_version(session, context, update["from"])

    assert call!(session, "update_feed", %{"mode" => "none"})["mode"] == "none"
    check_update(session, update, "Update: up to date")
    assert Enum.any?(call!(session, "update_feed", %{})["requests"], &(&1["status"] == 200)), "the app's check never reached the feed"

    assert {:error, %{code: :timeout}} = Session.call(session, "relaunch", %{"follow_update" => true, "wait_seconds" => 2}, @call_timeout_ms),
           "an app that is up to date asked for a relaunch"

    assert_version(session, context, update["from"])

    assert call!(session, "update_feed", %{"mode" => "forbidden"})["mode"] == "forbidden"
    check_update(session, update, "Update: forbidden")
    assert Enum.any?(call!(session, "update_feed", %{})["requests"], &(&1["status"] == 403)), "the feed never answered the app 403"

    assert call!(session, "update_feed", %{"mode" => "publish"})["mode"] == "publish"
    click_test_id!(session, update["check"])

    followed =
      case Session.call(session, "relaunch", %{"follow_update" => true, "wait_seconds" => 60}, @follow_timeout_ms) do
        {:ok, result} -> result
        {:error, error} -> flunk("the app never asked for a relaunch after its update: #{inspect(error)}")
      end

    assert %{"state" => "running", "version" => version} = followed
    assert version == update["to"], "the relaunched app is #{inspect(version)}, not the feed's #{update["to"]}"
    assert_version(session, context, update["to"])
  end

  defp tool_works(session, context, "ui_requests") do
    case context.fixture["request"] do
      nil ->
        assert is_list(ok!("ui_requests", exercise(session, context, "ui_requests"))["requests"])

      %{"method" => method, "path" => path} ->
        narrowed = %{"method" => String.downcase(method), "path" => path}
        first = settle_value!(fn -> taken(call!(session, "requests", narrowed)) end, "the app's #{method} #{path} is not among its requests")
        assert is_integer(first["dropped"]) and is_integer(first["root"]), "requests answered no dropped or root: #{inspect(first)}"

        assert Enum.all?(first["requests"], &(&1["method"] == method and URI.parse(&1["url"]).path == path)),
               "requests narrowed to #{method} #{path} answered others: #{inspect(first["requests"])}"

        again = call!(session, "requests", narrowed)["requests"]
        assert Enum.all?(again, &(&1 not in first["requests"])), "a second call answered requests the first had returned: #{inspect(again)}"
        assert call!(session, "requests", %{"method" => "NOPE"})["requests"] == [], "requests narrowed to a method no request has answered some"

        assert {:error, %{code: :invalid_params}} = Session.call(session, "requests", %{"root" => first["root"] + 1}, @call_timeout_ms),
               "a root the session never started was read"

        if move = context.fixture["move"], do: move_sent!(session, move)
    end
  end

  defp tool_works(session, context, "ui_catalog_list") do
    entries = ok!("ui_catalog_list", exercise(session, context, "ui_catalog_list"))["entries"]
    assert entries != [], "the fixture's catalog is empty"

    with %{"component" => component, "state" => state} <- context.fixture["catalog_entry"] do
      assert Enum.any?(entries, &(&1["component"] == component and state in &1["states"])), "#{component} in #{state} is not in the catalog: #{inspect(entries)}"
    end
  end

  defp tool_works(session, context, "ui_open.catalog") do
    assert ok!("ui_open.catalog", exercise(session, context, "ui_open.catalog")) == %{}

    with test_id when is_binary(test_id) <- context.fixture["catalog_shows"] do
      {"open", first} = request(session, context, "ui_open.catalog")
      process = shown_by(session, test_id, first)
      %{"states" => states} = Enum.find(call!(session, "catalog_list", %{})["entries"], &(&1["component"] == first["component"]))
      second = %{first | "state" => Enum.find(states, &(&1 != first["state"])), "appearance" => "light"}
      assert call!(session, "open", second) == %{}
      assert shown_by(session, test_id, second) == process, "the gallery was started again for its second entry"
    end
  end

  defp tool_works(session, context, "ui_catalog_draw") do
    {"catalog_draw", %{"entries" => [entry]} = params} = request(session, context, "ui_catalog_draw")
    missing = %{"component" => "NoSuchComponent", "state" => "default", "appearance" => "dark"}
    listed = %{params | "entries" => [entry, missing, %{entry | "appearance" => "light"}]}

    assert [%{"pictures" => dark}, not_drawn, %{"pictures" => light}] = ok!("ui_catalog_draw", Session.call(session, "catalog_draw", listed, @call_timeout_ms))["drawn"]
    Enum.each(dark ++ light, &assert_file(context, &1))
    assert %{"error" => %{"code" => "not_found"}} = not_drawn, "an entry the catalog lacks was drawn: #{inspect(not_drawn)}"
  end

  defp tool_works(session, context, "ui_look.crop") do
    whole = call!(session, "look", %{"target" => "window"})
    cropped = ok!("ui_look.crop", exercise(session, context, "ui_look.crop"))
    assert_file(context, cropped["picture"])
    {crop_size, whole_size} = {cropped["picture_size"], whole["picture_size"]}
    assert crop_size["width"] < whole_size["width"] and crop_size["height"] < whole_size["height"], "the crop is as large as the window: #{inspect(cropped)}"
    assert cropped["frame"] == %{"x" => 0, "y" => 0, "width" => 100, "height" => 100}, "the crop shows another region than asked: #{inspect(cropped["frame"])}"

    # An element's frame is a crop as it is, also below the fold of a page.
    if long_page = context.fixture["long_page"] do
      call!(session, "open", %{"location" => long_page["location"]})
      %{"elements" => [%{"frame" => frame}]} = call!(session, "find", %{"test_id" => long_page["end"]})
      pictured = call!(session, "look", %{"target" => "crop", "crop" => frame})
      assert pictured["frame"] == frame, "the crop of #{inspect(frame)}, below the window, shows #{inspect(pictured["frame"])}"
      assert_picture_of_frame(context, pictured)
    end
  end

  # The window's picture holds the app's elements and, opened over it, a menu: the menu is in the
  # picture whole, or the answer names it as not shown. A browser lists only a menu the page draws.
  defp tool_works(session, context, "ui_look.window") do
    look = ok!("ui_look.window", exercise(session, context, "ui_look.window"))
    assert_picture_of_frame(context, look)
    save = find!(session, %{"test_id" => "save"})
    {x, y, width, height} = save.frame
    assert holds?(look["frame"], %{"x" => x, "y" => y, "width" => width, "height" => height}), "the window's picture leaves out Save: #{inspect(look["frame"])}"

    if Capabilities.status(context.capabilities, "ui_context_menu") == :supported do
      items = call!(session, "context_menu", %{"target" => %{"handle" => save.handle}})["items"]
      opened = call!(session, "look", %{"target" => "window", "depth" => 1})
      told = [opened["frame"] | Enum.map(Map.get(opened, "not_shown", []), & &1["frame"])]
      for item <- items, do: assert(Enum.any?(told, &holds?(&1, item["frame"])), "the open menu's #{item["name"]} is neither in the window's picture nor named as not shown")
      close_menu(session)
    end
  end

  defp tool_works(session, context, "ui_look.screen") do
    screen = ok!("ui_look.screen", exercise(session, context, "ui_look.screen"))
    assert_picture_of_frame(context, screen)
    assert %{"x" => 0, "y" => 0} = screen["frame"]
    window = call!(session, "look", %{"target" => "window", "depth" => 1})
    {window_size, screen_size} = {window["picture_size"], screen["picture_size"]}
    assert window_size["width"] <= screen_size["width"] and window_size["height"] <= screen_size["height"], "the window's picture is larger than the screen's"
  end

  # An adapter that takes files only to the device's Downloads (limited) refuses a target.
  defp tool_works(session, context, "ui_upload") do
    case {context.fixture["files"], Capabilities.status(context.capabilities, "ui_upload")} do
      {nil, {:limited, _limit}} ->
        file = %{"name" => "picked.txt", "content_base64" => Base.encode64(@file_content)}
        refused = Session.call(session, "upload", %{"target" => save_target(session), "files" => [file]}, @call_timeout_ms)
        assert match?({:error, %{code: :invalid_params}}, refused), "an upload to a target was taken: #{inspect(refused)}"

      {nil, _supported} ->
        flunk("the fixture names no files, so no upload can be shown")

      {files, _status} ->
        upload_shown!(session, files, files["input"], "picked.txt")
        if files["picker"], do: upload_shown!(session, files, files["picker"], "replaced.txt")
        if files["drop"], do: upload_shown!(session, files, files["drop"], "dropped.txt")
    end
  end

  defp tool_works(session, context, "ui_dialog") do
    dialog = context.fixture["dialog"] || flunk("the fixture names no dialog, so none can be opened")
    assert {:error, %{code: :not_found}} = Session.call(session, "dialog", %{}, @call_timeout_ms), "a dialog was answered while none was open"

    for {accept, handled, answer} <- [{true, "accepted", "Answer: confirmed"}, {false, "dismissed", "Answer: cancelled"}] do
      click_test_id!(session, dialog["opens"])
      assert %{"type" => "confirm", "message" => message} = ok!("ui_dialog", Session.call(session, "dialog", %{}, @call_timeout_ms))
      assert message != "", "the confirm dialog has no message"
      assert ok!("ui_dialog", Session.call(session, "dialog", %{"accept" => accept}, @call_timeout_ms))["handled"] == handled
      if accept, do: answer_alert!(session)
      shown = fn -> read!(session, find!(session, %{"test_id" => dialog["shows"]})).text end
      settle!(fn -> shown.() == answer end, "the page never showed #{answer} once the dialog was #{handled}")
    end
  end

  defp tool_works(session, context, "ui_select") do
    select = context.fixture["select"] || flunk("the fixture names no select")
    target = %{"handle" => find!(session, %{"test_id" => select["target"]}).handle}
    assert ok!("ui_select", Session.call(session, "select", %{"target" => target, "values" => [select["option"]]}, @call_timeout_ms)) == %{"selected" => [select["value"]]}
    settle!(fn -> read!(session, find!(session, %{"test_id" => select["target"]})).value == select["option"] end, "the select never showed #{select["option"]}")

    assert {:error, %{code: :not_found}} = Session.call(session, "select", %{"target" => target, "values" => ["No such option"]}, @call_timeout_ms),
           "an option the select lacks was chosen"
  end

  defp tool_works(session, context, "ui_tabs") do
    link = context.fixture["tab_link"] || flunk("the fixture names no tab_link, so no tab can be opened")
    assert [%{"index" => 0, "current" => true}] = call!(session, "tabs", %{})["tabs"]
    click_test_id!(session, link)
    settle!(fn -> length(call!(session, "tabs", %{})["tabs"]) == 2 end, "the link opened no second tab")

    assert [%{"current" => false}, %{"current" => true}] = call!(session, "tabs", %{"action" => "select", "index" => 1})["tabs"]
    assert find!(session, %{"test_id" => "title"}), "the second tab does not show the other view"

    assert [%{"index" => 0, "current" => true}] = call!(session, "tabs", %{"action" => "close"})["tabs"]
    assert find!(session, %{"test_id" => "save"}).name == "Save", "closing the second tab did not come back to the first"
    assert {:error, %{code: :invalid_params}} = Session.call(session, "tabs", %{"action" => "close"}, @call_timeout_ms), "the last tab was closed"
  end

  defp tool_works(session, context, "ui_open.request") do
    assert ok!("ui_open.request", exercise(session, context, "ui_open.request")) == %{}
    settle!(fn -> found_one(session, %{"test_id" => "save"}) == nil end, "the app answered it showed the other view and shows home")
    missing = Session.call(session, "open", %{"request" => context.fixture["missing_request"]}, @call_timeout_ms)
    assert match?({:error, %{code: :not_found}}, missing), "a request the app does not know answered #{inspect(missing)}"
  end

  defp tool_works(session, context, "ui_open.back") do
    call!(session, "open", %{"location" => context.fixture["views"]["other"]})
    back = ok!("ui_open.back", Session.call(session, "open", %{"back" => true}, @call_timeout_ms))
    # A browser says the page it landed on; an app has none to say.
    assert Map.delete(back, "page") == %{}
    settle!(fn -> match?({:ok, _found}, Session.call(session, "find", %{"test_id" => "save"}, @call_timeout_ms)) end, "going back from the other view did not show home")
  end

  defp tool_works(session, context, "ui_appearance.reduced_motion") do
    motion = context.fixture["motion"] || flunk("the fixture names no motion text, so reduced motion cannot be seen")
    shown = fn -> read!(session, find!(session, %{"test_id" => motion})).text end

    for {reduced, text} <- [{true, "Motion: reduced"}, {false, "Motion: full"}] do
      answer = ok!("ui_appearance.reduced_motion", Session.call(session, "appearance", %{"mode" => "light", "reduced_motion" => reduced}, @call_timeout_ms))
      assert %{"mode" => "light"} = answer
      settle!(fn -> shown.() == text end, "the page never read #{text} with reduced_motion #{reduced}")
    end
  end

  defp tool_works(session, context, tool), do: check(tool, :supported, ok!(tool, exercise(session, context, tool)), context)

  # The process of the app that shows the catalog entry `opened`, in its appearance: the fixture's texts tell. None for
  # a page, which no process of its own draws.
  defp shown_by(session, test_id, opened) do
    text = fn id -> read!(session, find!(session, %{"test_id" => id})).text end
    entry = "#{opened["component"]} #{opened["state"]}"
    assert text.(test_id) =~ entry, "the app shows #{text.(test_id)}, not #{entry}"
    said = text.("appearance")
    shown = if said =~ ~r/appearance=(NSAppearanceNameDarkAqua|dark)/, do: "dark", else: "light"
    assert shown == opened["appearance"], "#{entry} is in another appearance than #{opened["appearance"]}: #{said}"
    with [_said, process] <- Regex.run(~r/process=(\d+)/, said), do: process
  end

  defp upload_shown!(session, files, test_id, name) do
    target = %{"handle" => find!(session, %{"test_id" => test_id}).handle}
    file = %{"name" => name, "content_base64" => Base.encode64(@file_content), "mime_type" => "text/plain"}
    size = byte_size(@file_content)
    assert ok!("ui_upload", Session.call(session, "upload", %{"target" => target, "files" => [file]}, @call_timeout_ms)) == %{"uploaded" => [%{"name" => name, "size" => size}]}
    shown = fn -> read!(session, find!(session, %{"test_id" => files["shows"]})).text end
    settle!(fn -> shown.() == "Attached: #{name} (#{size} bytes)" end, "the page never showed #{name} given to #{test_id}")
  end

  defp assert_version(session, context, version) do
    call!(session, "open", %{"location" => context.fixture["views"]["home"]})
    shown = fn -> read!(session, find!(session, %{"test_id" => context.fixture["update"]["version"]})).text || "" end
    settle!(fn -> shown.() =~ "version #{version} " end, "the app never showed version #{version}")
  end

  defp taken(%{"requests" => []}), do: nil
  defp taken(answer), do: answer

  # The move the app made once started, listed with the body it sent.
  defp move_sent!(session, %{"method" => method, "path" => path, "body" => body}) do
    narrowed = %{"method" => String.downcase(method), "path" => path}
    moves = settle_value!(fn -> taken(call!(session, "requests", narrowed)) end, "the app's #{method} #{path} is not among its requests")["requests"]
    assert Enum.any?(moves, &(&1["body"] == body)), "the app's #{method} #{path} was listed without the body it sent, #{inspect(body)}: #{inspect(moves)}"
  end

  # The alert a confirmed delete opens: a dialog the answer to another opened stays open to be
  # answered, and the page waits on it.
  defp answer_alert!(session) do
    assert %{"type" => "alert", "message" => message} = ok!("ui_dialog", Session.call(session, "dialog", %{}, @call_timeout_ms)), "the alert the confirm opened was lost"
    assert message != "", "the alert has no message"
    assert ok!("ui_dialog", Session.call(session, "dialog", %{"accept" => true}, @call_timeout_ms))["handled"] == "accepted"
  end

  defp check_update(session, update, status) do
    click_test_id!(session, update["check"])
    shown = fn -> read!(session, find!(session, %{"test_id" => update["status"]})).text end
    settle!(fn -> shown.() == status end, "the app's check for updates never read #{status}")
  end

  defp click_test_id!(session, test_id), do: call!(session, "click", %{"target" => %{"handle" => find!(session, %{"test_id" => test_id}).handle}})

  # A find and a look of the same view tell the same of an element's visibility.
  defp assert_find_and_look_agree(session, list, name) do
    found = :visible in find!(session, %{"name" => name}).states
    tree = call!(session, "look", %{"target" => "window", "within" => list.handle})["tree"]
    looked = tree |> tree_nodes() |> Enum.find(&(&1["name"] == name || &1["text"] == name))
    assert looked, "a look of the list showed no #{name}"
    assert found == "visible" in looked["states"], "find and look disagree on whether #{name} is visible"
  end

  defp assert_picture_of_frame(context, look) do
    assert_file(context, look["picture"])
    %{"frame" => %{"width" => width, "height" => height}, "picture_size" => size, "pixel_density" => density} = look

    assert abs(size["width"] - width * density) <= 1 and abs(size["height"] - height * density) <= 1,
           "the picture is #{inspect(size)}, not its frame's #{width}x#{height} px at a density of #{density}"
  end

  defp holds?(outer, inner) do
    outer["x"] <= inner["x"] + 1 and outer["y"] <= inner["y"] + 1 and
      outer["x"] + outer["width"] + 1 >= inner["x"] + inner["width"] and outer["y"] + outer["height"] + 1 >= inner["y"] + inner["height"]
  end

  defp tree_nodes(node), do: [node | Enum.flat_map(Map.get(node, "children", []), &tree_nodes/1)]

  @doc """
  Layout px only: an element's frame is where it shows on the screen. It lies within the frame the
  window's picture shows; cut out of the screen (look's crop, where supported), it gives a picture of
  the frame's own size at the screen's density; and a click at its centre, a point in the same px, reaches it.
  """
  def pixels(context) do
    with_app(context, fn session ->
      save = find!(session, %{"test_id" => "save"})
      {x, y, width, height} = save.frame
      look = call!(session, "look", %{"target" => "window", "depth" => 1})

      assert holds?(look["frame"], %{"x" => x, "y" => y, "width" => width, "height" => height}),
             "Save's frame #{inspect(save.frame)} is not within the #{inspect(look["frame"])} the picture shows"

      if supported?(context, "ui_look.crop") do
        cut = call!(session, "look", %{"target" => "crop", "depth" => 1, "crop" => %{"x" => x, "y" => y, "width" => width, "height" => height}})

        %{"picture_size" => %{"width" => cut_width, "height" => cut_height}, "pixel_density" => density} = cut

        assert abs(cut_width / density - width) <= 2 and abs(cut_height / density - height) <= 2,
               "Save's frame cut out of the picture is #{cut_width}x#{cut_height} at a density of #{density}, not its #{width}x#{height}"

        # Asked for more pixels a px than its screen has, an adapter draws them or answers what it has, and says which.
        asked = %{"target" => "crop", "depth" => 1, "least_pixel_density" => 16, "crop" => %{"x" => x, "y" => y, "width" => 10, "height" => 10}}
        %{"picture_size" => %{"width" => magnified_width}, "pixel_density" => magnified, "frame" => frame} = call!(session, "look", asked)
        assert magnified in [density, 16] and abs(magnified_width / magnified - frame["width"]) <= 1
      end

      status = find!(session, %{"test_id" => "status"})
      call!(session, "click", %{"target" => %{"point" => %{"x" => x + width / 2, "y" => y + height / 2}}})
      settle!(fn -> read!(session, status).text == "Saved" end, "a click at the centre of Save's frame did not reach Save")
    end)
  end

  @doc "A handle whose element went with its view, another one opened in its place, is `stale`, never quietly found again."
  def stale_handle(context) do
    with_app(context, fn session ->
      save = find!(session, %{"test_id" => "save"})
      call!(session, "open", %{"location" => context.fixture["views"]["other"]})

      result = Session.call(session, "click", %{"target" => %{"handle" => save.handle}}, @call_timeout_ms)
      assert match?({:error, %{code: :stale}}, result), "a handle whose view another took the place of was not stale: #{inspect(result)}"
    end)
  end

  @doc """
  A button the app builds again at each click is clicked each time: by a new find, and by the
  handle of the button it was, which may answer `stale` instead but never that it clicked.
  """
  def rebuilt_element(%{fixture: %{"rebuilt" => test_id}} = context) do
    with_app(context, fn session ->
      first = find!(session, %{"test_id" => test_id})

      for times <- 1..2 do
        call!(session, "click", %{"target" => %{"handle" => find!(session, %{"test_id" => test_id}).handle}})
        assert_rebuilt(session, test_id, times)
      end

      case Session.call(session, "click", %{"target" => %{"handle" => first.handle}}, @call_timeout_ms) do
        {:ok, _clicked} -> assert_rebuilt(session, test_id, 3)
        answer -> assert match?({:error, %{code: :stale}}, answer), "a click by the handle of a button built again answered #{inspect(answer)}"
      end
    end)
  end

  def rebuilt_element(_context), do: :ok

  defp assert_rebuilt(session, test_id, times) do
    settle!(
      fn -> find!(session, %{"test_id" => test_id}).name == "Rebuilt #{times}" end,
      "click #{times} answered and did not reach the button the app had built again"
    )
  end

  @doc """
  A click that opens a menu or a modal dialog answers while it is open, so the next call acts on it:
  an adapter waits for a click's answer, and the platform must give one.
  """
  def click_opens(%{fixture: %{"opens" => %{"menu" => menu, "modal" => modal}}} = context) do
    with_app(context, fn session ->
      click_found!(session, %{"test_id" => menu["button"]})
      click_found!(session, %{"role" => "menuitem", "name" => menu["item"]})
      settle!(fn -> find!(session, %{"test_id" => "status"}).text == menu["item"] end, "the menu's #{menu["item"]} was not picked")

      answer = %{"role" => "button", "name" => modal["answers"]}
      click_found!(session, %{"test_id" => modal["button"]})
      click_found!(session, answer)
      settle!(fn -> found_one(session, answer) == nil end, "the modal dialog did not close")
    end)
  end

  def click_opens(_context), do: :ok

  @doc """
  A control that holds a choice (a select, a pop-up button, a segmented control, a radio group, a
  slider, a stepper) reads what is chosen as its `value`, before and after another is picked.
  """
  def chosen_value(%{fixture: %{"choices" => [_choice | _others] = choices}} = context) do
    with_app(context, fn session ->
      for %{"control" => control, "shows" => shows} = choice <- choices do
        assert_chosen(session, control, shows)
        pick(session, choice)
        assert_chosen(session, control, Map.get(choice, "then", shows))
      end
    end)
  end

  defp pick(session, %{"select" => option, "control" => control}) do
    call!(session, "select", %{"target" => %{"handle" => find!(session, control).handle}, "values" => [option]})
  end

  defp pick(session, %{"clicks" => clicks}), do: Enum.each(clicks, &click_found!(session, &1))
  defp pick(_session, _shown_only), do: :ok

  defp assert_chosen(session, control, chosen) do
    settle!(fn -> find!(session, control).value == chosen end, "#{inspect(control)} does not read #{inspect(chosen)}, chosen in it", fn ->
      "its value reads #{inspect(find!(session, control).value)}"
    end)
  end

  defp click_found!(session, locator) do
    found = settle_value!(fn -> found_one(session, locator) end, "nothing matched #{inspect(locator)}")
    started = System.monotonic_time(:millisecond)
    call!(session, "click", %{"target" => %{"handle" => found.handle}})
    IO.puts("a click on #{inspect(locator)} answered in #{System.monotonic_time(:millisecond) - started} ms")
  end

  @doc """
  A call to a hung app ends within its bound as a `timeout`, and the session lives on. The call is
  the click that hangs it, where the platform answers a click once the app is idle again (macOS), or
  the one after. The adapter process is closed after it: a native call may still wait on the hung app.
  """
  def bounded_timeout(context) do
    with_app(context, fn session ->
      hang = %{"target" => %{"handle" => find!(session, %{"test_id" => "hang"}).handle}}

      with {:ok, _clicked} <- timed_out_or_answered(session, "click", hang) do
        Process.sleep(@hang_start_ms)
        assert timed_out_or_answered(session, "look", %{"target" => "window"}) == :timeout, "a look at a hung app answered"
      end

      assert Process.alive?(session), "the session ended at a timeout"
    end)

    discard(context)
  end

  defp timed_out_or_answered(session, method, params) do
    started = System.monotonic_time(:millisecond)
    answer = Session.call(session, method, params, @bounded_timeout_ms)
    assert System.monotonic_time(:millisecond) - started < @bounded_timeout_ms + 1_000, "the timeout was not bounded"

    case answer do
      {:ok, _result} -> answer
      {:error, %{code: :timeout}} -> :timeout
      {:error, error} -> flunk("#{method} on a hung app failed: #{inspect(error)}")
    end
  end

  @doc "Every tool the adapter declares unsupported answers `gap` with its reason."
  def declared_gaps(context) do
    unsupported = for %{tool: tool, status: :unsupported} <- Capabilities.gaps(context.capabilities), do: tool

    with_app(context, fn session ->
      for tool <- unsupported, do: assert_gap(tool, exercise(session, context, tool))
    end)
  end

  defp exercise(session, context, tool) do
    {method, params} = request(session, context, tool)
    Session.call(session, method, params, @call_timeout_ms)
  end

  defp request(session, _context, "ui_drag") do
    [from, to] = Enum.map(["Item 1", "Item 3"], &find!(session, %{"name" => &1}))
    {"drag", %{"from" => %{"handle" => from.handle}, "to" => %{"handle" => to.handle}, "hold_ms" => 200, "steps" => @drag_steps}}
  end

  defp request(session, _context, "ui_scroll.edge"), do: {"scroll", %{"target" => items_target(session), "to" => "bottom"}}
  defp request(session, _context, "ui_scroll.lines"), do: {"scroll", %{"target" => items_target(session), "lines" => 3}}

  defp request(_session, context, "ui_catalog_draw") do
    entry = Map.get(context.fixture, "catalog_entry", %{"component" => "Button", "state" => "default"})
    {"catalog_draw", %{"width" => 800, "entries" => [Map.put(entry, "appearance", "dark")]}}
  end

  defp request(_session, context, "ui_install.feed") do
    update = Map.get(context.fixture, "update", %{"build" => "main", "feed" => "main"})
    {"install", %{"build" => update["build"], "feed" => update["feed"]}}
  end

  defp request(_session, _context, "ui_relaunch.follow_update"), do: {"relaunch", %{"follow_update" => true, "wait_seconds" => 1}}

  defp request(session, _context, "ui_hover"), do: {"hover", %{"target" => save_target(session), "hold_ms" => 100}}
  defp request(session, _context, "ui_context_menu"), do: {"context_menu", %{"target" => save_target(session)}}
  # Pixels: at a backing scale of 2 a Mac window gets 500 by 450 points, above the fixture's fitting
  # size; at 1 it still fits a 1080 pixel screen.
  defp request(_session, _context, "ui_resize"), do: {"resize", %{"width" => 1000, "height" => 900}}
  defp request(_session, _context, "ui_appearance"), do: {"appearance", %{"mode" => "dark"}}
  defp request(_session, _context, "ui_device"), do: {"device", %{"rotation" => "portrait"}}
  defp request(_session, context, "ui_install"), do: {"install", %{"build" => Map.get(context.fixture, "build", "main")}}
  defp request(_session, _context, "ui_look.window"), do: {"look", %{"target" => "window", "depth" => 1}}
  defp request(_session, _context, "ui_look.screen"), do: {"look", %{"target" => "screen", "depth" => 1}}
  defp request(_session, _context, "ui_look.crop"), do: {"look", %{"target" => "crop", "crop" => %{"x" => 0, "y" => 0, "width" => 100, "height" => 100}}}
  defp request(_session, _context, "ui_look.app_report"), do: {"look", %{"target" => "window", "app_report" => true}}
  defp request(_session, _context, "ui_sample"), do: {"sample", %{"seconds" => 1}}

  defp request(_session, _context, "ui_upload.downloads"),
    do: {"upload", %{"to" => "downloads", "files" => [%{"name" => "conformance.txt", "content_base64" => Base.encode64(@file_content)}]}}

  defp request(_session, _context, "ui_dialog"), do: {"dialog", %{}}
  defp request(_session, _context, "ui_tabs"), do: {"tabs", %{}}
  defp request(_session, context, "ui_open.request"), do: {"open", %{"request" => Map.get(context.fixture, "open_request", %{"view" => "other"})}}
  defp request(_session, _context, "ui_open.back"), do: {"open", %{"back" => true}}
  defp request(_session, _context, "ui_appearance.reduced_motion"), do: {"appearance", %{"mode" => "light", "reduced_motion" => true}}

  defp request(session, context, "ui_upload") do
    target = fixture_target(session, get_in(context.fixture, ["files", "input"]))
    {"upload", %{"target" => target, "files" => [%{"name" => "conformance.txt", "content_base64" => Base.encode64(@file_content)}]}}
  end

  defp request(session, context, "ui_select") do
    select = Map.get(context.fixture, "select", %{"option" => "Large"})
    {"select", %{"target" => fixture_target(session, select["target"]), "values" => [select["option"]]}}
  end

  defp request(_session, context, "ui_open.catalog") do
    entry = Map.get(context.fixture, "catalog_entry", %{"component" => "Button", "state" => "default"})
    {"open", Map.merge(entry, %{"window" => %{"width" => 900, "height" => 600}, "appearance" => "dark"})}
  end

  defp request(_session, _context, tool) when tool in ~w(ui_catalog_list ui_requests ui_logs ui_relaunch ui_menu_bar ui_update_feed) do
    {Enum.find(Protocol.methods(), &(Protocol.tool(&1) == tool)), %{}}
  end

  defp check("ui_resize", :supported, result, _context), do: assert(result == %{"width" => 1000, "height" => 900})

  defp check("ui_scroll.edge", _status, result, _context) do
    assert result["at_edge"] == true, "the scroll to the bottom never reached it: #{inspect(result)}"
    assert get_in(result, ["visible", "last"]) == "Item 30", "the list's last row shown is not Item 30: #{inspect(result)}"
  end

  defp check("ui_scroll.lines", _status, result, _context), do: assert(get_in(result, ["moved", "y"]) > 0, "scrolling 3 lines down moved nothing: #{inspect(result)}")

  defp check("ui_drag", _status, result, context) do
    assert result["via"] in drag_events(context), "the drag's events were not sent as #{context.platform} needs: #{inspect(result)}"
    assert result["moves"] >= @drag_steps, "the drag sent #{inspect(result["moves"])} moves, not the #{@drag_steps} steps asked"
  end

  defp check("ui_catalog_draw", _status, result, context), do: for(drawn <- result["drawn"], picture <- drawn["pictures"], do: assert_file(context, picture))
  defp check("ui_appearance", _status, result, _context), do: assert(result["mode"] == "dark")
  defp check("ui_catalog_list", _status, result, _context), do: assert(result["entries"] != [], "the fixture's catalog is empty")
  defp check("ui_relaunch", _status, result, _context), do: assert(result["state"] == "running")
  defp check("ui_install", _status, result, context), do: assert(result["installed"] == context.fixture["build"])
  defp check("ui_look.app_report", _status, result, _context), do: element!(result["tree"])
  defp check("ui_look." <> _target, _status, result, context), do: assert_picture_of_frame(context, result)
  defp check("ui_sample", _status, result, context), do: assert_file(context, result["report"])

  defp check("ui_upload.downloads", _status, result, _context) do
    assert result == %{"uploaded" => [%{"name" => "conformance.txt", "size" => byte_size(@file_content), "path" => "Download/conformance.txt"}]},
           "the file put into Downloads is not the one given: #{inspect(result)}"
  end

  defp check("ui_upload", _status, result, _context), do: assert(result == %{"uploaded" => [%{"name" => "conformance.txt", "size" => byte_size(@file_content)}]})
  defp check("ui_select", _status, result, context), do: assert(result == %{"selected" => [get_in(context.fixture, ["select", "value"])]})
  defp check(tool, _status, result, _context) when tool in ~w(ui_context_menu ui_menu_bar), do: Enum.each(result["items"], &element!/1)
  defp check(_tool, _status, _result, _context), do: :ok

  # A macOS window reads a drag only from HID events, as XCUITest sends them; a browser
  # or an emulator also takes synthetic ones.
  defp drag_events(%{platform: "macos"}), do: ["hid"]
  defp drag_events(_context), do: ["hid", "synthetic"]

  defp assert_file(context, path), do: assert(File.regular?(Path.join(context.evidence_directory, path)), "#{path} is not under UI_EVIDENCE_DIR")

  defp assert_gap(tool, result) do
    assert match?({:error, %{code: :gap}}, result), "#{tool} is declared unsupported but did not answer gap: #{inspect(result)}"
    {:error, %{detail: detail}} = result
    assert detail != "", "#{tool}'s gap gives no reason"
  end

  defp ok!(_tool, {:ok, answer}), do: answer
  defp ok!(tool, result), do: flunk("#{tool} is declared but failed: #{inspect(result)}")

  defp with_app(context, target \\ nil, fun) do
    with_session(context, fn session ->
      start!(session, context, target || context.fixture["target"])
      call!(session, "open", %{"location" => context.fixture["views"]["home"]})
      fun.(session)
      :ok
    end)
  end

  # A start that times out names where the adapter got to: the last lines of each log it keeps
  # under the evidence directory (adapters/macos-appium: its stages, xcodebuild's and the runner's
  # output, the Appium server's log).
  defp start!(session, context, target) do
    params = %{"target" => target}

    case Session.call(session, "start", params, @call_timeout_ms) do
      {:ok, result} -> result
      {:error, %{code: :timeout} = error} -> flunk(Enum.join(["start #{inspect(params)} failed: #{inspect(error)}" | adapter_log_tails(context.evidence_directory)], "\n"))
      {:error, error} -> flunk("start #{inspect(params)} failed: #{inspect(error)}")
    end
  end

  @log_tail_lines 25

  @doc """
  The last lines of each log the newest adapter process kept under `evidence_directory/adapter-logs`
  (its `.log` files and the `.txt` output in its result bundles), one block per file, oldest first.
  """
  @spec adapter_log_tails(Path.t()) :: [String.t()]
  def adapter_log_tails(evidence_directory) do
    case evidence_directory |> Path.join("adapter-logs/*") |> Path.wildcard() |> Enum.max(fn -> nil end) do
      nil ->
        ["the adapter kept no logs under #{evidence_directory}/adapter-logs"]

      newest ->
        for file <- Path.wildcard(Path.join(newest, "**/*.{log,txt}")) |> Enum.sort_by(&File.stat!(&1, time: :posix).mtime) do
          lines = file |> File.read!() |> String.split("\n", trim: true) |> Enum.take(-@log_tail_lines)
          Enum.join(["--- #{Path.relative_to(file, evidence_directory)} (last #{length(lines)} lines)" | lines], "\n")
        end
    end
  end

  defp call!(session, method, params) do
    case Session.call(session, method, params, @call_timeout_ms) do
      {:ok, result} -> result
      {:error, error} -> flunk("#{method} #{inspect(params)} failed: #{inspect(error)}")
    end
  end

  defp find!(session, locator) do
    %{"elements" => [first | _rest]} = call!(session, "find", locator)
    element!(first)
  end

  defp text_or_name(%Element{text: text, name: name}), do: text || name

  defp found_one(session, locator) do
    case Session.call(session, "find", locator, @call_timeout_ms) do
      {:ok, %{"elements" => [first | _rest]}} -> element!(first)
      {:error, %{code: :not_found}} -> nil
      {:error, error} -> flunk("find #{inspect(locator)} failed: #{inspect(error)}")
    end
  end

  defp read!(session, %Element{handle: handle}), do: element!(call!(session, "read", %{"handle" => handle})["element"])

  defp items_target(session), do: %{"handle" => find!(session, %{"test_id" => "items"}).handle}

  defp save_target(session), do: %{"handle" => find!(session, %{"test_id" => "save"}).handle}

  # The fixture's element by its test id; Save when the fixture names none, as an adapter that
  # declares the tool unsupported answers gap whatever the target.
  defp fixture_target(session, nil), do: save_target(session)
  defp fixture_target(session, test_id), do: %{"handle" => find!(session, %{"test_id" => test_id}).handle}

  defp element!(wire) do
    case Element.from_wire(wire) do
      {:ok, element} -> element
      {:error, {:invalid, message}} -> flunk("not a protocol element: #{message}")
    end
  end

  defp settle_value!(check, message, waited \\ 0) do
    case check.() do
      value when value not in [nil, false] ->
        value

      _not_yet when waited >= @settle_ms ->
        flunk(message)

      _not_yet ->
        Process.sleep(100)
        settle_value!(check, message, waited + 100)
    end
  end

  defp settle!(check, message, diagnosis \\ fn -> nil end, waited \\ 0) do
    cond do
      check.() ->
        :ok

      waited >= @settle_ms ->
        flunk(Enum.join(Enum.reject([message, diagnosis.()], &is_nil/1), "\n"))

      true ->
        Process.sleep(100)
        settle!(check, message, diagnosis, waited + 100)
    end
  end

  # Where a click that changed nothing went: Save's frame against the screen and the status as it
  # reads now, with a picture of the screen under UI_EVIDENCE_DIR.
  defp click_diagnosis(session, context, save, status) do
    status_now = Session.call(session, "read", %{"handle" => status.handle}, @call_timeout_ms)

    screen =
      case Session.call(session, "look", %{"target" => "window"}, @call_timeout_ms) do
        {:ok, look} ->
          under = look["tree"] |> element!() |> elements_at(center(save.frame)) |> Enum.map_join(", ", &"#{&1.role} #{&1.test_id || &1.name} #{inspect(&1.frame)}")
          "the window's picture, #{inspect(look["frame"])}, #{Path.join(context.evidence_directory, look["picture"])}, at Save's center: #{under}"

        error ->
          "look failed: #{inspect(error)}"
      end

    "Save's frame #{inspect(save.frame)}, the status now #{inspect(status_now)}, #{screen}"
  end

  defp center({x, y, width, height}), do: {x + width / 2, y + height / 2}

  # Every element whose frame holds the point, outermost first.
  defp elements_at(%Element{frame: {x, y, width, height}} = element, {px, py} = point) do
    inside = px >= x and px <= x + width and py >= y and py <= y + height
    if(inside, do: [element], else: []) ++ Enum.flat_map(element.children, &elements_at(&1, point))
  end
end
