defmodule SymphonyElixir.UiAdapterWindowChecks do
  @moduledoc """
  The old QA driver's XCUITest cases (retired from `macos/UITests/SymphonyE2ETests`) as conformance
  cases: each checks, through the protocol, what one XCUITest case checked through the old QA driver,
  on the same QaFixture pads. `priv/ui_driver/xcuitest_mapping.json` maps each XCUITest case to its
  conformance case's name; `run/2` runs a case by that name.

  The pads come from the fixture's `window_pads`, a target per pad (`scroll`, `key`, `deep`,
  `drag`, `appearance`); an adapter whose fixture has none has no window to check, and every case
  passes without a session.

    * scroll: a `ScrollView` whose lazy stack loads another page of rows at its end (60 at a time,
      up to Page row 180) beside a `List` of List row 1 to 200;
    * key: the Director's menus (Settings… ⌘,, View › Inbox ⌘1 and Back ⌘[, Window › Close ⌘W) with
      a label `Shown: <command>`, a focused field, and a SwiftUI pane (Count, Details with a
      popover, a list of Row Alpha and Row Beta, a link "the report") with a label `Clicked: <what>`;
    * deep: the key pad with a second window, qa-key-deep, holding 1800 lines, in 60 sections of
      30, before a button Collapse deep. It is a pad of its own because every element in the app
      slows each of WebDriverAgentMac's reads, and the key cases need none of them (the
      conformance suite's crowd, `crowd`, is likewise the key pad with only the crowd);
    * drag: a pad ("Drag pad") counting its mouse events in a label `Drag: down <n> moved <n> up
      <n> dx <points> dy <points>`;
    * appearance: the conformance pad, whose text `appearance` reads `appearance=<effective
      appearance> argument=<AppleInterfaceStyle given at launch, or none> system=<the system's own
      appearance, Dark or Light> process=<the app's process>`.

  The scroll cases scroll as the old QA driver's edge and delta scrolls did, with `scroll`'s `to`
  and `lines`, and check its answer (`at_edge`, `scroll_area`, `visible`, `moved`) against the pad.
  The drag cases ask for 30 steps and check that the adapter sent them through the OS's input system
  (`via: hid`), and that the pad got one press, one release within a point of where it was aimed, and
  clearly more than one move: AppKit merges the moves of one frame, so the pad counts fewer than 30.
  """

  import ExUnit.Assertions

  alias SymphonyElixir.UiAdapterConformance
  alias SymphonyElixir.UiDriver.{Element, Session}

  @call_timeout_ms 30_000
  @settle_ms 5_000
  @drag_steps 30
  # A pointer that jumps gives the pad one move; one that travels, several, however many AppKit merges.
  @least_moves 5
  # Three wheel lines, at 8 to 40 points a line, in pixels at a backing scale of 1 or 2.
  @three_lines_pixels 24..240
  # The drag pad's width in the app's points (DragPad.swift): its frame on the wire, in pixels, over
  # it is the screen's backing scale, which the pad's label (points) is read with.
  @drag_pad_points 440
  @mapping Path.expand("../../priv/ui_driver/xcuitest_mapping.json", __DIR__)

  @doc "The XCUITest cases and their conformance cases, as `priv/ui_driver/xcuitest_mapping.json` maps them."
  def mapping, do: @mapping |> File.read!() |> Jason.decode!() |> Map.fetch!("cases")

  @doc "The names of the cases this module checks, in the mapping's order."
  def names do
    [
      "scroll: an edge scroll reaches the end of a ScrollView past the pages it loads",
      "scroll: an edge scroll reaches the last row of a List",
      "scroll: an edge scroll at a point scrolls the List back to its first row",
      "scroll: a delta scroll moves the List by about the points asked for, and a small one moves it down",
      "key: command-[ runs Back and command-1 runs Inbox",
      "key: command-comma opens Settings",
      "key: command-W closes Settings, then the main window",
      "key: a plain key types text into the focused field",
      "key: a click presses a button and selects a list row",
      "key: a click opens the popover and a click outside closes it",
      "key: a click folds a control deep in a long pane",
      "key: a click opens a link in text",
      "drag: from an element to a point, one mouse drag ending where it was aimed",
      "drag: from a point to an element, ending at the element's centre",
      "drag: to a point off the app, refused, sending nothing",
      "appearance: dark sets the dark appearance",
      "appearance: light sets the light appearance",
      "appearance: none asked for sets none"
    ]
  end

  @doc "Runs the case named `name` on the context's adapter."
  def run(context, name) do
    %{"pad" => pad} = Enum.find(mapping(), &(&1["conformance_case"] == name)) || raise ArgumentError, "no window check is named #{inspect(name)}"

    case context.fixture["window_pads"] do
      %{^pad => target} -> with_pad(context, target, &check(name, &1))
      _no_pads -> :ok
    end
  end

  ## Scroll

  defp check("scroll: an edge scroll reaches the end of a ScrollView past the pages it loads", session) do
    first = shown!(session, "Page row 1")
    refute text_shown?(session, "Page row 180"), "Page row 180 shows before any scroll: the pad shows too much"
    edge = call!(session, "scroll", %{"target" => %{"handle" => first.handle}, "to" => "bottom"})
    assert_edge!(session, edge, "Page row 180", :last)
  end

  defp check("scroll: an edge scroll reaches the last row of a List", session) do
    first = shown!(session, "List row 1")
    edge = call!(session, "scroll", %{"target" => %{"handle" => first.handle}, "to" => "bottom"})
    assert_edge!(session, edge, "List row 200", :last)
  end

  defp check("scroll: an edge scroll at a point scrolls the List back to its first row", session) do
    point = centre(shown!(session, "List row 1"))
    assert_edge!(session, call!(session, "scroll", %{"target" => %{"point" => point}, "to" => "bottom"}), "List row 200", :last)
    assert_edge!(session, call!(session, "scroll", %{"target" => %{"point" => point}, "to" => "top"}), "List row 1", :first)
  end

  defp check("scroll: a delta scroll moves the List by about the points asked for, and a small one moves it down", session) do
    point = centre(shown!(session, "List row 1"))
    {_x, before, _width, _height} = shown!(session, "List row 5").frame
    scrolled = call!(session, "scroll", %{"target" => %{"point" => point}, "y" => 120})
    {_x, after_delta, _width, _height} = text_element!(session, "List row 5").frame
    assert (before - after_delta) in 90..150, "List row 5 moved #{before - after_delta} pixels for a 120 pixel scroll"
    assert %{"moved" => %{"y" => moved}} = scrolled, "the delta scroll did not answer how far the List moved: #{inspect(scrolled)}"
    assert moved >= 90 and moved <= 150, "the delta scroll answered it moved #{moved} pixels for 120"

    # As the old line delta test: the answer says the List moved, down, by about three lines
    # (a wheel line is a few points to a few tens); which rows still show is not asked.
    lines = call!(session, "scroll", %{"target" => %{"point" => point}, "lines" => 3})
    assert %{"moved" => %{"y" => line_moved}} = lines, "the line scroll did not answer how far the List moved: #{inspect(lines)}"
    assert line_moved > 0, "a 3 line scroll down answered it moved #{line_moved} pixels"
    assert line_moved in @three_lines_pixels, "a 3 line scroll moved #{line_moved} pixels, not about three lines"
  end

  ## Key and click

  defp check("key: command-[ runs Back and command-1 runs Inbox", session) do
    wait_text!(session, "Shown: Home")
    call!(session, "key", %{"key" => "[", "modifiers" => ["meta"]})
    wait_text!(session, "Shown: Back")
    call!(session, "key", %{"key" => "1", "modifiers" => ["meta"]})
    wait_text!(session, "Shown: Inbox")
  end

  defp check("key: command-comma opens Settings", session) do
    wait_text!(session, "Shown: Home")
    call!(session, "key", %{"key" => ",", "modifiers" => ["meta"]})
    settle!(fn -> window?(session, "qa-key-settings") end, "⌘, opened no Settings window")
  end

  defp check("key: command-W closes Settings, then the main window", session) do
    wait_text!(session, "Shown: Home")
    call!(session, "key", %{"key" => ",", "modifiers" => ["meta"]})
    settle!(fn -> window?(session, "qa-key-settings") end, "⌘, opened no Settings window to close")
    call!(session, "key", %{"key" => "w", "modifiers" => ["meta"]})
    settle!(fn -> not window?(session, "qa-key-settings") end, "⌘W left Settings on screen")
    call!(session, "key", %{"key" => "w", "modifiers" => ["meta"]})
    settle!(fn -> not window?(session, "qa-key-fixture") end, "⌘W left the main window on screen")
  end

  defp check("key: a plain key types text into the focused field", session) do
    wait_text!(session, "Shown: Home")
    call!(session, "key", %{"key" => "x"})
    settle!(fn -> Enum.any?(found(session, %{"role" => "textbox"}), &(&1.value == "x")) end, "the focused field holds no x")
  end

  defp check("key: a click presses a button and selects a list row", session) do
    wait_text!(session, "Clicked: nothing")
    click!(session, find_one!(session, %{"role" => "button", "name" => "Count"}))
    wait_text!(session, "Clicked: Count")
    click!(session, text_element!(session, "Row Alpha"))
    wait_text!(session, "Clicked: Row Alpha")
  end

  defp check("key: a click opens the popover and a click outside closes it", session) do
    wait_text!(session, "Clicked: nothing")
    click!(session, find_one!(session, %{"role" => "button", "name" => "Details"}))
    wait_text!(session, "Clicked: Popover")
    # The window's empty content under the pane, far from the popover: not its title bar, where
    # the window server takes the press for a window drag.
    {x, y, _width, height} = find_one!(session, %{"role" => "window", "name" => "qa-key-fixture"}).frame
    call!(session, "click", %{"target" => %{"point" => %{"x" => x + 20, "y" => y + height - 20}}})
    wait_text!(session, "Clicked: Closed")
  end

  # The button is looked for in its own window, as a person looks at the pane it sits in.
  defp check("key: a click folds a control deep in a long pane", session) do
    pane = find_one!(session, %{"role" => "window", "name" => "qa-key-deep"})
    click!(session, find_one!(session, %{"role" => "button", "name" => "Collapse deep", "within" => pane.handle}))

    settle!(
      fn -> found(session, %{"role" => "button", "name" => "Expand deep", "within" => pane.handle}) != [] end,
      "the button still reads Collapse deep"
    )
  end

  defp check("key: a click opens a link in text", session) do
    wait_text!(session, "Clicked: nothing")
    link = List.first(found(session, %{"role" => "link", "name" => "the report"})) || text_element!(session, "the report")
    click!(session, link)
    wait_text!(session, "Clicked: Link report")
  end

  ## Drag

  defp check("drag: from an element to a point, one mouse drag ending where it was aimed", session) do
    pad = drag_pad!(session)
    %{"x" => x, "y" => y} = centre(pad)
    dragged = call!(session, "drag", %{"from" => %{"handle" => pad.handle}, "to" => %{"point" => %{"x" => x + 150, "y" => y + 60}}, "hold_ms" => 150, "steps" => @drag_steps})
    assert_hid!(dragged)
    wait_drag!(session, pad, 150, 60)
  end

  defp check("drag: from a point to an element, ending at the element's centre", session) do
    pad = drag_pad!(session)
    %{"x" => x, "y" => y} = centre(pad)
    dragged = call!(session, "drag", %{"from" => %{"point" => %{"x" => x - 120, "y" => y - 50}}, "to" => %{"handle" => pad.handle}, "hold_ms" => 150, "steps" => @drag_steps})
    assert_hid!(dragged)
    wait_drag!(session, pad, 120, 50)
  end

  defp check("drag: to a point off the app, refused, sending nothing", session) do
    pad = drag_pad!(session)
    params = %{"from" => %{"handle" => pad.handle}, "to" => %{"point" => %{"x" => -30_000, "y" => -30_000}}, "hold_ms" => 150}
    assert {:error, %{code: :not_found}} = Session.call(session, "drag", params, @call_timeout_ms)
    assert text_shown?(session, "Drag: none"), "the pad got mouse events from a refused drag"
  end

  ## Appearance

  # The app's effective appearance, as its page shows it while it runs: switched under it, with
  # nothing given at its launch and the same process before and after.
  defp check("appearance: dark sets the dark appearance", session) do
    started = process(session)
    assert %{"mode" => "dark"} = call!(session, "appearance", %{"mode" => "dark"})
    settle!(fn -> appearance(session) =~ "appearance=NSAppearanceNameDarkAqua argument=none system=Dark" end, "the app is not dark: #{appearance(session)}")
    assert process(session) == started, "the app was started again to show the dark appearance"
  end

  # Light after dark: light is set, not left where dark put it.
  defp check("appearance: light sets the light appearance", session) do
    call!(session, "appearance", %{"mode" => "dark"})
    started = process(session)
    assert %{"mode" => "light", "was" => "dark"} = call!(session, "appearance", %{"mode" => "light"})
    settle!(fn -> appearance(session) =~ "appearance=NSAppearanceNameAqua argument=none system=Light" end, "the app is not light: #{appearance(session)}")
    assert process(session) == started, "the app was started again to show the light appearance"
  end

  # No appearance asked for: the app is given none and follows the system's own.
  defp check("appearance: none asked for sets none", session) do
    settle!(fn -> appearance(session) =~ " system=" end, "the pad shows no system appearance: #{appearance(session)}")

    expected =
      case Regex.run(~r/ system=(Dark|Light) /, appearance(session), capture: :all_but_first) do
        ["Dark"] -> "appearance=NSAppearanceNameDarkAqua argument=none "
        ["Light"] -> "appearance=NSAppearanceNameAqua argument=none "
        nil -> flunk("the pad's system appearance is unreadable: #{appearance(session)}")
      end

    assert appearance(session) =~ expected, "the app does not follow the system's appearance with no argument: #{appearance(session)}"
  end

  ## Helpers

  # On the adapter process the module's cases share (UiAdapterConformance.share_adapter/1), an app
  # session of its own.
  defp with_pad(context, target, fun) do
    UiAdapterConformance.with_session(context, fn session ->
      call!(session, "start", %{"target" => target})
      fun.(session)
      :ok
    end)
  end

  defp call!(session, method, params) do
    case Session.call(session, method, params, @call_timeout_ms) do
      {:ok, result} -> result
      {:error, error} -> flunk("#{method} #{inspect(params)} failed: #{inspect(error)}")
    end
  end

  defp found(session, locator) do
    case Session.call(session, "find", locator, @call_timeout_ms) do
      {:ok, %{"elements" => elements}} -> Enum.map(elements, &element!/1)
      {:error, %{code: :not_found}} -> []
      {:error, error} -> flunk("find #{inspect(locator)} failed: #{inspect(error)}")
    end
  end

  defp find_one!(session, locator) do
    case found(session, locator) do
      [first | _rest] -> first
      [] -> flunk("nothing matches #{inspect(locator)}")
    end
  end

  defp element!(wire) do
    case Element.from_wire(wire) do
      {:ok, element} -> element
      {:error, {:invalid, message}} -> flunk("not a protocol element: #{message}")
    end
  end

  defp text_of(%Element{text: text, name: name}), do: text || name || ""

  # Every text that shows, of the first `Protocol.find_limit/0` texts: only on a pad with fewer
  # texts than that (the drag pad), where a label is read by its pattern rather than its words.
  defp texts(session), do: session |> found(%{"role" => "text"}) |> Enum.filter(&(:visible in &1.states))

  # A text by its words, through the platform's own query: a find answers only its first
  # `Protocol.find_limit/0` matches, so listing every text and picking one misses a row past them.
  defp text_element(session, wanted) do
    session |> found(%{"role" => "text", "text" => wanted}) |> Enum.find(&(:visible in &1.states and text_of(&1) == wanted))
  end

  defp text_element!(session, wanted), do: text_element(session, wanted) || flunk("no #{inspect(wanted)} shows")

  defp text_shown?(session, wanted), do: text_element(session, wanted) != nil

  defp shown!(session, wanted) do
    wait_text!(session, wanted)
    text_element!(session, wanted)
  end

  defp wait_text!(session, wanted) do
    settle!(fn -> text_shown?(session, wanted) end, fn -> "#{inspect(wanted)} never showed; #{texts_shown(session)}" end)
  end

  # What did show, for a failure's message only: the texts that show of the first
  # `Protocol.find_limit/0` the platform's query finds, so its cost is bounded and paid only then.
  defp texts_shown(session) do
    case Session.call(session, "find", %{"role" => "text"}, @call_timeout_ms) do
      {:ok, %{"elements" => elements}} ->
        shown = for element <- Enum.map(elements, &element!/1), :visible in element.states, do: text_of(element)
        "the texts that show (of the first #{length(elements)}): #{inspect(shown)}"

      {:error, error} ->
        "the texts that show could not be listed: #{inspect(error)}"
    end
  end

  defp window?(session, title), do: found(session, %{"role" => "window", "name" => title}) != []

  defp click!(session, %Element{handle: handle}), do: call!(session, "click", %{"target" => %{"handle" => handle}})

  defp centre(%Element{frame: {x, y, width, height}}), do: %{"x" => x + width / 2, "y" => y + height / 2}

  # An edge scroll's answer: it reached the edge, the row at that edge shows inside the scroll area
  # it names, and the answer's first or last text is that row.
  defp assert_edge!(session, edge, row, which) do
    assert edge["at_edge"] == true, "the edge scroll did not reach the edge: #{inspect(edge)}"
    assert get_in(edge, ["visible", Atom.to_string(which)]) == row, "the edge scroll's #{which} row is not #{row}: #{inspect(edge["visible"])}"
    %{"x" => area_x, "y" => area_y, "width" => area_width, "height" => area_height} = edge["scroll_area"]
    {x, y, width, height} = shown!(session, row).frame

    inside? = x >= area_x - 1 and y >= area_y - 1
    inside? = inside? and x + width <= area_x + area_width + 1 and y + height <= area_y + area_height + 1

    assert inside?,
           "#{row} at #{inspect({x, y, width, height})} is not inside the scroll area #{inspect(edge["scroll_area"])}"
  end

  defp assert_hid!(dragged) do
    assert dragged["via"] == "hid", "the drag did not go through the OS's input system: #{inspect(dragged)}"
    assert dragged["moves"] >= @drag_steps, "the drag sent #{inspect(dragged["moves"])} moves for #{@drag_steps} steps"
  end

  defp drag_pad!(session) do
    wait_text!(session, "Drag: none")
    find_one!(session, %{"name" => "Drag pad"})
  end

  # A drag of dx and dy pixels, as the pad's label reads it in points.
  defp wait_drag!(session, pad, dx, dy) do
    {_x, _y, width, _height} = pad.frame
    scale = width / @drag_pad_points
    {dx, dy} = {round(dx / scale), round(dy / scale)}

    settle!(
      fn -> Enum.any?(texts(session), &one_drag?(text_of(&1), dx, dy)) end,
      "the pad did not get one drag of dx #{dx} dy #{dy}: #{inspect(Enum.map(texts(session), &text_of/1))}"
    )
  end

  @doc "Whether the pad's label tells one drag: one press, several moves and one release, ending within a point of `dx` and `dy` away."
  def one_drag?(label, dx, dy) do
    case Regex.run(~r/^Drag: down (\d+) moved (\d+) up (\d+) dx (-?\d+) dy (-?\d+)$/, label, capture: :all_but_first) do
      nil ->
        false

      counts ->
        [down, moved, up, got_dx, got_dy] = Enum.map(counts, &String.to_integer/1)
        down == 1 and up == 1 and moved >= @least_moves and abs(got_dx - dx) <= 1 and abs(got_dy - dy) <= 1
    end
  end

  # The process that shows the pad, by its number.
  defp process(session), do: Regex.run(~r/ process=(\d+)$/, appearance(session), capture: :all_but_first)

  defp appearance(session) do
    case found(session, %{"test_id" => "appearance"}) do
      [element | _rest] -> text_of(element)
      [] -> ""
    end
  end

  defp settle!(check, message, waited \\ 0) do
    cond do
      check.() ->
        :ok

      waited >= @settle_ms ->
        flunk(if is_function(message, 0), do: message.(), else: message)

      true ->
        Process.sleep(100)
        settle!(check, message, waited + 100)
    end
  end
end
