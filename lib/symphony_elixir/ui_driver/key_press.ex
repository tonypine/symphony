defmodule SymphonyElixir.UiDriver.KeyPress do
  @moduledoc """
  A key press as an agent or a repository's manifest writes it, read into the one the protocol speaks:
  one character, or one of the protocol's key names (`Protocol.key_names/0`, the web's
  `KeyboardEvent.key` names but for `Space`), with its modifiers. Every adapter is sent the same names and
  translates them to its platform's own.

  A key's name is read in any letter case, with or without spaces, dashes and underscores, and in its other
  usual spellings (`esc`, `return`, `up`, `page down`). A physical key's name, the web's `KeyboardEvent.code`
  (`KeyA`, `Digit1`, `Slash`), is read as the character it types, and a modifier alone (`shift`) as a key. A chord written as the key (`Shift+Tab`, `ctrl+a`)
  is read as the key and its modifiers: a `+` between a modifier and something else means nothing else.
  """

  alias SymphonyElixir.UiDriver.{NearestNames, Protocol}

  # The other spellings of the protocol's names, as `plain/1` leaves them.
  @other_spellings %{
    "spacebar" => "Space",
    "return" => "Enter",
    "esc" => "Escape",
    "del" => "Delete",
    "forwarddelete" => "Delete",
    "ins" => "Insert",
    "up" => "ArrowUp",
    "down" => "ArrowDown",
    "left" => "ArrowLeft",
    "right" => "ArrowRight",
    "uparrow" => "ArrowUp",
    "downarrow" => "ArrowDown",
    "leftarrow" => "ArrowLeft",
    "rightarrow" => "ArrowRight",
    "pgup" => "PageUp",
    "pgdn" => "PageDown",
    "pgdown" => "PageDown",
    "back" => "BrowserBack",
    "plus" => "+"
  }
  # The physical keys that type a character, as `plain/1` leaves their `KeyboardEvent.code`: what each types
  # on the US layout those names are of, and what it types with shift.
  @physical_keys Map.merge(
                   Map.new(?a..?z, &{"key" <> <<&1>>, {<<&1>>, String.upcase(<<&1>>)}}),
                   %{
                     "digit1" => {"1", "!"},
                     "digit2" => {"2", "@"},
                     "digit3" => {"3", "#"},
                     "digit4" => {"4", "$"},
                     "digit5" => {"5", "%"},
                     "digit6" => {"6", "^"},
                     "digit7" => {"7", "&"},
                     "digit8" => {"8", "*"},
                     "digit9" => {"9", "("},
                     "digit0" => {"0", ")"},
                     "backquote" => {"`", "~"},
                     "minus" => {"-", "_"},
                     "equal" => {"=", "+"},
                     "bracketleft" => {"[", "{"},
                     "bracketright" => {"]", "}"},
                     "backslash" => {"\\", "|"},
                     "semicolon" => {";", ":"},
                     "quote" => {"'", "\""},
                     "comma" => {",", "<"},
                     "period" => {".", ">"},
                     "slash" => {"/", "?"},
                     "numpadadd" => {"+", "+"},
                     "numpadsubtract" => {"-", "-"},
                     "numpadmultiply" => {"*", "*"},
                     "numpaddivide" => {"/", "/"},
                     "numpaddecimal" => {".", "."}
                   }
                 )
                 |> Map.merge(Map.new(0..9, &{"numpad#{&1}", {"#{&1}", "#{&1}"}}))
  @characters %{" " => "Space", "\t" => "Tab", "\n" => "Enter", "\r" => "Enter", "\e" => "Escape"}
  @modifiers %{
    "shift" => "shift",
    "control" => "control",
    "ctrl" => "control",
    "alt" => "alt",
    "option" => "alt",
    "opt" => "alt",
    "meta" => "meta",
    "cmd" => "meta",
    "command" => "meta",
    "super" => "meta",
    "win" => "meta",
    "windows" => "meta",
    "shiftleft" => "shift",
    "shiftright" => "shift",
    "controlleft" => "control",
    "controlright" => "control",
    "altleft" => "alt",
    "altright" => "alt",
    "metaleft" => "meta",
    "metaright" => "meta",
    "controlormeta" => "control_or_meta"
  }
  @names @other_spellings
         |> Map.merge(@physical_keys)
         |> Map.merge(for {spelling, modifier} <- @modifiers, modifier != "control_or_meta", into: %{}, do: {spelling, String.capitalize(modifier)})
         |> Map.merge(Map.new(Protocol.key_names(), &{String.downcase(&1), &1}))
  @most_named 3

  @doc """
  `arguments` with its `key` and `modifiers` as the protocol names them, its other fields as they are; or
  what is wrong with the key. A key that is no text is left for the protocol's own check to refuse, as is a
  modifier that is none.
  """
  @spec read(map()) :: {:ok, map()} | {:error, String.t()}
  def read(%{"key" => written} = arguments) when is_binary(written) do
    {chord, name} = split_chord(written)
    unknown = Enum.reject(chord, &is_map_key(@modifiers, plain(&1)))

    case {unknown, key_named(name)} do
      {[], {:ok, key}} -> {:ok, with_press(arguments, key, Enum.map(chord, &modifier_named/1))}
      {[], :error} -> {:error, "`key` is #{Jason.encode!(written)}, which names no key.#{nearest(name)} #{usage()}"}
      {[modifier | _rest], _key} -> {:error, "`key` is #{Jason.encode!(written)}, and #{Jason.encode!(modifier)} is no modifier: shift, control, alt or meta. #{usage()}"}
    end
  end

  def read(arguments), do: {:ok, arguments}

  # The modifiers written before the key, and the key: the last `+` of `ctrl++` is the key itself.
  defp split_chord(written) do
    cond do
      String.length(written) == 1 -> {[], written}
      String.ends_with?(written, "++") -> {written |> String.slice(0..-3//1) |> String.split("+"), "+"}
      true -> written |> String.split("+") |> Enum.split(-1) |> then(fn {chord, [name]} -> {chord, name} end)
    end
  end

  defp key_named(name) do
    character = name |> trimmed() |> String.normalize(:nfc)

    cond do
      is_map_key(@characters, character) -> Map.fetch(@characters, character)
      match?([_one], String.codepoints(character)) -> {:ok, character}
      true -> Map.fetch(@names, plain(name))
    end
  end

  # A space is a key too: only what surrounds something is trimmed.
  defp trimmed(name), do: if(String.length(name) > 1, do: String.trim(name), else: name)

  defp with_press(arguments, key, chord) do
    modifiers = Enum.uniq(chord ++ given_modifiers(arguments["modifiers"]))
    press = Map.merge(arguments, %{"key" => key_with(key, modifiers), "modifiers" => modifiers})
    if modifiers == [], do: Map.delete(press, "modifiers"), else: press
  end

  defp given_modifiers(modifiers), do: modifiers |> List.wrap() |> Enum.map(&modifier_named/1)

  defp modifier_named(modifier) when is_binary(modifier), do: Map.get(@modifiers, plain(modifier), modifier)
  defp modifier_named(other), do: other

  # A physical key types its second character with shift alone. `Ctrl+A` is how the A key with control is
  # written, shift or not: only `shift` says shift there.
  defp key_with({_unshifted, shifted}, ["shift"]), do: shifted
  defp key_with({unshifted, _shifted}, _modifiers), do: unshifted
  defp key_with(<<_letter::utf8>> = key, modifiers), do: if(modifiers -- ["shift"] == [], do: key, else: String.downcase(key))
  defp key_with(key, _modifiers), do: key

  defp plain(name), do: name |> String.downcase() |> String.replace(~r/[-_\s]+/, "")

  defp nearest(name) do
    case plain(name) |> NearestNames.nearest_names(Map.keys(@names)) |> Enum.map(&key_with(@names[&1], [])) |> Enum.uniq() |> Enum.take(@most_named) do
      [] -> ""
      names -> " Nearest: #{Enum.join(names, ", ")}."
    end
  end

  defp usage, do: "A key is one character or one of #{Enum.join(Protocol.key_names(), ", ")}, with modifiers in `modifiers` or before it, as in ctrl+a."
end
