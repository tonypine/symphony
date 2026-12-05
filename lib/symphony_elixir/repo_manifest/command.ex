defmodule SymphonyElixir.RepoManifest.Command do
  @moduledoc """
  Expands a manifest command template into an argv list.

  The template is split into words first, then placeholders such as `{files}` are
  bound. A word that is exactly a list placeholder becomes one argv item per list
  element, so paths with spaces stay one item each. No shell is involved.
  """

  @placeholder ~r/\{([a-z_]+)\}/

  @type binding :: [String.t()] | String.t()

  @spec expand(String.t(), %{optional(atom) => binding}) ::
          {:ok, [String.t()]} | {:error, {:unbound, atom | String.t()}}
  def expand(template, bindings) when is_binary(template) and is_map(bindings) do
    template
    |> OptionParser.split()
    |> Enum.reduce_while({:ok, []}, fn word, {:ok, argv} ->
      case expand_word(word, bindings) do
        {:ok, items} -> {:cont, {:ok, argv ++ items}}
        {:error, _reason} = error -> {:halt, error}
      end
    end)
  end

  defp expand_word(word, bindings) do
    case Regex.run(~r/\A\{([a-z_]+)\}\z/, word) do
      [_, name] -> bind_whole_word(name, bindings)
      nil -> bind_inside_word(word, bindings)
    end
  end

  defp bind_whole_word(name, bindings) do
    case lookup(name, bindings) do
      {:ok, items} when is_list(items) -> {:ok, items}
      {:ok, text} -> {:ok, [text]}
      :error -> {:error, {:unbound, unbound_name(name)}}
    end
  end

  defp bind_inside_word(word, bindings) do
    @placeholder
    |> Regex.scan(word)
    |> Enum.reduce_while({:ok, word}, fn [placeholder, name], {:ok, text} ->
      case lookup(name, bindings) do
        {:ok, items} when is_list(items) ->
          {:cont, {:ok, String.replace(text, placeholder, Enum.join(items, ","))}}

        {:ok, value} ->
          {:cont, {:ok, String.replace(text, placeholder, value)}}

        :error ->
          {:halt, {:error, {:unbound, unbound_name(name)}}}
      end
    end)
    |> case do
      {:ok, text} -> {:ok, [text]}
      {:error, _reason} = error -> error
    end
  end

  defp lookup(name, bindings) do
    Enum.find_value(bindings, :error, fn {key, value} ->
      if Atom.to_string(key) == name, do: {:ok, value}
    end)
  end

  defp unbound_name(name) do
    String.to_existing_atom(name)
  rescue
    ArgumentError -> name
  end
end
