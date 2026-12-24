defmodule SymphonyElixir.UiDriver.CatalogEntriesTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.UiDriver.CatalogEntries

  @entries [
    %{"component" => "pageband", "states" => ["default", "with-lead"]},
    %{"component" => "Row", "states" => ["default"]},
    %{"component" => "row", "states" => ["default", "Default"]}
  ]

  defp listed(component, state), do: CatalogEntries.listed_names(@entries, %{"component" => component, "state" => state})

  test "a component and a state written as the code names them are the ones the catalog lists" do
    assert listed("PageBand", "Default") == %{"component" => "pageband", "state" => "default"}
    assert listed("PageBand", "WithLead") == %{"component" => "pageband", "state" => "with-lead"}
    assert listed("pageband", "With lead") == %{"component" => "pageband", "state" => "with-lead"}
  end

  test "a name that fits none or several stays as it was asked" do
    assert listed("Card", "Default") == %{"component" => "Card", "state" => "Default"}
    assert listed("PageBand", "Gone") == %{"component" => "pageband", "state" => "Gone"}
    assert listed("ROW", "Default") == %{"component" => "ROW", "state" => "Default"}
    assert listed("row", "DEFAULT") == %{"component" => "row", "state" => "DEFAULT"}
  end
end
