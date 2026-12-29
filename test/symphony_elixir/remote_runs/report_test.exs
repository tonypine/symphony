defmodule SymphonyElixir.RemoteRuns.ReportTest do
  use SymphonyElixir.TestSupport

  alias SymphonyElixir.{Artifacts, Infrastructure, Paths, PhaseSteps, RepoManifest, StepList, TicketEvents, TicketPlan}
  alias SymphonyElixir.Infrastructure.{CommandStream, Secret}
  alias SymphonyElixir.PhaseSteps.LocalSink
  alias SymphonyElixir.RemoteRuns.{ArtifactCompression, Dispatcher, RefusedReports, Report, RunToken}
  alias SymphonyElixir.RemoteRuns.{SavedWork, SessionTranscripts, TicketContext}
  alias SymphonyElixir.Runner.{ReportBuffer, RunApiClient}

  @repo_key "symphony"
  @issue_id "issue-1"
  @run_id "run-1"
  @ticket %{repo_key: @repo_key, issue_id: @issue_id}
  @sha String.duplicate("a", 40)

  setup do
    :ok = RunStore.clear()
    :ok = RefusedReports.clear()
    File.rm_rf!(Paths.artifacts_dir())

    on_exit(fn ->
      RunStore.clear()
      File.rm_rf(Paths.artifacts_dir())
    end)

    :ok =
      RunStore.put_run(%{
        repo_key: @repo_key,
        run_id: @run_id,
        issue_id: @issue_id,
        issue_identifier: "SY-9",
        started_at: DateTime.utc_now()
      })
  end

  defp report(seq, type \\ "agent.event", payload \\ nil, extra \\ %{}) do
    Map.merge(%{"seq" => seq, "type" => type, "payload" => payload || %{"run_id" => @run_id, "kind" => "message", "text" => "seq #{seq}"}}, extra)
  end

  defp events(types \\ ["agent.event"]), do: TicketEvents.query(@issue_id, types: types, limit: :all)
  defp texts, do: events() |> Enum.map(& &1.payload.text) |> Enum.sort()

  test "reports 1, 2, 3 and then 2, 3, 4 apply 4 once and answer applied through 4" do
    assert Report.apply(@run_id, [report(1), report(2), report(3)]) == {:ok, 3}
    assert Report.apply(@run_id, [report(2), report(3), report(4)]) == {:ok, 4}

    assert texts() == ["seq 1", "seq 2", "seq 3", "seq 4"]
  end

  describe "an agent's session a runner sent whole" do
    @session ~s({"type":"user"}\n)

    defp session_reports(run_id, seq, run_ids, contents) do
      sent = %{"run_id" => run_id, "kind" => "transcript", "data" => %{"session_id" => "s-1", "run_ids" => run_ids, "part" => 1, "parts" => 1}}
      artifact = %{"artifact" => Base.encode64(contents), "artifact_meta" => %{"kind" => "transcript", "label" => "Agent session s-1", "extension" => ".jsonl"}}

      [
        report(seq, "agent.event", %{"run_id" => run_id, "kind" => "session", "data" => %{"session_id" => "s-1"}}),
        report(seq + 1, "agent.event", sent, artifact)
      ]
    end

    defp ended!(run_id) do
      {:ok, event} = TicketEvents.record(@repo_key, @issue_id, "run.ended", %{run_id: run_id, exit: "ended"}, run_id: run_id)
      event
    end

    defp kept(run_id) do
      [%{artifacts: artifacts}] = TicketEvents.query(@issue_id, types: ["run.ended"], run_id: run_id, limit: :all)

      for id <- artifacts do
        {:ok, path} = Artifacts.path(id)
        File.read!(path)
      end
    end

    test "is on its run's end, though a stopped run ended before its runner's last reports came" do
      ended!(@run_id)
      assert Report.apply(@run_id, session_reports(@run_id, 1, [@run_id], @session)) == {:ok, 2}
      assert kept(@run_id) == [@session]
    end

    test "is on the end of an earlier run lost before its runner sent it, and on no run that did not report it" do
      run = %{repo_key: @repo_key, run_id: "run-0", issue_id: @issue_id, issue_identifier: "SY-9"}
      :ok = RunStore.put_run(Map.put(run, :started_at, DateTime.utc_now()))
      assert Report.apply("run-0", Enum.take(session_reports("run-0", 1, [], @session), 1)) == {:ok, 1}
      Enum.each(["run-0", "run-other"], &ended!/1)
      assert [%{session_id: "s-1", run_ids: ["run-0"]}] = SessionTranscripts.unsent_sessions(@issue_id)

      assert Report.apply(@run_id, session_reports(@run_id, 1, ["run-0", "run-other"], @session)) == {:ok, 2}

      assert kept("run-0") == [@session]
      assert kept("run-other") == []
      assert SessionTranscripts.unsent_sessions(@issue_id) == []
    end
  end

  describe "an agent's session in its run's saved work" do
    setup do
      root = Path.join(System.tmp_dir!(), "report-saved-work-#{System.unique_integer([:positive])}")
      Application.put_env(:symphony_elixir, :saved_work_root, root)

      on_exit(fn ->
        Application.delete_env(:symphony_elixir, :saved_work_root)
        File.rm_rf(root)
      end)
    end

    defp session_saved!(run_id) do
      :ok = RunStore.put_run_spec(run_id, %{run_id: run_id, kind: "implementation", host_id: "host-1", ticket: @ticket})
      file = SavedWork.receiving_file()
      File.write!(file, @session)
      :ok = SavedWork.put_piece(run_id, "session.jsonl", file, :sha256 |> :crypto.hash(@session) |> Base.encode16(case: :lower))
    end

    test "is on the end of a run whose runner was gone before it sent it" do
      session_saved!(@run_id)
      assert Report.apply(@run_id, Enum.take(session_reports(@run_id, 1, [], @session), 1)) == {:ok, 1}

      assert {:ok, 2} = Report.lost(@run_id, "The host lost the runner.")
      ended!(@run_id)
      assert SessionTranscripts.attach_after_run_ended(@issue_id) == :ok

      assert kept(@run_id) == [@session]
      assert SessionTranscripts.unsent_sessions(@issue_id) == []
    end

    test "is not kept a second time when its runner sent it" do
      session_saved!(@run_id)
      reports = session_reports(@run_id, 1, [@run_id], @session) ++ [report(3, "run.finished", %{"outcome" => "stopped"})]
      assert Report.apply(@run_id, reports) == {:ok, 3}
      assert [_sent_by_its_runner] = Enum.filter(events(), &(&1.payload.kind == "transcript"))
    end

    test "that can't be kept as the run ends holds up no end, and the log says why" do
      session_saved!(@run_id)
      secrets = Secret.table()
      log = capture_log(fn -> assert {:ok, 1} = run_store_table_unreadable(secrets, fn -> Report.lost(@run_id, "The host lost the runner.") end) end)
      assert log =~ "Run ended with its session in its saved work only issue_id=#{@issue_id} run_id=#{@run_id}: the agent's session"
      assert [%{type: "run.finished"}] = events(["run.finished"])
    end
  end

  test "a session that a run given no secrets sends is kept without the repository's, and not at all while they can't be read" do
    {:ok, _id} = Infrastructure.put_secret("application_secret", "#{@repo_key}/API_KEY", "tok-123456")
    :ok = RunStore.put_run_spec("save-1", %{run_id: "save-1", kind: "save_work", host_id: "host-1", ticket: @ticket})
    reports = session_reports("save-1", 1, ["save-1"], ~s({"text":"tok-123456"}\n))
    secrets = Secret.table()

    capture_log(fn -> assert {:error, {:unavailable, 1}} = run_store_table_unreadable(secrets, fn -> Report.apply("save-1", reports) end) end)
    assert Report.apply("save-1", reports) == {:ok, 2}

    assert [%{artifacts: [id]}] = Enum.filter(events(), &(&1.payload.kind == "transcript"))
    {:ok, path} = Artifacts.path(id)
    assert File.read!(path) == ~s({"text":"[redacted]"}\n)
    # One the secret can't be taken out of is replaced by an entry that says so.
    assert {:ok, replaced} = SessionTranscripts.redact(@repo_key, <<"tok-123456", 0>>)
    assert Jason.decode!(replaced)["content"] =~ "An entry of 11 bytes is left out here: it holds the value"
  end

  test "a ticket whose record cannot be read keeps a run's end: its sessions are not put on it, and the log says why" do
    log = capture_log(fn -> assert SessionTranscripts.attach_after_run_ended(nil) == :ok end)
    assert log =~ "Agent sessions not put on the run.ended events of issue_id=nil: :invalid_issue_id"
    assert SessionTranscripts.unsent_sessions(nil) == []
    assert SessionTranscripts.unsent_on_host(nil, "host-1") == []
    saved = %{run_id: @run_id, session_id: "s-1", path: "none"}
    assert {:error, _reason} = SessionTranscripts.file_saved(%{@ticket | issue_id: nil}, saved)
  end

  test "a batch is applied in seq order whatever order it arrives in, and a repeated seq once" do
    assert Report.apply(@run_id, [report(2), report(1), report(1)]) == {:ok, 2}
    assert texts() == ["seq 1", "seq 2"]
  end

  test "a run that only saved a ticket's work ends no run of the ticket; one lost before it saved records the save that failed" do
    for run_id <- ["save-1", "save-2"] do
      ticket = %{repo_key: @repo_key, issue_id: @issue_id}
      :ok = RunStore.put_run_spec(run_id, %{run_id: run_id, kind: "save_work", host_id: "host-1", ticket: ticket})
    end

    assert Report.apply("save-1", [report(1, "run.finished", %{"outcome" => "passed"})]) == {:ok, 1}
    assert RunStore.get_run_spec("save-1") == nil
    assert events(["run.finished", "work.save_failed"]) == []

    assert {:ok, 1} = Report.lost("save-2", "The host lost the runner.")
    assert [%{type: "work.save_failed", payload: %{run_id: "save-2", error: "The host lost the runner."}}] = events(["run.finished", "work.save_failed"])
  end

  test "a run that only saved a ticket's work and that its host had no place for failed no save" do
    ticket = %{repo_key: @repo_key, issue_id: @issue_id}
    :ok = RunStore.put_run_spec("save-3", %{run_id: "save-3", kind: "save_work", host_id: "host-1", ticket: ticket})

    assert {:ok, 1} = Report.lost("save-3", "Host host-1 did not start run save-3: the host has no place left", ended_because: "host_full")

    assert RunStore.get_run_spec("save-3") == nil
    assert events(["run.finished", "work.save_failed"]) == []
  end

  test "a run's end is told to its host at once, so the place it held is free there too; a run on no host tells none" do
    host_id = "hst_report_#{System.unique_integer([:positive])}"
    ticket = %{repo_key: @repo_key, issue_id: @issue_id}
    :ok = RunStore.put_run_spec("ended-1", %{run_id: "ended-1", kind: "implementation", host_id: host_id, ticket: ticket})

    assert Report.apply("ended-1", [report(1, "run.finished", %{"outcome" => "passed"})]) == {:ok, 1}

    assert {:ok, [%{type: "run.stop", run_id: "ended-1"}]} = CommandStream.connect(host_id, nil)
    :ok = CommandStream.disconnect(host_id)
    assert Dispatcher.run_ended_on_host(nil) == :ok
    assert Dispatcher.run_ended_on_host(%{run_id: "ended-2", host_id: nil}) == :ok
  end

  test "a run's end goes on to its ticket though its host could not be told: the failed command is logged with why" do
    host_id = "hst_report_#{System.unique_integer([:positive])}"
    ticket = %{repo_key: @repo_key, issue_id: @issue_id}
    :ok = RunStore.put_run_spec("ended-3", %{run_id: "ended-3", kind: "implementation", host_id: host_id, ticket: ticket})

    # The command stream is down when the run's end is applied: the run is finished all the same.
    log = capture_log(fn -> assert command_stream_down(fn -> Report.apply("ended-3", [report(1, "run.finished", %{"outcome" => "passed"})]) end) == {:ok, 1} end)

    assert log =~ "Host #{host_id} was not told that its run ended run_id=ended-3"
    assert log =~ "SymphonyElixir.Infrastructure.CommandStream"
    assert RunStore.get_run_spec("ended-3") == nil
    assert [%{type: "run.finished"}] = events(["run.finished"])

    # A command the stream refuses is logged too.
    log = capture_log(fn -> assert Dispatcher.run_ended_on_host(%{run_id: "", host_id: host_id}) == :ok end)
    assert log =~ "was not told that its run ended run_id=: :invalid_command"
  end

  describe "the agent's token usage" do
    @usage %{"event" => "turn_completed", "usage" => %{"input_tokens" => 12, "output_tokens" => 3, "usage_series" => 4}}

    test "is no ticket event: it goes to the task waiting on the run as the counts the harness reported" do
      {:ok, _owner} = Registry.register(SymphonyElixir.RemoteRuns.HostRun, @run_id, nil)

      assert Report.apply(@run_id, [report(1, "agent.usage", @usage)]) == {:ok, 1}

      assert_receive {SymphonyElixir.RemoteRuns.HostRun, :harness_update, @run_id, update}
      assert %{event: :turn_completed, usage_series: 4, usage: %{input_tokens: 12, output_tokens: 3}} = update
      assert events() == []
    end

    test "is refused with an unknown event, a count that is no whole number, or a field no harness counts" do
      assert [%{seq: 1}] = refused([report(1, "agent.usage", %{"event" => "other", "usage" => %{}})])
      assert [%{seq: 1}] = refused([report(1, "agent.usage", %{"event" => "token_count", "usage" => %{"output_tokens" => -1}})])
      assert [%{seq: 1}] = refused([report(1, "agent.usage", %{"event" => "token_count", "usage" => %{"output_tokens" => "3"}})])
      assert [%{seq: 1}] = refused([report(1, "agent.usage", %{"event" => "token_count", "usage" => %{"secret" => 3}})])
    end
  end

  describe "the agent's activity" do
    test "is no ticket event: it goes to the task waiting on the run as the update the harness gives on the Mac" do
      {:ok, _owner} = Registry.register(SymphonyElixir.RemoteRuns.HostRun, @run_id, nil)
      at = "2026-12-09T21:44:47Z"

      reports = [
        report(1, "agent.activity", %{"event" => "session_started", "at" => at, "session_id" => "s-1"}),
        report(2, "agent.activity", %{"event" => "agent_text", "at" => at, "text" => "Writing the change."}),
        report(3, "agent.activity", %{"event" => "tool_use", "at" => at, "tool" => "Edit", "file" => "lib/a.ex"}),
        report(4, "agent.activity", %{"event" => "tool_result", "at" => at, "text" => "boom", "failed" => true})
      ]

      assert Report.apply(@run_id, reports) == {:ok, 4}
      {:ok, timestamp, 0} = DateTime.from_iso8601(at)
      assert [started, said, called, answered] = harness_updates(4)
      assert %{event: :session_started, session_id: "s-1", timestamp: ^timestamp} = started
      assert %{event: :agent_text, payload: %{params: %{msg: %{content: "Writing the change."}}}} = said
      assert %{event: :tool_use, payload: %{params: %{tool: "Edit", file: "lib/a.ex"}}} = called
      assert %{event: :tool_result, payload: %{params: %{text: "boom", failed: true}}} = answered
      assert events() == []
    end

    test "is refused with an unknown event, no time, a field the event doesn't carry, or a text too long" do
      at = "2026-12-09T21:44:47Z"
      assert [%{seq: 1}] = refused([report(1, "agent.activity", %{"event" => "other", "at" => at})])
      assert [%{seq: 1}] = refused([report(1, "agent.activity", %{"event" => "agent_text", "text" => "hi"})])
      assert [%{seq: 1}] = refused([report(1, "agent.activity", %{"event" => "agent_text", "at" => "yesterday", "text" => "hi"})])
      assert [%{seq: 1}] = refused([report(1, "agent.activity", %{"event" => "agent_text", "at" => at, "tool" => "Edit"})])
      assert [%{seq: 1}] = refused([report(1, "agent.activity", %{"event" => "agent_text", "at" => at})])
      assert [%{seq: 1}] = refused([report(1, "agent.activity", %{"event" => "tool_result", "at" => at, "text" => "x", "failed" => "yes"})])
      assert [%{seq: 1}] = refused([report(1, "agent.activity", %{"event" => "agent_text", "at" => at, "text" => String.duplicate("x", 4_001)})])
    end
  end

  defp harness_updates(count) do
    for _n <- 1..count do
      assert_receive {SymphonyElixir.RemoteRuns.HostRun, :harness_update, @run_id, update}
      update
    end
  end

  test "a gap stops the batch: 1 and 3 answer applied through 1 and 3 is not applied" do
    assert Report.apply(@run_id, [report(1), report(3)]) == {:ok, 1}
    assert texts() == ["seq 1"]

    assert Report.apply(@run_id, [report(2), report(3)]) == {:ok, 3}
    assert texts() == ["seq 1", "seq 2", "seq 3"]
  end

  test "the last applied seq is kept with the run, and the event is recorded on the run's ticket as the machine's" do
    assert Report.apply(@run_id, [report(1)]) == {:ok, 1}
    assert %{applied_through: 1, repo_key: @repo_key, issue_id: @issue_id} = RunStore.get_run_reports(@run_id)

    assert [%{run_id: @run_id, actor: %{kind: :machine}, repo_key: @repo_key}] = events()
  end

  test "a report whose event was recorded before a crash is not recorded twice" do
    assert Report.apply(@run_id, [report(1)]) == {:ok, 1}
    :ok = RunStore.put_run_reports(@run_id, %{applied_through: 0, repo_key: @repo_key, issue_id: @issue_id})

    assert Report.apply(@run_id, [report(1)]) == {:ok, 1}
    assert texts() == ["seq 1"]
  end

  test "the runner's own events and a head sha are recorded as the catalog says" do
    reports = [
      report(1, "run.prepared", %{"run_id" => @run_id, "image" => "ghcr.io/symphony/sandbox:abc"}),
      report(2, "run.finished", %{"run_id" => @run_id, "outcome" => "passed"}, %{"head_sha" => @sha})
    ]

    assert Report.apply(@run_id, reports) == {:ok, 2}
    assert [%{type: "run.prepared"}, %{type: "run.finished", head_sha: @sha}] = events(["run.prepared", "run.finished"])
  end

  test "a batch that applied run.finished revokes the run's token and forgets its spec and progress" do
    {token, _digest} = RunToken.mint(@run_id)
    ticket = %{repo_key: @repo_key, issue_id: @issue_id}
    :ok = RunStore.put_run_spec(@run_id, %{run_id: @run_id, host_id: "hst_1", ticket: ticket})

    assert Report.apply(@run_id, [report(1), report(3, "run.finished", %{"run_id" => @run_id, "outcome" => "passed"})]) == {:ok, 1}
    assert RunToken.verify(@run_id, token) == :ok
    assert %{host_id: "hst_1"} = RunStore.get_run_spec(@run_id)

    assert Report.apply(@run_id, [report(2), report(3, "run.finished", %{"run_id" => @run_id, "outcome" => "passed"})]) == {:ok, 3}
    assert RunToken.verify(@run_id, token) == :error
    assert RunStore.get_run_spec(@run_id) == nil
    assert RunStore.get_run_reports(@run_id) == nil
    assert [%{type: "run.finished"}] = events(["run.finished"])
  end

  test "a stopped run's run.finished frees what it held on its host as a finished one does" do
    {token, _digest} = RunToken.mint(@run_id)
    ticket = %{repo_key: @repo_key, issue_id: @issue_id}
    :ok = RunStore.put_run_spec(@run_id, %{run_id: @run_id, host_id: "hst_1", ticket: ticket})

    assert Report.apply(@run_id, [report(1, "run.finished", %{"run_id" => @run_id, "outcome" => "stopped"}, %{"head_sha" => @sha})]) == {:ok, 1}

    assert RunToken.verify(@run_id, token) == :error
    assert RunStore.get_run_spec(@run_id) == nil
    assert [%{payload: %{outcome: "stopped"}}] = events(["run.finished"])
  end

  test "a run its host lost ends as lost, next in line after what its runner reported; a run with no record only has its spec forgotten" do
    {token, _digest} = RunToken.mint(@run_id)
    ticket = %{repo_key: @repo_key, issue_id: @issue_id}
    :ok = RunStore.put_run_spec(@run_id, %{run_id: @run_id, host_id: "hst_1", ticket: ticket})

    assert Report.apply(@run_id, [report(1)]) == {:ok, 1}
    assert Report.lost(@run_id, "Host h1 was recreated.") == {:ok, 2}

    assert RunToken.verify(@run_id, token) == :error
    assert RunStore.get_run_spec(@run_id) == nil
    assert [%{payload: %{outcome: "lost", error: "Host h1 was recreated."} = lost, run_id: @run_id}] = events(["run.finished"])
    refute Map.has_key?(lost, :start_refused)
    refute Map.has_key?(lost, :ended_because)

    # A start its host's agent declined for good is marked so.
    :ok = RunStore.put_run_spec("run-refused", %{run_id: "run-refused", host_id: "hst_1", ticket: ticket})
    assert Report.lost("run-refused", "Host h1 did not start run run-refused: no cache", start_refused: true, ended_because: "start_declined") == {:ok, 1}

    assert [%{payload: %{outcome: "lost", start_refused: true, ended_because: "start_declined"}}] =
             Enum.filter(events(["run.finished"]), &(&1.run_id == "run-refused"))

    :ok = RunStore.put_run_spec("run-unknown", %{run_id: "run-unknown", host_id: "hst_1"})
    assert Report.lost("run-unknown", "Host h1 was recreated.") == {:error, :unknown_run}
    assert RunStore.get_run_spec("run-unknown") == nil
  end

  test "Symphony's end of a run that ended already records and decides nothing; one that cannot hear its stop ends stopped" do
    ticket = %{repo_key: @repo_key, issue_id: @issue_id}
    :ok = RunStore.put_run_spec(@run_id, %{run_id: @run_id, host_id: "hst_1", ticket: ticket})

    # The runner's end applied first: a lost end that came after it finds the run ended.
    assert Report.apply(@run_id, [report(1, "run.finished", %{"run_id" => @run_id, "outcome" => "passed"}, %{"head_sha" => @sha})]) == {:ok, 1}
    assert Report.lost(@run_id, "Host h1 was recreated.") == {:error, :unknown_run}
    assert [%{payload: %{outcome: "passed"}}] = events(["run.finished"])
    assert RunStore.get_run_reports(@run_id) == nil

    # A lost end takes the seq after the runner's last, read under the run's lock, so the runner's
    # report at that seq, sent after it, is the one skipped.
    :ok = RunStore.put_run_spec("run-2", %{run_id: "run-2", host_id: "hst_1", ticket: ticket})
    :ok = RunStore.put_run(%{repo_key: @repo_key, run_id: "run-2", issue_id: @issue_id, started_at: DateTime.utc_now()})
    assert Report.ended("run-2", "stopped", "Host h1 is silent.") == {:ok, 1}
    assert Report.apply("run-2", [report(1, "run.finished", %{"run_id" => "run-2", "outcome" => "passed"}, %{"head_sha" => @sha})]) == {:ok, 1}
    run_2_ends = TicketEvents.query(@issue_id, types: ["run.finished"], run_id: "run-2", limit: :all)
    assert [%{payload: %{outcome: "stopped", error: "Host h1 is silent."}}] = run_2_ends
    assert RunStore.get_run_spec("run-2") == nil
  end

  test "an artifact is kept in the artifact store and put on the report's event" do
    bytes = "test output\n"
    artifact_meta = %{"kind" => "step_output", "label" => "Tests", "extension" => ".txt"}

    assert Report.apply(@run_id, [report(1, "agent.event", nil, %{"artifact" => Base.encode64(bytes), "artifact_meta" => artifact_meta})]) == {:ok, 1}

    assert [%{artifacts: [artifact_id]}] = events()
    assert {:ok, %{label: "Tests", kind: "step_output", repo_key: @repo_key, issue_id: @issue_id, run_id: @run_id}} = Artifacts.get(artifact_id)
    assert {:ok, path} = Artifacts.path(artifact_id)
    assert File.read!(path) == bytes
  end

  test "an artifact sent compressed is kept as it was before" do
    session = String.duplicate(~s({"type":"user"}\n), 20_000)
    meta = %{"kind" => "transcript", "label" => "Agent session s-1", "extension" => ".jsonl"}
    sent = ArtifactCompression.compress(report(1, "agent.event", nil, %{"artifact" => Base.encode64(session), "artifact_meta" => meta}))

    assert sent["artifact_compression"] == "zstd"
    assert Report.apply(@run_id, [sent]) == {:ok, 1}
    assert [%{artifacts: [artifact_id]}] = events()
    assert {:ok, path} = Artifacts.path(artifact_id)
    assert File.read!(path) == session
  end

  test "an artifact with no description is kept as step output named for the report's type" do
    assert Report.apply(@run_id, [report(1, "agent.event", nil, %{"artifact" => Base.encode64("out")})]) == {:ok, 1}

    assert [%{artifacts: [artifact_id]}] = events()
    assert {:ok, %{label: "agent.event", kind: "step_output"}} = Artifacts.get(artifact_id)
  end

  test "a note is recorded on the run's ticket" do
    assert Report.apply(@run_id, [report(1, "note", %{"text" => "SymphonyE2ETests could not open a window"})]) == {:ok, 1}
    assert [%{payload: %{text: "SymphonyE2ETests could not open a window"}, run_id: @run_id}] = events(["note"])
  end

  describe "a refusal of the plan's checks" do
    setup do
      plan = %{shape: "single", layers: ["engine"], summary: "s", text: "t", size: %{tokens: 1, runs: 1}, reason: "Grooming", by: "grooming"}
      checks = [%{id: "c1", kind: "outcome", statement: "It works.", proof: "test"}]
      {:ok, _plan} = TicketPlan.write(@repo_key, @issue_id, Map.put(plan, :checks, checks))
      :ok
    end

    test "is recorded as the checks hold's note on the ticket, once per head" do
      refusal = report(1, "checks.refused", %{"check_ids" => ["c1"], "head" => @sha})
      assert Report.apply(@run_id, [refusal]) == {:ok, 1}

      assert [%{run_id: @run_id, payload: %{text: text}}] = events(["note"])
      assert text =~ "[c1] It works."
    end

    test "of an attached file the checkout lost reopens the check, and of a proof that holds reopens nothing, though no run of its test is on the record" do
      agent = {:agent, @run_id, "implementation"}
      {:ok, _proved} = SymphonyElixir.TicketChecks.prove(@repo_key, @issue_id, %{check_id: "c1", by: "test", test: "test/it_test.exs: it works"}, actor: agent)

      # A runner of before refuses a proof whose test never ran, and names nothing the checkout lacks.
      assert Report.apply(@run_id, [report(1), report(2, "checks.refused", %{"check_ids" => ["c1"], "head" => @sha, "missing_files" => []})]) == {:ok, 2}
      assert events(["check.reopened"]) == []
      assert [%{state: :proved}] = SymphonyElixir.TicketChecks.list(@issue_id)

      {:ok, _proved} = SymphonyElixir.TicketChecks.prove(@repo_key, @issue_id, %{check_id: "c1", by: "attached", evidence: "docs/it.md"}, actor: agent)
      assert Report.apply(@run_id, [report(3, "checks.refused", %{"check_ids" => ["c1"], "missing_files" => ["docs/other.md"]})]) == {:ok, 3}
      assert events(["check.reopened"]) == []

      assert Report.apply(@run_id, [report(4, "checks.refused", %{"check_ids" => ["c1"], "missing_files" => ["docs/it.md"]})]) == {:ok, 4}
      assert [%{payload: %{check_id: "c1", reason: "attachment_removed"}}] = events(["check.reopened"])
      assert [%{state: :open, reopened: %{reason: "attachment_removed"}}] = SymphonyElixir.TicketChecks.list(@issue_id)
    end

    test "a test step of a runner of before, which says what it ran, is recorded" do
      ran = %{
        "test_files" => ["test/a_test.exs"],
        "tests_skipped" => 1,
        "tests_not_run" => [%{"file" => "test/a_test.exs"}],
        "files_without_result" => ["test/b_test.exs"],
        "coverage_gap" => ["App 50.00%"]
      }

      step = %{"step_id" => "tests_changed", "title" => "Changed tests", "mode" => "machine", "outcome" => "passed"}
      assert Report.apply(@run_id, [report(1, "step.completed", Map.merge(step, ran))]) == {:ok, 1}
      assert [%{payload: %{step_id: "tests_changed", test_files: ["test/a_test.exs"]}}] = events(["step.completed"])
    end

    test "of a proof by a test the runner's checkout does not hold reopens the check" do
      {answer, buffer} = checks_step_on_a_host("test/it_test.exs", ~s(test "it runs", do: :ok\n), "it works")
      assert {:failed, output} = answer
      assert output =~ "test not found: `it works` is not in `test/it_test.exs`"

      assert [%{"payload" => %{"missing_tests" => ["c1"]}} = refused] = Enum.filter(ReportBuffer.unacked(buffer), &(&1["type"] == "checks.refused"))
      assert Report.apply(@run_id, [%{refused | "seq" => 1}]) == {:ok, 1}

      assert [%{payload: %{check_id: "c1", reason: "test_not_found", text: text}}] = events(["check.reopened"])
      assert text =~ "test not found: `it works` is not in `test/it_test.exs`"
      assert [%{state: :open}] = SymphonyElixir.TicketChecks.list(@issue_id)

      # A runner of before 2026-12-26 names the check alone.
      {:ok, _proved} = SymphonyElixir.TicketChecks.prove(@repo_key, @issue_id, %{check_id: "c1", by: "test", test: "test/it_test.exs: it works"}, actor: {:agent, @run_id, "implementation"})
      assert Report.apply(@run_id, [report(2, "checks.refused", %{"check_ids" => ["c1"], "missing_tests" => ["c1"]})]) == {:ok, 2}
      assert %{payload: %{text: "test not found: the run's checkout does not hold `test/it_test.exs: it works`."}} = List.last(events(["check.reopened"]))
    end

    test "a proof by a test `list_tests` names holds on a host, whatever its language" do
      {answer, buffer} = checks_step_on_a_host("src/test/ShiftTest.kt", "class ShiftTest {\n  @Test fun adds() {}\n}\n", "ShiftTest.adds")
      assert answer == :passed
      refute Enum.any?(ReportBuffer.unacked(buffer), &(&1["type"] == "checks.refused"))
    end

    # The runner, in its own checkout of one test file it ran green: the plan's checks step with the
    # sink of a host run, the plan's check proved by the test `name` of that file.
    defp checks_step_on_a_host(file, text, name) do
      agent = {:agent, @run_id, "implementation"}
      {:ok, _proved} = SymphonyElixir.TicketChecks.prove(@repo_key, @issue_id, %{check_id: "c1", by: "test", test: "#{file}: #{name}"}, actor: agent)

      workspace = Path.join(System.tmp_dir!(), "report-#{System.unique_integer([:positive])}")
      on_exit(fn -> File.rm_rf(workspace) end)
      File.mkdir_p!(Path.dirname(Path.join(workspace, file)))
      File.write!(Path.join(workspace, file), text)
      {_out, 0} = System.cmd("git", ["init", "-q"], cd: workspace)
      buffer = :"report_test_buffer_#{System.unique_integer([:positive])}"
      start_supervised!({ReportBuffer, directory: Path.join(workspace, "reports"), name: buffer})
      checks = fn read -> %{issue_id: @issue_id} |> read.() |> TicketContext.encode_checks() end
      [open, claims] = Enum.map([&LocalSink.unproved_checks/1, &LocalSink.proof_claims/1], checks)
      answer = %{unproved_checks: open, refused_checks_answer: :retry, proof_claims: claims}
      client = [name: :"#{buffer}_client", buffer: buffer, on_stop: fn _reason -> :ok end, api_url: "https://symphony.test/run-api/run-1", run_token: fn -> "token" end]
      start_supervised!({RunApiClient, client ++ [req_options: [plug: &Req.Test.json(&1, answer)]]})

      gradle = %{"name" => "gradle", "test_files" => ["src/test/**/*.kt"], "run" => "gradle test {test_names:--tests %}", "tool" => "gradle", "source" => "s"}
      manifest = %RepoManifest{version: 6, toolchains: [%RepoManifest.Toolchain{host: :linux, tests: [gradle]}]}
      steps = StepList.steps(:implementation, manifest)

      context = %{
        harness_id: "claude",
        repo_key: @repo_key,
        issue_id: @issue_id,
        identifier: "SY-9",
        phase: "In Progress",
        run_id: @run_id,
        workspace: workspace,
        changes: %{changed: [], existing: [], tests: []},
        steps: steps,
        manifest: manifest,
        host: :linux,
        sink: PhaseSteps.RemoteSink,
        report_buffer: buffer,
        run_api: client[:name],
        ticket_context: TicketContext.empty()
      }

      {PhaseSteps.run_machine_step(Enum.find(steps, &(&1.id == "plan_checks")), context), buffer}
    end

    test "a search that found nothing proves the open removed checks it names, and nothing else; one found again reopens the check" do
      plan = %{shape: "single", layers: ["logic"], summary: "s", text: "t", size: %{tokens: 1, runs: 1}, reason: "The person asked.", by: "recalibration"}
      removed = %{kind: "evidence", statement: "The workpad is gone.", type: "removed", proof: "search", search: "workpad"}
      {:ok, _plan} = TicketPlan.write(@repo_key, @issue_id, Map.put(plan, :checks, [%{id: "c1", kind: "outcome", statement: "It works.", proof: "test"}, removed]))

      assert Report.apply(@run_id, [report(1), report(2, "checks.searched", %{"check_ids" => ["c1", "c2", "gone"], "head" => @sha})]) == {:ok, 2}
      assert [%{id: "c1", state: :open}, %{id: "c2", state: :proved, proved_by: %{by: "search", head: @sha, run_id: @run_id}}] = SymphonyElixir.TicketChecks.list(@issue_id)

      assert Report.apply(@run_id, [report(3, "checks.refused", %{"check_ids" => ["c2"], "found_again" => ["c2"]})]) == {:ok, 3}
      assert [%{payload: %{check_id: "c2", reason: "found_again", text: "the search for `workpad` finds it in the run's checkout again."}}] = events(["check.reopened"])

      assert {:error, {:invalid, [%{seq: 4}]}} = Report.apply(@run_id, [report(4, "checks.searched", %{"check_ids" => ["c2"], "head" => "main"})])
      assert {:error, {:invalid, [%{seq: 4}]}} = Report.apply(@run_id, [report(4, "checks.searched", %{"check_ids" => []})])
      assert {:error, {:invalid, [%{seq: 4}]}} = Report.apply(@run_id, [report(4, "checks.refused", %{"check_ids" => ["c2"], "found_again" => [2]})])
    end

    test "naming no check the plan still holds open records nothing" do
      assert Report.apply(@run_id, [report(1, "checks.refused", %{"check_ids" => ["gone"]})]) == {:ok, 1}
      assert events(["note"]) == []
    end

    test "with no check ids, or a head that is not a sha, is refused" do
      assert {:error, {:invalid, [%{seq: 1}]}} = Report.apply(@run_id, [report(1, "checks.refused", %{"check_ids" => []})])
      assert {:error, {:invalid, [%{seq: 1}]}} = Report.apply(@run_id, [report(1, "checks.refused", %{"check_ids" => ["c1"], "head" => "main"})])
      assert {:error, {:invalid, [%{seq: 1}]}} = Report.apply(@run_id, [report(1, "checks.refused", %{"check_ids" => ["c1"], "missing_files" => [1]})])
      assert {:error, {:invalid, [%{seq: 1}]}} = Report.apply(@run_id, [report(1, "checks.refused", %{"check_ids" => ["c1"], "missing_tests" => [1]})])
      assert {:error, {:invalid, [%{seq: 1}]}} = Report.apply(@run_id, [report(1, "checks.refused", %{"check_ids" => ["c1"], "test_faults" => %{"c1" => 1}})])
    end
  end

  describe "a step's transcript" do
    defp transcript(seq, event_id, extra \\ %{}) do
      artifact = %{"artifact" => Base.encode64(~s({"line":1}\n)), "artifact_meta" => %{"kind" => "transcript", "label" => "Code transcript", "extension" => ".ndjson"}}
      report(seq, "step.transcript", %{"event_id" => event_id, "step_id" => "code"}, Map.merge(artifact, extra))
    end

    test "is put on the agent's completion of the step it names" do
      payload = %{step_id: "code", title: "Code", mode: "delegated", outcome: "passed"}
      {:ok, completion} = TicketEvents.record(@repo_key, @issue_id, "step.completed", payload, run_id: @run_id, actor: %{kind: :agent, run_id: @run_id, run_kind: "implementation"})

      assert Report.apply(@run_id, [transcript(1, completion.id)]) == {:ok, 1}

      assert [%{artifacts: [artifact_id]}] = events(["step.completed"])
      assert {:ok, %{kind: "transcript", label: "Code transcript"}} = Artifacts.get(artifact_id)
    end

    test "for an event the ticket does not hold is dropped with a warning" do
      log = ExUnit.CaptureLog.capture_log(fn -> assert Report.apply(@run_id, [transcript(1, "event-gone")]) == {:ok, 1} end)
      assert log =~ "which the ticket does not hold"
    end

    test "whose event the ticket's history cannot be read for answers unavailable, and is not applied" do
      attributes = [:key, :repo_key, :issue_id, :run_id, :type, :seq, :record]
      table_options = [type: :bag, index: [:repo_key, :run_id, :type]]

      ticket_table_unreadable(:symphony_run_store_ticket_events, attributes, table_options, fn ->
        log = ExUnit.CaptureLog.capture_log(fn -> send(self(), {:applied, Report.apply(@run_id, [transcript(1, "event-1")])}) end)
        assert_received {:applied, {:error, {:unavailable, 0}}}
        assert log =~ "could not be stored"
      end)

      refute match?(%{applied_through: 1}, RunStore.get_run_reports(@run_id))
    end

    test "with no transcript, or no event it belongs to, is refused" do
      assert {:error, {:invalid, [%{seq: 1}]}} = Report.apply(@run_id, [transcript(1, "event-1", %{"artifact" => nil, "artifact_meta" => nil})])
      assert {:error, {:invalid, [%{seq: 1}]}} = Report.apply(@run_id, [report(1, "step.transcript", %{"step_id" => "code"})])
    end
  end

  describe "what the agent's tools record in the sandbox" do
    defp put_spec(kind) do
      :ok =
        RunStore.put_run_spec(@run_id, %{
          run_id: @run_id,
          kind: kind,
          ticket: %{repo_key: @repo_key, issue_id: @issue_id, identifier: "SY-9"},
          repo: %{git_url: "unused", base_commit: "unused", branch: "auto/SY-9", base_branch: "main"},
          steps: []
        })
    end

    test "checks.ran and tests.ran are recorded as the run's agent, of the kind Symphony dispatched it as" do
      put_spec("rework")

      reports = [
        report(1, "checks.ran", %{"findings" => 2, "formatted" => 1}, %{"head_sha" => @sha}),
        report(2, "tests.ran", %{"passed" => 12, "failed" => 0})
      ]

      assert Report.apply(@run_id, reports) == {:ok, 2}

      assert [checks_ran, tests_ran] = events(["checks.ran", "tests.ran"])
      assert %{type: "checks.ran", head_sha: @sha, payload: %{findings: 2}, actor: actor} = checks_ran
      assert %{type: "tests.ran", payload: %{passed: 12}, actor: ^actor} = tests_ran

      assert actor == %{kind: :agent, run_id: @run_id, run_kind: "rework"}
    end

    test "a run with no spec cannot report what its agent ran" do
      assert [%{seq: 1, reasons: ["checks.ran is the agent's, and the run has no spec that names its kind"]}] =
               refused([report(1, "checks.ran", %{"findings" => 0, "formatted" => 0})])

      assert [%{seq: 0}, %{seq: 2}] = refused([%{"seq" => 1}, report(2, "tests.ran", %{"passed" => 1, "failed" => 0})])
    end

    test "a payload the catalog refuses for the agent is refused, with the field" do
      put_spec(:implementation)
      assert [%{seq: 1, reasons: ["payload is invalid: failed"]}] = refused([report(1, "tests.ran", %{"passed" => 1})])
    end

    test "a spec whose kind is not an agent's run kind refuses the agent's report" do
      put_spec(nil)
      assert [%{seq: 1, reasons: [_no_kind]}] = refused([report(1, "tests.ran", %{"passed" => 1, "failed" => 0})])

      put_spec("review")
      assert [%{seq: 1, reasons: [reason]}] = refused([report(1, "tests.ran", %{"passed" => 1, "failed" => 0})])
      assert reason =~ "review"
    end
  end

  describe "a batch is checked whole before any of it is applied" do
    defp refused(reports) do
      assert {:error, {:invalid, problems}} = Report.apply(@run_id, reports)
      assert events() == []
      assert RunStore.get_run_reports(@run_id) == nil
      problems
    end

    test "a type the runner may not report is refused, whatever the machine could write" do
      for type <- ~w(verdict.recorded check.proved check.waived plan.written phase.entered pause.cleared situation.changed) do
        assert [%{seq: 2, reasons: [reason]}] = refused([report(1), report(2, type, %{"kind" => "qa", "outcome" => "pass"})])
        assert reason =~ "is not one a runner may report"
      end

      assert Report.reportable_types() ==
               ~w(step.started step.completed question.answer_delivered question.answer_corrected note run.prepared run.setup_step runtime.added runtime.not_added service.started heavy_step.waiting heavy_step.started agent.event agent.usage agent.activity run.finished checks.refused checks.searched step.transcript checks.ran tests.ran work.saved work.save_failed tool.crashed)
    end

    test "validate/2 checks a runner's batch without applying it" do
      assert {:ok, [_report]} = Report.validate(@run_id, [report(1)])
      assert {:error, [%{seq: 1, reasons: [reason]}]} = Report.validate(@run_id, [report(1, "verdict.recorded", %{})])
      assert reason =~ "is not one a runner may report"
      assert events() == []
    end

    test "the run id of a runner's event is the path's, whatever the body says" do
      assert Report.apply(@run_id, [report(1, "run.finished", %{"run_id" => "run-other", "outcome" => "passed"})]) == {:ok, 1}
      assert [%{payload: %{run_id: @run_id}}] = events(["run.finished"])
    end

    test "a runner's run.finished that says its start was refused is refused: only Symphony decides that" do
      for value <- [true, false] do
        payload = %{"outcome" => "failed", "error" => "step tests failed", "start_refused" => value}
        assert [%{seq: 1, reasons: [reason]}] = refused([report(1, "run.finished", payload)])
        assert reason =~ "start_refused"
      end

      assert events(["run.finished"]) == []
    end

    test "a runner's run.finished that says why Symphony ended it, or how its runner ended, is refused" do
      for {field, value} <- [{"ended_because", "runner_ended"}, {"runner_status", "exit status 1"}] do
        payload = %{"outcome" => "failed", "error" => "step tests failed", field => value}
        assert [%{seq: 1, reasons: [reason]}] = refused([report(1, "run.finished", payload)])
        assert reason =~ field
      end

      assert events(["run.finished"]) == []
    end

    test "a payload the catalog refuses is refused, with the field" do
      assert [%{seq: 1, reasons: ["payload is invalid: outcome"]}] = refused([report(1, "run.finished", %{"outcome" => "exploded"})])
      assert [%{seq: 1, reasons: ["payload is invalid: text"]}] = refused([report(1, "agent.event", %{"kind" => "m", "text" => String.duplicate("x", 2_001)})])
      assert [%{seq: 1, reasons: ["payload is invalid: run_id"]}] = refused([report(1, "step.started", %{"run_id" => "x", "step_id" => "a", "title" => "A", "mode" => "machine", "command" => "c"})])
      assert [%{seq: 1, reasons: ["payload must be an object"]}] = refused([%{"seq" => 1, "type" => "agent.event", "payload" => "text"}])
      assert [%{seq: 0}] = refused([%{"type" => "agent.event"}])
    end

    test "an artifact that is not base64, or not text, is refused" do
      assert [%{reasons: ["artifact is not valid base64"]}] = refused([report(1, "agent.event", nil, %{"artifact" => "***"})])
      assert [%{reasons: ["artifact must be base64 text"]}] = refused([report(1, "agent.event", nil, %{"artifact" => 7})])
      compression = fn name -> %{"artifact" => Base.encode64("not compressed"), "artifact_compression" => name} end
      assert [%{reasons: ["artifact is not valid zstd"]}] = refused([report(1, "agent.event", nil, compression.("zstd"))])
      assert [%{reasons: ["artifact_compression must be zstd"]}] = refused([report(1, "agent.event", nil, compression.("gzip"))])
      assert [%{reasons: ["artifact_meta needs an artifact"]}] = refused([report(1, "agent.event", nil, %{"artifact_meta" => %{"kind" => "log"}})])

      assert [%{reasons: ["artifact is refused: unsupported_mime"]}] =
               refused([report(1, "agent.event", nil, %{"artifact" => Base.encode64("not a png"), "artifact_meta" => %{"kind" => "screenshot"}})])
    end

    test "an artifact's description must be a store kind, a plain extension and a short label" do
      meta = fn fields -> report(1, "agent.event", nil, %{"artifact" => Base.encode64("x"), "artifact_meta" => fields}) end

      assert [%{reasons: ["artifact_meta.kind is not an artifact kind"]}] = refused([meta.(%{"kind" => "executable"})])
      assert [%{reasons: [_]}] = refused([meta.(%{"extension" => "/etc/passwd"})])
      assert [%{reasons: [_]}] = refused([meta.(%{"extension" => ".a/b"})])
      assert [%{reasons: [_]}] = refused([meta.(%{"extension" => 7})])
      assert [%{reasons: [_]}] = refused([meta.(%{"label" => String.duplicate("x", 201)})])
      assert [%{reasons: [_]}] = refused([meta.(%{"label" => "  "})])
      assert [%{reasons: ["artifact_meta must be an object"]}] = refused([meta.("log")])
      assert [%{reasons: [_, _, _]}] = refused([meta.(%{"kind" => "x", "extension" => "x", "label" => 1})])
    end

    test "a head sha is 40 hex digits or nothing" do
      assert [%{reasons: ["head_sha must be 40 hex digits"]}] = refused([report(1, "agent.event", nil, %{"head_sha" => "abc1234"})])
      assert [%{reasons: ["head_sha must be 40 hex digits"]}] = refused([report(1, "agent.event", nil, %{"head_sha" => 7})])

      sha = String.duplicate("a", 40)
      assert Report.apply(@run_id, [report(1, "agent.event", nil, %{"head_sha" => sha}), report(2, "agent.event", nil, %{"head_sha" => nil, "artifact" => nil, "artifact_meta" => nil})]) == {:ok, 2}
      assert [%{head_sha: ^sha}, %{head_sha: nil}] = events()
    end

    test "a batch with one invalid report applies none of it, and names each problem" do
      problems = refused([report(1), report(2, "run.finished", %{"outcome" => "x"}), report(3, "verdict.recorded", %{"text" => "t"})])
      assert Enum.map(problems, & &1.seq) == [2, 3]
    end
  end

  describe "when the store fails" do
    test "an artifact the store cannot keep stops the batch where it is: what was applied stays, the seq does not advance" do
      artifacts_dir = Paths.artifacts_dir()
      File.rm_rf!(artifacts_dir)
      File.mkdir_p!(Path.dirname(artifacts_dir))
      File.write!(artifacts_dir, "not a directory")
      on_exit(fn -> File.rm_rf(artifacts_dir) end)

      reports = [report(1), report(2, "agent.event", nil, %{"artifact" => Base.encode64("out")}), report(3)]
      assert Report.apply(@run_id, reports) == {:error, {:unavailable, 1}}
      assert texts() == ["seq 1"]
      assert %{applied_through: 1} = RunStore.get_run_reports(@run_id)
      # Symphony keeps since when it refuses the run's reports, from the first refusal.
      assert %{@run_id => refused_since} = RefusedReports.all()
      assert Report.apply(@run_id, reports) == {:error, {:unavailable, 1}}
      assert %{@run_id => ^refused_since} = RefusedReports.all()
      # Asked what was applied, Symphony says it, and still refuses the reports.
      assert Report.apply(@run_id, []) == {:ok, 1}
      assert %{@run_id => ^refused_since} = RefusedReports.all()

      File.rm!(artifacts_dir)
      assert Report.apply(@run_id, reports) == {:ok, 3}
      assert texts() == ["seq 1", "seq 2", "seq 3"]
      refute Map.has_key?(RefusedReports.all(), @run_id)
    end

    test "a store that cannot read the run's progress or the run answers unavailable, not unknown" do
      ticket_table_unreadable(:symphony_run_store_totals, [:key, :record], [], fn ->
        assert Report.apply(@run_id, [report(1)]) == {:error, {:unavailable, nil}}
        # Nor its spec: Symphony's end of it is not recorded, and is tried again.
        assert {:error, _unreadable} = Report.lost(@run_id, "Host h1 was recreated.")
      end)

      ticket_table_unreadable(:symphony_run_store_runs, [:key, :repo_key, :run_id, :record], [index: [:repo_key]], fn ->
        assert Report.apply(@run_id, [report(1)]) == {:error, {:unavailable, nil}}
      end)

      assert Report.apply("run-9", [report(1)]) == {:error, :unknown_run}
    end
  end

  test "a batch whose apply raises is refused all the same: Symphony keeps since when, and the raise goes on" do
    # A spec Symphony cannot read the step list of: deciding the run's end raises, and the Run API
    # answers 500.
    ticket = %{repo_key: @repo_key, issue_id: @issue_id, identifier: "SY-9"}
    spec = %{run_id: @run_id, host_id: "hst-1", kind: "implementation", steps: ["code"], ticket: ticket}
    :ok = RunStore.put_run_spec(@run_id, spec)

    assert_raise FunctionClauseError, fn -> Report.apply(@run_id, [report(1, "run.finished", %{"outcome" => "passed"})]) end
    assert %{@run_id => %DateTime{}} = RefusedReports.all()
  end

  test "a run's end goes on to its ticket when its host's machine cannot be sent its settings" do
    ticket = %{repo_key: @repo_key, issue_id: @issue_id, identifier: "SY-9"}
    spec = %{run_id: @run_id, host_id: "hst-1", kind: "implementation", ticket: ticket}
    :ok = RunStore.put_run_spec(@run_id, spec)

    log =
      capture_log(fn ->
        ticket_table_unreadable(:symphony_infrastructure_hosts, [:id, :record], [], fn ->
          assert Report.apply(@run_id, [report(1, "run.finished", %{"outcome" => "passed"})]) == {:ok, 1}
        end)
      end)

    assert log =~ "Host hst-1's machine was not sent its settings after a run ended"
    assert RunStore.get_run_spec(@run_id) == nil
    refute Map.has_key?(RefusedReports.all(), @run_id)
  end

  defp ticket_table_unreadable(table, attributes, extra, fun) do
    {:atomic, :ok} = :mnesia.delete_table(table)

    try do
      fun.()
    after
      {:atomic, :ok} = :mnesia.create_table(table, [attributes: attributes, disc_copies: [node()]] ++ extra)
    end
  end

  test "a run Symphony has no record of is unknown" do
    assert Report.apply("run-unknown", [report(1)]) == {:error, :unknown_run}
  end
end
