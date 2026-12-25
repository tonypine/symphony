defmodule SymphonyElixir.ToolErrorSentenceTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.AgentTools.FailureAnswer
  alias SymphonyElixir.{ErrorSentence, ToolErrorSentence}

  defp symphony_error(error), do: Jason.encode!(%{"error" => error}, pretty: true)

  test "a command that exited non-zero reads as the first short line it printed, or as nothing" do
    assert ToolErrorSentence.describe("Bash", "Exit code 1\n\nmix: command not found\nmore") == "mix: command not found"
    assert ToolErrorSentence.describe("shell", "Exit code 127") == nil
    assert ToolErrorSentence.describe("Bash", "Exit code 1\n{\n  \"providers\": [") == nil
    assert ToolErrorSentence.describe("Bash", "Exit code 1\n" <> String.duplicate("word ", 30)) == nil
    assert ToolErrorSentence.describe("Bash", "Command timed out after 2m 0.0s") == "Took longer than its time limit."
    assert ToolErrorSentence.describe("Bash", "killed") == ToolErrorSentence.unknown_sentence()
  end

  test "a Symphony tool's error reads as its message's first sentence, backticks dropped" do
    output =
      symphony_error(%{
        "message" => "test/a_test.exs already ran in this round of the code step and passed. A file that passed runs once per round.",
        "reason" => "already_ran"
      })

    assert ToolErrorSentence.describe("mcp__symphony__run_tests", output) == "test/a_test.exs already ran in this round of the code step and passed."

    assert ToolErrorSentence.describe("mcp__symphony__qa_click", symphony_error(%{"code" => "invalid_arguments", "message" => "`path` is required"})) ==
             "path is required"
  end

  test "a failed GitHub command reads as what GitHub said" do
    answer = &symphony_error(FailureAnswer.answer({:gh_failed, ["pr", "view", "auto/SY-11"], 1, &1}))

    assert ToolErrorSentence.describe("mcp__symphony__github_get_pr_checks", answer.("HTTP 502")) == "GitHub answered: HTTP 502 (gh ended with status 1)."
    assert ToolErrorSentence.describe("mcp__symphony__github_merge_pull_request", answer.("no pull requests found for branch \"auto/SY-11\"")) == "No pull request for this branch yet."
  end

  test "an error with no message reads as its code's sentence" do
    assert ToolErrorSentence.describe("x", symphony_error(%{"code" => "missing_linear_api_token"})) == "Symphony has no Linear API token."
    assert ToolErrorSentence.describe("x", symphony_error(%{"code" => "qa_never_heard_of_it_zz"})) == ToolErrorSentence.unknown_sentence()
    assert ToolErrorSentence.describe("x", symphony_error(%{"code" => "closed_door_q"})) == ToolErrorSentence.unknown_sentence()
    assert ToolErrorSentence.describe("x", symphony_error(%{"code" => "Not a tag"})) == ToolErrorSentence.unknown_sentence()
    assert ToolErrorSentence.describe("x", symphony_error(%{"fields" => ["reason"]})) == ToolErrorSentence.unknown_sentence()
  end

  test "the harness's own tool errors read as their first sentence" do
    assert ToolErrorSentence.describe("ticket_events", "<tool_use_error>Error: No such tool available: ticket_events</tool_use_error>") ==
             "No tool named ticket_events in this run."

    assert ToolErrorSentence.describe("Edit", "<tool_use_error>String to replace not found in file.\nString: foo</tool_use_error>") ==
             "String to replace not found in file."

    assert ToolErrorSentence.describe("Edit", "<tool_use_error>File has not been read yet") == "File has not been read yet"
  end

  test "Symphony's own crash, unknown output and no output read as short sentences, bounded" do
    crashed = Jason.encode!(%{"error" => SymphonyElixir.AgentTools.FailureAnswer.crashed("run_tests")})

    assert ToolErrorSentence.describe("mcp__symphony__run_tests", crashed) ==
             "Symphony itself failed while it ran run_tests: the fault is in Symphony's code, not in what you sent."

    assert ToolErrorSentence.describe(nil, nil) == ToolErrorSentence.unknown_sentence()
    assert ToolErrorSentence.describe("Read", "[1, 2]") == ToolErrorSentence.unknown_sentence()

    long = symphony_error(%{"message" => String.duplicate("word ", 60)})
    sentence = ToolErrorSentence.describe("x", long)
    assert String.length(sentence) == ErrorSentence.max_length() and String.ends_with?(sentence, "…")
  end
end
