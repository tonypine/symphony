defmodule SymphonyElixir.Runner.UiElementArgumentsTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.Runner.UiElementArguments

  @handle_usage ~s|A handle is a string, exactly as the answer that gave it has it, such as "9.51".|

  defp refusal(tool, arguments) do
    assert {:error, detail} = UiElementArguments.read(tool, arguments)
    detail
  end

  test "a handle written as a number is refused wherever a handle goes, with how one is written" do
    for {tool, arguments, param} <- [
          {"ui_find", %{"role" => "button", "within" => 9.51}, "`within`"},
          {"ui_look", %{"target" => "window", "within" => 9}, "`within`"},
          {"ui_wait_for", %{"name" => "Save", "within" => 9.51}, "`within`"},
          {"ui_read", %{"handle" => 9.51}, "`handle`"},
          {"ui_scroll", %{"reveal" => 9.51}, "`reveal`"},
          {"ui_measure", %{"handles" => ["9.50", 9.51]}, "`handles[1]`"},
          {"ui_measure", %{"handles" => 9.51}, "`handles`"},
          {"ui_click", %{"target" => %{"role" => "button", "within" => 9.51}}, "`target.within`"}
        ] do
      assert refusal(tool, arguments) == "#{param} is a number. #{@handle_usage}"
    end
  end

  test "a target that names no element is refused with what a target takes" do
    for {tool, arguments, problem} <- [
          {"ui_scroll", %{"target" => 9.51, "by" => %{"x" => 200, "y" => 0}}, "`target` is a number."},
          {"ui_click", %{"target" => %{"handle" => 9.51}}, "`target`'s `handle` is a number."},
          {"ui_click", %{"target" => ["9.51"]}, ~s|`target` is ["9.51"].|},
          {"ui_click", %{"target" => %{}}, "`target` is {}, which names no element."},
          {"ui_click", %{"target" => %{"x" => 1, "y" => 2}}, ~s|`target` is {"x":1,"y":2}, which names no element.|},
          {"ui_click", %{"target" => %{"handle" => "9.51", "role" => "button"}}, ~s|`target` is {"handle":"9.51","role":"button"}, which names its element more than one way.|},
          {"ui_hover", %{"target" => %{"point" => %{"x" => 1}}}, ~s|`target` is {"point":{"x":1}}, which is no point.|},
          {"ui_hover", %{"target" => %{"point" => 3}}, ~s|`target` is {"point":3}, which is no point.|},
          {"ui_drag", %{"from" => "9.1", "to" => 9.2}, "`to` is a number."}
        ] do
      detail = refusal(tool, arguments)
      assert String.starts_with?(detail, problem <> ~s| A target is one of: {"handle":"9.51"}, a string|), detail
      assert detail =~ ~s|{"point":{"x":10,"y":20}}, in px; or a locator, as {{tool:ui_find}} takes it, such as {"role":"button","name":"Save"}.|
    end
  end

  test "a handle alone where a target goes, and a target's where a handle goes, are the element they name" do
    assert UiElementArguments.read("ui_click", %{"target" => "9.51"}) == {:ok, %{"target" => %{"handle" => "9.51"}}}

    assert UiElementArguments.read("ui_drag", %{"from" => "9.1", "to" => %{"point" => %{"x" => 1, "y" => 2.5}}}) ==
             {:ok, %{"from" => %{"handle" => "9.1"}, "to" => %{"point" => %{"x" => 1, "y" => 2.5}}}}

    assert UiElementArguments.read("ui_find", %{"role" => "link", "within" => %{"handle" => "9.51"}}) == {:ok, %{"role" => "link", "within" => "9.51"}}
    assert UiElementArguments.read("ui_click", %{"target" => %{"role" => "link", "within" => %{"handle" => "9.51"}}}) == {:ok, %{"target" => %{"role" => "link", "within" => "9.51"}}}
    assert UiElementArguments.read("ui_measure", %{"handles" => "9.51"}) == {:ok, %{"handles" => ["9.51"]}}
  end

  test "the JSON of a target in a string is that target, wherever an element is named" do
    json = ~s|{"handle": "21.54"}|

    for {tool, param, read} <- [
          {"ui_scroll", "reveal", "21.54"},
          {"ui_look", "within", "21.54"},
          {"ui_read", "handle", "21.54"},
          {"ui_measure", "handles", ["21.54"]},
          {"ui_click", "target", %{"handle" => "21.54"}}
        ] do
      assert UiElementArguments.read(tool, %{param => json}) == {:ok, %{param => read}}
    end

    assert UiElementArguments.read("ui_click", %{"target" => ~s|{"role":"button","name":"Save"}|}) == {:ok, %{"target" => %{"role" => "button", "name" => "Save"}}}
    assert refusal("ui_scroll", %{"reveal" => ~s|{"handle":21.54}|}) == ~s|`reveal` is {"handle":21.54}. #{@handle_usage}|
  end

  test "a null names nothing, and what is no element of a tool's is left as it is" do
    assert UiElementArguments.read("ui_type", %{"target" => nil, "text" => "hi"}) == {:ok, %{"text" => "hi"}}
    assert UiElementArguments.read("ui_click", %{"target" => %{"role" => "link", "within" => nil}}) == {:ok, %{"target" => %{"role" => "link"}}}
    assert UiElementArguments.read("ui_look", %{"target" => "window"}) == {:ok, %{"target" => "window"}}
    assert UiElementArguments.read("ui_scroll", %{"target" => %{"test_id" => "items"}, "to" => "bottom"}) == {:ok, %{"target" => %{"test_id" => "items"}, "to" => "bottom"}}
    assert UiElementArguments.read("ui_places", %{"target" => 1}) == {:ok, %{"target" => 1}}
  end
end
