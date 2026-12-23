defmodule SymphonyElixir.ToolNames do
  @moduledoc """
  The name an agent calls each of Symphony's tools by, per harness.

  Symphony defines a tool once, under its source name (`run_tests`). A harness may spell it another
  way to its agent: Claude Code names every tool of an MCP server `mcp__<server>__<tool>`, so its
  agent can only call `mcp__symphony__run_tests`, while Codex takes Symphony's tools as its dynamic
  tools and keeps the source name. Every text an agent reads names a tool as its run's harness
  spells it (`call_name/2`), and a call an agent made reads back to the tool it is
  (`source_name/1`). Nothing else writes or strips a harness's spelling.

  The tools are read from where they are defined: every scope of
  `SymphonyElixir.Codex.DynamicTool.tool_specs/1` and the tools a host's runner answers
  (`SymphonyElixir.Runner.RunServices`, `SymphonyElixir.Runner.Runtimes`,
  `SymphonyElixir.Runner.UiTools`). A name that is none of them is refused
  (`SymphonyElixir.ToolNames.UnknownToolError`): a typo in an instruction never prints a name no
  agent can call.

  OpenCode is given Symphony's MCP server too. How it spells an MCP tool to its agent is not
  established from a live session (its v2.3.0 build names an MCP tool `<server>_<tool>`, and may
  group tools under a Code Mode runtime instead), so it is no entry of the table below: its agent
  reads the source names until one session's tool list settles it.
  """

  alias SymphonyElixir.Codex.DynamicTool
  alias SymphonyElixir.McpServer
  alias SymphonyElixir.Runner.{RunServices, Runtimes, UiTools}

  defmodule UnknownToolError do
    @moduledoc "A name that is no tool of Symphony's, or a family prefix no tool of Symphony's starts with."
    defexception [:name]

    @impl true
    def message(%{name: name}), do: "`#{name}` is no tool of Symphony's"
  end

  @scopes [:default, :read_only, :conductor, :plan_trace, :qa]
  @source_names (for(scope <- @scopes, spec <- DynamicTool.tool_specs(scope), do: spec["name"]) ++
                   RunServices.tool_names() ++ [Runtimes.tool_name()] ++ UiTools.tool_names())
                |> Enum.uniq()
                |> Enum.sort()
  @known MapSet.new(@source_names)

  # What each harness puts before a source name. Claude Code's is its MCP naming, with the name
  # Symphony's server is configured under.
  @claude_prefix "mcp__" <> McpServer.server_name() <> "__"
  # A harness that is not here has no spelling Symphony knows: its agent reads the source name.
  @prefixes %{"claude" => @claude_prefix, "codex" => ""}

  # A tool, or a family of them, in a text that is no Liquid template.
  @marker ~r/\{\{(tool|tool_family):([^}]*)\}\}/

  @typedoc "A harness id (`SymphonyElixir.Harnesses`); nil when the text is for no known harness."
  @type harness :: String.t() | nil

  @doc "Every tool of Symphony's, by its source name, sorted."
  @spec source_names() :: [String.t()]
  def source_names, do: @source_names

  @doc """
  The name `harness`'s agent calls the tool `source_name` by. With no harness (nil), the source
  name. Raises `UnknownToolError` for a name that is no tool of Symphony's.
  """
  @spec call_name(harness(), String.t()) :: String.t()
  def call_name(harness, source_name) when is_binary(source_name) do
    if MapSet.member?(@known, source_name), do: prefix(harness) <> source_name, else: raise(UnknownToolError, name: source_name)
  end

  @doc """
  How `harness`'s agent sees the family of tools whose source names start with `family_prefix`
  (`linear_`): `linear_*` or `mcp__symphony__linear_*`. Raises `UnknownToolError` when no tool
  starts with it.
  """
  @spec family_pattern(harness(), String.t()) :: String.t()
  def family_pattern(harness, family_prefix) when is_binary(family_prefix) do
    if family?(family_prefix),
      do: prefix(harness) <> family_prefix <> "*",
      else: raise(UnknownToolError, name: family_prefix <> "*")
  end

  @doc """
  The source name of the tool an agent called as `called`, whichever harness spelled it; `called`
  itself when it is no tool of Symphony's (a harness's own tool, another MCP server's).
  """
  @spec source_name(String.t()) :: String.t()
  def source_name(@claude_prefix <> name = called), do: if(MapSet.member?(@known, name), do: name, else: called)
  def source_name(called) when is_binary(called), do: called

  @doc """
  `text` with each marker of a tool filled as `harness`'s agent calls it: `{{tool:run_tests}}` is
  `call_name/2` and `{{tool_family:linear_}}` is `family_pattern/2`. For the prompts that are not
  Liquid templates (the Conductor's prompt files, the QA prompts), whose own markers are written
  this way. Raises `UnknownToolError` for a marker that names no tool of Symphony's: for Symphony's
  own text, before anything a ticket holds joins it.
  """
  @spec fill_markers!(String.t(), harness()) :: String.t()
  def fill_markers!(text, harness) when is_binary(text) do
    Regex.replace(@marker, text, fn _marker, kind, name -> marked(kind, harness, name) end)
  end

  @doc """
  `fill_markers!/2` for a text that holds what a ticket or a repository wrote: a marker that names
  no tool of Symphony's stays as it was written.
  """
  @spec fill_markers(String.t(), harness()) :: String.t()
  def fill_markers(text, harness) when is_binary(text) do
    Regex.replace(@marker, text, fn marker, kind, name ->
      if marker_names_tool?(kind, name), do: marked(kind, harness, name), else: marker
    end)
  end

  @doc """
  `fill_markers/2` for every text a map holds, at any depth: a tool's spec (its description and
  the descriptions of its input schema, as `tools/list` and Codex's `dynamicTools` give it) and a
  tool's answer as Codex takes it. A spec's own `name` holds no marker, so it stays the source
  name: the harness spells it to its agent itself.
  """
  @spec fill_markers_within(map(), harness()) :: map()
  def fill_markers_within(%{} = map, harness), do: fill_nested(map, harness)

  defp fill_nested(%{} = map, harness), do: Map.new(map, fn {key, value} -> {key, fill_nested(value, harness)} end)
  defp fill_nested(list, harness) when is_list(list), do: Enum.map(list, &fill_nested(&1, harness))
  defp fill_nested(text, harness) when is_binary(text), do: fill_markers(text, harness)
  defp fill_nested(other, _harness), do: other

  @doc """
  The name `harness`'s agent calls `called` by when it is a tool of Symphony's, else `called` as it
  is: for an answer that names the tool the agent asked for, which may be none of Symphony's.
  """
  @spec call_name_or_given(harness(), String.t()) :: String.t()
  def call_name_or_given(harness, called) when is_binary(called), do: if(tool?(called), do: call_name(harness, called), else: called)

  @doc "The marker `fill_markers!/2` fills with the tool `source_name`: `{{tool:run_tests}}`. Raises for a name that is no tool of Symphony's."
  @spec marker(String.t()) :: String.t()
  def marker(source_name), do: "{{tool:" <> call_name(nil, source_name) <> "}}"

  @doc """
  `called` as a text that `fill_markers/2` fills names it: its marker when it is a tool of
  Symphony's, else `called` as it is. For an answer that names the tool the agent asked for.
  """
  @spec marker_or_given(String.t()) :: String.t()
  def marker_or_given(called) when is_binary(called), do: if(tool?(called), do: marker(called), else: called)

  @doc "Whether a marker of `kind` (`tool` or `tool_family`) with `name` names a tool of Symphony's, or a family of them."
  @spec marker_names_tool?(String.t(), String.t()) :: boolean()
  def marker_names_tool?("tool", name), do: tool?(name)
  def marker_names_tool?("tool_family", family_prefix), do: family?(family_prefix)

  defp marked("tool", harness, name), do: call_name(harness, name)
  defp marked("tool_family", harness, family_prefix), do: family_pattern(harness, family_prefix)

  @doc "Whether a tool of Symphony's starts with `family_prefix`."
  @spec family?(String.t()) :: boolean()
  def family?(family_prefix) when is_binary(family_prefix), do: family_prefix != "" and Enum.any?(@source_names, &String.starts_with?(&1, family_prefix))

  @doc "Whether `source_name` is a tool of Symphony's."
  @spec tool?(String.t()) :: boolean()
  def tool?(source_name) when is_binary(source_name), do: MapSet.member?(@known, source_name)

  @doc """
  The Liquid filters a template names a tool with, for a render to `harness`
  (Solid's `custom_filters`): `{{ "run_tests" | tool_name }}` is `call_name/2` and
  `{{ "linear_" | tool_family }}` is `family_pattern/2`. An unknown name is the render's error, at
  its line.
  """
  @spec liquid_filters(harness()) :: (String.t(), list() -> {:ok, String.t()} | :error)
  def liquid_filters(harness) do
    fn
      "tool_name", [name] when is_binary(name) -> {:ok, named(fn -> call_name(harness, name) end)}
      "tool_family", [prefix] when is_binary(prefix) -> {:ok, named(fn -> family_pattern(harness, prefix) end)}
      _filter, _arguments -> :error
    end
  end

  # Solid reports a filter's `Solid.ArgumentError` as the render's error, with the tag's line.
  defp named(resolve) do
    resolve.()
  rescue
    error in UnknownToolError -> reraise Solid.ArgumentError, [message: Exception.message(error)], __STACKTRACE__
  end

  defp prefix(harness), do: Map.get(@prefixes, harness, "")
end
