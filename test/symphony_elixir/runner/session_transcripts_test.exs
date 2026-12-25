defmodule SymphonyElixir.Runner.SessionTranscriptsTest do
  use SymphonyElixir.TestSupport

  alias SymphonyElixir.Artifacts.Transcript
  alias SymphonyElixir.RemoteRuns.TicketContext
  alias SymphonyElixir.Runner.{ReportBuffer, SecretRedaction, SessionTranscripts}

  setup do
    root = Path.join(System.tmp_dir!(), "session-transcripts-#{System.unique_integer([:positive])}")
    buffer = :"session_transcripts_#{System.unique_integer([:positive])}"
    Application.put_env(:symphony_elixir, :claude_projects_dir, Path.join(root, "projects"))
    start_supervised!({ReportBuffer, directory: Path.join(root, "buffer"), name: buffer})

    on_exit(fn ->
      Application.delete_env(:symphony_elixir, :claude_projects_dir)
      SecretRedaction.hold([])
      File.rm_rf(root)
    end)

    ticket_context = %{TicketContext.empty() | artifact_max_bytes: 1_000}
    context = %{run_id: "run-1", workspace: Path.join(root, "work"), report_buffer: buffer, answer_dir: ReportBuffer.directory(buffer), harness_id: "claude", ticket_context: ticket_context}
    %{context: context}
  end

  defp session!(context, session_id, contents) do
    path = Transcript.session_path(:claude, context.workspace, session_id)
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, contents)
    path
  end

  defp started!(context, session_id) do
    ReportBuffer.append("agent.event", %{run_id: "run-1", kind: "session", data: %{session_id: session_id}}, nil, server: context.report_buffer)
  end

  defp sent(context) do
    for %{"type" => "agent.event", "payload" => %{"kind" => "transcript", "data" => data}} = report <- ReportBuffer.journal(context.report_buffer) do
      assert %{"kind" => "transcript", "extension" => ".jsonl"} = report["artifact_meta"]
      {data, Base.decode64!(report["artifact"])}
    end
  end

  defp notes(context), do: for(%{"type" => "note", "payload" => %{"text" => text}} <- ReportBuffer.journal(context.report_buffer), do: text)

  test "each session the run was in goes whole, once, whatever folder it ran in", %{context: context} do
    session!(context, "s-1", ~s({"n":1}\n))
    session!(%{context | workspace: context.workspace <> "-base"}, "s-2", ~s({"n":2}\n))
    Enum.each(["s-1", "s-2", "s-1"], &started!(context, &1))

    assert SessionTranscripts.send_own(context) == :ok

    data = %{"run_ids" => ["run-1"], "part" => 1, "parts" => 1}
    assert sent(context) == [{Map.put(data, "session_id", "s-1"), ~s({"n":1}\n)}, {Map.put(data, "session_id", "s-2"), ~s({"n":2}\n)}]
    assert notes(context) == []
  end

  test "a session larger than one artifact goes in parts cut between entries, and an entry too large for one says it is left out", %{context: context} do
    entry = fn number, size -> Jason.encode!(%{n: number, text: String.duplicate("x", size)}) end
    entries = [entry.(1, 400), entry.(2, 400), entry.(3, 2_000), entry.(4, 10)]
    session!(context, "s-1", Enum.map_join(entries, &(&1 <> "\n")))
    started!(context, "s-1")

    assert SessionTranscripts.send_own(context) == :ok

    assert [{%{"part" => 1, "parts" => 2}, first}, {%{"part" => 2, "parts" => 2}, second}] = sent(context)
    assert Enum.all?([first, second], &(byte_size(&1) <= 900))
    assert [one, two, left_out, four] = String.split(first <> second, "\n", trim: true)
    assert [one, two, four] == [Enum.at(entries, 0), Enum.at(entries, 1), Enum.at(entries, 3)]
    assert Jason.decode!(left_out)["content"] =~ "An entry of #{byte_size(Enum.at(entries, 2))} bytes is left out here"
  end

  test "a session that cannot be sent is named on the ticket with why", %{context: context} do
    unreadable = session!(context, "s-2", ~s({"n":1}\n))
    File.chmod!(unreadable, 0o000)
    session!(context, "s-3", "not a session\n")
    Enum.each(["s-1", "s-2", "s-3"], &started!(context, &1))

    capture_log(fn -> assert SessionTranscripts.send_own(context) == :ok end)

    assert sent(context) == []
    assert [missing, denied, refused] = notes(context)
    assert missing == "The agent's session s-1 could not be kept: the agent left no session file."
    assert denied == "The agent's session s-2 could not be kept: its file could not be read (permission denied)."
    assert refused =~ "Agent session s-3 could not be kept: "
  end

  test "a harness that keeps no session file sends none and says nothing", %{context: context} do
    started!(context, "s-1")
    assert SessionTranscripts.send_own(%{context | harness_id: "codex"}) == :ok
    assert {sent(context), notes(context)} == {[], []}
  end

  test "a walk that was killed has its sessions sent for it, but for one it sent already", %{context: context} do
    session!(context, "s-1", ~s({"n":1}\n))
    started!(context, "s-1")
    spec = %{"run_id" => "run-1"}
    options = [workspace: context.workspace, report_buffer: context.report_buffer]

    assert SessionTranscripts.send_after_walk(spec, options) == :ok
    assert [{%{"session_id" => "s-1", "run_ids" => ["run-1"]}, ~s({"n":1}\n)}] = sent(context)
    assert SessionTranscripts.send_after_walk(spec, options) == :ok
    assert [_once] = sent(context)
  end

  test "a failure as a killed walk's sessions are sent is on the ticket, and fails nothing else", %{context: context} do
    options = [workspace: context.workspace, report_buffer: context.report_buffer]
    log = capture_log(fn -> assert SessionTranscripts.send_after_walk(%{"run_id" => "run-1", "context" => "no context"}, options) == :ok end)
    assert log =~ "Runner could not send the sessions of run run-1"
    assert ["The agent's sessions of this run could not be sent: " <> _why] = notes(context)
  end

  test "an earlier run's session goes under that run, and one this sandbox does not hold is left to another", %{context: context} do
    session!(context, "s-0", ~s({"n":0}\n))
    unsent = [%{session_id: "s-0", run_ids: ["run-0"]}, %{session_id: "s-other-host", run_ids: ["run-00"]}]

    assert SessionTranscripts.send_earlier(put_in(context.ticket_context.unsent_sessions, unsent)) == :ok

    assert [{%{"session_id" => "s-0", "run_ids" => ["run-0"]}, ~s({"n":0}\n)}] = sent(context)
    assert notes(context) == []
  end

  test "the run's secrets are out of a session as it leaves the host", %{context: context} do
    SecretRedaction.hold(["tok-123456"])
    session!(context, "s-1", ~s({"text":"token=tok-123456"}\n))
    started!(context, "s-1")
    SessionTranscripts.send_own(context)

    %{"reports" => reports} = SecretRedaction.redact_request(%{"reports" => ReportBuffer.journal(context.report_buffer)})
    assert Base.decode64!(List.last(reports)["artifact"]) == ~s({"text":"token=[redacted]"}\n)
  end
end
