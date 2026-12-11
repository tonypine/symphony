defmodule SymphonyElixir.TestRunner.ElixirTests do
  @moduledoc """
  Lists the tests an Elixir test file declares, for `SymphonyElixir.TestRunner.ExUnit`: its `test`,
  `property` and `doctest` calls, read by Elixir's own parser with no atom made of what it reads.
  """

  alias SymphonyElixir.TestRunner.Adapter

  @doc "The tests of the test file `source`, each named as ExUnit does (its describe, a space and its name), a computed name as the file writes it; `:error` when it does not parse."
  @spec read(String.t()) :: {:ok, [Adapter.test()]} | :error
  def read(source) do
    keep_text = fn name, _metadata -> {:ok, name} end

    case Code.string_to_quoted(source, emit_warnings: false, static_atoms_encoder: keep_text) do
      {:ok, quoted} -> {:ok, quoted |> tests(nil, String.split(source, "\n")) |> List.flatten()}
      {:error, _reason} -> :error
    end
  end

  defp tests({"describe", metadata, [name | [_ | _] = body]}, _describe, lines), do: tests(body, named(name, metadata, lines), lines)

  defp tests({kind, metadata, [name | _rest]}, describe, lines) when kind in ["test", "property", "doctest"] do
    {name, computed?} = if kind == "doctest", do: {"doctest", true}, else: named(name, metadata, lines)
    {outer, outer_computed?} = describe || {nil, false}
    test = %{name: [outer, name] |> Enum.reject(&is_nil/1) |> Enum.join(" "), line: metadata[:line]}
    [if(computed? or outer_computed?, do: Map.put(test, :computed, true), else: test)]
  end

  defp tests({call, _metadata, arguments}, describe, lines), do: [tests(call, describe, lines), tests(arguments, describe, lines)]
  defp tests({left, right}, describe, lines), do: [tests(left, describe, lines), tests(right, describe, lines)]
  defp tests(list, describe, lines) when is_list(list), do: Enum.map(list, &tests(&1, describe, lines))
  defp tests(_literal, _describe, _lines), do: []

  defp named(name, _metadata, _lines) when is_binary(name), do: {name, false}

  defp named({sigil, _metadata, [{:<<>>, _string, [name]}, _modifiers]}, _test, _lines) when sigil in [:sigil_s, :sigil_S] and is_binary(name), do: {name, false}

  # What the file writes for the name: the string with its `#{…}`, else the expression.
  defp named(_computed, metadata, lines) do
    line = Enum.at(lines, metadata[:line] - 1)

    case Regex.run(~r/^\s*\w+[\s(]+(?:"((?:\\.|[^"\\])*)"|([^,"]+?))(?:,|\s+do\b|\)|\s*$)/, line, capture: :all_but_first) do
      nil -> {String.trim(line), true}
      groups -> {List.last(groups), true}
    end
  end
end
