defmodule SymphonyElixir.ClaudeCode.GitHubCliHook do
  @moduledoc """
  The Claude Code `PreToolUse` hook that answers a `gh` command with the tools that replace it
  (`priv/claude_hooks/github_cli_hook.pl`).

  Every session denies `gh` (`SymphonyElixir.ClaudeCode.AppServer`), and Claude's own message says only
  that it was denied: an agent told so goes on without what it was looking for. Hooks run before the
  permission rules, so this one refuses the command first and names Symphony's GitHub tools. The rules
  stay what keeps `gh` from running. Symphony writes the script next to the session's `settings.json`,
  as it does `SymphonyElixir.ClaudeCode.AppLaunchHook`'s.
  """

  @script_name "github-cli-hook.pl"
  @script_source Path.expand(Path.join([__DIR__, "..", "..", "..", "priv", "claude_hooks", "github_cli_hook.pl"]))
  @external_resource @script_source
  @script File.read!(@script_source)
  # Seconds Claude Code waits for the hook, which reads only its input.
  @timeout 10

  @doc "The `{path, contents}` pair of the hook script in the session's settings folder."
  @spec files(Path.t()) :: [{Path.t(), binary()}]
  def files(settings_dir) when is_binary(settings_dir), do: [{script_path(settings_dir), @script}]

  @doc "The `hooks` entry of the session's `settings.json`, running the script before each Bash command."
  @spec settings(Path.t()) :: map()
  def settings(settings_dir) when is_binary(settings_dir) do
    command = "/usr/bin/perl '" <> String.replace(script_path(settings_dir), "'", ~S('"'"')) <> "'"
    %{"PreToolUse" => [%{"matcher" => "Bash", "hooks" => [%{"type" => "command", "command" => command, "timeout" => @timeout}]}]}
  end

  defp script_path(settings_dir), do: Path.join(settings_dir, @script_name)
end
