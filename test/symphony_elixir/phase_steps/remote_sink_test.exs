defmodule SymphonyElixir.PhaseSteps.RemoteSinkTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias SymphonyElixir.PhaseSteps.RemoteSink
  alias SymphonyElixir.RemoteRuns.{Report, TicketContext}
  alias SymphonyElixir.Runner.ReportBuffer
  alias SymphonyElixir.TicketEvents.Event

  @sha String.duplicate("b", 40)
  @meta %{kind: "step_output", label: "Tests output", extension: ".log"}

  setup do
    directory = Path.join(System.tmp_dir!(), "remote-sink-#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf(directory) end)
    buffer = :"remote_sink_buffer_#{System.unique_integer([:positive])}"
    start_supervised!({ReportBuffer, directory: directory, name: buffer})

    context = %{repo_key: "symphony", issue_id: "issue-1", run_id: "run-1", report_buffer: buffer, ticket_context: TicketContext.empty()}
    %{context: context, buffer: buffer, directory: directory}
  end

  defp step_payload(extra \\ %{}), do: Map.merge(%{step_id: "tests", title: "Tests", mode: "machine"}, extra)

  defp past_event(attrs) do
    struct!(%Event{id: "past-#{System.unique_integer([:positive])}", at: ~U[2026-12-01 10:00:00Z], actor: %{kind: :machine}}, attrs)
  end

  test "a recorded step goes to the buffer in the report envelope, with its kept output and head", %{context: context, buffer: buffer} do
    assert [id] = RemoteSink.keep_artifact(context, "2 tests failed\n", @meta)
    assert :ok = RemoteSink.record_event(context, "step.completed", step_payload(%{outcome: "passed"}), artifacts: [id], head_sha: @sha)

    assert [entry] = ReportBuffer.unacked(buffer)
    assert %{"seq" => 1, "type" => "step.completed", "head_sha" => @sha, "artifact_id" => ^id} = entry
    assert entry["payload"] == %{"step_id" => "tests", "title" => "Tests", "mode" => "machine", "outcome" => "passed"}
    assert Base.decode64!(entry["artifact"]) == "2 tests failed\n"
    assert entry["artifact_meta"] == %{"kind" => "step_output", "label" => "Tests output", "extension" => ".log"}
  end

  test "a type the Run API does not take fails loudly instead of being buffered", %{context: context, buffer: buffer} do
    assert_raise ArgumentError, ~r/"note" is not a type a runner may report/, fn -> RemoteSink.record_event(context, "note", %{text: "x"}, []) end
    assert ReportBuffer.unacked(buffer) == []
  end

  test "a report carries one artifact: more fail loudly", %{context: context} do
    ids = RemoteSink.keep_artifact(context, "a", @meta) ++ RemoteSink.keep_artifact(context, "b", @meta)
    assert_raise ArgumentError, ~r/one artifact/, fn -> RemoteSink.record_event(context, "step.completed", step_payload(), artifacts: ids) end
  end

  test "an artifact id it never kept fails loudly", %{context: context} do
    assert_raise ArgumentError, ~r/never kept/, fn -> RemoteSink.record_event(context, "step.completed", step_payload(), artifacts: ["runner-gone"]) end
  end

  test "an artifact Symphony would refuse, too large or of the wrong format, is set aside with a warning", %{context: context, buffer: buffer} do
    context = put_in(context.ticket_context.artifact_max_bytes, 10)

    log =
      capture_log(fn ->
        assert RemoteSink.keep_artifact(context, String.duplicate("x", 11), @meta) == []
        assert RemoteSink.keep_artifact(context, "plain\n", %{kind: "transcript", label: "Code transcript", extension: ".ndjson"}) == []
      end)

    assert log =~ "could not keep Tests output: :too_large"
    assert log =~ "could not keep Code transcript: :unsupported_mime"
    assert [_id] = RemoteSink.keep_artifact(context, "ten bytes!", @meta)
    assert ReportBuffer.unacked(buffer) == []
  end

  test "keeping an artifact that cannot be written keeps none and says why", %{context: context, directory: directory} do
    File.write!(Path.join(directory, "artifacts"), "a file in the way")
    log = capture_log(fn -> assert RemoteSink.keep_artifact(context, "x", @meta) == [] end)
    assert log =~ "could not keep Tests output"
  end

  test "the walker reads the ticket's past from the spec and what this run recorded since, in order", %{context: context} do
    past = past_event(%{seq: 7, type: "step.completed", run_id: "run-0", payload: step_payload(%{outcome: "passed"})})
    context = put_in(context.ticket_context.events, [past])

    RemoteSink.record_event(context, "step.started", step_payload(%{command: "mix test"}), [])

    assert [^past, %Event{type: "step.started", seq: 8, run_id: "run-1"} = mine] = RemoteSink.step_events(context)
    assert mine.actor == %{kind: :machine}
    assert mine.payload == %{step_id: "tests", title: "Tests", mode: "machine", command: "mix test"}

    assert %DateTime{} = mine.at
    assert mine.id == "runner:run-1:1"
    assert {:ok, [^past, ^mine]} = RemoteSink.read_ticket_events(context)
  end

  test "a restart reads the output its failed step kept, from the spec or from this run", %{context: context} do
    context = put_in(context.ticket_context.artifacts, %{"artifact-past" => "past output"})
    assert RemoteSink.read_artifact(context, "artifact-past") == {:ok, "past output"}

    [id] = RemoteSink.keep_artifact(context, "mine", @meta)
    assert RemoteSink.read_artifact(context, id) == {:ok, "mine"}
    assert RemoteSink.read_artifact(context, "runner-gone") == {:error, :enoent}

    RemoteSink.record_event(context, "step.completed", step_payload(%{outcome: "failed", returns_to: "code"}), artifacts: [id])
    assert [%Event{artifacts: [^id]}] = RemoteSink.step_events(context)
  end

  test "the interrupted run is the spec's when its id matches", %{context: context} do
    run = %{run_id: "run-gone", session_id: "sess-1", state: "In Progress"}
    context = put_in(context.ticket_context.interrupted_run, run)

    assert RemoteSink.find_interrupted_run(context, "run-gone") == run
    assert RemoteSink.find_interrupted_run(context, "run-other") == nil
  end

  test "open checks come from the spec, and a refusal is reported and answered as dispatch foresaw", %{context: context, buffer: buffer} do
    checks = [%{id: "c1", kind: "outcome", statement: "It works.", proof: "test", state: :open}]
    ticket_context = %{context.ticket_context | unproved_checks: checks, refused_checks_answer: :ask}
    context = %{context | ticket_context: ticket_context}

    assert RemoteSink.unproved_checks(context) == checks
    assert RemoteSink.refuse_checks(context, checks) == :ask

    assert [%{"type" => "agent.event", "payload" => %{"run_id" => "run-1", "kind" => "checks.refused", "text" => text, "data" => %{"check_ids" => ["c1"]}}}] =
             ReportBuffer.unacked(buffer)

    assert text =~ "[c1] It works."
    assert RemoteSink.refuse_checks(%{context | ticket_context: TicketContext.empty()}, checks) == :retry
  end

  test "the agent's completion of a step in this run since a time is found, the last one", %{context: context} do
    since = ~U[2026-12-01 10:00:00Z]
    agent = %{kind: :agent, run_id: "run-1", run_kind: "implementation"}
    early = past_event(%{seq: 1, type: "step.completed", run_id: "run-1", actor: agent, at: ~U[2026-12-01 09:00:00Z], payload: step_payload(%{step_id: "code"})})
    failed = step_payload(%{step_id: "code", outcome: "failed"})
    passed = step_payload(%{step_id: "code", outcome: "passed"})
    first = past_event(%{seq: 2, type: "step.completed", run_id: "run-1", actor: agent, payload: failed})
    last = past_event(%{seq: 3, type: "step.completed", run_id: "run-1", actor: agent, at: ~U[2026-12-01 11:00:00Z], payload: passed})
    other_run = past_event(%{seq: 4, type: "step.completed", run_id: "run-0", actor: agent, payload: step_payload(%{step_id: "code"})})
    machine = past_event(%{seq: 5, type: "step.completed", run_id: "run-1", payload: step_payload(%{step_id: "code"})})
    context = put_in(context.ticket_context.events, [early, first, last, other_run, machine])

    assert RemoteSink.find_agent_completion(context, "code", since) == last
    assert RemoteSink.find_agent_completion(context, "tests", since) == nil
  end

  test "a transcript put on an agent's event is reported with the event and step it belongs to", %{context: context, buffer: buffer} do
    [id] = RemoteSink.keep_artifact(context, ~s({"line":1}\n), %{kind: "transcript", label: "Code transcript", extension: ".ndjson"})
    event = past_event(%{seq: 3, type: "step.completed", run_id: "run-1", payload: step_payload(%{step_id: "code"})})

    assert RemoteSink.attach_artifacts(context, event, [id]) == :ok

    assert [%{"type" => "agent.event", "artifact_id" => ^id, "payload" => payload}] = ReportBuffer.unacked(buffer)
    assert payload == %{"run_id" => "run-1", "kind" => "step.transcript", "text" => "Transcript of step code", "data" => %{"event_id" => event.id, "step_id" => "code"}}
  end

  test "every report it buffers is one the Run API validates", %{context: context, buffer: buffer} do
    checks = [%{id: "c1", kind: "outcome", statement: "It works.", proof: "test", state: :open}]
    [output] = RemoteSink.keep_artifact(context, "ok\n", @meta)
    [transcript] = RemoteSink.keep_artifact(context, ~s({"line":1}\n), %{kind: "transcript", label: "Code transcript", extension: ".ndjson"})

    RemoteSink.record_event(context, "step.started", step_payload(%{command: "mix test"}), [])
    passed = step_payload(%{outcome: "passed", duration_ms: 12})
    RemoteSink.record_event(context, "step.completed", passed, artifacts: [output], head_sha: @sha)
    RemoteSink.refuse_checks(context, checks)
    agent_completion = past_event(%{seq: 1, type: "step.completed", payload: step_payload(%{step_id: "code"})})
    RemoteSink.attach_artifacts(context, agent_completion, [transcript])

    envelopes = Enum.map(ReportBuffer.unacked(buffer), &Map.take(&1, ~w(seq type payload artifact artifact_meta head_sha)))
    assert {:ok, [_started, _completed, _refused, _transcript]} = Report.validate("run-1", envelopes)
  end
end
