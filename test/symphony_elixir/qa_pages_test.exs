defmodule SymphonyElixir.QaPagesTest do
  # The pages of Symphony.app's window `qa_launch_app` opens the app on (TP-1664).
  use ExUnit.Case, async: true

  alias SymphonyElixir.QaPages

  @window_swift Path.expand("../../macos/Sources/SymphonyBarCore/SymphonyWindow.swift", __DIR__)

  # The app's `SymphonyView` cases, in order, each with its title, read from the Swift source.
  defp swift_pages do
    source = File.read!(@window_swift)
    [_all, cases] = Regex.run(~r/public enum SymphonyView[^{]*\{.*?\n    case ([a-z, ]+)\n/s, source)
    [_all, titles] = Regex.run(~r/public var title: String \{\n        switch self \{\n(.*?)\n        \}/s, source)
    titles = Map.new(Regex.scan(~r/case \.(\w+): "([^"]+)"/, titles), fn [_line, name, title] -> {name, title} end)
    for name <- String.split(cases, ", "), do: %{name: name, title: Map.fetch!(titles, name)}
  end

  test "lists every page of the app's window, by name and title, in sidebar order" do
    assert QaPages.all() == swift_pages()
    assert length(QaPages.all()) == 15
  end

  test "names a page by its name or title, whatever the case" do
    assert QaPages.named("overview") == {:ok, %{name: "overview", title: "Home"}}
    assert QaPages.named(" HOME\n") == {:ok, %{name: "overview", title: "Home"}}
    assert QaPages.named("Tickets") == {:ok, %{name: "tickets", title: "Tickets"}}
    assert QaPages.named("the Home page") == :error
    assert QaPages.named("") == :error
    assert QaPages.listing() =~ "`inbox` (Inbox), `overview` (Home), `journal` (Journal)"
  end

  test "places a plan's free-text page: a ticket's page, a page of the window, or unknown" do
    assert QaPages.place("Tickets") == {:page, %{name: "tickets", title: "Tickets"}}
    assert QaPages.place("the Home page") == {:page, %{name: "overview", title: "Home"}}
    assert QaPages.place("Quality tab") == {:page, %{name: "quality", title: "Quality"}}
    assert QaPages.place("TP-1609's page") == {:ticket, "TP-1609"}
    assert QaPages.place("the ticket page of tp-7") == {:ticket, "TP-7"}
    assert QaPages.place("The board of cards") == :unknown
    assert QaPages.place(nil) == :unknown
  end

  test "knows a ticket identifier" do
    assert QaPages.ticket?("TP-12")
    assert QaPages.ticket?("tp-12")
    refute QaPages.ticket?("TP-12 page")
    refute QaPages.ticket?("Tickets")
    refute QaPages.ticket?(12)
  end

  describe "where a QA walk starts (TP-1695)" do
    test "reads the data a plan's setting holds, by name or title, with atom or string keys" do
      assert QaPages.start(%{view: "tickets"}) == %{view: "tickets"}
      assert QaPages.start(%{"view" => "Home"}) == %{view: "overview"}
      assert QaPages.start(%{"ticket" => " shop-410 "}) == %{ticket: "SHOP-410"}
      assert QaPages.start(%{ticket: "SHOP-410", view: "Tickets"}) == %{ticket: "SHOP-410", view: "tickets"}
      # A part that names nothing is left out, and data that names nowhere is no start place.
      assert QaPages.start(%{ticket: "SHOP-410", view: "board"}) == %{ticket: "SHOP-410"}
      assert QaPages.start(%{"ticket" => "SHOP 410", "view" => 3}) == nil
      assert QaPages.start(%{}) == nil
      assert QaPages.start(nil) == nil
    end

    test "reads a stored plan's free text once into the same data" do
      assert QaPages.start("SHOP-410's page") == %{ticket: "SHOP-410"}
      assert QaPages.start("the Home page") == %{view: "overview"}
      assert QaPages.start("Tickets") == %{view: "tickets"}
      assert QaPages.start("Ticket page") == nil
    end

    test "carries a stored setting's page as data, and leaves one that names nowhere as it is" do
      assert QaPages.started(%{source: "live", page: "SHOP-410's page"}) == %{source: "live", page: %{ticket: "SHOP-410"}}
      assert QaPages.started(%{"source" => "live", "page" => "Tickets"}) == %{"source" => "live", "page" => %{view: "tickets"}}
      assert QaPages.started(%{source: "live", page: %{view: "tickets"}}) == %{source: "live", page: %{view: "tickets"}}
      assert QaPages.started(%{source: "live", page: "Ticket page"}) == %{source: "live", page: "Ticket page"}
      assert QaPages.started(nil) == nil

      # A window stored in points, from before plans gave pixels, is the same real size in pixels.
      assert QaPages.started(%{"window" => %{"width" => 1440, "height" => 900}}) == %{"window" => %{width_pixels: 2880, height_pixels: 1800}}
    end

    test "says a start place as a person reads it" do
      assert QaPages.start_text(%{view: "overview"}) == "Home"
      assert QaPages.start_text(%{ticket: "SHOP-410"}) == "SHOP-410's page"
      assert QaPages.start_text(%{ticket: "SHOP-410", view: "tickets"}) == "SHOP-410's page over Tickets"
    end
  end
end
