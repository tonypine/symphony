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
end
