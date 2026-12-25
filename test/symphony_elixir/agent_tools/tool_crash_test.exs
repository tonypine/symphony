defmodule SymphonyElixir.AgentTools.ToolCrashTest do
  use SymphonyElixir.TestSupport

  alias SymphonyElixir.AgentTools.ToolCrash
  alias SymphonyElixir.Runner.ReportBuffer
  alias SymphonyElixir.{RunStore, TicketEvents}

  @moduletag :tmp_dir

  test "in Symphony it is an event of the run's ticket, with the secrets Symphony holds taken out" do
    issue_id = "issue-crash-#{System.unique_integer([:positive])}"
    on_exit(fn -> RunStore.delete_ticket_state(issue_id) end)
    :ok = RunStore.put_ticket_state(%{repo_key: "default", issue_id: issue_id, issue_identifier: "SY-1", phase: "Rework"})
    write_workflow_file!(Workflow.workflow_file_path(), tracker_api_token: "crash-test-secret")

    :ok = ToolCrash.record(%{issue_id: issue_id, repo_key: "default", run_id: "run-1"}, "run_tests", "63A1A1B3", "** (RuntimeError) crash-test-secret\n    lib/a.ex:1")
    :ok = ToolCrash.record(%{issue: %{id: issue_id, repo_key: "default"}}, nil, "63A1A1B4", String.duplicate("a", 7_000))

    assert [first, second] = TicketEvents.query(issue_id, types: ["tool.crashed"])
    assert %{run_id: "run-1", payload: %{tool: "run_tests", reference: "63A1A1B3", error: "** (RuntimeError) " <> rest}} = first
    refute rest =~ "crash-test-secret"
    assert rest =~ "lib/a.ex:1"
    assert %{payload: %{tool: "unknown", error: cut}} = second
    assert String.length(cut) == 6_000
  end

  test "in the runner it is a report of the run", %{tmp_dir: folder} do
    buffer = :"crash_buffer_#{System.unique_integer([:positive])}"
    start_supervised!({ReportBuffer, directory: folder, name: buffer})
    :ok = ToolCrash.record(%{report_buffer: buffer, run_id: "run-1"}, "ui_look", "63A1A1B3", "** (EXIT) gone")
    assert [%{"type" => "tool.crashed", "payload" => payload}] = ReportBuffer.journal(buffer)
    assert payload == %{"run_id" => "run-1", "tool" => "ui_look", "reference" => "63A1A1B3", "error" => "** (EXIT) gone"}
  end

  test "a session of no ticket records nothing, and a record that fails is logged, never raised" do
    assert ToolCrash.record(%{workspace: "/w"}, "run_tests", "63A1A1B3", "boom") == :ok

    log = capture_log(fn -> assert ToolCrash.record(%{report_buffer: :no_such_buffer}, "run_tests", "63A1A1B5", "boom") == :ok end)
    assert log =~ "tool.crashed could not be recorded reference=63A1A1B5"
  end
end
