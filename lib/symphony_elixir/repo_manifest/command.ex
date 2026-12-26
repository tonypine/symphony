defmodule SymphonyElixir.RepoManifest.Command do
  @moduledoc """
  Expands a manifest command template into an argv list.

  Placeholders are taken out of the template before it is split into words, then bound:

    * `{name}`: the items, one argv item each when the placeholder is a whole word
      (paths with spaces stay one item); joined with spaces inside a longer word
    * `{name/SEP}`: the items joined with SEP into one argv item, as `{test_names/|}`
    * `{name:TEMPLATE}`: TEMPLATE once per item with `%` as the item, as
      `{test_names:--tests %}`; each rendered template is split into argv items

  A name bound to `:none` leaves its whole word out, and the option before it that the word is the
  value of (`-run ^({test_names/|})$`): the command without its filter.

  No shell is involved (`SymphonyElixir.RepoManifest.ShellOperators` finds the commands written as if
  one were). Any other `{...}` is `{:unsupported_placeholder, text}`.
  """

  @group ~r/\{[^{}]*\}/
  @grammar ~r/\A\{([a-z_]+)(?:([\/:])(.+))?\}\z/s
  @mark <<1>>

  @type binding :: [String.t()] | String.t() | :none
  @type placeholder :: {:plain | :joined | :repeated, atom | String.t(), String.t() | nil}

  @spec expand(String.t(), %{optional(atom) => binding}) ::
          {:ok, [String.t()]}
          | {:error, {:unbound, atom | String.t()} | {:unsupported_placeholder, String.t()}}
  def expand(template, bindings) when is_binary(template) and is_map(bindings) do
    with {:ok, marked, placeholders} <- extract(template) do
      marked
      |> OptionParser.split()
      |> Enum.reduce_while({:ok, []}, &append_word(&1, &2, placeholders, bindings))
    end
  end

  defp append_word(word, {:ok, argv}, placeholders, bindings) do
    case expand_word(word, placeholders, bindings) do
      {:ok, items} -> {:cont, {:ok, argv ++ items}}
      :left_out -> {:cont, {:ok, without_its_option(argv, word)}}
      {:error, _reason} = error -> {:halt, error}
    end
  end

  # A word that is an option itself (`-run=…`) is no other's value.
  defp without_its_option(argv, word) do
    if not String.starts_with?(word, "-") and Regex.match?(~r/^--?[^-=][^=]*$/, List.last(argv) || ""), do: Enum.drop(argv, -1), else: argv
  end

  defp extract(template) do
    @group
    |> Regex.scan(template)
    |> Enum.map(&hd/1)
    |> Enum.reduce_while({:ok, []}, fn text, {:ok, parsed} ->
      case Regex.run(@grammar, text) do
        [_, name] -> {:cont, {:ok, [{text, {:plain, name, nil}} | parsed]}}
        [_, name, "/", separator] -> {:cont, {:ok, [{text, {:joined, name, separator}} | parsed]}}
        [_, name, ":", item_template] -> {:cont, {:ok, [{text, {:repeated, name, item_template}} | parsed]}}
        nil -> {:halt, {:error, {:unsupported_placeholder, text}}}
      end
    end)
    |> case do
      {:ok, parsed} ->
        parsed = Enum.reverse(parsed)
        {marked, _index} = mark(template, parsed)
        {:ok, marked, Map.new(Enum.with_index(parsed), fn {{_text, placeholder}, index} -> {index, placeholder} end)}

      {:error, _reason} = error ->
        error
    end
  end

  # Replaces each placeholder, in order, with a space-free marker so splitting cannot tear it.
  defp mark(template, parsed) do
    Enum.reduce(parsed, {template, 0}, fn {text, _placeholder}, {acc, index} ->
      {String.replace(acc, text, "#{@mark}#{index}#{@mark}", global: false), index + 1}
    end)
  end

  defp expand_word(word, placeholders, bindings) do
    whole = ~r/\A#{@mark}(\d+)#{@mark}\z/

    case Regex.run(whole, word) do
      [_, index] -> expand_whole(Map.fetch!(placeholders, String.to_integer(index)), bindings)
      nil -> expand_inside(word, placeholders, bindings)
    end
  end

  defp expand_whole({:plain, name, nil}, bindings) do
    with {:ok, value} <- lookup(name, bindings), do: {:ok, List.wrap(value)}
  end

  defp expand_whole({:joined, name, separator}, bindings) do
    with {:ok, value} <- lookup(name, bindings), do: {:ok, [Enum.join(List.wrap(value), separator)]}
  end

  defp expand_whole({:repeated, name, item_template}, bindings) do
    case lookup(name, bindings) do
      {:ok, value} -> {:ok, Enum.flat_map(List.wrap(value), &render_item(item_template, &1))}
      :left_out -> {:ok, []}
      {:error, _reason} = error -> error
    end
  end

  defp render_item(item_template, item) do
    item_template |> OptionParser.split() |> Enum.map(&String.replace(&1, "%", item))
  end

  defp expand_inside(word, placeholders, bindings) do
    ~r/#{@mark}(\d+)#{@mark}/
    |> Regex.scan(word)
    |> Enum.reduce_while({:ok, word}, fn [marker, index], {:ok, text} ->
      case expand_whole(Map.fetch!(placeholders, String.to_integer(index)), bindings) do
        {:ok, items} -> {:cont, {:ok, String.replace(text, marker, Enum.join(items, " "))}}
        unexpanded -> {:halt, unexpanded}
      end
    end)
    |> case do
      {:ok, text} -> {:ok, [text]}
      unexpanded -> unexpanded
    end
  end

  defp lookup(name, bindings) do
    case Enum.find(bindings, fn {key, _value} -> Atom.to_string(key) == name end) do
      nil -> {:error, {:unbound, unbound_name(name)}}
      {_key, :none} -> :left_out
      {_key, value} -> {:ok, value}
    end
  end

  defp unbound_name(name) do
    String.to_existing_atom(name)
  rescue
    ArgumentError -> name
  end
end
