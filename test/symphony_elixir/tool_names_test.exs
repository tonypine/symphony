defmodule SymphonyElixir.ToolNamesTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.BareToolNames
  alias SymphonyElixir.Codex.DynamicTool
  alias SymphonyElixir.{Harnesses, McpServer, ToolNames}
  alias SymphonyElixir.Runner.{RunServices, Runtimes, UiTools}
  alias SymphonyElixir.ToolNames.UnknownToolError

  # Every tool Symphony serves an agent, in any scope, on the Mac or through a host's runner.
  defp served_tools do
    scopes = [:default, :read_only, :conductor, :plan_trace, :qa]
    dynamic = for scope <- scopes, spec <- DynamicTool.tool_specs(scope), do: spec["name"]
    Enum.uniq(dynamic ++ RunServices.tool_names() ++ [Runtimes.tool_name()] ++ UiTools.tool_names())
  end

  test "the tools are the ones Symphony serves, read from where they are defined" do
    assert ToolNames.source_names() == Enum.sort(served_tools())
    assert ToolNames.tool?("run_tests")
    refute ToolNames.tool?("run_tsts")
  end

  test "every tool: Claude Code calls it through Symphony's MCP server, Codex by its source name, and each harness's call reads back to its tool" do
    assert Harnesses.ids() == ["claude", "codex", "opencode"]
    assert McpServer.server_name() == "symphony"

    for name <- ToolNames.source_names() do
      assert ToolNames.call_name("claude", name) == "mcp__symphony__" <> name
      assert ToolNames.call_name("codex", name) == name
      assert ToolNames.call_name(nil, name) == name

      for harness <- Harnesses.ids() ++ [nil] do
        assert harness |> ToolNames.call_name(name) |> ToolNames.source_name() == name
      end
    end
  end

  test "a call that is no tool of Symphony's reads back as it was called" do
    assert ToolNames.source_name("Bash") == "Bash"
    assert ToolNames.source_name("mcp__linear__get_issue") == "mcp__linear__get_issue"
    assert ToolNames.source_name("mcp__symphony__not_a_tool") == "mcp__symphony__not_a_tool"
  end

  test "a name that is no tool of Symphony's is refused, for every harness" do
    for harness <- Harnesses.ids() ++ [nil] do
      error = assert_raise UnknownToolError, fn -> ToolNames.call_name(harness, "run_tsts") end
      assert Exception.message(error) == "`run_tsts` is no tool of Symphony's"
      assert_raise UnknownToolError, fn -> ToolNames.call_name(harness, "mcp__symphony__run_tests") end
    end
  end

  test "a family of tools reads as the harness's agent sees it, and a prefix no tool starts with is refused" do
    assert ToolNames.family_pattern("claude", "linear_") == "mcp__symphony__linear_*"
    assert ToolNames.family_pattern("codex", "github_") == "github_*"
    assert ToolNames.family_pattern(nil, "ui_") == "ui_*"

    assert_raise UnknownToolError, "`gitlab_*` is no tool of Symphony's", fn -> ToolNames.family_pattern("claude", "gitlab_") end
    assert_raise UnknownToolError, fn -> ToolNames.family_pattern("codex", "") end
  end

  test "a marker in a text that is no Liquid template reads as the harness's agent calls the tool, and one of no tool is refused or, in a ticket's text, left" do
    text = "Look with `{{tool:ui_look}}`, test with `{{tool:run_e2e_tests}}`, through the `{{tool_family:ui_}}` tools. {{evidence_folder}} stays."

    assert ToolNames.fill_markers!(text, "claude") ==
             "Look with `mcp__symphony__ui_look`, test with `mcp__symphony__run_e2e_tests`, through the `mcp__symphony__ui_*` tools. {{evidence_folder}} stays."

    assert ToolNames.fill_markers!(text, "codex") == "Look with `ui_look`, test with `run_e2e_tests`, through the `ui_*` tools. {{evidence_folder}} stays."
    assert ToolNames.fill_markers(text, "claude") == ToolNames.fill_markers!(text, "claude")

    for name <- ToolNames.source_names(), harness <- Harnesses.ids() do
      assert name |> ToolNames.marker() |> ToolNames.fill_markers!(harness) == ToolNames.call_name(harness, name)
    end

    assert_raise UnknownToolError, "`ui_lok` is no tool of Symphony's", fn -> ToolNames.fill_markers!("`{{tool:ui_lok}}`", "claude") end
    assert_raise UnknownToolError, fn -> ToolNames.fill_markers!("`{{tool_family:gitlab_}}`", "claude") end
    assert_raise UnknownToolError, fn -> ToolNames.marker("ui_lok") end

    # What a ticket wrote is never an error: its marker of no tool stays as written.
    assert ToolNames.fill_markers("The ticket says {{tool:ui_lok}} and {{tool_family:gitlab_}}, and `{{tool:ui_look}}`.", "claude") ==
             "The ticket says {{tool:ui_lok}} and {{tool_family:gitlab_}}, and `mcp__symphony__ui_look`."

    assert ToolNames.marker_names_tool?("tool", "ui_look")
    refute ToolNames.marker_names_tool?("tool", "ui_")
    assert ToolNames.marker_names_tool?("tool_family", "ui_")
    assert ToolNames.family?("linear_")
    refute ToolNames.family?("")
  end

  test "the Liquid filters name a tool and a family for the harness, refuse an unknown one as a Liquid error, and are no other filter" do
    filters = ToolNames.liquid_filters("claude")

    assert filters.("tool_name", ["run_tests"]) == {:ok, "mcp__symphony__run_tests"}
    assert filters.("tool_family", ["github_"]) == {:ok, "mcp__symphony__github_*"}
    assert ToolNames.liquid_filters("codex").("tool_name", ["run_tests"]) == {:ok, "run_tests"}

    # Solid gives the error its line as it reports it.
    refused = fn filter, name ->
      try do
        filters.(filter, [name])
      rescue
        error in Solid.ArgumentError -> error.message
      end
    end

    assert refused.("tool_name", "run_tsts") == "`run_tsts` is no tool of Symphony's"
    assert refused.("tool_family", "gitlab_") == "`gitlab_*` is no tool of Symphony's"

    assert filters.("tool_name", [3]) == :error
    assert filters.("tool_name", ["run_tests", "extra"]) == :error
    assert filters.("upcase", ["run_tests"]) == :error
  end

  test "a tool an answer names: its call name or its marker when it is Symphony's, else as it was given" do
    assert ToolNames.call_name_or_given("claude", "run_tests") == "mcp__symphony__run_tests"
    assert ToolNames.call_name_or_given("codex", "run_tests") == "run_tests"
    assert ToolNames.call_name_or_given("claude", "Bash") == "Bash"

    assert ToolNames.marker_or_given("run_tests") == "{{tool:run_tests}}"
    assert ToolNames.marker_or_given("not_a_tool") == "not_a_tool"
  end

  test "every text a map holds is filled, at any depth, and what is no text stays" do
    spec = %{
      "name" => "run_tests",
      "description" => "Names as `{{tool:list_tests}}` gives them.",
      "inputSchema" => %{"required" => ["files"], "properties" => %{"files" => %{"maxItems" => 3, "description" => "Or `{{tool:run_checks}}`. {{tool:not_one}} stays."}}}
    }

    assert ToolNames.fill_markers_within(spec, "claude") == %{
             "name" => "run_tests",
             "description" => "Names as `mcp__symphony__list_tests` gives them.",
             "inputSchema" => %{"required" => ["files"], "properties" => %{"files" => %{"maxItems" => 3, "description" => "Or `mcp__symphony__run_checks`. {{tool:not_one}} stays."}}}
           }

    assert ToolNames.fill_markers_within(spec, "codex")["description"] == "Names as `list_tests` gives them."
  end

  describe "what Symphony tells an agent of a tool, outside its prompt" do
    # Every tool's spec as a session lists it: on the Mac in each scope, and a host runner's own.
    defp served_specs do
      scopes = [:default, :read_only, :conductor, :plan_trace, :qa]
      dynamic = for scope <- scopes, spec <- DynamicTool.tool_specs(scope), do: spec
      Enum.uniq(dynamic ++ RunServices.tool_specs() ++ [Runtimes.tool_spec()] ++ UiTools.tools("/evidence"))
    end

    defp texts(%{} = map), do: Enum.flat_map(map, fn {key, value} -> if(key == "name", do: [], else: texts(value)) end)
    defp texts(list) when is_list(list), do: Enum.flat_map(list, &texts/1)
    defp texts(text) when is_binary(text), do: [text]
    defp texts(_other), do: []

    # A word in backticks that is a tool's name and, here, a field of the repository's manifest.
    @manifest_fields %{"infrastructure_save_environment" => ["services"], "manifest_write_entry" => ["services"], "manifest_check" => ["services"]}

    test "no tool's description names another tool as Symphony defines it: each is a marker, filled for the harness that lists it" do
      # Symphony's own text: a marker of no tool raises here, and none is left for an agent. What a
      # Claude agent then reads names every tool through Symphony's MCP server.
      for spec <- served_specs(), text <- texts(spec) do
        filled = ToolNames.fill_markers!(text, "claude")
        refute filled =~ "{{tool"
        assert BareToolNames.in_text(filled) -- Map.get(@manifest_fields, spec["name"], []) == [], "#{spec["name"]} names a tool as Symphony defines it: #{filled}"
      end

      run_tests = Enum.find(served_specs(), &(&1["name"] == "run_tests"))
      assert ToolNames.fill_markers_within(run_tests, "claude")["description"] =~ "single `tests` by the name `mcp__symphony__list_tests` gives them"
      assert ToolNames.fill_markers_within(run_tests, "codex")["description"] =~ "single `tests` by the name `list_tests` gives them"
    end

    # The sentences that name a tool as Symphony defines it, with why each may: none is an
    # instruction an agent reads as the name to call.
    @named_as_defined %{
      # `services` is the manifest's field here: of an environment, or of a test runner's entry.
      {"symphony_elixir/agent_tools/infrastructure.ex", "services"} => :manifest_field,
      {"symphony_elixir/agent_tools/manifest_check.ex", "services"} => :manifest_field,
      {"symphony_elixir/agent_tools/manifest_write_entry.ex", "services"} => :manifest_field,
      {"symphony_elixir/repo_manifest/map_rules.ex", "services"} => :manifest_field
    }

    test "no sentence Symphony's code writes names a tool as Symphony defines it" do
      found =
        for path <- Path.wildcard("lib/symphony_elixir{,_web}/**/*.ex"),
            {line, names, sentence} <- BareToolNames.in_source(path),
            names = Enum.reject(names, &is_map_key(@named_as_defined, {Path.relative_to(path, "lib"), &1})),
            names != [] do
          "#{path}:#{line} names #{Enum.join(names, ", ")}: #{String.slice(sentence, 0, 120)}"
        end

      assert found == [], "Name a tool with ToolNames.call_name/2, or by its marker where the text is filled for its reader:\n" <> Enum.join(found, "\n")
    end

    test "the scan finds a tool named bare, and passes one named by its marker or through ToolNames" do
      path = Path.join(System.tmp_dir!(), "bare_tool_names_#{System.unique_integer([:positive])}.ex")

      File.write!(path, ~S"""
      defmodule Sample do
        @moduledoc "Docs may say run_tests as it is defined."
        @tools ~w(run_tests run_checks)
        require Logger
        def refusal(file), do: "Run #{file} again with run_tests."
        def marked, do: "Run it again with {{tool:run_tests}}, then `services`."
        def spelled(harness), do: "Run it with #{SymphonyElixir.ToolNames.call_name(harness, "run_tests")}."
        def logged, do: Logger.info("run_tests ran for a ticket")
        def task, do: "usage: mix ui_places.check <adapter>"
      end
      """)

      assert BareToolNames.in_source(path) == [{5, ["run_tests"], "Run … again with run_tests."}, {6, ["services"], "Run it again with {{tool:run_tests}}, then `services`."}]
      assert BareToolNames.in_text("call mcp__symphony__run_tests, never run_tests or `services`; the services run") == ["run_tests", "services"]
    end
  end
end
