defmodule SymphonyElixir.AgentRunnerHostRunTest do
  # Where SymphonyElixir.AgentRunner runs a ticket's run: a coding run (implementation, rework,
  # CI fix, review feedback) goes to a host's sandbox (SymphonyElixir.RemoteRuns.HostRun) and builds nothing on this
  # Mac; its task ends as Symphony read the run's end.
  use SymphonyElixir.TestSupport

  alias SymphonyElixir.HostDispatchDouble
  alias SymphonyElixir.RemoteRuns.HostRun
  alias SymphonyElixir.RunKind

  setup do
    test_root = Path.join(System.tmp_dir!(), "symphony-agent-runner-host-#{System.unique_integer([:positive])}")
    workspace_root = Path.join(test_root, "workspaces")
    active = ["Todo", "In Progress", "Rework", "CI Fix", "Merging"]
    write_workflow_file!(Workflow.workflow_file_path(), workspace_root: workspace_root, tracker_active_states: active)
    HostDispatchDouble.install()
    on_exit(fn -> File.rm_rf(test_root) end)
    %{workspace_root: workspace_root}
  end

  defp issue(identifier, state), do: %Issue{id: "issue-#{identifier}", identifier: identifier, title: "Add the export", description: "Export the table", state: state}

  defp start_run(issue, run_id, recipient \\ nil, opts \\ []) do
    Task.async(fn ->
      try do
        AgentRunner.run(on_ticket_record(issue), recipient, [run_id: run_id] ++ opts)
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

  test "no coding kind runs here: a run given any coding kind's profile goes to a host, whatever the ticket's phase", ctx do
    for kind <- RunKind.coding_kinds() do
      issue = issue("TP-#{kind}-profile", "Merging")
      run_id = "run-profile-#{kind}"
      task = start_run(issue, run_id, nil, run_profile: hd(Config.runs(Config.settings!(), kind)))

      assert_receive {:host_dispatched, ^run_id, _ticket, ^kind, _spec}, 5_000
      :ok = HostRun.notify_end(run_id, :decided)
      assert Task.await(task, 5_000) == :ok
      refute File.exists?(Path.join([ctx.workspace_root, "default", issue.identifier]))
    end
  end

  test "a run whose end waits on CI for its head ends: its ticket's gate holds it, not the run" do
    task = start_run(issue("TP-CI", "In Progress"), "run-ci")
    assert_receive {:host_dispatched, "run-ci", _ticket, :implementation, _spec}, 5_000

    :ok = HostRun.notify_end("run-ci", {:awaiting, "sha-head", "CI runs on the run's head"})
    assert Task.await(task, 5_000) == :ok
  end

  test "a run's claim of a Todo ticket Linear rate-limits tells the orchestrator it waits, then goes to its host" do
    rate_limited = {:error, {:linear_rate_limited, 1_791_000_030_000}}
    Application.put_env(:symphony_elixir, :memory_tracker_update_issue_state_result, [rate_limited])
    on_exit(fn -> Application.delete_env(:symphony_elixir, :memory_tracker_update_issue_state_result) end)
    parent = self()
    linear_retry_opts = [now_ms_fun: fn -> 1_791_000_000_000 end, sleep_fun: &send(parent, {:linear_wait_slept, &1})]

    task = start_run(issue("TP-CLAIM", "Todo"), "run-claim", self(), linear_retry_opts: linear_retry_opts)

    # The orchestrator hears of the wait before the run goes to its host, so its stall check holds off.
    assert_receive {:linear_wait, "issue-TP-CLAIM", 30_000}, 5_000
    assert_receive {:linear_wait_slept, 30_000}
    assert_receive {:host_dispatched, "run-claim", _ticket, :implementation, _spec}, 5_000

    :ok = HostRun.notify_end("run-claim", :decided)
    assert Task.await(task, 5_000) == :ok
  end
end
