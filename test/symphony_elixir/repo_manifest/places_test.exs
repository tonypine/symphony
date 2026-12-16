defmodule SymphonyElixir.RepoManifest.PlacesTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.RepoManifest
  alias SymphonyElixir.RepoManifest.{Ownership, Part, Places, Product}

  @ticket %{
    "description" => "A ticket's page",
    "params" => %{"id" => %{"pattern" => "[A-Z]+-[0-9]+", "example" => "SHOP-410", "description" => "the ticket"}},
    "launch_settings" => %{"environment" => "fixture"},
    "test_data" => %{"data" => "shop"},
    "open" => %{"request" => %{"ticket" => "{id}"}},
    "proof" => %{"report" => %{"ticket" => "{id}"}},
    "files" => ["macos/Ticket*.swift"]
  }
  @home %{"description" => "The home page", "open" => %{"request" => %{"page" => "home"}}, "proof" => %{"test_id" => "home"}}
  @settings %{
    "environment" => %{"values" => %{"fixture" => [], "live" => []}},
    "appearance" => %{"values" => %{"dark" => []}},
    "data" => %{"directory" => "fixtures"},
    "size" => %{"pattern" => "[0-9]+"},
    "broken" => %{"pattern" => "("}
  }
  @target %{"qa_root" => %{"env" => "ROOT", "open_request" => "open.json", "element_report" => "report.json"}}

  defp document(places, ui \\ %{}, platform \\ "macos") do
    ui = Map.merge(%{"target" => @target, "launch_settings" => @settings, "places" => places}, ui)
    %{"parts" => [%{"id" => "core"}, %{"id" => "app", "ui" => %{platform => ui}}]}
  end

  defp problems(places, ui \\ %{}, platform \\ "macos"), do: places |> document(ui, platform) |> Places.problems()

  defp place(name, document), do: {name, Places.from_document(name, document)}
  defp product(places), do: %Product{name: "app", kind: :client, platform: :macos, ui: %Product.Ui{places: Map.new(places, fn {name, document} -> place(name, document) end)}}

  test "a place's params fill its open and its proof, encoded in an address alone" do
    page = %{"description" => "A page", "params" => %{"name" => %{"pattern" => ".+", "example" => "a"}}, "open" => %{"url" => "/pages/{name}"}, "proof" => %{"report" => %{"title" => "{name}"}}}
    app = product(%{"ticket" => @ticket, "page" => page})

    assert {:ok, %{name: "ticket", values: %{"id" => "SHOP-1"}, open: %{"request" => %{"ticket" => "SHOP-1"}}, proof: %{"report" => %{"ticket" => "SHOP-1"}}}} =
             Places.resolve(app, "ticket", %{"id" => "SHOP-1"})

    assert {:ok, %{open: %{"url" => "/pages/a%20b%2Fc"}, proof: %{"report" => %{"title" => "a b/c"}}}} = Places.resolve(app, "page", %{"name" => "a b/c"})
    assert {:ok, %{values: %{"name" => "7"}}} = Places.resolve(app, "page", %{"name" => 7})
    assert %{values: %{"id" => "SHOP-410"}} = Places.example(app.ui.places["ticket"])
  end

  test "a name, a param or a value that is none of a place's is refused with the valid ones" do
    app = product(%{"ticket" => @ticket, "home" => @home})

    for {name, params, words} <- [
          {"tickets", nil, ["\"tickets\" is not a place of app", "`home`: The home page", "`ticket`: A ticket's page (params `id`: the ticket, such as `SHOP-410`)"]},
          {"ticket", nil, ["`id` is missing", "`ticket` takes `id`"]},
          {"ticket", %{"id" => "410"}, ["matching `[A-Z]+-[0-9]+`, not `410`"]},
          {"ticket", %{"id" => "SHOP-1\n"}, ["takes a value matching"]},
          {"ticket", %{"id" => ["SHOP-1"]}, ["not a text"]},
          {"ticket", %{"id" => "SHOP-1", "tab" => "x"}, ["\"tab\" is not a param of `ticket`"]},
          {"home", %{"id" => "x"}, ["`home` takes no params"]},
          {"home", "x", ["not an object of params by name"]}
        ] do
      assert {:error, refused} = Places.resolve(app, name, params)
      for word <- words, do: assert(refused =~ word)
    end

    assert {:error, none} = Places.resolve(%Product{name: "bare", kind: :client}, "home", nil)
    assert none =~ "bare declares no places"
  end

  test "the list names each place, its params with an example and the launch settings it needs" do
    app = product(%{"ticket" => @ticket, "home" => @home})

    assert Places.list(app) == [
             %{"place" => "home", "description" => "The home page"},
             %{
               "place" => "ticket",
               "description" => "A ticket's page",
               "params" => %{"id" => %{"description" => "the ticket", "example" => "SHOP-410"}},
               "launch_settings" => %{"environment" => "fixture"}
             }
           ]

    assert Places.settings(app.ui.places["ticket"]) == %{"environment" => "fixture", "data" => "shop"}
  end

  test "places that open and prove themselves have no problem" do
    steps = %{"description" => "A sheet", "open" => %{"steps" => [%{"open" => "home"}, %{"click" => %{"test_id" => "add"}}]}, "over" => "home", "proof" => %{"test_id" => "sheet"}, "parts" => ["core"]}
    assert problems(%{"home" => @home, "ticket" => @ticket, "sheet" => steps}) == []
    assert Places.problems(%{}) == []
  end

  test "each problem of a place says where it is and why" do
    steps = fn start, rest -> Map.merge(%{"description" => "s", "open" => %{"steps" => [%{"open" => start}]}, "proof" => %{"test_id" => "s"}}, rest) end

    for {places, why} <- [
          {%{"home" => Map.put(@home, "open", %{"url" => "/"})}, "open: only a web app is opened by url, not a macos one"},
          {%{"ticket" => Map.put(@ticket, "params", %{})}, "open: {id} is none of its params"},
          {%{"ticket" => Map.put(@ticket, "open", %{"request" => %{}})}, "params/id: open never uses {id}"},
          {%{"ticket" => Map.put(@ticket, "proof", %{"test_id" => "ticket"})}, "places/ticket/params/id: proof never uses {id}, so another `ticket` would pass for the one asked"},
          {%{"ticket" => put_in(@ticket, ["params", "id", "example"], "410")}, "params/id: the example \"410\" does not match"},
          {%{"ticket" => put_in(@ticket, ["params", "id", "pattern"], "(")}, "params/id: pattern \"(\" is not a regular expression"},
          {%{"a" => steps.("gone", %{})}, "a/open/steps: gone is no place of the app"},
          {%{"a" => steps.("ticket", %{}), "ticket" => @ticket}, "a/open/steps: ticket takes params"},
          {%{"a" => steps.("b", %{}), "b" => steps.("a", %{})}, "a/open/steps: a starts from b, which comes back to it"},
          {%{"a" => steps.("home", %{}), "home" => Map.put(@home, "launch_settings", %{"environment" => "fixture"})}, "home needs the launch settings environment fixture, and a does not name them"},
          {%{"home" => Map.put(@home, "launch_settings", %{"nope" => "x"})}, "launch_settings/nope: is not a launch setting of the app (appearance, broken, data, environment, size)"},
          {%{"home" => Map.put(@home, "launch_settings", %{"environment" => "x"})}, "launch_settings/environment: takes fixture, live, not x"},
          {%{"home" => Map.put(@home, "launch_settings", %{"size" => "x"})}, "launch_settings/size: takes a value matching [0-9]+, not x"},
          {%{"home" => Map.put(@home, "launch_settings", %{"appearance" => "dark"})}, "launch_settings/appearance: the appearance is whoever opens the place's to choose"},
          {%{"ticket" => put_in(@ticket, ["test_data", "environment"], "live")}, "test_data/environment: launch_settings has it as fixture, not live"},
          {%{"home" => Map.put(@home, "over", "home")}, "over: a place is not over itself"},
          {%{"home" => Map.put(@home, "over", "gone")}, "over: gone is no place of the app"},
          {%{"home" => Map.put(@home, "parts", ["gone"])}, "parts: gone is no part's id"}
        ] do
      assert Enum.any?(problems(places), &(&1 =~ why)), "#{why}: #{inspect(problems(places))}"
    end

    assert problems(%{"home" => Map.put(@home, "launch_settings", %{"broken" => "x"})}) == []
  end

  test "a request and a report are proved only by an app that has them, and a page by its path and title" do
    assert ["#/parts/1/ui/macos/places/home/open: a request needs the file" <> _rest] = problems(%{"home" => @home}, %{"target" => %{}})
    report = %{"home" => %{@home | "open" => %{"deep_link" => "app://home"}, "proof" => %{"report" => %{"page" => "home"}}}}
    assert Enum.any?(problems(report, %{"target" => %{}}), &(&1 =~ "target.qa_root names no element_report"))
    assert Enum.any?(problems(report, %{}, "android"), &(&1 =~ "a android app reports nothing of itself"))
    web = %{"home" => %{@home | "open" => %{"url" => "/"}, "proof" => %{"report" => %{"path" => "/", "page" => "x"}}}}
    assert problems(web, %{}, "web") == ["#/parts/1/ui/web/places/home/proof/report/page: a web page reports its path and its title"]
  end

  test "a screen's files that match nothing, and test data that is gone, are refused against the tree" do
    document = document(%{"ticket" => @ticket, "home" => @home})
    assert Places.tree_problems(document, ["macos/TicketView.swift", "fixtures/shop/a.json"]) == []

    assert Places.tree_problems(document, ["macos/Home.swift"]) == [
             "#/parts/1/ui/macos/places/ticket/files: macos/Ticket*.swift matches no file of the repository",
             "#/parts/1/ui/macos/places/ticket/test_data/data: the repository has no fixtures/shop"
           ]
  end

  test "a change reaches the places it declares anew or otherwise, and those whose screen it touches" do
    app = product(%{"ticket" => @ticket, "home" => @home, "board" => Map.put(@home, "parts", ["core"])})
    core = %Part{id: "core", kind: :library, paths: ["core"]}
    manifest = %RepoManifest{version: 7, parts: [core, %Part{id: "app", kind: :client, paths: ["macos"]}]}
    reached = &Places.reached(manifest, app, &1, &2)

    assert reached.(app.ui.places, ["docs/a.md"]) == []
    assert reached.(app.ui.places, ["macos/TicketView.swift"]) == ["home", "ticket"]
    assert reached.(app.ui.places, ["core/a.swift"]) == ["board"]
    assert reached.(Map.delete(app.ui.places, "home"), []) == ["home"]
    assert reached.(nil, []) == ["board", "home", "ticket"]

    # What opens the places is every place's.
    opened_by = put_in(app.ui.places_opened_by, ["macos/Open*.swift"])
    assert Places.reached(manifest, opened_by, app.ui.places, ["macos/OpenRequest.swift"]) == ["board", "home", "ticket"]
    assert Places.reached(manifest, opened_by, app.ui.places, ["docs/a.md"]) == []
    assert Places.reached(manifest, %{app | ui: nil}, %{}, ["docs/a.md"]) == []
    document = document(%{"home" => @home}, %{"places_opened_by" => ["macos/Open*.swift"]})
    assert Places.tree_problems(document, ["macos/Home.swift"]) == ["#/parts/1/ui/macos/places_opened_by: macos/Open*.swift matches no file of the repository"]
  end

  # What takes a request (`QAOpenRequest`, `QAWindowPlaces`) and what says where the app is
  # (`QAElementReport.State`, which the proofs read) open and prove every place, wherever they are used.
  test "Symphony's own map has each source of its app that opens a place, or says which shows, in places_opened_by" do
    {:ok, %RepoManifest{products: products}} = ".symphony/manifest.yml" |> File.read!() |> RepoManifest.parse()
    %{ui: %{places_opened_by: opened_by}} = Enum.find(products, &(&1.name == "mac-app"))

    opening =
      for file <- Path.wildcard("macos/Sources/**/*.swift"),
          code = file |> File.read!() |> String.replace(~r{//.*}, ""),
          code =~ ~r/\b(QAOpenRequest|QAWindowPlaces|struct QAElementReport|QAElementReport\.State)\b/,
          do: file

    assert "macos/Sources/SymphonyBar/SymphonyWindowController.swift" in opening
    assert for(file <- opening, not Enum.any?(opened_by, &Ownership.matches?(&1, file)), do: file) == []
  end

  test "a check's data that is not the place's own is a conflict, in words" do
    needed = %{"environment" => "fixture", "data" => "shop", "appearance" => "dark", "page" => "tickets"}
    {_name, ticket} = place("ticket", Map.put(@ticket, "launch_settings", needed))
    closed = %{description: "x", values: %{}, pattern: nil, directory: nil, effect: nil}
    folder = %{closed | values: nil, directory: "fixtures"}
    settings = %{"environment" => closed, "appearance" => closed, "page" => closed, "data" => folder, "texts" => %{folder | directory: "texts"}}
    conflict = &Places.setting_conflict(ticket, &1, settings)
    assert conflict.(%{source: "fixture", fixture: "fixtures/shop/"}) == nil
    assert conflict.(%{source: "fixture", fixture: "shop"}) == nil
    assert conflict.(%{source: "live"}) == "`ticket` opens only in data shop and environment fixture, and the check is set on live"
    assert conflict.(%{source: "fixture", fixture: "fixtures/other"}) == "`ticket` opens only in data shop, and the check is set on fixtures/other"
    # The directory itself is the app's default data, which is not the place's.
    assert conflict.(%{source: "fixture", fixture: "fixtures"}) == "`ticket` opens only in data shop, and the check is set on fixtures"
    # Another folder of data is beside the place's, not in its way.
    assert conflict.(%{source: "fixture", fixture: "texts/pt"}) == nil
    # What else the check is set on, a page as data alone, and a check that names no data yet.
    assert conflict.(%{appearance: "light", page: %{view: "home"}}) == "`ticket` opens only in appearance dark and page tickets, and the check is set on light and home"
    assert conflict.(%{appearance: "dark", page: %{view: "tickets", ticket: "T-1"}}) == nil
    assert conflict.(%{page: "Home"}) == nil
    # A place that needs a fixture is not opened on the live server, in an app with no `environment` either.
    {_name, stocked} = place("ticket", Map.put(@ticket, "launch_settings", %{"data" => "shop"}))
    assert Places.setting_conflict(stocked, %{source: "live"}, %{"data" => folder}) == "`ticket` opens only in data shop, and the check is set on live"
    {_name, home} = place("home", @home)
    assert Places.setting_conflict(home, %{source: "live"}, %{}) == nil
  end
end
