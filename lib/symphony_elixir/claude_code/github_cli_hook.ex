defmodule SymphonyElixir.ClaudeCode.GitHubCliHook do
  @moduledoc """
  The Claude Code `PreToolUse` hook that answers a `gh` command with the tools that replace it
  (`priv/claude_hooks/github_cli_hook.pl`).

  Every session denies `gh` (`SymphonyElixir.ClaudeCode.AppServer`), and Claude's own message says only
  that it was denied: an agent told so goes on without what it was looking for. Hooks run before the
  permission rules, so this one refuses the command first and names Symphony's GitHub tools. The rules
  stay what keeps `gh` from running. Symphony writes the script next to the session's `settings.json`,
  as it does `SymphonyElixir.ClaudeCode.AppLaunchHook`'s, and beside it what to answer: for each `gh`
  subcommand a tool replaces, the tools that do among the ones the session has, and for any other every GitHub tool
  the session has.
  """

  alias SymphonyElixir.ToolNames

  @script_name "github-cli-hook.pl"
  @answers_name "github-cli-tools.json"
  @script_source Path.expand(Path.join([__DIR__, "..", "..", "..", "priv", "claude_hooks", "github_cli_hook.pl"]))
  @external_resource @script_source
  @script File.read!(@script_source)
  # Seconds Claude Code waits for the hook, which reads only its input.
  @timeout 10

  @ci_tools ~w(github_ci_runs github_ci_log)
  # The tools that do what a `gh` subcommand does, the nearest first.
  @tools_by_subcommand %{
    "pr view" => ["github_get_pull_request", "github_list_pr_comments", "github_list_pr_reviews"],
    "pr list" => ["github_get_pull_request"],
    "pr status" => ["github_get_pull_request", "github_get_pr_checks"],
    "pr checks" => ["github_get_pr_checks" | @ci_tools],
    "pr create" => ["github_create_pull_request"],
    "pr edit" => ["github_update_pull_request_body"],
    "pr comment" => ["github_add_pr_comment"],
    "pr merge" => ["github_merge_pull_request"],
    "run list" => @ci_tools,
    "run view" => @ci_tools,
    "run watch" => @ci_tools,
    "run download" => @ci_tools
  }
  @uses %{
    "github_get_pull_request" => "reads this run's pull request, its title and description with it",
    "github_list_pr_comments" => "its comments",
    "github_list_pr_reviews" => "its reviews",
    "github_get_pr_checks" => "reads the pull request's checks",
    "github_ci_runs" => "lists workflow runs on any branch and reads a run's attempts, their jobs and its artifacts",
    "github_ci_log" => "reads a failed job's log (`run_id` and `attempt` for `gh run view <run_id> --attempt <n> --log-failed`, `job_id` alone for `--job <job_id>`)",
    "github_create_pull_request" => "opens the pull request",
    "github_update_pull_request_body" => "rewrites the pull request's description",
    "github_add_pr_comment" => "comments on the pull request",
    "github_merge_pull_request" => "merges the pull request"
  }

  @doc "The `{path, contents}` pairs of the hook in the session's settings folder: its script, and its answers for a session that has the tools `tool_names`."
  @spec files(Path.t(), [String.t()]) :: [{Path.t(), binary()}]
  def files(settings_dir, tool_names) when is_binary(settings_dir) and is_list(tool_names),
    do: [{script_path(settings_dir), @script}, {Path.join(settings_dir, @answers_name), tool_names |> answers() |> Jason.encode!()}]

  defp answers(tool_names) do
    for {subcommand, tools} <- @tools_by_subcommand, [_ | _] = had <- [Enum.filter(tools, &(&1 in tool_names))], into: %{"other" => other_answer(tool_names)} do
      {subcommand, "In place of `gh #{subcommand}`: #{Enum.map_join(had, "; ", &"#{called(&1)} #{@uses[&1]}")}."}
    end
  end

  defp other_answer(tool_names) do
    case Enum.filter(tool_names, &String.starts_with?(&1, "github_")) do
      [] -> "This session has no tool that reads GitHub."
      had -> "Symphony's own tools reach GitHub for this repository: #{Enum.map_join(had, ", ", &called/1)}."
    end
  end

  # As the agent calls it: the hook is Claude Code's alone.
  defp called(tool_name), do: "`#{ToolNames.call_name("claude", tool_name)}`"

  @doc "The `hooks` entry of the session's `settings.json`, running the script before each Bash command."
  @spec settings(Path.t()) :: map()
  def settings(settings_dir) when is_binary(settings_dir) do
    command = "/usr/bin/perl '" <> String.replace(script_path(settings_dir), "'", ~S('"'"')) <> "'"
    %{"PreToolUse" => [%{"matcher" => "Bash", "hooks" => [%{"type" => "command", "command" => command, "timeout" => @timeout}]}]}
  end

  defp script_path(settings_dir), do: Path.join(settings_dir, @script_name)
end
