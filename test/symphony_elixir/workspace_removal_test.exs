defmodule SymphonyElixir.WorkspaceRemovalTest do
  # Removing a workspace is an allow list (TP-1648): one place decides every removal, and a reason
  # outside the list is refused with nothing removed and nothing recorded.
  use SymphonyElixir.TestSupport

  alias SymphonyElixir.Infrastructure.CommandStream
  alias SymphonyElixir.{TicketEvents, WorkspaceRemoval}

  defmodule FakeWorkspace do
    def remove_issue_workspaces_checked(issue) do
      send(self(), {:remove_issue_workspaces, issue.identifier})
      :ok
    end

    def remove(path, worker_host) do
      send(self(), {:remove_path, path, worker_host})
      {:ok, [path]}
    end
  end

  @refused [:stop, :cleanup, :reclaim, true, false, nil, "terminal"]

  setup do
    workspace_root = Path.join(System.tmp_dir!(), "symphony-workspace-removal-#{System.unique_integer([:positive])}")
    write_workflow_file!(Workflow.workflow_file_path(), workspace_root: workspace_root)
    on_exit(fn -> File.rm_rf(workspace_root) end)
    %{workspace_root: workspace_root}
  end

  test "the allow list holds the ticket's end, Start over and the age collector's two sweeps" do
    assert WorkspaceRemoval.reasons() == [:terminal, :restart, :age_gc, :orphan]
    assert Enum.all?(WorkspaceRemoval.reasons(), &(WorkspaceRemoval.check(&1) == :ok))

    # The former stop reason, a boolean a caller might pass and any other value are refused.
    for reason <- @refused do
      assert {:error, {:removal_not_allowed, ^reason}} = WorkspaceRemoval.check(reason)
    end
  end

  test "a refused reason removes nothing and records nothing", %{workspace_root: root} do
    workspace = Path.join([root, "default", "MT-KEEP"])
    File.mkdir_p!(workspace)
    File.write!(Path.join(workspace, "uncommitted.txt"), "keep me\n")
    issue = %{id: "issue-keep", identifier: "MT-KEEP", repo_key: "default"}
    missing_server = Module.concat(__MODULE__, MissingServer)

    log =
      capture_log(fn ->
        for reason <- @refused do
          assert {:error, {:removal_not_allowed, ^reason}} = WorkspaceRemoval.remove(issue, nil, reason, missing_server)
          assert {:error, {:removal_not_allowed, ^reason}} = WorkspaceRemoval.remove_now(issue, reason, FakeWorkspace)

          assert {:error, {:removal_not_allowed, ^reason}} =
                   WorkspaceRemoval.remove_path(workspace, nil, reason, FakeWorkspace)

          # The default remover (SymphonyElixir.Workspace) is refused the same way, before it runs.
          assert {:error, {:removal_not_allowed, ^reason}} = WorkspaceRemoval.remove_now(issue, reason)
          assert {:error, {:removal_not_allowed, ^reason}} = WorkspaceRemoval.remove_path(workspace, nil, reason)
        end
      end)

    assert log =~ "Refused to remove the workspace of MT-KEEP: :stop is not a removal reason; keeping it"
    assert File.read!(Path.join(workspace, "uncommitted.txt")) == "keep me\n"
    refute_received {:remove_issue_workspaces, _identifier}
    refute_received {:remove_path, _path, _worker_host}
    assert TicketEvents.query("issue-keep", types: ["workspace.removed"]) == []
  end

  test "an allowed reason removes the workspace and records why on the ticket", %{workspace_root: root} do
    workspace = Path.join([root, "default", "MT-DONE"])
    File.mkdir_p!(workspace)
    issue = %{id: "issue-done", identifier: "MT-DONE", repo_key: "default", state: "Done"}

    # Without the cleanup server the removal runs inline, so it is done when the call returns.
    assert :ok = WorkspaceRemoval.remove(issue, nil, :terminal, Module.concat(__MODULE__, MissingServer))
    refute File.exists?(workspace)
    assert [%{payload: %{reason: "terminal"}}] = TicketEvents.query("issue-done", types: ["workspace.removed"])

    assert :ok = WorkspaceRemoval.remove_now(issue, :restart, FakeWorkspace)
    assert_received {:remove_issue_workspaces, "MT-DONE"}

    assert {:ok, [^workspace]} = WorkspaceRemoval.remove_path(workspace, "worker-01", :terminal, FakeWorkspace)
    assert_received {:remove_path, ^workspace, "worker-01"}
  end

  test "the ticket's end and Start over remove its sandbox from its host; the age collector's sweep does not" do
    host_id = "hst_removal_#{System.unique_integer([:positive])}"
    {:ok, _pending} = CommandStream.connect(host_id, nil)
    issue = %{id: "issue-sandbox", identifier: "MT-SANDBOX", repo_key: "default", state: "Done"}
    missing_server = Module.concat(__MODULE__, MissingServer)

    dispatched!(issue, "run-1", host_id)
    assert :ok = WorkspaceRemoval.remove_now(issue, :restart, FakeWorkspace)
    assert_receive {CommandStream, :command, %{type: "run.stop", run_id: "run-1"}}
    assert_receive {CommandStream, :command, %{type: "run.remove", run_id: "run-1"}}

    dispatched!(issue, "run-2", host_id)
    assert :ok = WorkspaceRemoval.remove(issue, nil, :age_gc, missing_server)
    refute_receive {CommandStream, :command, _command}

    # The ticket's end is read from its record: one whose record is open keeps its sandbox, whatever state it is handed
    # in (a state seen in the tracker that Symphony's record does not hold).
    assert :ok = WorkspaceRemoval.remove(issue, nil, :terminal, missing_server)
    refute_received {CommandStream, :command, _command}

    :ok = SymphonyElixir.TicketSignals.record_phase("default", "issue-sandbox", "Done")
    assert :ok = WorkspaceRemoval.remove(issue, nil, :terminal, missing_server)
    assert_receive {CommandStream, :command, %{type: "run.remove", run_id: "run-2"}}
    assert [%{payload: %{run_id: "run-1"}}, %{payload: %{run_id: "run-2"}}] = TicketEvents.query("issue-sandbox", types: ["run.removed"])
  end

  test "a sandbox that could not be removed is logged, and the ticket's folder is removed all the same" do
    issue = %{id: "issue-stuck", identifier: "MT-STUCK", repo_key: "default", state: "Done"}
    dispatched!(issue, "run-1", "hst_stuck")
    :ok = SymphonyElixir.TicketSignals.record_phase("default", "issue-stuck", "Done")
    table = :symphony_run_store_ticket_events
    on_exit(fn -> :mnesia.change_table_access_mode(table, :read_write) end)
    {:atomic, :ok} = :mnesia.change_table_access_mode(table, :read_only)

    log =
      capture_log(fn ->
        assert :ok = WorkspaceRemoval.remove(issue, nil, :terminal, Module.concat(__MODULE__, MissingServer))
        assert :ok = WorkspaceRemoval.remove(issue, nil, :restart, Module.concat(__MODULE__, MissingServer))
      end)

    {:atomic, :ok} = :mnesia.change_table_access_mode(table, :read_write)
    # The ticket's end hands its sandboxes to SandboxRemoval, which says what it could not remove.
    assert log =~ "The sandbox of issue-stuck on host hst_stuck was not removed run_id=run-1"
    # Start over removes them itself.
    assert log =~ "Couldn't remove the sandbox of MT-STUCK from its host"
  end

  test "a ticket that names no repository or id is warned about, and its folder is removed all the same" do
    no_repository = %{id: "issue-norepo", identifier: "MT-NOREPO", repo_key: nil, state: "Done"}
    no_id = %{id: nil, identifier: "MT-NOID", repo_key: "default", state: "Done"}

    for issue <- [no_repository, no_id] do
      log = capture_log(fn -> assert :ok = WorkspaceRemoval.remove(issue, nil, :terminal, Module.concat(__MODULE__, MissingServer)) end)

      assert log =~ "Sandbox removal skipped issue_id=#{inspect(issue.id)} issue_identifier=#{issue.identifier}"
    end

    log = capture_log(fn -> assert :ok = WorkspaceRemoval.remove(%{id: nil, identifier: "MT-AGE", repo_key: nil, state: "Done"}, nil, :age_gc, Module.concat(__MODULE__, MissingServer)) end)
    refute log =~ "Sandbox removal skipped"
  end

  defp dispatched!(issue, run_id, host_id) do
    {:ok, _event} = TicketEvents.record(issue.repo_key, issue.id, "run.dispatched", %{run_id: run_id, host_id: host_id, kind: "implementation"}, run_id: run_id)
  end

  # The run store a workspace's ticket is read from: the records the test put, and a read that fails
  # or raises.
  defmodule Store do
    def get_ticket_state("MT-RAISE"), do: raise("store down")
    def get_ticket_state("MT-DOWN"), do: {:error, :mnesia_down}
    def get_ticket_state(_issue_id), do: nil
    def list_all_ticket_states, do: Process.get(:records, [])
  end

  test "a workspace's ticket is ended, missing, open or unknown, and only the first two are removable" do
    Process.put(:records, [
      SymphonyElixir.TicketState.new("repo", "id-done", %{issue_identifier: "MT-DONE", phase: " done "}),
      SymphonyElixir.TicketState.new("repo", "id-open", %{issue_identifier: "MT-OPEN", phase: "In Progress"}),
      SymphonyElixir.TicketState.new("repo", "id-no-state", %{issue_identifier: "MT-NO-STATE"})
    ])

    opts = [store: Store, terminal_states: ["Done", "Canceled"]]

    assert WorkspaceRemoval.ticket_status("MT-DONE", opts) == :ended
    assert WorkspaceRemoval.ticket_status("MT-OPEN", opts) == :open
    assert WorkspaceRemoval.ticket_status("MT-NO-STATE", opts) == :open
    assert WorkspaceRemoval.ticket_status("MT-GONE", opts) == :missing
    assert WorkspaceRemoval.ticket_status("MT-DOWN", opts) == :unknown

    log = capture_log(fn -> assert WorkspaceRemoval.ticket_status("MT-RAISE", opts) == :unknown end)
    assert log =~ "Couldn't read the ticket of workspace MT-RAISE: store down; keeping the workspace"

    assert WorkspaceRemoval.removable_ticket?("MT-DONE", opts)
    assert WorkspaceRemoval.removable_ticket?("MT-GONE", opts)
    refute WorkspaceRemoval.removable_ticket?("MT-OPEN", opts)
    refute WorkspaceRemoval.removable_ticket?("MT-DOWN", opts)
  end

  test "without options the ticket is read from its record against the workflow's terminal states" do
    :ok =
      SymphonyElixir.RunStore.put_ticket_state(%{
        repo_key: Config.repo_key!(),
        issue_id: "issue-canceled",
        issue_identifier: "MT-CANCELED",
        phase: "Canceled"
      })

    assert WorkspaceRemoval.ticket_status("MT-CANCELED") == :ended
    assert WorkspaceRemoval.ticket_status("MT-NOWHERE") == :missing
    assert WorkspaceRemoval.removable_ticket?("MT-CANCELED")
  end

  test "ended_state? compares trimmed and case-insensitively, and a missing state never ended" do
    assert WorkspaceRemoval.ended_state?("CANCELED ", ["Done", "Canceled"])
    refute WorkspaceRemoval.ended_state?("Merging", ["Done", "Canceled"])
    refute WorkspaceRemoval.ended_state?(nil, ["Done"])
  end
end
