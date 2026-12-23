defmodule SymphonyElixir.BareToolNames do
  @moduledoc """
  Finds a tool of Symphony's named by its source name (`run_tests`) where an agent would read it:
  in a text (`in_text/1`), and in the sentences a source file writes (`in_source/1`). A harness may
  call the tool by another name (`SymphonyElixir.ToolNames`), so a text for an agent names it
  through `ToolNames`, or by its marker (`{{tool:run_tests}}`), never as written.

  `services` is a tool and a common word: it counts only in backticks.
  """

  alias SymphonyElixir.ToolNames

  @names ToolNames.source_names() -- ["services"]
  @alternatives @names |> Enum.sort_by(&(-String.length(&1))) |> Enum.map_join("|", &Regex.escape/1)
  # A whole word: `mcp__symphony__run_tests` holds no bare `run_tests`.
  @in_text Regex.compile!("(?<![A-Za-z0-9_])(" <> @alternatives <> ")(?![A-Za-z0-9_])|`(services)`")
  # In source, a name inside a marker, a module path, a file name (`run_tests.ex`) or a Mix task
  # (`ui_places.check`) is not a tool named to an agent.
  @in_source Regex.compile!("(?<![A-Za-z0-9_.:/{-])(" <> @alternatives <> ")(?![A-Za-z0-9_(/-]|\\.[a-z])|`(services)`")
  @unread_attributes [:moduledoc, :doc, :typedoc, :spec, :type, :typep, :callback]

  @doc "The source names `text` holds as whole words, each once."
  @spec in_text(String.t()) :: [String.t()]
  def in_text(text) when is_binary(text), do: names(@in_text, text)

  @doc """
  The sentences of the Elixir file at `path` that name a tool by its source name, as `{line, names,
  sentence}`. A sentence is a string with a space in it that is more than a list of tool names (a
  `~w` list of them is data). Documentation attributes and log lines are left out: no agent reads
  them. An interpolation reads as `…`.
  """
  @spec in_source(Path.t()) :: [{pos_integer(), [String.t()], String.t()}]
  def in_source(path) do
    {_ast, {_line, strings}} = path |> File.read!() |> Code.string_to_quoted!() |> Macro.prewalk({0, []}, &string/2)

    for {line, text} <- Enum.reverse(strings),
        sentence?(text),
        names = names(@in_source, text),
        names != [],
        do: {line, names, text}
  end

  defp string({:@, _meta, [{attribute, _attribute_meta, _value}]}, acc) when attribute in @unread_attributes, do: {nil, acc}
  defp string({{:., _dot_meta, [{:__aliases__, _alias_meta, [:Logger]}, _level]}, _meta, _arguments}, acc), do: {nil, acc}

  defp string({:<<>>, meta, parts}, {line, strings}) do
    text = Enum.map_join(parts, &if(is_binary(&1), do: &1, else: "…"))
    {nil, {meta[:line] || line, [{meta[:line] || line, text} | strings]}}
  end

  defp string(text, {line, strings}) when is_binary(text), do: {text, {line, [{line, text} | strings]}}
  defp string({_form, meta, _arguments} = node, {line, strings}) when is_list(meta), do: {node, {meta[:line] || line, strings}}
  defp string(node, acc), do: {node, acc}

  defp sentence?(text), do: String.contains?(text, " ") and Enum.any?(String.split(text), &(&1 not in ToolNames.source_names()))

  defp names(pattern, text), do: pattern |> Regex.scan(text, capture: :all_but_first) |> List.flatten() |> Enum.reject(&(&1 == "")) |> Enum.uniq()
end
