defmodule SymphonyElixir.RemoteRuns.ReportTest do
  use SymphonyElixir.TestSupport

  alias SymphonyElixir.{Artifacts, Paths, TicketEvents}
  alias SymphonyElixir.RemoteRuns.Report

  @repo_key "symphony"
  @issue_id "issue-1"
  @run_id "run-1"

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
      report(2, "run.finished", %{"run_id" => @run_id, "outcome" => "passed"}, %{"head_sha" => "abc1234"})
    ]

    assert Report.apply(@run_id, reports) == {:ok, 2}
    assert [%{type: "run.prepared"}, %{type: "run.finished", head_sha: "abc1234"}] = events(["run.prepared", "run.finished"])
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

  test "an artifact with no description is kept as step output named for the report's type, and one that is not base64 is dropped" do
    assert Report.apply(@run_id, [report(1, "agent.event", nil, %{"artifact" => Base.encode64("out")}), report(2, "agent.event", nil, %{"artifact" => "***"})]) == {:ok, 2}

    assert [%{artifacts: [artifact_id]}, %{artifacts: []}] = events()
    assert {:ok, %{label: "agent.event", kind: "step_output"}} = Artifacts.get(artifact_id)
  end

  test "a report the catalog refuses is skipped, so the ones behind it still apply" do
    assert Report.apply(@run_id, [report(1, "no.such_type", %{}), report(2)]) == {:ok, 2}
    assert texts() == ["seq 2"]
  end

  test "a run Symphony has no record of is unknown" do
    assert Report.apply("run-unknown", [report(1)]) == {:error, :unknown_run}
  end
end
