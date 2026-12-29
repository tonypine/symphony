defmodule SymphonyElixir.ClaudeCode.GuidanceHook do
  @moduledoc """
  The Claude Code hook that gives a working agent the Conductor's guidance after any tool it calls.

  An answer of one of Symphony's own tools carries the guidance waiting (`SymphonyElixir.McpServer`), but an agent
  may work for a long time with Claude Code's own (`Bash`, `Edit`, `Read`). After each call that is not Symphony's,
  failed or not, the hook calls `tool_name/0` on the session's own MCP server, the one place that takes guidance off
  the run's queue, and Claude Code puts what it answers beside the tool's result. No list of tools names it, so the
  agent never sees it. A helper's call takes none: the guidance is for the agent that started it.
  """

  @tool "waiting_guidance"
  # Seconds Claude Code waits for the answer, which is a read of a queue in memory. Behind a tool of Symphony's
  # that is still running it gives up, and that tool's answer carries the guidance.
  @timeout 10
  # Claude Code shows a longer text as a file the agent need not open.
  @longest_shown 10_000

  @doc "The name the hook calls on Symphony's MCP server."
  @spec tool_name() :: String.t()
  def tool_name, do: @tool

  @doc "The `hooks` entries of the session's `settings.json`, for the MCP server `server`."
  @spec settings(String.t()) :: map()
  def settings(server) when is_binary(server) do
    Map.new(["PostToolUse", "PostToolUseFailure"], fn event ->
      input = %{"event" => event, "agent_id" => "${agent_id}"}
      hook = %{"type" => "mcp_tool", "server" => server, "tool" => @tool, "input" => input, "timeout" => @timeout}
      {event, [%{"matcher" => "^(?!mcp__#{server}__)", "hooks" => [hook]}]}
    end)
  end

  @doc """
  What the hook's call with `arguments` answers: the guidance `take_guidance` takes, as Claude Code reads it, or `{}`.
  `take_guidance` is given the most characters it may take, and leaves a longer one to the run's next tool of
  Symphony's or agent turn.
  """
  @spec answer(map(), (pos_integer() -> String.t())) :: String.t()
  def answer(%{"event" => event, "agent_id" => ""}, take_guidance) do
    case take_guidance.(@longest_shown) do
      "" -> "{}"
      guidance -> Jason.encode!(%{"hookSpecificOutput" => %{"hookEventName" => event, "additionalContext" => guidance}})
    end
  end

  def answer(_a_helpers_call, _take_guidance), do: "{}"
end
