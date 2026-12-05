defmodule SymphonyElixir.RemoteRuns.ReportTest do
  use SymphonyElixir.TestSupport

  alias SymphonyElixir.{Artifacts, Paths, TicketEvents}
  alias SymphonyElixir.RemoteRuns.Report

  @repo_key "symphony"
  @issue_id "issue-1"
  @run_id "run-1"
  @sha String.duplicate("a", 40)

  setup do
    :ok = RunStore.clear()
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

  test "a batch is applied in seq order whatever order it arrives in, and a repeated seq once" do
    assert Report.apply(@run_id, [report(2), report(1), report(1)]) == {:ok, 2}
    assert texts() == ["seq 1", "seq 2"]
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

  test "an artifact is kept in the artifact store and put on the report's event" do
    bytes = "test output\n"
    artifact_meta = %{"kind" => "step_output", "label" => "Tests", "extension" => ".txt"}

    assert Report.apply(@run_id, [report(1, "agent.event", nil, %{"artifact" => Base.encode64(bytes), "artifact_meta" => artifact_meta})]) == {:ok, 1}

    assert [%{artifacts: [artifact_id]}] = events()
    assert {:ok, %{label: "Tests", kind: "step_output", repo_key: @repo_key, issue_id: @issue_id, run_id: @run_id}} = Artifacts.get(artifact_id)
    assert {:ok, path} = Artifacts.path(artifact_id)
    assert File.read!(path) == bytes
  end

  test "an artifact with no description is kept as step output named for the report's type" do
    assert Report.apply(@run_id, [report(1, "agent.event", nil, %{"artifact" => Base.encode64("out")})]) == {:ok, 1}

    assert [%{artifacts: [artifact_id]}] = events()
    assert {:ok, %{label: "agent.event", kind: "step_output"}} = Artifacts.get(artifact_id)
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

      assert Report.reportable_types() == ~w(step.started step.completed run.prepared agent.event run.finished)
    end

    test "the run id of a runner's event is the path's, whatever the body says" do
      assert Report.apply(@run_id, [report(1, "run.finished", %{"run_id" => "run-other", "outcome" => "passed"})]) == {:ok, 1}
      assert [%{payload: %{run_id: @run_id}}] = events(["run.finished"])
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
      problems = refused([report(1), report(2, "run.finished", %{"outcome" => "x"}), report(3, "note", %{"text" => "t"})])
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

      File.rm!(artifacts_dir)
      assert Report.apply(@run_id, reports) == {:ok, 3}
      assert texts() == ["seq 1", "seq 2", "seq 3"]
    end

    test "a store that cannot read the run's progress or the run answers unavailable, not unknown" do
      ticket_table_unreadable(:symphony_run_store_totals, [:key, :record], [], fn ->
        assert Report.apply(@run_id, [report(1)]) == {:error, {:unavailable, nil}}
      end)

      ticket_table_unreadable(:symphony_run_store_runs, [:key, :repo_key, :run_id, :record], [index: [:repo_key]], fn ->
        assert Report.apply(@run_id, [report(1)]) == {:error, {:unavailable, nil}}
      end)

      assert Report.apply("run-9", [report(1)]) == {:error, :unknown_run}
    end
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
