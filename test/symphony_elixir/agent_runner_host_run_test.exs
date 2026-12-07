defmodule SymphonyElixir.AgentRunnerHostRunTest do
  # Where SymphonyElixir.AgentRunner runs a ticket's run: a coding run (implementation, rework,
  # CI fix) goes to a host's sandbox (SymphonyElixir.RemoteRuns.HostRun) and builds nothing on this
  # Mac; its task ends as Symphony read the run's end.
  use SymphonyElixir.TestSupport

  alias SymphonyElixir.HostDispatchDouble
  alias SymphonyElixir.RemoteRuns.HostRun

  setup do
    test_root = Path.join(System.tmp_dir!(), "symphony-agent-runner-host-#{System.unique_integer([:positive])}")
    workspace_root = Path.join(test_root, "workspaces")
    active = ["Todo", "In Progress", "Rework", "CI Fix"]
    write_workflow_file!(Workflow.workflow_file_path(), workspace_root: workspace_root, tracker_active_states: active)
    HostDispatchDouble.install()
    on_exit(fn -> File.rm_rf(test_root) end)
    %{workspace_root: workspace_root}
  end

  defp issue(identifier, state), do: %Issue{id: "issue-#{identifier}", identifier: identifier, title: "Add the export", description: "Export the table", state: state}

  defp start_run(issue, run_id) do
    Task.async(fn ->
      try do
        AgentRunner.run(on_ticket_record(issue), nil, run_id: run_id)
      catch
        :exit, reason -> {:exited, reason}
      end
    end)
  end

  test "a coding run goes to a host with its kind and the orchestrator's run id, and builds no workspace here", ctx do
    for {state, kind} <- [{"In Progress", :implementation}, {"Rework", :rework}, {"CI Fix", :ci_fix}] do
      issue = issue("TP-#{kind}", state)
      run_id = "run-#{kind}"
      task = start_run(issue, run_id)

      assert_receive {:host_dispatched, ^run_id, %{issue_id: issue_id}, ^kind, spec}, 5_000
      assert issue_id == issue.id
      assert is_binary(spec[:prompt])

      :ok = HostRun.notify_end(run_id, :decided)
      assert Task.await(task, 5_000) == :ok
      refute File.exists?(Path.join([ctx.workspace_root, "default", issue.identifier]))
    end
  end

  test "a run waiting on CI for its head ends as the orchestrator retries after CI" do
    task = start_run(issue("TP-CI", "In Progress"), "run-ci")
    assert_receive {:host_dispatched, "run-ci", _ticket, :implementation, _spec}, 5_000

    :ok = HostRun.notify_end("run-ci", {:awaiting, "sha-head", "CI runs on the run's head"})
    assert Task.await(task, 5_000) == {:exited, {:ci_pending, %{sha: "sha-head", runs: []}}}
  end
end
