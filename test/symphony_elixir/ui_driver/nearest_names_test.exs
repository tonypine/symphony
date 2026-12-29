defmodule SymphonyElixir.UiDriver.NearestNamesTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.UiDriver.NearestNames

  @tree %{
    "role" => "window",
    "name" => "Save your work",
    "children" => [
      %{"role" => "button", "name" => "Save a copy", "test_id" => "copy"},
      %{"role" => "text", "text" => "Save"},
      %{"role" => "group", "children" => [%{"role" => "link", "name" => "Unsaved changes"}, %{"role" => "button", "name" => "SALVAR ação"}]},
      %{"role" => "button", "name" => "Save as", "states" => ["enabled"]}
    ]
  }

  defp names(locator, tree \\ @tree), do: NearestNames.names_with(locator, tree)

  test "a name stands for the shown ones that hold it as whole words, never as a part of a word" do
    assert names(%{"name" => "save"}) == ["Save a copy"]
    assert names(%{"name" => "Copy", "role" => "button", "test_id" => "copy"}) == ["Save a copy"]
    assert names(%{"name" => "save", "role" => "link"}) == []
    assert names(%{"name" => "save", "test_id" => "other"}) == []
    assert names(%{"name" => "aça"}) == []
    assert names(%{"name" => "a"}) == []
    assert names(%{"text" => "Save"}) == []
    assert names(%{"name" => "save"}, %{"role" => "button", "name" => "Save"}) == []
  end

  test "an element there under another role is told by its test id, its name or a part of its text" do
    for {field, value} <- [{"test_id", "copy"}, {"name", "Save a copy"}] do
      assert NearestNames.describe(%{"role" => "link", field => value}, @tree, %{}) =~ "It is there as role button:"
    end

    assert NearestNames.describe(%{"role" => "link", "text" => "a cop"}, @tree, %{}) =~ "It is there as role button:"
    assert NearestNames.describe(%{"role" => "link", "text" => "SAV"}, @tree, %{}) =~ "It is there as role text:"
  end

  test "the one element of the role asked for whose name holds the one asked is told before the same words under another role" do
    tree = %{"children" => [%{"role" => "button", "name" => "Search Ctrl K"}, %{"role" => "text", "text" => "Search"}]}
    said = NearestNames.describe(%{"role" => "button", "name" => "Search"}, tree, %{})
    assert said =~ ~s|The one button whose name holds "Search" is "Search Ctrl K": ask for it by that name.|
    refute said =~ "It is there as role"

    several = update_in(tree["children"], &[%{"role" => "button", "name" => "Search all"} | &1])
    assert NearestNames.describe(%{"role" => "button", "name" => "Search"}, several, %{}) =~ "It is there as role text:"
  end

  test "an element found by a part of its text is told by its text shortened, else by its name" do
    assert NearestNames.text_told(%{"name" => "Save", "text" => String.duplicate("x", 61)}, "XX") == String.duplicate("x", 60) <> "…"
    assert NearestNames.text_told(%{"name" => "Save", "text" => nil}, "sav") == "Save"
    assert NearestNames.text_told(%{"name" => "Close survey", "text" => "x"}, "close") == "Close survey"
    assert NearestNames.text_told(%{"name" => nil, "text" => "Whole"}, "other") == "Whole"
    assert NearestNames.text_told(%{"name" => nil}, "save") == nil
  end

  test "a name written in another case stands for the one that is it, though others hold it" do
    tree = %{"children" => for(name <- ["Save", "Save", "Save as"], do: %{"role" => "button", "name" => name})}
    assert names(%{"name" => "SAVE"}, tree) == ["Save"]
    assert names(%{"name" => "salvar ação"}) == ["SALVAR ação"]

    both = %{"children" => for(name <- ["Save", "save"], do: %{"role" => "button", "name" => name})}
    assert names(%{"name" => "SAVE"}, both) == ["Save", "save"]

    short = %{"children" => for(name <- ["OK", "ok", "ok then"], do: %{"role" => "button", "name" => name})}
    assert names(%{"name" => "Ok"}, short) == ["OK", "ok"]
  end

  test "of many names that hold it, the first eight are told" do
    said = NearestNames.describe_several("Item", for(index <- 1..9, do: "Item #{index}"))
    assert said =~ ~s|No element is named "Item", and 9 names hold it: "Item 1", |
    assert String.ends_with?(said, ~s|"Item 8" and others. Give one of them whole.|)
  end

  test "a long name is told whole, since a cut one names no element" do
    long = "Move down: " <> String.duplicate("São Paulo ", 15) <> "em 2025"
    assert NearestNames.describe_several("Move down", [long, "Move down: x"]) =~ ~s|"#{long}", |
    assert NearestNames.describe_left("Move down", [long]) =~ ~s|"#{long}"|

    row = %{"role" => "row", "name" => nil, "text" => String.duplicate("x", 301)}
    tree = %{"children" => [%{"role" => "row", "name" => long}, row, %{"role" => "row", "name" => nil, "text" => nil}]}
    assert NearestNames.of_role(%{"role" => "row"}, tree) == [long, String.duplicate("x", 300) <> "…"]
  end
end
