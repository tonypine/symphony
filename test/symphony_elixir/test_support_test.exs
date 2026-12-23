defmodule SymphonyElixir.TestSupportTest do
  use SymphonyElixir.TestSupport

  describe "write_workflow_file!/2" do
    test "a rewrite of the same size within a second reads as the new file, even when a read puts the old entry back" do
      write_workflow_file!(Workflow.workflow_file_path(), pr_review_mode: "polling")
      symphony = Path.expand(Workflow.symphony_file_path())
      assert {:ok, %{pr_review: %{auto_reply: false}}} = Config.settings()
      old_entry = :persistent_term.get({Cache, :symphony, symphony})
      old_size = File.stat!(symphony).size

      # `reply_after_addressing: null` becomes `true`: the same size.
      write_workflow_file!(Workflow.workflow_file_path(), pr_review_mode: "polling", pr_review_auto_reply: true)
      assert File.stat!(symphony).size == old_size

      # A read that loaded the old file before the rewrite puts its entry back after the helper.
      put_cache_entry!(old_entry)
      assert {:ok, %{pr_review: %{auto_reply: true}}} = Config.settings()
    end

    test "a rejected rewrite reads as an error once the cache is settled, even after a read put the old entry back" do
      symphony = Path.expand(Workflow.symphony_file_path())
      assert {:ok, _settings} = Config.settings()
      old_entry = :persistent_term.get({Cache, :symphony, symphony})

      write_workflow_file!(Workflow.workflow_file_path(), github: %{webhooks: %{silence_alert_minutes: 0}})

      # A read that loaded the old file before the rewrite puts its entry back after the clear.
      put_cache_entry!(old_entry)
      assert :ok = SymphonyElixir.TestSupport.settle_config_cache!([Workflow.workflow_file_path(), symphony])
      assert {:error, _reason} = Config.settings()
    end

    test "a rejected rewrite reads as an error once the cache is settled, even after a read put a stale entry back" do
      symphony = Path.expand(Workflow.symphony_file_path())
      assert {:ok, _settings} = Config.settings()
      old_entry = :persistent_term.get({Cache, :symphony, symphony})

      write_workflow_file!(Workflow.workflow_file_path(), github: %{webhooks: %{silence_alert_minutes: 0}})

      # A read that began before the rewrite found the new file rejected and kept the old value.
      %File.Stat{mtime: mtime, size: size, type: type} = File.stat!(symphony, time: :posix)
      put_cache_entry!(%{old_entry | stale?: true, failed_stamp: {mtime, size, type}})
      assert :ok = SymphonyElixir.TestSupport.settle_config_cache!([Workflow.workflow_file_path(), symphony])
      assert {:error, _reason} = Config.settings()
    end
  end

  describe "stop_verification_port_pool/0" do
    # SY-98: stopped directly, the app's own pool was restarted, and two tests' worth of restarts
    # stopped the app's supervisor, the TaskSupervisor with it, under a later test.
    test "stops the app's own pool through its supervisor, so it is not restarted and counts no restart" do
      alias SymphonyElixir.Verification.PortPool

      supervisor = Process.whereis(SymphonyElixir.Supervisor)

      on_exit(fn ->
        with app when is_pid(app) <- Process.whereis(SymphonyElixir.Supervisor) do
          Supervisor.terminate_child(app, PortPool)
          Supervisor.delete_child(app, PortPool)
        end
      end)

      for _stop <- 1..4 do
        {:ok, pid} =
          case Supervisor.start_child(supervisor, PortPool) do
            {:error, :already_present} -> Supervisor.restart_child(supervisor, PortPool)
            started -> started
          end

        ref = Process.monitor(pid)
        assert :ok = stop_verification_port_pool()
        assert_receive {:DOWN, ^ref, :process, ^pid, _reason}
        children = Supervisor.which_children(supervisor)
        assert {PortPool, :undefined, :worker, _modules} = List.keyfind(children, PortPool, 0)
      end

      assert Process.whereis(SymphonyElixir.Supervisor) == supervisor
    end
  end

  describe "stop_leftover_work/0" do
    test "stops a task left under the shared task supervisor" do
      {:ok, pid} = Task.Supervisor.start_child(SymphonyElixir.TaskSupervisor, fn -> Process.sleep(:infinity) end)
      ref = Process.monitor(pid)

      assert :ok = SymphonyElixir.TestSupport.stop_leftover_work()

      assert_received {:DOWN, ^ref, :process, ^pid, _reason}
      assert Task.Supervisor.children(SymphonyElixir.TaskSupervisor) == []
    end

    test "lets a task that ends within the grace period finish" do
      test_pid = self()

      Task.Supervisor.start_child(SymphonyElixir.TaskSupervisor, fn ->
        Process.sleep(50)
        send(test_pid, :finished)
      end)

      assert :ok = SymphonyElixir.TestSupport.stop_leftover_work()
      assert_received :finished
    end

    test "starts WorkspaceCleanup again empty when a removal is still running" do
      test_root = Path.join(System.tmp_dir!(), "symphony-test-support-cleanup-#{System.unique_integer([:positive])}")
      hook_log = Path.join(test_root, "hooks.log")
      File.mkdir_p!(Path.join([test_root, "workspaces", "default", "S-1"]))
      on_exit(fn -> File.rm_rf(test_root) end)

      write_workflow_file!(Workflow.workflow_file_path(),
        workspace_root: Path.join(test_root, "workspaces"),
        hook_before_remove: """
        echo remove-started >> #{hook_log}
        sleep 30
        echo remove-finished >> #{hook_log}
        """
      )

      cleanup = Process.whereis(WorkspaceCleanup)
      assert :ok = WorkspaceCleanup.remove(%{id: "issue-1", identifier: "S-1", remove_reason: :terminal}, nil)
      # S-2 has no workspace: a restart's removal of it runs no hook (a terminal one would run it too).
      assert :ok = WorkspaceCleanup.remove(%{id: "issue-2", identifier: "S-2", remove_reason: :restart}, nil)
      wait_until(fn -> File.exists?(hook_log) end)

      assert :ok = SymphonyElixir.TestSupport.stop_leftover_work()

      restarted = Process.whereis(WorkspaceCleanup)
      assert is_pid(restarted) and restarted != cleanup
      assert %{running: running, queue: []} = :sys.get_state(restarted)
      assert running == %{}
      assert :ok = WorkspaceCleanup.await("S-1")
      assert File.read!(hook_log) == "remove-started\n"
    end

    test "leaves an idle WorkspaceCleanup running" do
      cleanup = Process.whereis(WorkspaceCleanup)
      {:ok, _pid} = Task.Supervisor.start_child(SymphonyElixir.TaskSupervisor, fn -> Process.sleep(:infinity) end)

      assert :ok = SymphonyElixir.TestSupport.stop_leftover_work()
      assert Process.whereis(WorkspaceCleanup) == cleanup
    end
  end

  defp wait_until(fun, attempts \\ 200) do
    cond do
      fun.() ->
        :ok

      attempts == 0 ->
        flunk("condition not met in time")

      true ->
        Process.sleep(25)
        wait_until(fun, attempts - 1)
    end
  end

  defp put_cache_entry!(%{kind: kind, path: path} = entry) do
    key = {Cache, kind, path}
    :persistent_term.put(key, entry)
    :persistent_term.put({Cache, :index}, MapSet.put(:persistent_term.get({Cache, :index}, MapSet.new()), key))
  end
end
