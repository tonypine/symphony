defmodule SymphonyElixir.ClaudeCode.SavedOutputHook do
  @moduledoc """
  The Claude Code `PostToolBatch` hook that gives the agent a copy it may read of each tool output
  Claude Code found too long to show (`priv/claude_hooks/saved_output_hook.pl`).

  Claude Code saves such an output in `~/.claude/projects/<project>/<session id>/tool-results` and tells
  the agent to read it there. A session on the operator's machine is refused all of `~/.claude/projects`
  (`SymphonyElixir.AgentSandboxConfig.claude_read_deny_rules/1`), and no rule can open one folder in it:
  a deny rule beats an allow rule, and rules that deny every other folder by name make the shell's sandbox
  profile too long for macOS, which then runs no command (checked with Claude Code 2.1.335). So every
  rule stays, and the hook, which runs outside them, copies the session's own saved outputs beside the
  session's `settings.json`, which goes with the session. A failed hook leaves the agent the preview alone.

  A session a host's sandbox bounds needs none: it may read its own `~/.claude/projects`.
  """

  @script_name "saved-output-hook.pl"
  @script_source Path.expand(Path.join([__DIR__, "..", "..", "..", "priv", "claude_hooks", "saved_output_hook.pl"]))
  @external_resource @script_source
  @script File.read!(@script_source)
  # Seconds Claude Code waits for the hook, which copies files on one disk.
  @timeout 30

  @doc "The `{path, contents}` pair of the hook script in the session's settings folder."
  @spec files(Path.t()) :: [{Path.t(), binary()}]
  def files(settings_dir) when is_binary(settings_dir), do: [{script_path(settings_dir), @script}]

  @doc "The `hooks` entry of the session's `settings.json`, running the script after each round of tool calls."
  @spec settings(Path.t()) :: map()
  def settings(settings_dir) when is_binary(settings_dir) do
    command = "/usr/bin/perl '" <> String.replace(script_path(settings_dir), "'", ~S('"'"')) <> "'"
    %{"PostToolBatch" => [%{"hooks" => [%{"type" => "command", "command" => command, "timeout" => @timeout}]}]}
  end

  defp script_path(settings_dir), do: Path.join(settings_dir, @script_name)
end
