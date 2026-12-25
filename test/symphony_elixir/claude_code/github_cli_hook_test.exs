defmodule SymphonyElixir.ClaudeCode.GitHubCliHookTest do
  # Runs the hook script the way Claude Code does, with the tool call as JSON on stdin.
  use ExUnit.Case, async: true

  alias SymphonyElixir.ClaudeCode.GitHubCliHook
  alias SymphonyElixir.Codex.DynamicTool
  alias SymphonyElixir.ToolNames

  setup do
    root = Path.join(System.tmp_dir!(), "github-cli-hook-#{System.unique_integer([:positive])}")
    File.mkdir_p!(root)
    on_exit(fn -> File.rm_rf(root) end)
    {:ok, root: root, script: write_hook(root, :qa)}
  end

  # The hook of a session that has the tools of `scope`, as `AppServer` writes it.
  defp write_hook(root, scope) do
    [{script, _script}, _answers] = files = GitHubCliHook.files(root, for(spec <- DynamicTool.tool_specs(scope), do: spec["name"]))
    for {path, contents} <- files, do: File.write!(path, contents)
    script
  end

  defp tools_named(said), do: for([name] <- Regex.scan(~r/mcp__symphony__github_[a-z_]+[a-z]/, said), do: ToolNames.source_name(name))

  defp run(script, root, input) do
    path = Path.join(root, "input.json")
    File.write!(path, input)
    System.cmd("/bin/sh", ["-c", ~s(/usr/bin/perl "$0" < "$1"), script, path], stderr_to_stdout: true)
  end

  defp call(script, root, command), do: run(script, root, Jason.encode!(%{tool_name: "Bash", tool_input: %{command: command}}))

  test "settings run the script with perl before each Bash command", %{root: root, script: script} do
    assert %{"PreToolUse" => [%{"matcher" => "Bash", "hooks" => [%{"type" => "command", "command" => command, "timeout" => 10}]}]} = GitHubCliHook.settings(root)
    assert command == "/usr/bin/perl '#{script}'"
  end

  test "a gh command is refused with the tools that do what its subcommand does", %{root: root, script: script} do
    for {command, tools} <- %{
          "gh pr view 24 --json body -q .body" => ~w(github_get_pull_request github_list_pr_comments github_list_pr_reviews),
          "gh pr checks" => ~w(github_get_pr_checks github_ci_runs github_ci_log),
          "gh run list" => ~w(github_ci_runs github_ci_log),
          "cd /work; gh run list --workflow e2e.yml --branch main -L 8 2>&1 | head -12; grep -n x y" => ~w(github_ci_runs github_ci_log),
          "echo $(gh pr list)" => ~w(github_get_pull_request),
          "gh -R owner/repo pr view 24" => ~w(github_get_pull_request github_list_pr_comments github_list_pr_reviews),
          "gh --hostname github.com --repo=owner/repo run view 7 --log" => ~w(github_ci_runs github_ci_log),
          ~s(gh --repo "$REPO" pr checks) => ~w(github_get_pr_checks github_ci_runs github_ci_log),
          "gh -Rowner/repo pr list" => ~w(github_get_pull_request),
          "gh pr -R owner/repo list" => ~w(github_get_pull_request),
          "gh run list; gh run list && gh pr list" => ~w(github_ci_runs github_ci_log github_get_pull_request)
        } do
      assert {said, 2} = call(script, root, command), command
      assert tools_named(said) == tools, command
    end
  end

  test "reading a failed attempt's log is answered with the call that reads it", %{root: root, script: script} do
    assert {said, 2} = call(script, root, "gh run view 50888396461 --attempt 1 --job 157079286776 --log-failed")
    assert said =~ "`mcp__symphony__github_ci_log` reads a failed job's log (`run_id` and `attempt` for `gh run view <run_id> --attempt <n> --log-failed`, `job_id` alone for `--job <job_id>`)"
  end

  test "a subcommand no tool of the session replaces is answered with every GitHub tool it has, and no other", %{root: root, script: script} do
    had = for %{"name" => "github_" <> _rest = name} <- DynamicTool.tool_specs(:qa), do: name
    assert "github_get_pull_request" in had
    refute "github_create_pull_request" in had

    for command <- ["true && GH_HOST=x gh api user", "ls | env gh", "ghe status", "gh pr create --fill", "gh -R a/b api user", "gh -R", "gh --version", "gh pr diff"] do
      assert {said, 2} = call(script, root, command), command
      assert tools_named(said) == had, command
    end

    script = write_hook(root, :default)
    assert {said, 2} = call(script, root, "gh pr create --fill")
    assert tools_named(said) == ["github_create_pull_request"]
  end

  test "a session with no GitHub tool is told so, and one whose answers cannot be read is sent to its tool list", %{root: root, script: script} do
    [_script, {answers, contents}] = GitHubCliHook.files(root, ["run_tests"])
    File.write!(answers, contents)
    assert {"`gh` is not available in this session. This session has no tool that reads GitHub.\n", 2} = call(script, root, "gh pr view")
    File.rm!(answers)
    assert {said, 2} = call(script, root, "gh pr view")
    assert said =~ "`github_*` tools, in this session's tool list"
  end

  test "anything else is left to the permission rules", %{root: root, script: script} do
    shapes = [
      "cat <<'END-OF'\ngh run list\nEND-OF",
      "cat <<\\EOF\ngh run list\nEOF",
      "grep x f # it's\nrg 'x|y; gh run' lib",
      "echo it\\'s; grep 'a; gh run' f",
      "rg foo\\|gh lib",
      "tools=(gh git)",
      "true # see (gh docs)"
    ]

    for command <- shapes ++ ["grep -rn gh lib", "git log --grep 'x; gh run'", ~s(echo "a | gh b"), "ghost run", "cat <<'EOF' > note\ngh run list\nEOF", "./gh-stub list"],
        do: assert({"", 0} = call(script, root, command), command)

    for input <- ["", "[]", ~s({"tool_input": {}}), ~s({"tool_input": {"command": ["gh"]}})], do: assert({"", 0} = run(script, root, input))
  end
end
