defmodule SymphonyElixir.UiDriver.ElementTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.UiDriver.Element

  @button %{
    "role" => "button",
    "name" => "Save",
    "test_id" => "save",
    "text" => nil,
    "value" => nil,
    "states" => ["enabled", "visible"],
    "frame" => %{"x" => 10, "y" => 20.5, "width" => 80, "height" => 24},
    "handle" => "3:save"
  }

  test "the roles are the design's closed list" do
    assert Element.roles() ==
             ~w(button link textbox checkbox switch menu menuitem list listitem row cell tab dialog image heading text group window other)a

    assert Element.states() == ~w(enabled selected current focused expanded checked visible out_of_view)a
  end

  test "reads an element and its children" do
    list = %{"role" => "list", "states" => [], "frame" => %{"x" => 0, "y" => 0, "width" => 1, "height" => 1}, "handle" => "l", "children" => [@button]}

    assert {:ok, %Element{role: :list, children: [button]}} = Element.from_wire(list)

    assert button == %Element{
             role: :button,
             name: "Save",
             test_id: "save",
             text: nil,
             value: nil,
             states: MapSet.new([:enabled, :visible]),
             frame: {10, 20.5, 80, 24},
             handle: "3:save",
             children: []
           }
  end

  test "keeps a value that is text, a number or a boolean" do
    for value <- ["Ada", 0.5, true] do
      assert {:ok, %Element{value: ^value}} = Element.from_wire(Map.put(@button, "value", value))
    end
  end

  test "keeps where a link goes, that it opens a new tab, and a field's placeholder" do
    link = Map.merge(@button, %{"role" => "link", "url" => "https://example.test/", "opens_new_tab" => true})
    assert {:ok, %Element{url: "https://example.test/", opens_new_tab: true, placeholder: nil}} = Element.from_wire(link)
    assert {:ok, %Element{url: nil, opens_new_tab: false, placeholder: "Your name"}} = Element.from_wire(Map.put(@button, "placeholder", "Your name"))
    assert {:error, {:invalid, "element url is not text"}} = Element.from_wire(%{link | "url" => 1})
  end

  test "refuses a platform's own role" do
    assert {:error, {:invalid, "element role \"AXButton\" is not one of: button, link" <> _}} = Element.from_wire(%{@button | "role" => "AXButton"})
  end

  test "refuses what the protocol does not name" do
    assert {:error, {:invalid, "element is not an object"}} = Element.from_wire("button")
    assert {:error, {:invalid, "element has fields the protocol does not name: appium_id"}} = Element.from_wire(Map.put(@button, "appium_id", "e1"))
    assert {:error, {:invalid, "element has no handle"}} = Element.from_wire(%{@button | "handle" => ""})
    assert {:error, {:invalid, "element frame is not x, y and a width and height of at least 0"}} = Element.from_wire(put_in(@button["frame"]["width"], -1))
    assert {:error, {:invalid, "element frame is not an object of x, y, width and height"}} = Element.from_wire(%{@button | "frame" => [1, 2, 3, 4]})
    assert {:error, {:invalid, "element state \"pressed\" is not one of: " <> _}} = Element.from_wire(%{@button | "states" => ["pressed"]})
    assert {:error, {:invalid, "element states is not a list"}} = Element.from_wire(%{@button | "states" => "enabled"})
    assert {:error, {:invalid, "element name is not text"}} = Element.from_wire(%{@button | "name" => 1})
    assert {:error, {:invalid, "element value is not text, a number or a boolean"}} = Element.from_wire(%{@button | "value" => [1]})
    assert {:error, {:invalid, "element children is not a list"}} = Element.from_wire(Map.put(@button, "children", %{}))
  end

  test "names the child that is invalid" do
    group = Map.put(@button, "children", [@button, %{@button | "role" => "android.widget.Button"}])
    assert {:error, {:invalid, "element.children[1] role \"android.widget.Button\"" <> _}} = Element.from_wire(group)
  end
end
