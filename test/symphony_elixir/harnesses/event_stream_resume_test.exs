defmodule SymphonyElixir.Harnesses.EventStreamResumeTest do
  # SY-132: a turn whose session to resume is not on this host ends with a named error, ahead of the
  # process's exit status, so the runner can start a new session instead.
  use ExUnit.Case, async: true

  alias SymphonyElixir.ClaudeCode.AppServer
  alias SymphonyElixir.Harnesses.EventStream

  @id "80d79dc4-ef1f-4797-81f7-f7871c19b1ff"
  # The line Claude Code 2.1.337 prints for a `--resume <id>` of a missing session
  # (`-p --output-format stream-json --verbose`).
  @refusal ~s({"type":"result","subtype":"error_during_execution","duration_ms":0,"is_error":true,"num_turns":0,"session_id":"#{@id}","errors":["No conversation found with session ID: #{@id}"],"startup_failure_reason":"resume_target_not_found"})
  @other_failure ~s({"type":"result","subtype":"error_during_execution","is_error":true,"num_turns":1,"session_id":"#{@id}","errors":["something else broke"]})

  defp read(lines, parse) do
    test = self()
    script = Enum.map_join(lines, "; ", &"printf '%s\\n' '#{&1}'") <> "; exit 1"
    port = Port.open({:spawn_executable, "/bin/sh"}, [:binary, :exit_status, {:line, 4096}, args: ["-c", script]])
    EventStream.read(port, &send(test, {:message, &1}), 10_000, 0, parse: parse, label: "Claude")
  end

  test "a resume_not_found event ends the turn with the named error, not the exit status" do
    info = %{session_id: @id, message: "No conversation found with session ID: #{@id}"}

    assert {:error, {:resume_not_found, ^info}} = read(["refused"], fn _line -> {:resume_not_found, info} end)
    assert_received {:message, {:turn_failed, "the session to resume was not found (No conversation found with session ID: " <> _}}
  end

  test "Claude Code's refusal of a resume reads as the named error carrying the session id" do
    assert {:error, {:resume_not_found, %{session_id: @id, message: "No conversation found with session ID: " <> @id}}} =
             read([@refusal], &AppServer.parse_event/1)
  end

  test "another error_during_execution result keeps today's exit status" do
    assert {:error, {:exit_status, 1, %{stderr: _output}}} = read([@other_failure], &AppServer.parse_event/1)
  end
end
