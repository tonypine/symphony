defmodule SymphonyElixir.ClaudeCode.GuidanceHookTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.ClaudeCode.GuidanceHook

  test "Claude Code asks after each tool that is not Symphony's, failed or not, and says which agent called it" do
    settings = GuidanceHook.settings("symphony")
    assert settings |> Map.keys() |> Enum.sort() == ["PostToolUse", "PostToolUseFailure"]

    for {event, [%{"matcher" => matcher, "hooks" => [hook]}]} <- settings do
      assert %{"type" => "mcp_tool", "server" => "symphony", "tool" => tool, "timeout" => 10} = hook
      # The name Symphony's MCP server answers to.
      assert tool == GuidanceHook.tool_name()
      assert hook["input"] == %{"event" => event, "agent_id" => "${agent_id}"}
      for tool <- ["Bash", "Edit", "Agent", "mcp__other__find"], do: assert(tool =~ Regex.compile!(matcher))
      refute "mcp__symphony__run_tests" =~ Regex.compile!(matcher)
    end
  end

  test "the answer is the guidance as Claude Code shows it to the agent, and nothing when none waits" do
    test = self()

    take_guidance = fn longest ->
      send(test, {:longest, longest})
      "Run one file."
    end

    assert Jason.decode!(GuidanceHook.answer(%{"event" => "PostToolUseFailure", "agent_id" => ""}, take_guidance)) ==
             %{"hookSpecificOutput" => %{"hookEventName" => "PostToolUseFailure", "additionalContext" => "Run one file."}}

    # Claude Code cuts a longer text, so a longer one is not taken.
    assert_received {:longest, 10_000}
    assert GuidanceHook.answer(%{"event" => "PostToolUse", "agent_id" => ""}, fn _longest -> "" end) == "{}"
  end

  test "a helper's call takes nothing, and neither does one that does not say whose it is" do
    never = fn _longest -> flunk("the guidance is for the agent that started the helper") end
    assert GuidanceHook.answer(%{"event" => "PostToolUse", "agent_id" => "a57b"}, never) == "{}"
    assert GuidanceHook.answer(%{}, never) == "{}"
  end
end
