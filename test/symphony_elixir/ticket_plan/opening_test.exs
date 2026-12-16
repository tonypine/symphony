defmodule SymphonyElixir.TicketPlan.OpeningTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.RepoManifest.{Places, Product}
  alias SymphonyElixir.TicketPlan.Opening

  @fixtures %{description: "The fixtures", values: nil, pattern: nil, directory: "fixtures", effect: %{env: %{}}}

  defp app(places \\ ["home", "ticket"]) do
    all = %{
      "home" => %{"description" => "Home", "open" => %{"request" => %{}}, "proof" => %{"test_id" => "home"}},
      "ticket" => %{"description" => "A ticket", "params" => %{"id" => %{"pattern" => "[0-9]+", "example" => "7"}}, "open" => %{"request" => %{}}, "proof" => %{"test_id" => "t"}}
    }

    places = for {name, place} <- Map.take(all, places), into: %{}, do: {name, Places.from_document(name, place)}
    settings = %{"data" => @fixtures, "environment" => %{@fixtures | directory: nil, values: %{}}}
    ui = %Product.Ui{places: places, launch_settings: settings}
    %Product{name: "app", kind: :client, platform: :macos, ui: ui}
  end

  defp unknown(setting, extra \\ %{}, app \\ app(), kept \\ []) do
    Opening.unknown_starts([Map.merge(%{id: "c1", setting: setting}, extra)], kept, fn _check -> [app] end, fn "fixtures" -> ["busy", "quiet"] end)
  end

  test "a check that starts from a place its client declares, with its params and a folder it has, starts" do
    assert unknown(%{place: %{name: "home"}, fixture: "fixtures/busy/"}) == []
    assert unknown(%{place: %{name: "ticket", params: %{"id" => "3"}}, fixture: "fixtures"}) == []
    assert Opening.unknown_starts([%{id: "c1"}], [], fn _check -> [app()] end, & &1) == []
  end

  test "a place, a param or a fixture folder that does not exist is refused with the valid ones" do
    assert [place] = unknown(%{place: %{name: "tickets"}})
    assert place =~ ~s(check c1's `setting.place`: "tickets" is not a place of app. Its places: `home`: Home; `ticket`: A ticket)
    assert [param] = unknown(%{place: %{name: "ticket", params: %{"id" => "x"}}})
    assert param =~ "`id` takes a value matching"
    assert [none] = unknown(%{page: %{view: "home"}})
    assert none =~ "check c1 names no `setting.place`, where it starts: one of `home`: Home"
    assert [folder] = unknown(%{place: %{name: "home"}, fixture: "fixtures/gone"})
    assert folder =~ "fixtures/gone is not in the repository, and its `walked_on` does not say the change adds it: fixtures holds busy, quiet"
    assert [elsewhere] = unknown(%{place: %{name: "home"}, fixture: "seed/busy"})
    assert elsewhere =~ "is not a folder app can be started on: those are in fixtures"

    # Nor one the change adds where no launch setting reads it, or any of an app that takes none.
    added = %{walked_on: [%{path: "seed/busy/state.json", holds: "added"}]}
    assert unknown(%{place: %{name: "home"}, fixture: "seed/busy"}, added) == [elsewhere]
    none = put_in(app().ui.launch_settings, %{})
    assert [refused] = unknown(%{place: %{name: "home"}, fixture: "fixtures/busy"}, %{}, none)
    assert refused =~ "is not a folder app can be started on: it declares no launch setting that takes one, so the check's source is `live`"
  end

  test "a check set on other data than its place opens in is refused" do
    of_place = put_in(app().ui.places["home"].launch_settings, %{"environment" => "fixture", "data" => "busy"})
    checks = [%{id: "c1", setting: %{place: %{name: "home"}, source: "live"}}]
    unknown = Opening.unknown_starts(checks, [], fn _check -> [of_place] end, fn _directory -> nil end)
    assert unknown == ["check c1's `setting`: `home` opens only in data busy and environment fixture, and the check is set on live"]
  end

  test "what is not asked: a place of a check kept from before, one of a client with none, a folder the change adds or no one could list" do
    assert unknown(%{page: %{view: "home"}, fixture: "fixtures/gone"}, %{}, app(), ["c1"]) == []
    assert unknown(%{page: %{view: "home"}}, %{}, app([])) == []
    assert unknown(%{window: nil}, %{type: "design_match"}) == []
    added = %{walked_on: [%{path: "fixtures/gone/state.json", holds: "added"}]}
    assert unknown(%{place: %{name: "home"}, fixture: "fixtures/gone"}, added) == []
    checks = [%{id: "c1", setting: %{place: %{name: "home"}, fixture: "fixtures/gone"}}]
    assert Opening.unknown_starts(checks, [], fn _check -> [app()] end, fn _directory -> nil end) == []
  end
end
