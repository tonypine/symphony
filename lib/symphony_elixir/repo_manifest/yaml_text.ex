defmodule SymphonyElixir.RepoManifest.YamlText do
  @moduledoc """
  Edits the YAML text of a repository's manifest in place. `rewrite/2` takes the text and the
  document it must hold, and changes only the lines of what differs: every comment, blank line and
  the order and layout of the rest stay. `text_at/2` reads one entry of the text back.

  A mapping or a list written one entry a line is changed entry by entry: a new key or item goes
  after the last one, at the same indentation, and a changed item keeps the lines of the fields that
  did not change. A value written on its key's line (`tests: []`, `runtimes: {node: "22"}`) is
  written anew, one entry a line.

  Nothing is guessed. A value that must be written anew or removed and whose lines hold a comment is
  refused, and the new text is read back: when it does not hold exactly the document asked for (an
  anchor, a layout this module does not know), it is refused too.
  """

  # The order a new entry's fields are written in; any other field comes after `requires`, by name.
  @first_fields ~w(name version port host test_files run related dir before when hosts platforms requires)
  @last_fields ~w(required_by tool source)
  @field_pattern ~r/\A *(?<key>"[^"]*"|'[^']*'|[^\s"'#\[{-][^:#]*?)\s*:(?:\s+(?<value>.*))?\z/
  @plain_pattern ~r/\A[A-Za-z_.\/][^:#\x00-\x1f\x7f]*\z/
  @plain_in_list_pattern ~r/\A[A-Za-z_][A-Za-z0-9_-]*\z/

  @doc "`text` changed to hold `document`, or why it cannot be changed safely."
  @spec rewrite(String.t(), map()) :: {:ok, String.t()} | {:error, String.t()}
  def rewrite(text, document) do
    {:ok, %{} = current} = YamlElixir.read_from_string(text)
    newline = newline(text)
    {lines, end_of_file} = lines(text)
    changed = lines |> mapping(0, current, document) |> Enum.join("\n") |> Kernel.<>(end_of_file)

    if YamlElixir.read_from_string(changed) == {:ok, document},
      do: {:ok, String.replace(changed, "\n", newline)},
      else: {:error, "its layout is one Symphony does not edit"}
  catch
    {:unsafe, why} -> {:error, why}
  end

  @doc """
  The lines of the entry at `path` (keys, and the index of a list's item) in `text`, its own
  indentation taken off. Each key of the path holds its entries one a line, as `rewrite/2` writes them.
  """
  @spec text_at(String.t(), [String.t() | non_neg_integer()]) :: String.t()
  def text_at(text, path) do
    {lines, _end_of_file} = lines(text)
    [first | _rest] = lines = Enum.reduce(path, ["" | lines], fn step, [_key_line | below] -> entry_at(below, step) end)
    Enum.map_join(lines, "\n", &String.replace_prefix(&1, String.duplicate(" ", indent(first)), ""))
  end

  defp entry_at(lines, key) when is_binary(key) do
    {_leading, fields} = split_entries(lines, &field_key/1)
    fields |> Enum.find(&(&1.id == key)) |> Map.fetch!(:lines)
  end

  defp entry_at(lines, index) do
    {_leading, items} = split_entries(lines, &item/1)
    items |> Enum.at(index) |> Map.fetch!(:lines)
  end

  defp newline(text) do
    unix = String.replace(text, "\r\n", "\n")

    cond do
      not String.contains?(text, "\r") -> "\n"
      String.replace(unix, "\n", "\r\n") == text -> "\r\n"
      true -> throw({:unsafe, "its lines end in different ways"})
    end
  end

  defp lines(text) do
    lines = text |> String.replace("\r\n", "\n") |> String.split("\n")
    if List.last(lines) == "", do: {Enum.drop(lines, -1), "\n"}, else: {lines, ""}
  end

  # The lines of a mapping whose keys are at `indent`, changed from `current` to `wanted`.
  defp mapping(lines, indent, current, wanted) do
    {leading, fields} = split_entries(lines, &field_key/1)
    added = wanted |> Map.drop(Map.keys(current)) |> mapping_lines(indent)
    # The file's own sections are a blank line apart.
    added = if indent == 0 and added != [] and fields != [], do: ["" | added], else: added
    join(leading, Enum.map(fields, &%{&1 | lines: field(&1, indent, current, wanted)}), added)
  end

  defp field(%{id: key, lines: lines}, indent, current, wanted) do
    cond do
      Map.get(current, key) == Map.get(wanted, key) -> lines
      not Map.has_key?(wanted, key) -> written_anew(lines, [])
      true -> value(lines, indent, current[key], wanted[key], key)
    end
  end

  # A value below its key is changed entry by entry, any other is written anew. A list that got shorter is too: which
  # item a comment above one belongs to is not known then.
  defp value([key_line | below] = lines, indent, current, wanted, key) do
    case below_key?(key_line) and one_by_one(current, wanted) do
      :mapping -> [key_line | mapping(below, first_indent(below), current, wanted)]
      :list -> [key_line | list(below, first_indent(below), current, wanted)]
      false -> written_anew(lines, field_lines(key, wanted, indent))
    end
  end

  defp below_key?(key_line) do
    %{"value" => value} = Regex.named_captures(@field_pattern, key_line)
    String.trim(value) == "" or String.starts_with?(value, "#")
  end

  # How a value written below its key is changed entry by entry; false when it is written anew.
  defp one_by_one(%{} = current, %{}) when current != %{}, do: :mapping
  defp one_by_one([_ | _] = current, wanted) when is_list(wanted) and length(wanted) >= length(current), do: :list
  defp one_by_one(_current, _wanted), do: false

  defp list(lines, indent, current, wanted) do
    {leading, items} = split_entries(lines, &item/1)
    {kept, added} = Enum.split(wanted, length(current))

    changed =
      for {item, current, wanted} <- Enum.zip([items, current, kept]) do
        if current == wanted, do: item, else: %{item | lines: list_item(item.lines, indent, current, wanted)}
      end

    join(leading, changed, Enum.flat_map(added, &item_lines(&1, indent)))
  end

  # An item that is a mapping is changed as one: its dash is taken off its first field, and put back.
  defp list_item([first | below] = lines, indent, current, wanted) do
    opened = String.replace_prefix(first, spaces(indent) <> "-", spaces(indent + 1))

    if is_map(current) and is_map(wanted) and field_key(opened) != nil do
      changed = mapping([opened | below], indent(opened), current, wanted)
      {comments, [field | rest]} = Enum.split_while(changed, &(not content?(&1)))
      comments ++ [spaces(indent) <> "-" <> String.replace_prefix(field, spaces(indent + 1), "") | rest]
    else
      written_anew(lines, item_lines(wanted, indent))
    end
  end

  defp written_anew(lines, new_lines) do
    if Enum.any?(lines, &(&1 =~ ~r/(^|\s)#/)),
      do: throw({:unsafe, "the lines to replace hold a comment, or a `#`: #{lines |> Enum.map_join(" / ", &String.trim/1) |> String.slice(0, 200)}"}),
      else: new_lines
  end

  # The entries of a mapping or a list: what is above the first, then each with its own lines and the
  # blank lines and comments after them, which belong to the next. `id_of` names the entry a line starts.
  defp split_entries(lines, id_of) do
    indent = first_indent(lines)
    starts? = &(content?(&1) and indent(&1) == indent and id_of.(&1) != nil)
    {leading, rest} = Enum.split_while(lines, &(not starts?.(&1)))

    add_line = fn line, chunk ->
      if chunk != [] and starts?.(line), do: {:cont, Enum.reverse(chunk), [line]}, else: {:cont, [line | chunk]}
    end

    chunks = Enum.chunk_while(rest, [], add_line, &{:cont, Enum.reverse(&1), []})
    {leading, for([_ | _] = lines <- chunks, do: entry(lines, indent, id_of))}
  end

  defp entry([first | _rest] = lines, indent, id_of) do
    following = lines |> Enum.reverse() |> Enum.take_while(&(not content?(&1))) |> Enum.reverse()
    # A comment deeper than the entry is still its own.
    {own, following} = Enum.split_while(following, &(String.trim(&1) != "" and indent(&1) > indent))
    %{id: id_of.(first), lines: Enum.drop(lines, -length(own ++ following)) ++ own, following: following}
  end

  defp join(leading, [], added), do: leading ++ added

  defp join(leading, entries, added) do
    {before, [last]} = Enum.split(entries, -1)
    leading ++ Enum.flat_map(before, &(&1.lines ++ &1.following)) ++ last.lines ++ added ++ last.following
  end

  defp field_key(line) do
    case item(line) == nil && Regex.named_captures(@field_pattern, line) do
      %{"key" => "'" <> _quoted = key} -> String.trim(key, "'")
      %{"key" => key} -> String.trim(key, "\"")
      _no_field -> nil
    end
  end

  defp item(line), do: if(line =~ ~r/\A *-(\s|\z)/, do: :item)

  defp content?(line), do: String.trim(line) != "" and not String.starts_with?(String.trim_leading(line), "#")
  defp first_indent(lines), do: lines |> Enum.find("", &content?/1) |> indent()
  defp indent(line), do: byte_size(line) - byte_size(String.trim_leading(line, " "))
  defp spaces(count), do: String.duplicate(" ", count)

  defp field_lines(key, %{} = value, indent) when value != %{},
    do: ["#{spaces(indent)}#{scalar(key)}:" | mapping_lines(value, indent + 2)]

  defp field_lines(key, [%{} | _rest] = items, indent),
    do: ["#{spaces(indent)}#{scalar(key)}:" | Enum.flat_map(items, &item_lines(&1, indent + 2))]

  defp field_lines(key, value, indent), do: ["#{spaces(indent)}#{scalar(key)}: #{scalar(value)}"]

  defp mapping_lines(map, indent), do: map |> ordered() |> Enum.flat_map(fn {key, value} -> field_lines(key, value, indent) end)

  defp item_lines(%{} = item, indent) when item != %{} do
    [first | rest] = mapping_lines(item, indent + 2)
    ["#{spaces(indent)}- #{String.trim_leading(first)}" | rest]
  end

  defp item_lines(item, indent), do: ["#{spaces(indent)}- #{scalar(item)}"]

  defp ordered(map), do: Enum.sort_by(map, fn {key, _value} -> {place(key), key} end)

  defp place(key) do
    case {Enum.find_index(@first_fields, &(&1 == key)), Enum.find_index(@last_fields, &(&1 == key))} do
      {nil, nil} -> length(@first_fields)
      {nil, last} -> length(@first_fields) + 1 + last
      {first, _none} -> first
    end
  end

  # A text is written plain when it reads back as itself, else quoted as JSON quotes it, which YAML reads.
  defp scalar(values) when is_list(values), do: "[" <> Enum.map_join(values, ", ", &quoted_unless(&1, @plain_in_list_pattern)) <> "]"
  defp scalar(value), do: quoted_unless(value, @plain_pattern)

  defp quoted_unless(value, plain) do
    if is_binary(value) and value =~ plain and YamlElixir.read_from_string(value) == {:ok, value}, do: value, else: Jason.encode!(value)
  end
end
