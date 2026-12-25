defmodule SymphonyElixir.Harnesses.EventStreamUnparsedInputTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias SymphonyElixir.ClaudeCode.AppServer
  alias SymphonyElixir.Harnesses.EventStream

  # A code review's refused `review_verdict` call (TP-1584), as Claude Code streams one: the input it could not parse.
  @raw ~S|{"verdict": "approve", "comments": <parameter name="comments">["c2: grep for after_merge finds nothing.", "No unrelated coverage was removed."]}|

  test "a call the harness refused because its input is no JSON is logged with the input it hands on, and still counts as a call" do
    input = %{"__unparsedToolInput" => %{"raw" => @raw, "len" => 5913}}
    block = %{"type" => "tool_use", "id" => "toolu_1", "name" => "mcp__symphony__review_verdict", "input" => input}
    line = Jason.encode!(%{"type" => "assistant", "message" => %{"content" => [block]}, "session_id" => "sess-1"})

    folder = Path.join(System.tmp_dir!(), "symphony-unparsed-input-#{System.unique_integer([:positive])}")
    File.mkdir_p!(folder)
    on_exit(fn -> File.rm_rf(folder) end)
    stream = Path.join(folder, "stream.jsonl")
    File.write!(stream, line <> "\n")

    test = self()
    port = Port.open({:spawn_executable, "/bin/sh"}, [:binary, :exit_status, {:line, 4096}, args: ["-c", "cat '#{stream}'; exit 1"]])
    issue = %{id: "issue-1", identifier: "MA-38"}

    log =
      capture_log(fn ->
        EventStream.read(port, &send(test, {:message, &1}), 10_000, 0, parse: &AppServer.parse_event/1, provider: "anthropic", label: "Claude", issue: issue)
      end)

    assert log =~ ~s(Claude tool call input did not parse issue_id="issue-1" issue_identifier="MA-38")
    assert log =~ "tool=mcp__symphony__review_verdict input_bytes=5913 input=#{inspect(@raw)}"
    assert_received {:message, {:tool_use, "mcp__symphony__review_verdict", ^input}}
  end
end
