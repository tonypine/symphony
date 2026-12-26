defmodule SymphonyElixir.Runner.UiLogsTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.Runner.UiLogs

  defp entry(level, text, source \\ "console"), do: %{"level" => level, "text" => text, "source" => source}
  defp texts(%{"entries" => entries}), do: Enum.map(entries, & &1["text"])

  test "entries that fit are answered as they are, with nothing said of any left out" do
    entries = [entry("info", "up", "app:Server"), entry("error", "boom")]
    assert UiLogs.answer(entries, %{}) == %{"entries" => entries}
    assert UiLogs.answer([], %{"level" => "error"}) == %{"entries" => []}
  end

  test "too many for one answer: the errors and warnings, then the newest of each source, oldest first, and the rest counted" do
    long = String.duplicate("x", 180)
    old_error = entry("error", "old error")
    console = for number <- 1..200, do: entry("info", "c#{number} #{long}")
    server = for number <- 1..200, do: entry("info", "s#{number} #{long}", "app:Server")
    entries = [old_error] ++ console ++ server

    answer = UiLogs.answer(entries, %{})
    shown = answer["entries"]
    assert byte_size(Jason.encode!(answer)) < 21_000
    assert shown == Enum.filter(entries, &(&1 in shown))
    assert hd(shown) == old_error
    assert List.last(console) in shown
    assert List.last(server) in shown

    left = 401 - length(shown)
    assert %{"entries" => ^left, "levels" => %{"info" => ^left}, "sources" => %{"console" => of_console, "app:Server" => of_server}} = answer["left_out"]
    assert of_console + of_server == left
    assert abs(of_console - of_server) <= 1
    assert answer["more"] =~ "`all: true`"

    assert UiLogs.answer(entries, %{"all" => true}) == %{"entries" => entries}
    assert length(UiLogs.answer(entries, %{"all" => true, "source" => "app:Server"})["entries"]) == 200
  end

  test "one long entry is cut, saying by how much, and is whole with all; an entry with no source is counted as unnamed" do
    long = entry("info", String.duplicate("é", 2_005))
    assert [cut] = texts(UiLogs.answer([long], %{}))
    assert String.ends_with?(cut, "é… (5 more characters: ask with `all`)")
    assert UiLogs.answer([long], %{"all" => true}) == %{"entries" => [long]}

    unnamed = for _number <- 1..20, do: %{"level" => "debug", "text" => String.duplicate("y", 1_900)}
    assert %{"sources" => %{"unnamed" => 10}} = UiLogs.answer(unnamed, %{})["left_out"]
  end

  test "level takes that one and worse, source is exact, text is found whatever its case" do
    entries = [entry("debug", "a"), entry("info", "Fetched B"), entry("warning", "c"), entry("error", "d", "page")]
    assert texts(UiLogs.answer(entries, %{"level" => "warning"})) == ["c", "d"]
    assert texts(UiLogs.answer(entries, %{"source" => "page"})) == ["d"]
    assert texts(UiLogs.answer(entries, %{"text" => "fetched b"})) == ["Fetched B"]

    assert UiLogs.answer(entries, %{"source" => "app:Web"}) ==
             %{"entries" => [], "none_matched" => "None of the 4 entries matches. They come from console, page."}
  end

  test "a call it cannot take is refused in words, with one that works" do
    assert UiLogs.problem(%{"level" => "error", "source" => "page", "text" => "x", "all" => true}) == nil
    assert UiLogs.problem(%{"lines" => 5, "after" => 1}) =~ "{{tool:ui_logs}} takes no `after`, `lines`. It takes `level` (debug, info, warning, error: that one and worse)"
    assert UiLogs.problem(%{"level" => "fatal"}) =~ ~s(`level` is "fatal". It takes)
    assert UiLogs.problem(%{"all" => "yes"}) =~ ~s(`all` is "yes", not true or false.)
    assert UiLogs.problem(%{"text" => 5}) =~ ~s(`text` is 5, not a string. It takes)
    assert UiLogs.properties() |> Map.keys() |> Enum.sort() == ~w(all level source text)
  end
end
