defmodule SymphonyElixir.Runner.ReportBufferTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias SymphonyElixir.Runner.ReportBuffer

  setup do
    directory = Path.join(System.tmp_dir!(), "report-buffer-#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf(directory) end)
    %{directory: directory, server: :"report_buffer_#{System.unique_integer([:positive])}"}
  end

  defp start_buffer(directory, server, extra \\ []) do
    start_supervised!({ReportBuffer, [directory: directory, name: server] ++ extra}, id: server)
  end

  defp seqs(entries), do: Enum.map(entries, & &1["seq"])

  test "three appends survive a kill of the buffer: the restarted buffer replays seq 1 to 3", %{directory: directory, server: server} do
    pid = start_buffer(directory, server)

    assert ReportBuffer.append("step.started", %{step_id: "fast_checks"}, nil, server: server) == 1
    assert ReportBuffer.append("step.completed", %{step_id: "fast_checks", outcome: "passed"}, nil, server: server, head_sha: String.duplicate("a", 40)) == 2
    assert ReportBuffer.append("agent.event", %{kind: "message"}, nil, server: server) == 3

    Process.exit(pid, :kill)
    stop_supervised!(server)
    start_buffer(directory, server)

    assert [first, second, third] = ReportBuffer.unacked(server)
    assert seqs([first, second, third]) == [1, 2, 3]

    assert first == %{
             "seq" => 1,
             "type" => "step.started",
             "payload" => %{"step_id" => "fast_checks"},
             "artifact" => nil,
             "artifact_meta" => nil,
             "head_sha" => nil,
             "artifact_id" => nil,
             "at" => first["at"]
           }

    assert second["head_sha"] == String.duplicate("a", 40)
    assert {:ok, _at, 0} = DateTime.from_iso8601(first["at"])
    assert ReportBuffer.append("agent.event", %{kind: "message"}, nil, server: server) == 4
  end

  test "ack(2) leaves only 3 unacked, on disk too, and the journal keeps all three", %{directory: directory, server: server} do
    start_buffer(directory, server)
    for n <- 1..3, do: ReportBuffer.append("agent.event", %{kind: "message", text: "#{n}"}, nil, server: server)

    assert ReportBuffer.ack(2, server) == :ok
    assert seqs(ReportBuffer.unacked(server)) == [3]
    assert seqs(ReportBuffer.journal(server)) == [1, 2, 3]

    stop_supervised!(server)
    start_buffer(directory, server)
    assert seqs(ReportBuffer.unacked(server)) == [3]
    assert seqs(ReportBuffer.journal(server)) == [1, 2, 3]
  end

  test "once everything is acked a restart goes on numbering after the journal", %{directory: directory, server: server} do
    start_buffer(directory, server)
    ReportBuffer.append("agent.event", %{kind: "message"}, nil, server: server)
    ReportBuffer.ack(1, server)

    stop_supervised!(server)
    start_buffer(directory, server)

    assert ReportBuffer.unacked(server) == []
    assert ReportBuffer.append("agent.event", %{kind: "message"}, nil, server: server) == 2
  end

  test "an artifact rides on its report as base64 with its meta and the id it was kept under", %{directory: directory, server: server} do
    start_buffer(directory, server)
    artifact = %{id: "runner-1", bytes: "output\n", kind: "step_output", label: "Tests output", extension: ".log"}

    ReportBuffer.append("step.completed", %{step_id: "tests"}, artifact, server: server)

    assert [entry] = ReportBuffer.unacked(server)
    assert entry["artifact"] == Base.encode64("output\n")
    assert entry["artifact_meta"] == %{"kind" => "step_output", "label" => "Tests output", "extension" => ".log"}
    assert entry["artifact_id"] == "runner-1"
  end

  test "appending calls the on_append callback, and a start with unacked reports calls it too", %{directory: directory, server: server} do
    test = self()
    start_buffer(directory, server, on_append: fn -> send(test, :appended) end)

    ReportBuffer.append("agent.event", %{kind: "message"}, nil, server: server)
    assert_receive :appended

    stop_supervised!(server)
    start_buffer(directory, server, on_append: fn -> send(test, :replayed) end)
    assert_receive :replayed
  end

  test "a torn last line from a crash mid-write is dropped from its file, so the next report keeps its own line", %{directory: directory, server: server} do
    start_buffer(directory, server)
    ReportBuffer.append("agent.event", %{kind: "message"}, nil, server: server)
    stop_supervised!(server)

    File.write!(Path.join(directory, "reports.log"), ~s({"seq": 2, "typ), [:append])
    File.write!(Path.join(directory, "journal.log"), ~s({"seq": 2, "typ), [:append])

    log = capture_log(fn -> start_buffer(directory, server) end)
    assert log =~ "dropped a line it could not read"
    assert seqs(ReportBuffer.unacked(server)) == [1]

    assert ReportBuffer.append("agent.event", %{kind: "message"}, nil, server: server) == 2
    stop_supervised!(server)
    start_buffer(directory, server)

    assert seqs(ReportBuffer.unacked(server)) == [1, 2]
    assert seqs(ReportBuffer.journal(server)) == [1, 2]
    assert ReportBuffer.append("agent.event", %{kind: "message"}, nil, server: server) == 3
  end

  test "a crash after the journal was written but before reports.log still sends the report", %{directory: directory, server: server} do
    start_buffer(directory, server)
    for _n <- 1..2, do: ReportBuffer.append("agent.event", %{kind: "message"}, nil, server: server)
    ReportBuffer.ack(1, server)
    stop_supervised!(server)

    reports = Path.join(directory, "reports.log")
    [mark, _second] = reports |> File.read!() |> String.split("\n", trim: true)
    File.write!(reports, mark <> "\n")

    start_buffer(directory, server)
    assert seqs(ReportBuffer.unacked(server)) == [2]
    assert reports |> File.read!() |> String.split("\n", trim: true) |> length() == 2
  end

  test "a report reports.log holds and the journal misses goes back in the journal, and its seq is never reused", %{directory: directory, server: server} do
    start_buffer(directory, server)
    for _n <- 1..3, do: ReportBuffer.append("agent.event", %{kind: "message"}, nil, server: server)
    stop_supervised!(server)

    journal = Path.join(directory, "journal.log")
    [first, second, _third] = journal |> File.read!() |> String.split("\n", trim: true)
    File.write!(journal, first <> "\n" <> second <> "\n")

    start_buffer(directory, server)
    assert seqs(ReportBuffer.journal(server)) == [1, 2, 3]
    ReportBuffer.ack(3, server)
    stop_supervised!(server)

    start_buffer(directory, server)
    assert ReportBuffer.unacked(server) == []
    assert ReportBuffer.append("agent.event", %{kind: "message"}, nil, server: server) == 4
  end

  test "the directory is where the buffer keeps its files", %{directory: directory, server: server} do
    start_buffer(directory, server)
    assert ReportBuffer.directory(server) == directory
    assert File.exists?(Path.join(directory, "journal.log"))
  end

  test "the default directory is .symphony-runner in the home folder" do
    assert ReportBuffer.default_directory() == Path.join(System.user_home!(), ".symphony-runner")
  end
end
