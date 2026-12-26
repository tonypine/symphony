defmodule SymphonyElixir.AgentRunnerHostRunTest do
  # Where SymphonyElixir.AgentRunner runs a ticket's run: a coding run (implementation, rework,
  # CI fix, review feedback) goes to a host's sandbox (SymphonyElixir.RemoteRuns.HostRun) and builds nothing on this
  # Mac; its task ends as Symphony read the run's end.
  use SymphonyElixir.TestSupport

  alias SymphonyElixir.AgentRunner.RunFailedError

  alias SymphonyElixir.{HostDispatchDouble, Infrastructure, RunStore, TicketEvents}
  alias SymphonyElixir.Infrastructure.CommandStream
  alias SymphonyElixir.RemoteRuns.{Control, HostRun, Placement, Report, RunnerLoss}
  alias SymphonyElixir.RunKind

  setup do
    test_root = Path.join(System.tmp_dir!(), "symphony-agent-runner-host-#{System.unique_integer([:positive])}")
    workspace_root = Path.join(test_root, "workspaces")
    write_workflow_file!(Workflow.workflow_file_path(), workspace_root: workspace_root)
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
        :error, error -> {:raised, error}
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

  test "a run its host's agent declined to start for good is held, not failed: its ticket's gate names the host" do
    {:ok, %{token: token}} = Infrastructure.mint_enrolment_token("pac_owned")
    {:ok, %{host: host}} = Infrastructure.enrol_host(token, %{name: "linux-vm", agent_version: "0.3.0"})
    HostDispatchDouble.place_on(host.id)
    why = "run.start for run run-refused carries the runner for \"linux-amd64\", this host runs linux-arm64"

    task = start_run(issue("TP-REFUSED", "In Progress"), "run-refused")
    assert_receive {:host_dispatched, "run-refused", _ticket, :implementation, _spec}, 5_000
    {:ok, command_id} = CommandStream.send(host.id, %{type: "run.start", run_id: "run-refused"})

    capture_log(fn ->
      assert {:ok, _command} = Control.decline(host.id, command_id, why, {:permanent, "2026-12-08T10:00:00Z"})
      assert Task.await(task, 5_000) == {:exited, {:shutdown, {:host_held, {:start_refused, "linux-vm", why}}}}
    end)

    assert RunStore.get_run_spec("run-refused") == nil
  end

  test "a run its host's restart cut off is told to the orchestrator as that, not as a failure" do
    task = start_run(issue("TP-CUT", "In Progress"), "run-cut")
    assert_receive {:host_dispatched, "run-cut", _ticket, :implementation, _spec}, 5_000

    capture_log(fn ->
      assert {:ok, _applied} = Report.lost("run-cut", "Host linux-vm restarted while run run-cut worked on it.", ended_because: "host_restarted")
      assert Task.await(task, 5_000) == {:exited, {:host_restarted, "Host linux-vm restarted while run run-cut worked on it."}}
    end)
  end

  test "a run its host stopped for memory is told to the orchestrator as that; the next one stopped so too, as a failure" do
    error = "Host linux-vm ran out of memory for its runs."

    stop = fn run_id ->
      task = start_run(issue("TP-MEMORY", "In Progress"), run_id)
      assert_receive {:host_dispatched, ^run_id, _ticket, :implementation, _spec}, 5_000
      assert {:ok, _applied} = Report.lost(run_id, error, ended_because: "out_of_memory")
      Task.await(task, 5_000)
    end

    capture_log(fn ->
      assert stop.("run-memory-1") == {:exited, {:out_of_memory, error}}
      assert {:raised, %RunFailedError{reason: {:host_run_ended, "lost", ^error}}} = stop.("run-memory-2")
    end)
  end

  test "a run its runner interrupted as Symphony stayed out of reach is told to the orchestrator as that, in the runner's words" do
    task = start_run(issue("TP-AWAY", "In Progress"), "run-away")
    assert_receive {:host_dispatched, "run-away", _ticket, :implementation, _spec}, 5_000
    finished = %{"outcome" => "stopped", "ended_because" => "symphony_unreachable", "error" => "The run's host could not reach Symphony."}

    capture_log(fn ->
      assert {:ok, 1} = Report.apply("run-away", [%{"seq" => 1, "type" => "run.finished", "payload" => finished}])
      assert Task.await(task, 5_000) == {:exited, {:symphony_unreachable, "The run's host could not reach Symphony."}}
    end)
  end

  test "every run whose start its host declined for good is held, whichever decline came last; any other loss keeps its own cause" do
    {:ok, %{token: token}} = Infrastructure.mint_enrolment_token("pac_owned")
    {:ok, %{host: host}} = Infrastructure.enrol_host(token, %{name: "linux-vm", agent_version: "0.3.0"})
    HostDispatchDouble.place_on(host.id)
    why = "this host has no runner cache"

    first = start_run(issue("TP-FIRST", "In Progress"), "run-first")
    assert_receive {:host_dispatched, "run-first", _ticket, :implementation, _spec}, 5_000
    second = start_run(issue("TP-SECOND", "In Progress"), "run-second")
    assert_receive {:host_dispatched, "run-second", _ticket, :implementation, _spec}, 5_000
    {:ok, first_command} = CommandStream.send(host.id, %{type: "run.start", run_id: "run-first"})
    {:ok, second_command} = CommandStream.send(host.id, %{type: "run.start", run_id: "run-second"})

    capture_log(fn ->
      # Both declined for good, one after the other: the second's refusal replaces the first's.
      assert {:ok, _command} = Control.decline(host.id, first_command, why, {:permanent, "2026-12-08T10:00:00Z"})
      assert {:ok, _command} = Control.decline(host.id, second_command, why, {:permanent, "2026-12-08T10:00:00Z"})
      assert Task.await(first, 5_000) == {:exited, {:shutdown, {:host_held, {:start_refused, "linux-vm", why}}}}
      assert Task.await(second, 5_000) == {:exited, {:shutdown, {:host_held, {:start_refused, "linux-vm", why}}}}
    end)

    # While the host refuses runs, a run lost to a transient decline, or whose runner is gone
    # mid-run, ends with its own cause: its ticket's gate holds it, not its run's end.
    third = start_run(issue("TP-THIRD", "In Progress"), "run-third")
    assert_receive {:host_dispatched, "run-third", _ticket, :implementation, _spec}, 5_000
    {:ok, third_command} = CommandStream.send(host.id, %{type: "run.start", run_id: "run-third"})

    capture_log(fn ->
      assert {:ok, _command} = Control.decline(host.id, third_command, "secret DATABASE_URL: not found")
      assert {:raised, %RunFailedError{message: message}} = Task.await(third, 5_000)
      assert message =~ "host_run_ended"
      assert message =~ "secret DATABASE_URL: not found"
    end)

    fourth = start_run(issue("TP-FOURTH", "In Progress"), "run-fourth")
    assert_receive {:host_dispatched, "run-fourth", _ticket, :implementation, _spec}, 5_000

    capture_log(fn ->
      assert {:ok, _applied} = Report.lost("run-fourth", "The runner of run run-fourth on host linux-vm is gone.")
      assert {:raised, %RunFailedError{message: message}} = Task.await(fourth, 5_000)
      assert message =~ "The runner of run run-fourth on host linux-vm is gone."
    end)
  end

  test "a run its host had no place left for is held as a full host holds it, its ticket free to go elsewhere" do
    {:ok, %{token: token}} = Infrastructure.mint_enrolment_token("pac_owned")
    {:ok, %{host: host}} = Infrastructure.enrol_host(token, %{name: "linux-vm", agent_version: "0.3.0"})
    HostDispatchDouble.place_on(host.id)
    issue = issue("TP-FULL", "In Progress")

    task = start_run(issue, "run-full")
    assert_receive {:host_dispatched, "run-full", ticket, :implementation, _spec}, 5_000
    {:ok, _event} = TicketEvents.record(ticket.repo_key, ticket.issue_id, "run.dispatched", %{run_id: "run-full", host_id: host.id, kind: "implementation"}, run_id: "run-full")
    assert %{run_id: "run-full"} = Placement.sandbox(ticket.issue_id)
    {:ok, command_id} = CommandStream.send(host.id, %{type: "run.start", run_id: "run-full"})

    capture_log(fn ->
      assert {:ok, _command} = Control.decline(host.id, command_id, "the host has no place left: it holds 4 of the 4 tickets it takes", :full)
      assert Task.await(task, 5_000) == {:exited, {:shutdown, {:host_held, :no_free_slot}}}
    end)

    assert RunStore.get_run_spec("run-full") == nil
    assert Placement.sandbox(ticket.issue_id) == nil
    # Declined again late, there is no run to end.
    assert RunnerLoss.start_declined(host.id, "run-full", "late", :full) == :ok
  end

  test "a run whose start was declined for good, on a host that takes runs again since, ends lost" do
    {:ok, %{token: token}} = Infrastructure.mint_enrolment_token("pac_owned")
    {:ok, %{host: host}} = Infrastructure.enrol_host(token, %{name: "linux-vm", agent_version: "0.3.0"})
    HostDispatchDouble.place_on(host.id)

    task = start_run(issue("TP-LIFTED", "In Progress"), "run-lifted")
    assert_receive {:host_dispatched, "run-lifted", _ticket, :implementation, _spec}, 5_000

    capture_log(fn ->
      assert {:ok, _applied} = Report.lost("run-lifted", "Host linux-vm did not start run run-lifted: no runner cache", start_refused: true)
      assert {:raised, %RunFailedError{message: message}} = Task.await(task, 5_000)
      assert message =~ "host_run_ended"
      assert message =~ "no runner cache"
    end)
  end

  test "a run another run's transient decline lost, or a dispatch the gate holds, is as before" do
    {:ok, %{token: token}} = Infrastructure.mint_enrolment_token("pac_owned")
    {:ok, %{host: host}} = Infrastructure.enrol_host(token, %{name: "linux-vm", agent_version: "0.3.0"})
    HostDispatchDouble.place_on(host.id)

    task = start_run(issue("TP-TRANSIENT", "In Progress"), "run-transient")
    assert_receive {:host_dispatched, "run-transient", _ticket, :implementation, _spec}, 5_000
    {:ok, command_id} = CommandStream.send(host.id, %{type: "run.start", run_id: "run-transient"})

    capture_log(fn ->
      assert {:ok, _command} = Control.decline(host.id, command_id, "secret DATABASE_URL: not found")
      assert {:raised, %RunFailedError{message: message}} = Task.await(task, 5_000)
      assert message =~ "host_run_ended"
    end)

    HostDispatchDouble.answer({:held, :no_free_slot})
    task = start_run(issue("TP-FULL", "In Progress"), "run-full")

    capture_log(fn ->
      assert Task.await(task, 5_000) == {:exited, {:shutdown, {:host_held, :no_free_slot}}}
    end)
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

  test "a run on a host taken back after Symphony's restart is waited on again, and its task ends as a run's does" do
    issue = issue("TP-BACK", "In Progress")
    ticket = %{repo_key: "default", issue_id: issue.id, identifier: issue.identifier}

    resume = fn run_id ->
      :ok = RunStore.put_run_spec(run_id, %{run_id: run_id, host_id: "host-1", kind: "implementation", ticket: ticket})
      kept = Enum.find(HostRun.kept(), &(&1.run_id == run_id))

      task =
        Task.async(fn ->
          try do
            AgentRunner.resume_on_host(issue, nil, kept)
          catch
            :exit, reason -> {:exited, reason}
            :error, error -> {:raised, error}
          end
        end)

      eventually(fn -> HostRun.awaited?(run_id) end)
      task
    end

    task = resume.("run-back-decided")
    :ok = HostRun.notify_end("run-back-decided", :decided)
    assert Task.await(task, 5_000) == :ok

    capture_log(fn ->
      task = resume.("run-back-lost")
      :ok = HostRun.notify_end("run-back-lost", {:ended, "lost", "The runner is gone"})
      assert {:raised, %RunFailedError{message: message}} = Task.await(task, 5_000)
      assert message =~ "host_run_ended"
    end)
  end
end
