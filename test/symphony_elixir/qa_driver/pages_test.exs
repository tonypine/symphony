defmodule SymphonyElixir.QaDriver.PagesTest do
  # The pages of Symphony.app's window `qa_launch_app` opens the app on (TP-1664).
  use ExUnit.Case, async: true

  alias SymphonyElixir.QaDriver.Pages

  @window_swift Path.expand("../../../macos/Sources/SymphonyBarCore/SymphonyWindow.swift", __DIR__)

  # The app's `SymphonyView` cases, in order, each with its title, read from the Swift source.
  defp swift_pages do
    source = File.read!(@window_swift)
    [_all, cases] = Regex.run(~r/public enum SymphonyView[^{]*\{.*?\n    case ([a-z, ]+)\n/s, source)
    [_all, titles] = Regex.run(~r/public var title: String \{\n        switch self \{\n(.*?)\n        \}/s, source)
    titles = Map.new(Regex.scan(~r/case \.(\w+): "([^"]+)"/, titles), fn [_line, name, title] -> {name, title} end)
    for name <- String.split(cases, ", "), do: %{name: name, title: Map.fetch!(titles, name)}
  end

  test "lists every page of the app's window, by name and title, in sidebar order" do
    assert Pages.all() == swift_pages()
    assert length(Pages.all()) == 15
  end

  test "names a page by its name or title, whatever the case" do
    assert Pages.named("overview") == {:ok, %{name: "overview", title: "Home"}}
    assert Pages.named(" HOME\n") == {:ok, %{name: "overview", title: "Home"}}
    assert Pages.named("Tickets") == {:ok, %{name: "tickets", title: "Tickets"}}
    assert Pages.named("the Home page") == :error
    assert Pages.named("") == :error
    assert Pages.listing() =~ "`inbox` (Inbox), `overview` (Home), `journal` (Journal)"
  end

  test "places a plan's free-text page: a ticket's page, a page of the window, or unknown" do
    assert Pages.place("Tickets") == {:page, %{name: "tickets", title: "Tickets"}}
    assert Pages.place("the Home page") == {:page, %{name: "overview", title: "Home"}}
    assert Pages.place("Quality tab") == {:page, %{name: "quality", title: "Quality"}}
    assert Pages.place("TP-1609's page") == {:ticket, "TP-1609"}
    assert Pages.place("the ticket page of tp-7") == {:ticket, "TP-7"}
    assert Pages.place("The board of cards") == :unknown
    assert Pages.place(nil) == :unknown
  end

  test "knows a ticket identifier" do
    assert Pages.ticket?("TP-12")
    assert Pages.ticket?("tp-12")
    refute Pages.ticket?("TP-12 page")
    refute Pages.ticket?("Tickets")
    refute Pages.ticket?(12)
  end

  describe "where a QA walk starts (TP-1695)" do
    test "reads the data a plan's setting holds, by name or title, with atom or string keys" do
      assert Pages.start(%{view: "tickets"}) == %{view: "tickets"}
      assert Pages.start(%{"view" => "Home"}) == %{view: "overview"}
      assert Pages.start(%{"ticket" => " shop-410 "}) == %{ticket: "SHOP-410"}
      assert Pages.start(%{ticket: "SHOP-410", view: "Tickets"}) == %{ticket: "SHOP-410", view: "tickets"}
      # A part that names nothing is left out, and data that names nowhere is no start place.
      assert Pages.start(%{ticket: "SHOP-410", view: "board"}) == %{ticket: "SHOP-410"}
      assert Pages.start(%{"ticket" => "SHOP 410", "view" => 3}) == nil
      assert Pages.start(%{}) == nil
      assert Pages.start(nil) == nil
    end

    test "reads a stored plan's free text once into the same data" do
      assert Pages.start("SHOP-410's page") == %{ticket: "SHOP-410"}
      assert Pages.start("the Home page") == %{view: "overview"}
      assert Pages.start("Tickets") == %{view: "tickets"}
      assert Pages.start("Ticket page") == nil
    end

    test "carries a stored setting's page as data, and leaves one that names nowhere as it is" do
      assert Pages.started(%{source: "live", page: "SHOP-410's page"}) == %{source: "live", page: %{ticket: "SHOP-410"}}
      assert Pages.started(%{"source" => "live", "page" => "Tickets"}) == %{"source" => "live", "page" => %{view: "tickets"}}
      assert Pages.started(%{source: "live", page: %{view: "tickets"}}) == %{source: "live", page: %{view: "tickets"}}
      assert Pages.started(%{source: "live", page: "Ticket page"}) == %{source: "live", page: "Ticket page"}
      assert Pages.started(nil) == nil
    end

    test "says a start place as a person reads it" do
      assert Pages.start_text(%{view: "overview"}) == "Home"
      assert Pages.start_text(%{ticket: "SHOP-410"}) == "SHOP-410's page"
      assert Pages.start_text(%{ticket: "SHOP-410", view: "tickets"}) == "SHOP-410's page over Tickets"
    end
  end
end
