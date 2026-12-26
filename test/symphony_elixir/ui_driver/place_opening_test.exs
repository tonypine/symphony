defmodule SymphonyElixir.UiDriver.PlaceOpeningTest do
  # What the shared code makes of an adapter's answers, on a scripted adapter; that a real one answers
  # so is the conformance suite's (`SymphonyElixir.UiAdapterConformance`).
  use ExUnit.Case, async: true

  alias SymphonyElixir.RepoManifest.{Places, Product}
  alias SymphonyElixir.UiDriver.{NearestNames, PlaceCheck, PlaceOpening}

  @places Map.new(
            %{
              "home" => %{"description" => "Home", "open" => %{"url" => "/"}, "proof" => %{"test_id" => "home"}},
              "ticket" => %{
                "description" => "A ticket",
                "params" => %{"id" => %{"pattern" => "[0-9]+", "example" => "7"}},
                "open" => %{"request" => %{"ticket" => "{id}"}},
                "proof" => %{"report" => %{"ticket" => "{id}", "sheet" => nil}}
              },
              "sheet" => %{
                "description" => "The add sheet",
                "open" => %{
                  "steps" => [
                    %{"open" => "home"},
                    %{"click" => %{"test_id" => "add"}},
                    %{"type" => %{"target" => %{"test_id" => "name"}, "text" => "x"}},
                    %{"key" => %{"key" => "enter"}},
                    %{"wait_for" => %{"test_id" => "sheet"}}
                  ]
                },
                "over" => "home",
                "proof" => %{"test_id" => "sheet"}
              }
            },
            fn {name, place} -> {name, Places.from_document(name, place)} end
          )

  defp element(test_id, states \\ ["visible"]), do: %{"handle" => test_id, "test_id" => test_id, "states" => states}

  # An app that shows elements and says a report: `answer` overrides a call's answer, and state keeps the calls.
  defp session(answer, extra \\ %{}) do
    request = fn method, params, calls ->
      {answer.(method, params, calls) || default(method, params), [{method, params} | calls]}
    end

    Map.merge(%{places: @places, request: request, shown_within_ms: 30, poll_ms: 1}, extra)
  end

  defp default("find", %{"test_id" => test_id}), do: {:ok, %{"elements" => [element(test_id)]}}
  defp default("status", _params), do: {:ok, %{"state" => "running"}}
  defp default(_method, _params), do: {:ok, %{}}

  defp open(name, values, answer) do
    destination = %{(@places |> Map.fetch!(name) |> Places.example()) | name: name}

    destination =
      if values == %{},
        do: destination,
        else: with({:ok, filled} <- Places.resolve_among(@places, "app", name, values), do: filled)

    PlaceOpening.open(destination, session(answer), [])
  end

  # An app whose report is `report`.
  defp says(report), do: fn method, _params, _calls -> if method == "status", do: {:ok, %{"report" => report}} end

  test "recorded steps are replayed in order, an element that went stale looked up again" do
    stale_once = fn
      "click", _params, calls -> if not List.keymember?(calls, "click", 0), do: {:error, "stale", "gone"}
      _method, _params, _calls -> nil
    end

    assert {{:ok, %{"place" => "sheet"}}, calls} = open("sheet", %{}, stale_once)
    acts = for {method, params} <- Enum.reverse(calls), method in ["open", "click", "type", "key"], do: {method, params}

    assert acts == [
             {"open", %{"location" => "/"}},
             {"click", %{"target" => %{"handle" => "add"}}},
             {"click", %{"target" => %{"handle" => "add"}}},
             {"type", %{"target" => %{"handle" => "name"}, "text" => "x", "replace" => true}},
             {"key", %{"key" => "Enter"}}
           ]
  end

  test "a place's proof and steps ask for a text whole, so one that only contains it never proves the place" do
    steps = [%{"click" => %{"text" => "Save"}}]
    proof = %{"test_id" => "status", "text" => "Saved"}
    saved = Places.from_document("saved", %{"description" => "Saved", "open" => %{"steps" => steps}, "proof" => proof})

    contained = fn "find", params, _calls ->
      if params["whole_text_only"], do: {:error, "not_found", "none"}, else: {:ok, %{"elements" => [element("status")]}}
    end

    shown = fn method, _params, _calls -> if method == "find", do: {:ok, %{"elements" => [element("status")]}} end

    assert {{:ok, []}, _calls} = PlaceOpening.showing(session(contained, %{places: %{"saved" => saved}}), [])
    assert {{:ok, %{"place" => "saved"}}, calls} = PlaceOpening.open(%{Places.example(saved) | name: "saved"}, session(shown, %{places: %{"saved" => saved}}), [])

    assert for({"find", params} <- Enum.reverse(calls), do: params) == [
             %{"text" => "Save", "whole_text_only" => true},
             %{"test_id" => "status", "text" => "Saved", "whole_text_only" => true}
           ]
  end

  test "a recorded key that is no key fails its step, and is never sent" do
    [home, _click, _type, key, _wait] = @places["sheet"].open["steps"]
    places = put_in(@places["sheet"].open["steps"], [home, put_in(key["key"]["key"], "entre")])
    session = session(fn _method, _params, _calls -> nil end, %{places: places})

    destination = %{Places.example(places["sheet"]) | name: "sheet"}
    assert {{:error, "invalid_params", detail}, calls} = PlaceOpening.open(destination, session, [])
    assert detail =~ ~s(step 2, {"key":{"key":"entre"}}: `key` is "entre", which names no key. Nearest: Enter)
    refute List.keymember?(calls, "key", 0)
  end

  test "a step that fails is named, with what shows; a gap or a fault of any call is passed on as it is" do
    hidden = fn
      "find", %{"test_id" => "add"}, _calls -> {:ok, %{"elements" => [element("add", [])]}}
      "find", %{"test_id" => "sheet"}, _calls -> {:ok, %{"elements" => []}}
      _method, _params, _calls -> nil
    end

    assert {{:error, "not_found", detail}, _calls} = open("sheet", %{}, hidden)
    assert detail =~ "`sheet` did not open: step 2"
    assert detail =~ ~s(nothing matching {"test_id":"add"} shows)
    assert detail =~ "The app is on `home`"

    assert {{:gap, %{}}, _calls} = open("sheet", %{}, fn method, _params, _calls -> if method == "click", do: {:gap, %{}} end)
    assert {{:fault, %{}}, _calls} = open("home", %{}, fn method, _params, _calls -> if method == "find", do: {:fault, %{}} end)
    lost = fn method, params, _calls -> if method == "find" and params["test_id"] == "add", do: {:fault, %{}} end
    assert {{:fault, %{}}, _calls} = open("sheet", %{}, lost)
    assert {{:fault, %{}}, _calls} = open("ticket", %{}, fn method, _params, _calls -> if method == "status", do: {:fault, %{}} end)
  end

  test "the app's answer to the request is no proof: the report is read after it, its params with it" do
    says = fn report -> fn method, _params, _calls -> if method == "status", do: {:ok, %{"report" => report}} end end
    assert {{:ok, %{"place" => "ticket", "params" => %{"id" => "9"}}}, _calls} = open("ticket", %{"id" => "9"}, says.(%{"ticket" => 9}))

    assert {{:error, "place_not_shown", detail}, _calls} = open("ticket", %{"id" => "9"}, says.(%{"ticket" => 8}))
    assert detail =~ ~s(`ticket` {"id":"9"} was opened, and 0.03 s later its proof does not show: expected the app's report to say)
    assert detail =~ ~s(`ticket` {"id":"8"})
    assert detail =~ ~s(its report says {"ticket":8})

    assert {{:error, "place_not_shown", silent}, _calls} = open("ticket", %{}, fn _method, _params, _calls -> nil end)
    assert silent =~ "it has written no report"

    nowhere = fn method, _params, _calls -> if method == "find", do: {:error, "not_found", "nothing"} end
    assert {{:error, "place_not_shown", none}, _calls} = open("home", %{}, nowhere)
    assert none =~ ~s(expected the element {"test_id":"home"}. The app is on none of its places.)
  end

  test "a place whose page the server answered with an error says the error" do
    failing = fn
      "find", _params, _calls -> {:error, "not_found", "nothing"}
      "status", _params, _calls -> {:ok, %{"page" => %{"url" => "http://app.test/", "http_status" => 500}}}
      _method, _params, _calls -> nil
    end

    assert {{:error, "place_not_shown", detail}, _calls} = open("home", %{}, failing)
    assert String.ends_with?(detail, "The app is on none of its places; its page http://app.test/ was answered HTTP 500.")
  end

  test "a page's path is compared decoded, as the browser and the manifest may write it otherwise" do
    page = %{
      "description" => "A user",
      "params" => %{"mail" => %{"pattern" => "[^/]+", "example" => "a@b.c"}},
      "open" => %{"url" => "/users/{mail}"},
      "proof" => %{"report" => %{"path" => "/users/{mail}"}}
    }

    places = %{"user" => Places.from_document("user", page)}
    at = fn path -> session(says(%{"path" => path}), %{places: places}) end

    for path <- ["/users/a%40b.c", "/users/a@b.c"] do
      assert {{:ok, %{"place" => "user"}}, calls} = PlaceOpening.open(Places.example(places["user"]), at.(path), [])
      assert {"open", %{"location" => "/users/a%40b.c"}} in calls
      assert {{:ok, [%{"params" => %{"mail" => "a@b.c"}}]}, _calls} = PlaceOpening.showing(at.(path), [])
    end

    assert {{:error, "place_not_shown", _detail}, _calls} = PlaceOpening.open(Places.example(places["user"]), at.("/users/%zz"), [])

    # A value that reads as an encoding itself is decoded once, in the address alone: never `50%`.
    site = %Product{name: "site", kind: :client, platform: :web, ui: %Product.Ui{places: places}}
    {:ok, odd} = Places.resolve(site, "user", %{"mail" => "50%25"})
    assert {{:ok, %{"place" => "user"}}, calls} = PlaceOpening.open(odd, at.("/users/50%2525"), [])
    assert {"open", %{"location" => "/users/50%2525"}} in calls
    assert {{:ok, [%{"params" => %{"mail" => "50%25"}}]}, _calls} = PlaceOpening.showing(at.("/users/50%2525"), [])
    assert {{:error, "place_not_shown", _detail}, _calls} = PlaceOpening.open(odd, at.("/users/50%25"), [])

    # A path the manifest itself writes encoded is the same page.
    cafe = Places.from_document("cafe", %{"description" => "x", "open" => %{"url" => "/caf%C3%A9"}, "proof" => %{"report" => %{"path" => "/caf%C3%A9"}}})
    assert {{:ok, %{"place" => "cafe"}}, _calls} = PlaceOpening.open(Places.example(cafe), session(says(%{"path" => "/caf%C3%A9"}), %{places: %{"cafe" => cafe}}), [])
  end

  test "a param a report says twice is read once, and the two must agree; a value ends where its text does" do
    twice = %{
      "description" => "x",
      "params" => %{"id" => %{"pattern" => "[0-9]+", "example" => "7"}},
      "open" => %{"url" => "/{id}"},
      "proof" => %{"report" => %{"title" => "{id} of {id}", "path" => "/{id}"}}
    }

    places = %{"twice" => Places.from_document("twice", twice)}
    showing = fn report -> report |> says() |> session(%{places: places}) |> PlaceOpening.showing([]) |> elem(0) end
    assert showing.(%{"title" => "7 of 7", "path" => "/7"}) == {:ok, [%{"place" => "twice", "params" => %{"id" => "7"}}]}
    assert showing.(%{"title" => "7 of 8", "path" => "/7"}) == {:ok, []}
    assert showing.(%{"title" => "7 of 7", "path" => "/8"}) == {:ok, []}
    assert showing.(%{"title" => "7 of 7", "path" => "/7\n"}) == {:ok, []}
  end

  test "what shows cannot always be read" do
    broken = fn method, _params, calls -> if method == "status" and length(calls) > 1, do: {:error, "app_crashed", "gone"} end
    assert {{:error, "app_crashed", _detail}, _calls} = open("ticket", %{}, broken)
    refused = fn method, _params, _calls -> if method in ["open", "status"], do: {:error, "app_crashed", "gone"} end
    assert {{:error, "app_crashed", detail}, _calls} = open("ticket", %{}, refused)
    assert detail =~ "What the app is on could not be read."
  end

  test "the place that shows is the one on top, its params read from the report, or known from its opening" do
    shown = fn report ->
      said = fn method, _params, _calls -> if method == "status", do: {:ok, %{"report" => report}} end
      {answer, _calls} = PlaceOpening.showing(session(said), [])
      answer
    end

    # Every element shows: home lies under its sheet.
    assert shown.(%{"ticket" => "12"}) == {:ok, [%{"place" => "sheet"}, %{"place" => "ticket", "params" => %{"id" => "12"}}]}
    assert shown.(%{"ticket" => "x"}) == {:ok, [%{"place" => "sheet"}]}
    assert shown.(%{"ticket" => "12", "sheet" => "pause"}) == {:ok, [%{"place" => "sheet"}]}

    of_row = %{"params" => %{"id" => %{"pattern" => ".+", "example" => "1"}}, "proof" => %{"test_id" => "row-{id}"}}
    row = Places.from_document("row", Map.merge(of_row, %{"description" => "r", "open" => %{"url" => "/{id}"}}))
    rows = fn known -> session(fn _method, _params, _calls -> nil end, %{places: %{"row" => row}, known: known}) end
    on_row = fn known -> known |> rows.() |> PlaceOpening.showing([]) |> elem(0) end
    assert on_row.(nil) == {:ok, []}
    assert on_row.(%{name: "row", values: %{"id" => "4"}}) == {:ok, [%{"place" => "row", "params" => %{"id" => "4"}}]}

    gone = fn method, _params, _calls -> if method == "find", do: {:fault, %{}} end
    assert {{:fault, %{}}, _calls} = PlaceOpening.showing(session(gone), [])
    looped = Map.new(@places, fn {name, place} -> {name, %{place | over: if(name == "home", do: "sheet", else: "home")}} end)
    assert PlaceOpening.under("sheet", looped) == ["home", "sheet"]
  end

  describe "the check of the places" do
    defp check(names, held, opened \\ fn _name -> {:ok, %{}} end) do
      app = %{
        open: fn %{name: name}, opened_names -> {opened.(name), opened_names ++ [name]} end,
        holding: fn %{name: name}, opened_names -> {held.(name), opened_names} end
      }

      PlaceCheck.run(names, @places, app, [])
    end

    test "opens each from another, and a proof that also holds elsewhere fails its place" do
      held = fn name -> {:ok, [{name, %{}}, {"home", %{}}]} end
      assert {outcomes, ["home", "sheet", "ticket"]} = check(["home", "sheet", "ticket"], held)
      assert [%{place: "home", problem: problem}, %{place: "sheet", problem: nil}, %{place: "ticket", problem: nil}] = outcomes
      assert problem =~ "its proof also holds on `ticket`"
    end

    test "names why a place did not open, and what could not be read on it" do
      opened = fn name -> if name == "home", do: {:error, "place_not_shown", "nothing shows"}, else: {:gap, %{"gap" => "ui_open.request"}} end
      assert {[%{problem: "place_not_shown: nothing shows"}, %{problem: gap}], _names} = check(["home", "ticket"], fn _name -> {:ok, []} end, opened)
      assert gap =~ "ui_open.request"
      assert {[%{problem: unread}], _names} = check(["home"], fn _name -> {:error, "timeout", "late"} end)
      assert unread =~ "could not be read: timeout: late"
      assert {[], []} = check([], fn _name -> {:ok, []} end)
    end

    test "an app's only place is opened from wherever it starts" do
      app = %{
        open: fn _destination, opens -> {{:ok, %{}}, opens + 1} end,
        holding: fn _destination, opens -> {{:ok, []}, opens} end
      }

      assert {[%{place: "home", problem: nil}], 1} = PlaceCheck.run(["home"], Map.take(@places, ["home"]), app, 0)
    end
  end

  describe "the nearest names" do
    @tree %{
      "role" => "window",
      "children" => [
        %{"role" => "button", "name" => "Save", "test_id" => "save-button", "text" => "Save"},
        %{"role" => "button", "name" => "Save", "test_id" => "save-button"},
        %{"role" => "text", "name" => nil, "text" => "Settings page"},
        %{"role" => "button", "name" => "Quit"}
      ]
    }

    test "are those most like the text asked, each once, and at most five" do
      assert [%{"role" => "button", "name" => "Save", "test_id" => "save-button"}] = NearestNames.nearest(%{"test_id" => "save_buton"}, @tree)
      assert NearestNames.nearest(%{"name" => "zzz"}, @tree) == []
      assert NearestNames.nearest(%{"role" => "button"}, @tree) == []
      # An element known by its text is told by it, a long one shortened.
      assert NearestNames.nearest(%{"text" => "Settings"}, @tree) == [%{"role" => "text", "text" => "Settings page"}]
      long = %{"children" => [%{"role" => "text", "name" => nil, "text" => "Terms " <> String.duplicate("x", 400)}]}
      assert [%{"text" => told}] = NearestNames.nearest(%{"text" => "Terms"}, long)
      assert String.length(told) == 301 and String.ends_with?(told, "x…")
      # Words asked for as plain text that are a heading's are told with its role and that text: only the role differs.
      heading = %{"role" => "heading", "name" => "How it was made", "text" => "How it was made"}
      assert NearestNames.nearest(%{"role" => "text", "text" => "How it was made"}, %{"children" => [heading]}) == [heading]
      assert NearestNames.nearest(%{"name" => "How it was"}, %{"children" => [heading]}) == [Map.delete(heading, "text")]
      many = %{"children" => for(number <- 1..9, do: %{"role" => "row", "name" => "Item #{number}"})}
      assert length(NearestNames.nearest(%{"name" => "Item"}, many)) == 5
    end

    test "say when the name is a place's, or its proof's" do
      assert NearestNames.describe(%{"name" => "Ticket"}, nil, @places) ==
               ~s(What is on the screen could not be read. It names the place `ticket`: open it with {{tool:ui_open}} {"params":{"id":"7"},"place":"ticket"}.)

      assert NearestNames.describe(%{"test_id" => "home"}, @tree, @places) =~ ~s(No name on the screen is like it. It names the place `home`)
      assert NearestNames.describe(%{"name" => "save"}, @tree, @places) =~ "Nearest on the screen: {"
    end

    test "are only of what the screen shows" do
      left_out = %{"role" => "text", "name" => nil, "text" => "The component failed to render", "states" => ["enabled"]}
      shown = %{"role" => "text", "name" => nil, "text" => "The component", "states" => ["enabled", "visible"]}
      tree = %{"role" => "window", "states" => ["enabled", "visible"], "children" => [%{"role" => "group", "states" => ["enabled"], "children" => [left_out]}, shown]}

      assert NearestNames.nearest(%{"text" => "The component failed"}, tree) == [%{"role" => "text", "text" => "The component"}]
      assert NearestNames.nearest(%{"text" => "The component failed"}, %{tree | "children" => [left_out]}) == []
    end

    test "with none alike, say what the screen has of the role asked for" do
      assert NearestNames.describe(%{"role" => "link", "text" => "settings  PAGE"}, @tree, %{}) =~ "It is there as role text: ask for it with that role"
      assert NearestNames.describe(%{"role" => "button", "name" => "Housing"}, @tree, %{}) == ~s(No name on the screen is like it. The screen's button elements: "Save", "Quit".)
      assert NearestNames.describe(%{"role" => "link", "name" => "Housing"}, @tree, %{}) == "No name on the screen is like it."
      assert NearestNames.describe(%{"name" => "Housing"}, @tree, %{}) == "No name on the screen is like it."

      links = for number <- 1..9, do: %{"role" => "link", "name" => nil, "text" => "Link #{number} " <> String.duplicate("x", 80), "states" => ["visible"]}
      hidden = %{"role" => "link", "name" => "Skip", "states" => []}
      said = NearestNames.of_role(%{"role" => "link"}, %{"children" => [hidden, %{"role" => "link", "name" => ""} | links]})
      assert length(said) == 8 and hd(said) == "Link 1 " <> String.duplicate("x", 53) <> "…"
    end
  end
end
