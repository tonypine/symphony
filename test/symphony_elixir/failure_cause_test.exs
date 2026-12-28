defmodule SymphonyElixir.FailureCauseTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias SymphonyElixir.FailureCause

  @body "Closes MA-43.\n\n## What it does"

  test "a cause reads inside another sentence, never as a term, and is logged whole" do
    log =
      capture_log(fn ->
        for {reason, words} <- [
              {"it is busy.", "it is busy"},
              {:enoent, "no such file or directory"},
              {{:error, :econnrefused}, "connection refused"},
              {{:error, "no list"}, "no list"},
              {:timeout, "it took longer than its time limit"},
              {:gh_down, "GitHub could not be reached"},
              {:never_heard_of_it, "never heard of it"},
              {{:claude_prompt_write_failed, :enospc}, "no space left on device"},
              {{:agent_unreachable, "this sandbox has no host agent socket"}, "this sandbox has no host agent socket"},
              {{:relay_unanswered, :timeout}, "it gave no answer in the time it had"},
              {{:command_timeout, %{command: "mcp__symphony__run_tests", timeout_ms: 1_320_000}}, "its call of run_tests had not ended after 22 minutes"},
              {{:relay_unanswered, :closed}, "it closed the connection before it answered"},
              {{:relay_unanswered, :enotconn}, "it gave no answer (socket is not connected)"},
              {{:relay_refused, 503, "no slot"}, "it answered HTTP 503: no slot"},
              {{:status, 404}, "it answered HTTP 404"},
              {{:symphony_unreachable, {:status, 530}}, "Symphony could not be reached, and the wait for it ran out (last: it answered HTTP 530)"},
              {{:status, 500, %{"body" => @body}}, "it answered HTTP 500"},
              {{:status, 409, %{"error" => %{"code" => "ended", "message" => "The run has ended."}}}, "it answered HTTP 409: The run has ended"},
              {{:evidence_refused, 404, "no such file"}, "evidence refused 404: no such file"},
              {{:invalid_capabilities, ["a", "b"]}, "invalid capabilities: a; b"},
              {{:qa_tool, "adapter_fault", "The window is gone."}, "adapter_fault: The window is gone"},
              {{:invalid_payload, [:payload, "`model`"]}, "invalid payload: payload; `model`"},
              {{:invalid_workspace_cwd, :outside_workspace_root, "/a", "/b"}, "invalid workspace cwd: outside workspace root"},
              {{:qa_agent_failed, {:exit_status, 1, %{stderr: "no login"}}}, "the agent's process exited with status 1: no login"},
              {{:never_heard_of_it, {:evidence_refused, 404, "gone"}}, "never heard of it: evidence refused 404: gone"},
              {{:machine_handoff_failed, {:never_heard_of_it, 1}}, "Symphony could not move the ticket to its next state"},
              {%Req.TransportError{reason: :econnrefused}, "connection refused"},
              {%RuntimeError{message: @body}, "an error in Symphony's own code"}
            ] do
          assert FailureCause.describe(reason) == words
        end
      end)

    assert log =~ "failure_cause reason={:status, 500, %{"
  end

  test "a failed command says what it printed and how it ended, never the command" do
    capture_log(fn ->
      assert FailureCause.describe({:gh_failed, ["pr", "create", "--body", @body], 1, "HTTP 502: Bad Gateway\n"}) ==
               "GitHub answered: HTTP 502: Bad Gateway (gh ended with status 1)"

      assert FailureCause.describe({:gh_failed, ["pr", "view"], 1, "no pull requests found for branch \"b\""}) == "no pull request for this branch yet"
      assert FailureCause.describe({:git_failed, ["fetch"], 128, "fatal: no route\n"}) == "git answered: fatal: no route (it ended with status 128)"
    end)
  end

  test "an agent's turn that failed says what its process or its provider said" do
    capture_log(fn ->
      for {reason, words} <- [
            {{:exit_status, 1, %{stderr: "Error: no such model\n"}}, "the agent's process exited with status 1: Error: no such model"},
            {{:port_exit, 137, %{stderr: " \n"}}, "the agent's process exited with status 137"},
            {{:turn_failed, "API Error: overloaded"}, "API Error: overloaded"},
            {{:turn_failed, %{"error" => %{"message" => "bad request"}}}, "bad request"},
            {{:turn_failed, %{"turn" => %{"error" => %{"message" => "stream lost"}}}}, "stream lost"},
            {{:turn_failed, %{"odd" => true}}, "the agent's turn failed"},
            {{:usage_limited, %{message: "resets at 5pm"}}, "the agent reached its provider's usage limit: resets at 5pm"}
          ] do
        assert FailureCause.describe(reason) == words
      end

      assert {:turn_failed, String.duplicate("a", 600) <> "the end"} |> FailureCause.describe() |> String.length() == 500
    end)
  end
end
