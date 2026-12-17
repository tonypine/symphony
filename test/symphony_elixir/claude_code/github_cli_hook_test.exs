defmodule SymphonyElixir.ClaudeCode.GitHubCliHookTest do
  # Runs the hook script the way Claude Code does, with the tool call as JSON on stdin.
  use ExUnit.Case, async: true

  alias SymphonyElixir.ClaudeCode.GitHubCliHook
  alias SymphonyElixir.Codex.DynamicTool

  setup do
    root = Path.join(System.tmp_dir!(), "github-cli-hook-#{System.unique_integer([:positive])}")
    File.mkdir_p!(root)
    on_exit(fn -> File.rm_rf(root) end)
    [{script, contents}] = GitHubCliHook.files(root)
    File.write!(script, contents)
    {:ok, root: root, script: script}
  end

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

  test "a gh command is refused with the tools that replace it, which exist", %{root: root, script: script} do
    for command <- [
          "gh run list",
          "cd /work; gh run list --workflow e2e.yml --branch main -L 8 2>&1 | head -12; grep -n x y",
          "true && GH_HOST=x gh api user",
          "echo $(gh pr view)",
          "ls | env gh pr list",
          "ghe status"
        ] do
      assert {said, 2} = call(script, root, command), command
      names = for [name] <- Regex.scan(~r/github_[a-z_]+[a-z]/, said), do: name
      assert Enum.sort(names) == ["github_ci_log", "github_ci_runs"]
      assert names -- Enum.map(DynamicTool.tool_specs(:plan_trace), & &1["name"]) == []
    end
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
