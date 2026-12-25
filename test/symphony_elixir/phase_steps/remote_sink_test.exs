defmodule SymphonyElixir.PhaseSteps.RemoteSinkTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias SymphonyElixir.PhaseSteps.RemoteSink
  alias SymphonyElixir.RemoteRuns.{Report, TicketContext}
  alias SymphonyElixir.Runner.{Answers, ReportBuffer, RunApiClient}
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

  # A Run API client whose server answers each request with `answer.(conn)`.
  defp start_client(buffer, answer) do
    name = :"remote_sink_client_#{System.unique_integer([:positive])}"

    plug = fn conn ->
      {status, reply} = answer.(conn)
      conn |> Plug.Conn.put_status(status) |> Req.Test.json(reply)
    end

    api = [api_url: "https://symphony.test/run-api/run-1", run_token: fn -> "token" end, req_options: [plug: plug]]
    start_supervised!({RunApiClient, [name: name, buffer: buffer, on_stop: fn _reason -> :ok end] ++ api}, id: name)
    name
  end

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

  test "a QA pass's evidence: each picture, tree, report and gap list is a note carrying it; a fault a note alone", %{context: context, buffer: buffer, directory: directory} do
    picture = Path.join(directory, "look-1.png")
    File.mkdir_p!(directory)
    File.write!(picture, <<0x89, "PNG\r\n", 0x1A, "\n", 0::64>>)

    evidence = [
      %{kind: :picture, label: "look-1.png", path: picture},
      %{kind: :tree, label: "look-1.tree.json", bytes: ~s({"role":"window"})},
      %{kind: :gaps, label: "gaps.json", bytes: ~s([{"gap":"ui_resize"}])},
      %{kind: :report, label: "sample-1.weird_extension!", bytes: "sampled"},
      %{kind: :fault, label: "Symphony.app: no grant (missing accessibility-grant)"},
      %{kind: :note, label: "not checked"}
    ]

    log =
      capture_log(fn ->
        assert ["runner-" <> _picture, "runner-" <> _tree, "runner-" <> _gaps, "runner-" <> _report] =
                 RemoteSink.keep_ui_evidence(context, evidence ++ [%{kind: :report, label: "gone.ips", path: Path.join(directory, "gone.ips")}])
      end)

    assert log =~ "Runner could not keep gone.ips: no such file or directory"

    entries = ReportBuffer.unacked(buffer)
    assert Enum.map(entries, & &1["type"]) == List.duplicate("note", 7)

    assert Enum.map(entries, & &1["payload"]["text"]) == [
             "QA picture: look-1.png",
             "QA element tree: look-1.tree.json",
             "QA gap list: gaps.json",
             "QA report: sample-1.weird_extension!",
             "QA environment fault: Symphony.app: no grant (missing accessibility-grant)",
             "QA pass: not checked",
             "QA pass: the QA report gone.ips could not be kept: no such file or directory"
           ]

    assert Enum.map(entries, &get_in(&1, ["artifact_meta", "kind"])) == ["screenshot", "report", "report", "log", nil, nil, nil]
    assert Enum.map(entries, &get_in(&1, ["artifact_meta", "extension"])) == [".png", ".json", ".json", ".txt", nil, nil, nil]
    assert Base.decode64!(Enum.at(entries, 1)["artifact"]) == ~s({"role":"window"})
  end

  test "a coding run's look at its app is kept under titles that never call it QA evidence", %{context: context, buffer: buffer} do
    context = Map.put(context, :kind, "implementation")

    evidence = [
      %{kind: :picture, label: "look-1.png", bytes: <<0x89, "PNG\r\n", 0x1A, "\n", 0::64>>},
      %{kind: :tree, label: "look-1.tree.json", bytes: ~s({"role":"document"})},
      %{kind: :fault, label: "Web: build_failed: prepare exited with status 1"},
      %{kind: :note, label: "whether the app is closed was not checked"},
      %{kind: :picture, label: "broken.png", bytes: "no png"}
    ]

    capture_log(fn -> assert ["runner-" <> _picture, "runner-" <> _tree] = RemoteSink.keep_ui_evidence(context, evidence) end)

    texts = Enum.map(ReportBuffer.unacked(buffer), & &1["payload"]["text"])

    assert texts == [
             "Coding run picture: look-1.png",
             "Coding run element tree: look-1.tree.json",
             "Coding run environment fault: Web: build_failed: prepare exited with status 1",
             "Coding run UI: whether the app is closed was not checked",
             "Coding run UI: the Coding run picture broken.png could not be kept: its bytes are not of a type the ticket keeps"
           ]

    refute Enum.any?(texts, &(&1 =~ "QA"))
  end

  test "a file of the pass Symphony would refuse, or that stayed on its host, is named on the ticket with why", %{context: context, buffer: buffer} do
    context = put_in(context.ticket_context.artifact_max_bytes, 10)

    files = [
      %{kind: :report, label: "long.md", bytes: "more than ten bytes"},
      %{kind: :picture, label: "broken.png", bytes: "no png"},
      %{kind: :picture, label: "look-2.png", path: "/nowhere", lost: "it was not brought back from the host: :timeout"}
    ]

    capture_log(fn -> assert RemoteSink.keep_ui_evidence(context, files) == [] end)

    assert Enum.map(ReportBuffer.unacked(buffer), & &1["payload"]["text"]) == [
             "QA pass: the QA report long.md could not be kept: it is larger than a ticket's file may be",
             "QA pass: the QA picture broken.png could not be kept: its bytes are not of a type the ticket keeps",
             "QA pass: the QA picture look-2.png could not be kept: it was not brought back from the host: :timeout"
           ]
  end

  test "a type the Run API does not take fails loudly instead of being buffered", %{context: context, buffer: buffer} do
    assert_raise ArgumentError, ~r/"verdict.recorded" is not a type a runner may report/, fn -> RemoteSink.record_event(context, "verdict.recorded", %{text: "x"}, []) end
    assert ReportBuffer.unacked(buffer) == []
  end

  test "a report carries one artifact: more fail loudly", %{context: context} do
    ids = RemoteSink.keep_artifact(context, "a", @meta) ++ RemoteSink.keep_artifact(context, "b", @meta)
    assert_raise ArgumentError, ~r/one artifact/, fn -> RemoteSink.record_event(context, "step.completed", step_payload(), artifacts: ids) end
  end

  test "an artifact id it never kept fails loudly", %{context: context} do
    assert_raise ArgumentError, ~r/never kept/, fn -> RemoteSink.record_event(context, "step.completed", step_payload(), artifacts: ["runner-gone"]) end
  end

  test "an artifact Symphony would refuse, too large or of the wrong format, is set aside, and the ticket told why", %{context: context, buffer: buffer} do
    context = put_in(context.ticket_context.artifact_max_bytes, 10)

    log =
      capture_log(fn ->
        assert RemoteSink.keep_artifact(context, String.duplicate("x", 11), @meta) == []
        assert RemoteSink.keep_artifact(context, "plain\n", %{kind: "transcript", label: "Code transcript", extension: ".ndjson"}) == []
      end)

    assert log =~ "could not keep Tests output: it is larger"
    assert log =~ "could not keep Code transcript: its bytes"
    assert [_id] = RemoteSink.keep_artifact(context, "ten bytes!", @meta)

    assert Enum.map(ReportBuffer.unacked(buffer), &{&1["type"], &1["payload"]["text"]}) == [
             {"note", "Tests output could not be kept: it is larger than a ticket's file may be"},
             {"note", "Code transcript could not be kept: its bytes are not of a type the ticket keeps"}
           ]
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

  test "open checks come from the spec when the Run API cannot answer, and a refusal is reported and answered as dispatch foresaw", %{context: context, buffer: buffer} do
    checks = [%{id: "c1", kind: "outcome", statement: "It works.", proof: "test", state: :open}]
    ticket_context = %{context.ticket_context | unproved_checks: checks, refused_checks_answer: :ask}
    context = Map.merge(context, %{ticket_context: ticket_context, run_api: :"remote_sink_no_client_#{System.unique_integer([:positive])}", changes: %{head: @sha}})

    capture_log(fn ->
      assert RemoteSink.unproved_checks(context) == checks
      assert RemoteSink.plan_version(context) == nil
      assert RemoteSink.proof_claims(context) == []
      assert RemoteSink.refuse_checks(context, checks) == :ask
    end)

    assert [%{"type" => "checks.refused", "payload" => %{"check_ids" => ["c1"], "head" => @sha}}] = ReportBuffer.unacked(buffer)

    capture_log(fn -> assert RemoteSink.refuse_checks(%{context | ticket_context: TicketContext.empty()}, checks) == :retry end)
  end

  test "open checks and a refusal's answer are read from Symphony when the Run API answers", %{context: context, buffer: buffer} do
    checks = [%{"id" => "c2", "kind" => "outcome", "statement" => "It ships.", "proof" => "test", "state" => "open"}]
    answers = %{"unproved_checks" => checks, "refused_checks_answer" => "ask", "plan_version" => 3}
    client = start_client(buffer, fn _conn -> {200, answers} end)
    context = Map.put(context, :run_api, client)

    assert [%{id: "c2", statement: "It ships."}] = RemoteSink.unproved_checks(context)
    assert RemoteSink.plan_version(context) == 3
    assert RemoteSink.proof_claims(context) == []
    assert RemoteSink.refuse_checks(context, []) == :ask

    # The proofs the checks step judges ride along, and a refusal names the attached files the checkout lost.
    claim = %{"id" => "c3", "kind" => "evidence", "statement" => "The file is there.", "proof" => "attached", "state" => "proved", "rests_on" => %{"file" => "docs/it.md"}}
    claiming = start_client(buffer, fn _conn -> {200, Map.put(answers, "proof_claims", [claim])} end)
    context = Map.put(context, :run_api, claiming)

    assert [%{id: "c3", state: :proved, rests_on: %{file: "docs/it.md"}} = claimed] = RemoteSink.proof_claims(context)
    lost = Map.put(claimed, :unproved, %{reason: "attachment_removed", text: "gone"})
    assert RemoteSink.refuse_checks(context, [%{id: "c2"}, lost]) == :ask

    assert %{"type" => "checks.refused", "payload" => %{"check_ids" => ["c2", "c3"], "missing_files" => ["docs/it.md"], "missing_tests" => [], "found_again" => []}} =
             List.last(ReportBuffer.unacked(buffer))

    # So does the id of a check whose test the checkout does not hold.
    unfound = %{id: "c5", rests_on: %{test: "test/a_test.exs"}, unproved: %{reason: "test_not_found", text: "gone"}}
    unattached = %{id: "c6", rests_on: %{unproved: "nothing_attached"}, unproved: %{reason: "nothing_attached", text: "nothing"}}
    assert RemoteSink.refuse_checks(context, [unfound, unattached]) == :ask
    assert %{"payload" => %{"check_ids" => ["c5", "c6"], "missing_tests" => ["c5"], "test_faults" => %{"c5" => "gone"}}} = List.last(ReportBuffer.unacked(buffer))

    # A search that found nothing is reported for Symphony to record, and a text found again rides on the refusal.
    context = Map.put(context, :changes, %{head: @sha})
    assert RemoteSink.prove_searched(context, [%{id: "c4"}]) == :ok
    assert %{"type" => "checks.searched", "payload" => %{"check_ids" => ["c4"], "head" => @sha}} = List.last(ReportBuffer.unacked(buffer))
    back = %{id: "c4", rests_on: %{search: "workpad"}, unproved: %{reason: "found_again", text: "there"}}
    assert RemoteSink.refuse_checks(context, [back]) == :ask
    assert %{"type" => "checks.refused", "payload" => %{"check_ids" => ["c4"], "found_again" => ["c4"]}} = List.last(ReportBuffer.unacked(buffer))

    odd = start_client(buffer, fn _conn -> {500, %{}} end)
    log = capture_log(fn -> assert RemoteSink.unproved_checks(%{context | run_api: odd}) == [] end)
    assert log =~ "could not answer"
  end

  test "the waivers the run asked for are read from Symphony, and an answer of another shape to the wait for them is an error", %{context: context, buffer: buffer} do
    client = start_client(buffer, fn _conn -> {200, %{"unproved_checks" => [], "refused_checks_answer" => "retry", "waiver_requests" => [%{"check_id" => "c2", "refusal" => nil}]}} end)
    context = Map.put(context, :run_api, client)
    assert RemoteSink.waiver_requests(context) == [%{check_id: "c2", refusal: nil}]
    assert {:error, {:unexpected_answer, %{"unproved_checks" => []}}} = RemoteSink.await_waiver_answers(context, ["c2"])

    unreached = %{context | run_api: start_client(buffer, fn _conn -> {404, %{}} end)}
    capture_log(fn -> assert RemoteSink.waiver_requests(unreached) == [] end)
  end

  test "a question is asked at its step through the Run API; an answer already given is delivered at once", %{context: context, buffer: buffer} do
    test = self()

    client =
      start_client(buffer, fn conn ->
        {:ok, raw, _conn} = Plug.Conn.read_body(conn)
        send(test, {:asked, Jason.decode!(raw)})
        {200, %{"question_id" => "q-1", "answer" => %{"text" => "Use A"}}}
      end)

    answers = :"remote_sink_answers_#{System.unique_integer([:positive])}"
    start_supervised!({Answers, name: answers}, id: answers)
    context = Map.merge(context, %{run_api: client, answers: answers})

    assert RemoteSink.ask_question(context, %{title: "Pick"}, "code") == {:ok, "q-1"}
    assert_received {:asked, %{"title" => "Pick", "step_id" => "code"}}
    assert {:ok, %{"text" => "Use A"}} = Answers.await("q-1", server: answers)

    odd = start_client(buffer, fn _conn -> {200, %{"asked" => true}} end)
    assert RemoteSink.ask_question(%{context | run_api: odd}, %{}, "code") == {:error, {:unexpected_answer, %{"asked" => true}}}

    # Reports that cannot be delivered do not keep the question from being asked.
    gone = catch_exit(RemoteSink.ask_question(%{context | run_api: :no_client}, %{}, "code"))
    assert {:noproc, {GenServer, :call, [:no_client, :connection | _timeout]}} = gone

    refusing = start_client(buffer, fn _conn -> {422, %{"error" => "no"}} end)
    assert RemoteSink.ask_question(%{context | run_api: refusing}, %{}, "code") == {:error, {:status, 422, %{"error" => "no"}}}
  end

  test "the answered questions and the handoff state are the spec's", %{context: context} do
    answered = [%{asked_at: ~U[2026-12-01 10:00:00Z], options: [%{label: "A"}]}]
    context = %{context | ticket_context: %{context.ticket_context | answered_questions: answered, handoff_state: "Code Review"}}

    assert RemoteSink.answered_questions(context) == answered
    assert RemoteSink.handoff_state(context) == "Code Review"
  end

  test "an event the agent recorded through its forwarded tool is among the run's, with its artifacts' ids", %{context: context, buffer: buffer} do
    record = %{
      "id" => "agent-1",
      "seq" => 7,
      "at" => "2026-12-01T11:00:00Z",
      "type" => "step.completed",
      "actor" => %{"kind" => "agent", "run_id" => "run-1", "run_kind" => "implementation"},
      "run_id" => "run-1",
      "payload" => %{"step_id" => "code", "title" => "Code", "mode" => "delegated", "outcome" => "passed"},
      "artifacts" => [%{"id" => "artifact-1"}, "artifact-2"]
    }

    :ok = ReportBuffer.remember(record, buffer)

    assert %Event{id: "agent-1", artifacts: ["artifact-1", "artifact-2"]} = RemoteSink.find_agent_completion(context, "code", ~U[2026-12-01 10:00:00Z])
  end

  test "the agent's completion is found and ordered on the runner's clock, whatever Symphony's says", %{context: context, buffer: buffer} do
    # Symphony's clock runs an hour behind the sandbox's: its `at` is before the turn began.
    behind = DateTime.utc_now() |> DateTime.add(-3600, :second) |> DateTime.to_iso8601()
    turn_began = DateTime.utc_now()
    past = past_event(%{seq: 1, type: "note", run_id: "run-0", at: DateTime.add(turn_began, 7200, :second), payload: %{text: "earlier run"}})
    context = put_in(context.ticket_context.events, [past])

    :ok = RemoteSink.record_event(context, "step.started", step_payload(%{step_id: "code"}), [])

    record = %{
      "id" => "agent-2",
      "seq" => 8,
      "at" => behind,
      "type" => "step.completed",
      "actor" => %{"kind" => "agent", "run_id" => "run-1", "run_kind" => "implementation"},
      "run_id" => "run-1",
      "payload" => %{"step_id" => "code", "title" => "Code", "mode" => "delegated", "outcome" => "passed"}
    }

    :ok = ReportBuffer.remember(record, buffer)

    assert %Event{id: "agent-2"} = RemoteSink.find_agent_completion(context, "code", turn_began)
    assert [%Event{id: id}, %Event{type: "step.started"}, %Event{id: "agent-2"}] = RemoteSink.step_events(context)
    assert id == past.id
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

    assert [%{"type" => "step.transcript", "artifact_id" => ^id, "payload" => payload}] = ReportBuffer.unacked(buffer)
    assert payload == %{"event_id" => event.id, "step_id" => "code"}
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
