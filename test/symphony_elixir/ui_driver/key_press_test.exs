defmodule SymphonyElixir.UiDriver.KeyPressTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.UiDriver.{KeyPress, Protocol}

  defp read(key, modifiers \\ nil) do
    arguments = if modifiers, do: %{"key" => key, "modifiers" => modifiers}, else: %{"key" => key}

    with {:ok, press} <- KeyPress.read(arguments) do
      assert Protocol.validate_params("key", press) == :ok
      {press["key"], press["modifiers"] || []}
    end
  end

  test "a key's name is read in every usual spelling into the protocol's" do
    for {name, spellings} <- %{
          "Space" => ["space", "Space", "SPACE", "spacebar", "space bar", " "],
          "Enter" => ["enter", "return", "Return", "\n", "\r"],
          "NumpadEnter" => ["NumpadEnter", "numpad enter"],
          "Tab" => ["tab", "TAB", "\t"],
          "Escape" => ["esc", "escape", "Escape", "\e"],
          "Backspace" => ["backspace", "BackSpace"],
          "Delete" => ["del", "delete", "forward delete"],
          "Insert" => ["insert", "ins"],
          "ArrowUp" => ["up", "Up", "arrowup", "arrow_up", "up arrow"],
          "ArrowDown" => ["down", "ArrowDown", "down-arrow"],
          "ArrowLeft" => ["left", "arrow left", "LeftArrow"],
          "ArrowRight" => ["right", "arrow-right", "right arrow"],
          "Home" => ["home"],
          "End" => ["END"],
          "PageUp" => ["pageup", "page up", "page_up", "PgUp"],
          "PageDown" => ["PageDown", "page down", "pgdn", "pgdown"],
          "BrowserBack" => ["back", "BrowserBack"],
          "F1" => ["f1"],
          "F12" => ["F12", "f12"],
          "F13" => ["f13"],
          "F24" => ["F24"],
          "Shift" => ["shift", "Shift", "ShiftLeft"],
          "Control" => ["ctrl", "Control", "ControlRight"],
          "Alt" => ["alt", "option", "AltLeft"],
          "Meta" => ["cmd", "Meta", "super", "MetaLeft"],
          "CapsLock" => ["caps lock"],
          "ContextMenu" => ["ContextMenu"]
        },
        spelling <- spellings,
        do: assert(read(spelling) == {name, []}, inspect(spelling))

    for name <- Protocol.key_names(), do: assert(read(name) == {name, []})
  end

  test "a character is itself, whatever its case and however it is composed" do
    for character <- ["a", "A", "7", "-", "_", "+", "/", "é"], do: assert(read(character) == {character, []})
    assert read("e\u0301") == {"é", []}
    assert read("plus") == {"+", []}
  end

  test "a physical key's name is the character it types, its shifted one with shift alone" do
    for {code, character} <- %{"KeyA" => "a", "keyz" => "z", "Digit1" => "1", "Slash" => "/", "Backslash" => "\\", "Numpad7" => "7", "NumpadAdd" => "+"},
        do: assert(read(code) == {character, []}, code)

    assert read("Shift+KeyA") == {"A", ["shift"]}
    assert read("Digit1", ["shift"]) == {"!", ["shift"]}
    assert read("ShiftLeft+Slash") == {"?", ["shift"]}
    assert read("ctrl+shift+Digit1") == {"1", ["control", "shift"]}
    assert read("Control+KeyA") == {"a", ["control"]}
  end

  test "a modifier ends a chord as its key, and the platform's own shortcut key is one of them" do
    assert read("ctrl+shift") == {"Shift", ["control"]}
    assert read("ControlOrMeta+A") == {"a", ["control_or_meta"]}
  end

  test "a chord is its key and its modifiers, joined by the ones given beside it" do
    assert read("Shift+Tab") == {"Tab", ["shift"]}
    assert read("ctrl+a") == {"a", ["control"]}
    assert read("Cmd + Shift + page up") == {"PageUp", ["meta", "shift"]}
    assert read("Option+F5") == {"F5", ["alt"]}
    assert read("ctrl++") == {"+", ["control"]}
    assert read("ctrl+a", ["shift", "Ctrl"]) == {"a", ["control", "shift"]}
    assert read("Tab", ["Command"]) == {"Tab", ["meta"]}
    assert read("Tab", "shift") == {"Tab", ["shift"]}
  end

  test "a letter in capitals says shift alone, never in a chord with another modifier" do
    assert read("Ctrl+A") == {"a", ["control"]}
    assert read("A", ["meta", "shift"]) == {"a", ["meta", "shift"]}
    assert read("Shift+A") == {"A", ["shift"]}
  end

  test "a name that is no key is refused with the nearest and what a key is" do
    assert {:error, said} = read("spcae")
    assert said =~ ~s|`key` is "spcae", which names no key. Nearest: Space|
    assert said =~ "one character or one of Space, Enter, "
    assert {:error, said} = read("ctrl+pagup")
    assert said =~ ~s|`key` is "ctrl+pagup", which names no key. Nearest: PageUp|
    assert {:error, "`key` is \"zzz\", which names no key. A key is" <> _} = read("zzz")
    for none <- ["", "ctrl+", "F25"], do: assert({:error, _said} = read(none))
  end

  test "a chord on something that is no modifier is refused by that word" do
    assert {:error, said} = read("hyper+a")
    assert said =~ ~s|`key` is "hyper+a", and "hyper" is no modifier: shift, control, alt or meta.|
  end

  test "the rest of a call is as it was, and what is no key or no modifier is the protocol's to refuse" do
    assert KeyPress.read(%{"key" => "esc", "look" => "window"}) == {:ok, %{"key" => "Escape", "look" => "window"}}
    assert KeyPress.read(%{"key" => 7}) == {:ok, %{"key" => 7}}
    assert KeyPress.read(%{}) == {:ok, %{}}

    for odd <- ["hyper", 7] do
      assert {:ok, press} = KeyPress.read(%{"key" => "a", "modifiers" => [odd]})
      assert {:error, [_refused]} = Protocol.validate_params("key", press)
    end
  end
end
