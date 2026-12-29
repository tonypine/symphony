defmodule SymphonyElixir.PhaseSteps.ToolRowsTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.Codex.DynamicTool
  alias SymphonyElixir.PhaseSteps.ToolRows
  alias SymphonyElixir.Runner.{RunServices, Runtimes, UiTools}

  # Every tool Symphony serves an agent, in any scope, on the Mac or through a host's runner.
  defp served_tools do
    dynamic = for scope <- [:default, :read_only, :conductor, :qa], spec <- DynamicTool.tool_specs(scope), do: spec["name"]
    Enum.uniq(dynamic ++ RunServices.tool_names() ++ [Runtimes.tool_name()] ++ UiTools.tool_names())
  end

  test "every tool Symphony serves has a row: an icon and a phrase" do
    missing = Enum.reject(served_tools(), &Map.has_key?(ToolRows.symphony_entries(), &1))
    assert missing == [], "Symphony tools with no row in ToolRows: #{Enum.join(missing, ", ")}"

    for {name, %{icon: icon, phrase: phrase}} <- ToolRows.symphony_entries() do
      assert icon != "" and phrase != ""
      assert ToolRows.row("mcp__symphony__" <> name, %{}) == %{icon: icon, phrase: phrase, symphony: true}
    end
  end

  test "a tool reads by its own name or through Symphony's MCP server; any other tool has no row" do
    assert ToolRows.row("mcp__symphony__run_tests", nil) == %{phrase: "Ran the tests", icon: "testtube.2", symphony: true}
    assert ToolRows.row("run_tests", %{}) == ToolRows.row("mcp__symphony__run_tests", %{})
    assert ToolRows.row("mcp__linear__get_issue", %{"id" => "x"}) == %{phrase: "Used linear: get issue"}
    assert ToolRows.row("mcp__odd", %{}) == %{phrase: "Used a tool"}
    assert ToolRows.row("SomethingNew", %{}) == %{phrase: "Used a tool"}
  end

  test "every harness tool the registry names has a designed phrase, from its input, with no tool name" do
    for tool <- ToolRows.agent_tools() do
      assert %{phrase: phrase} = ToolRows.row(tool, %{})
      refute phrase == "Used a tool", "#{tool} has no designed phrase"
      refute phrase =~ ~r/\b#{tool}\b/ and tool not in ["Read"], "#{tool}'s phrase names the tool: #{phrase}"
    end
  end

  test "a harness call reads from its input, a path relative to its repository" do
    repo = Path.join(System.tmp_dir!(), "tool-rows-#{System.unique_integer([:positive])}")
    File.mkdir_p!(Path.join([repo, ".git"]))
    on_exit(fn -> File.rm_rf(repo) end)
    file = Path.join([repo, "lib", "app.ex"])

    assert ToolRows.row("Read", %{"file_path" => file}) == %{phrase: "Read lib/app.ex"}
    assert ToolRows.row("Read", %{"file_path" => "/nowhere/at/all.ex"}) == %{phrase: "Read /nowhere/at/all.ex"}
    assert ToolRows.row("Read", %{"file_path" => "relative.ex"}) == %{phrase: "Read relative.ex"}
    assert ToolRows.row("LS", %{}) == %{phrase: "Listed the workspace"}
    assert ToolRows.row("Edit", %{"file_path" => file, "old_string" => "a\nb\nc", "new_string" => "x\n"}) == %{phrase: "Edited lib/app.ex · +1 −3"}

    assert ToolRows.row("MultiEdit", %{"file_path" => file, "edits" => [%{"old_string" => "a", "new_string" => "b\nc"}, %{"new_string" => "d"}]}) ==
             %{phrase: "Edited lib/app.ex · +3 −1"}

    assert ToolRows.row("Write", %{"file_path" => file, "content" => "a\nb\n"}) == %{phrase: "Wrote lib/app.ex · 2 lines"}
    assert ToolRows.row("Glob", %{"pattern" => "**/*.ex"}) == %{phrase: "Listed files matching “**/*.ex”"}
    assert ToolRows.row("Bash", %{"command" => "which mix", "description" => "Check the runtimes"}) == %{phrase: "Check the runtimes"}
    assert ToolRows.row("Bash", %{"command" => "cd /w/x && git status\nmore"}) == %{phrase: "Ran git status"}
    assert ToolRows.row("Bash", %{"command" => "x", "description" => ""}) == %{phrase: "Ran x"}
    assert ToolRows.row("WebFetch", %{"url" => "https://hexdocs.pm/elixir/Map.html"}) == %{phrase: "Read hexdocs.pm"}
    assert ToolRows.row("WebFetch", %{"url" => "not a url"}) == %{phrase: "Read not a url"}
    assert ToolRows.row("WebSearch", %{"query" => "swift ui"}) == %{phrase: "Searched the web for “swift ui”"}
    assert ToolRows.row("Task", %{"description" => "Find the callers"}) == %{phrase: "Asked a helper to find the callers"}
    assert ToolRows.row("Agent", %{"description" => ""}) == %{phrase: "Asked a helper to "}
    assert ToolRows.row("Skill", %{"skill" => "commit"}) == %{phrase: "Used the commit skill"}
    assert %{phrase: long} = ToolRows.row("Bash", %{"description" => String.duplicate("word ", 80)})
    assert String.length(long) == 200 and String.ends_with?(long, "…")
  end

  test "a harness search's result says how many it found" do
    assert ToolRows.summary("Grep", "Found 3 files\na\nb\nc") == "3 files"
    assert ToolRows.summary("Grep", "Found 1 match") == "1 match"
    assert ToolRows.summary("Grep", "No matches found") == "no matches"
    assert ToolRows.summary("Glob", "No files found") == "no matches"
    assert ToolRows.summary("Glob", "a.ex\nb.ex\n") == "2 files"
    assert ToolRows.summary("Grep", "lib/a.ex:3: x") == nil
  end

  test "what a person may unfold under a Symphony tool's row is read from its answer, never the raw answer" do
    json = &Jason.encode!/1

    assert ToolRows.details("mcp__symphony__run_tests", json.(%{"failures" => [%{"test" => "test a"}, %{"x" => 1}], "errors" => [%{"reason" => "compile"}], "more_failures" => "and 3 more"})) ==
             ["test a", "compile", "and 3 more"]

    assert ToolRows.details("run_checks", json.(%{"checks" => [%{"findings" => ["credo: lib/x.ex:3: long line"]}, %{"result" => "ok"}]})) == ["credo: lib/x.ex:3: long line"]
    assert ToolRows.details("run_tests", json.(%{"passed" => 1})) == []
    assert ToolRows.details("run_tests", "not json") == []
    assert ToolRows.details("run_tests", nil) == []
    assert ToolRows.details("github_push_branch", json.(%{"branch" => "x"})) == []
  end

  test "a summary is read from the fields of the tool's answer" do
    json = &Jason.encode!/1

    assert ToolRows.summary("mcp__symphony__run_tests", json.(%{"passed" => 12, "failed" => 0})) == "12 passed"
    assert ToolRows.summary("run_tests", json.(%{"passed" => 10, "failed" => 2})) == "10 passed, 2 failed"
    assert ToolRows.summary("run_tests", json.(%{"ran" => false})) == "no test reached a result"
    assert ToolRows.summary("run_checks", json.(%{"checks" => []})) == "nothing to check"
    assert ToolRows.summary("run_checks", json.(%{"checks" => [%{"result" => "not_run"}]})) == "nothing checked"
    assert ToolRows.summary("run_checks", json.(%{"checks" => [%{"result" => "ok"}]})) == "all clear"
    assert ToolRows.summary("run_checks", json.(%{"checks" => [%{"result" => "findings"}]})) == "1 check with findings"
    assert ToolRows.summary("run_checks", json.(%{"checks" => [%{"result" => "findings"}, %{"result" => "findings"}]})) == "2 checks with findings"
    assert ToolRows.summary("github_get_pull_request", json.(%{"pull_request" => nil})) == "none yet"
    assert ToolRows.summary("run_tests", json.(%{"ran" => [], "passed_before" => ["test/a_test.exs"]})) == "already passed in this round"
    assert ToolRows.summary("github_list_pr_reviews", json.(%{"pull_request" => nil, "reviews" => []})) == "no pull request yet"
    assert ToolRows.summary("github_get_pull_request", json.(%{"number" => 1204, "state" => "OPEN"})) == "#1204 · open"
    assert ToolRows.summary("github_create_pull_request", json.(%{"number" => 7, "draft" => true})) == "#7 · draft"
    assert ToolRows.summary("github_create_pull_request", json.(%{"number" => 7, "draft" => false})) == "#7"
    assert ToolRows.summary("github_push_branch", json.(%{"branch" => "auto/SY-1"})) == "auto/SY-1"
    assert ToolRows.summary("ticket_record", json.(%{"event" => %{"type" => "step.completed"}})) == "step completed"
    assert ToolRows.summary("ticket_events", json.(%{"events" => [%{}]})) == "1 event"
    assert ToolRows.summary("code_search", json.(%{"matches" => [1, 2]})) == "2 matches"
    assert ToolRows.summary("ui_find", json.(%{"elements" => [], "none" => "Nothing matches it."})) == "nothing matches"
    assert ToolRows.summary("mcp__symphony__ui_find", json.(%{"elements" => [%{}]})) == "1 element"
    assert ToolRows.summary("ui_find", json.(%{"elements" => [%{}, %{}], "more" => true})) == "more than 2 elements"
    assert ToolRows.summary("linear_add_comment", json.(%{"id" => "c"})) == nil
    assert ToolRows.summary("run_tests", "not json") == nil
    assert ToolRows.summary(nil, nil) == nil
  end
end
