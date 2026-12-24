defmodule SymphonyElixir.WorkflowRenderHoldTest do
  use SymphonyElixir.TestSupport

  import ExUnit.CaptureLog

  alias SymphonyElixir.Inbox.FromRecord
  alias SymphonyElixir.{Pauses, TicketEvents, WorkflowRenderHold}

  @repo_key "default"
  @fault %{error: "unknown variable `run.phase`"}

  setup do
    write_workflow!("Broken: {{ run.phase }}")
    :ok = RunStore.clear()
    on_exit(fn -> :ok = RunStore.clear() end)
  end

  describe "current_rendering/1" do
    test "is the same until the workflow or the running build is another" do
      rendering = WorkflowRenderHold.current_rendering(@repo_key)
      assert rendering =~ ~r/\A[0-9a-f]{16}\z/
      assert WorkflowRenderHold.current_rendering(@repo_key) == rendering

      write_workflow!("Fixed: {{ run.kind }}")
      refute WorkflowRenderHold.current_rendering(@repo_key) == rendering
    end

    test "is none for a repository whose workflow can't be read, or for no repository" do
      assert WorkflowRenderHold.current_rendering("unknown") == nil
      assert WorkflowRenderHold.current_rendering(nil) == nil
    end
  end

  describe "hold/3" do
    test "holds the ticket on the rendering that failed, with nothing asked of a person" do
      log = capture_log(fn -> assert hold("a") == :ok end)
      assert log =~ "Holding for the repository's WORKFLOW.md: issue_id=a"

      assert [reason] = reasons("a")
      assert %{kind: :environment, text: "The WORKFLOW.md of default can't be rendered: unknown variable `run.phase`", releasable: false} = reason
      assert reason.waits_on == %{condition: "workflow_render:" <> WorkflowRenderHold.current_rendering(@repo_key)}
      assert WorkflowRenderHold.reason?(reason)
      refute WorkflowRenderHold.reason?(%{reason | waits_on: %{condition: "usage_limit"}})
    end

    test "cuts a long fault to what a pause can say" do
      capture_log(fn -> assert WorkflowRenderHold.hold(@repo_key, %{id: "a"}, %{error: String.duplicate("x", 500)}) == :ok end)
      assert [%{text: text}] = reasons("a")
      assert String.length(text) == 300
    end

    test "a workflow fixed while the run was failing leaves no hold" do
      failed_on = WorkflowRenderHold.current_rendering(@repo_key)
      write_workflow!("Fixed: {{ run.kind }}")
      capture_log(fn -> assert WorkflowRenderHold.hold(@repo_key, %{id: "a"}, Map.put(@fault, :rendering, failed_on)) == :ok end)
      assert reasons("a") == []
    end

    test "is an error for no ticket, a workflow that can't be read, or a pause the store refuses" do
      assert WorkflowRenderHold.hold(nil, %{id: "a"}, @fault) == {:error, :no_ticket}
      assert WorkflowRenderHold.hold(@repo_key, nil, @fault) == {:error, :no_ticket}
      assert WorkflowRenderHold.hold("unknown", %{id: "a"}, @fault) == {:error, :workflow_unreadable}
      assert {:error, _reason} = WorkflowRenderHold.hold(" ", %{id: "a"}, Map.put(@fault, :rendering, "ab12"))
    end
  end

  describe "release" do
    test "the orchestrator's cycle keeps a hold on the same workflow and build, and releases one the build before an update left" do
      for id <- ["same", "updated"], do: :ok = put_ticket_record(id, @repo_key)
      Application.put_env(:symphony_elixir, :memory_tracker_issues, [ticket("same"), ticket("updated")])
      capture_log(fn -> assert hold("same") == :ok end)
      # A rendering of another build is another digest.
      {:ok, _pause} = Pauses.set({:ticket, @repo_key, "updated"}, %{kind: :environment, waits_on: %{condition: "workflow_render:0123456789abcdef"}, text: "Held"})

      repos = [%{name: @repo_key}]
      log = capture_log(fn -> Orchestrator.run_repo_poll_task_for_test(%Orchestrator.State{}, repos, 0) end)
      assert log =~ "Released from the WORKFLOW.md hold: issue_id=updated"
      assert reasons("updated") == []
      assert [_held] = reasons("same")
      assert WorkflowRenderHold.resolve([%Issue{id: nil}], @repo_key) == :ok
    end

    test "a changed workflow releases every ticket of the repository held on it, and only this hold" do
      capture_log(fn -> for id <- ["a", "b"], do: assert(hold(id) == :ok) end)
      {:ok, _pause} = Pauses.set({:ticket, @repo_key, "b"}, %{kind: :person, waits_on: %{action: "unblock"}, text: "Deploy freeze"})
      write_workflow!("Fixed: {{ run.kind }}")

      capture_log(fn -> assert WorkflowRenderHold.release_repo(@repo_key) == :ok end)
      assert reasons("a") == []
      assert [%{kind: :person}] = reasons("b")
    end

    test "tickets that can't be read are left to the next cycle" do
      log = capture_log(fn -> assert WorkflowRenderHold.release_repo(" ") == :ok end)
      assert log =~ "the next dispatch cycle releases them"
    end
  end

  describe "the orchestrator" do
    test "holds a run that ends on it, with no retry, no count toward the loop guard and no question" do
      :ok = put_ticket_record("held", @repo_key)
      reason = {:workflow_unrenderable, Map.put(@fault, :rendering, WorkflowRenderHold.current_rendering(@repo_key))}
      state = end_run!("held", reason, %{run_id: "run-held"})

      refute Map.has_key?(state.retry_attempts, "held")
      refute MapSet.member?(state.claimed, "held")
      assert [%{kind: :environment}] = reasons("held")
      assert [%{payload: %{counted: false, exit: exit}}] = TicketEvents.query("held", types: ["run.ended"])
      assert exit == "held: its repository's WORKFLOW.md can't be rendered (unknown variable `run.phase`)"
      record = RunStore.get_ticket_state("held")
      assert FromRecord.items([record], %{}) == []
    end

    test "a pull request's run, which has no ticket to hold, fails" do
      state = end_run!("pr:default:7", {:workflow_unrenderable, @fault}, %{run_kind: :pr})
      refute Map.has_key?(state.running, "pr:default:7")
      assert reasons("pr:default:7") == []
    end
  end

  # An orchestrator whose run on ticket `id` ends for `reason`: its state after that.
  defp end_run!(id, reason, entry) do
    Application.put_env(:symphony_elixir, :memory_tracker_issues, [])
    pid = start_supervised!({Orchestrator, name: Module.concat(__MODULE__, id)}, id: id)
    ref = make_ref()
    issue = ticket(id)
    running = %{pid: self(), ref: ref, repo_key: @repo_key, identifier: issue.identifier, issue: issue}
    running = Map.put(running, :started_at, DateTime.utc_now())
    :sys.replace_state(pid, &%{&1 | running: %{id => Map.merge(running, entry)}, claimed: MapSet.new([id]), retry_attempts: %{}})

    {state, _log} =
      with_log(fn ->
        send(pid, {:DOWN, ref, :process, self(), reason})
        :sys.get_state(pid)
      end)

    state
  end

  defp write_workflow!(prompt) do
    write_workflow_file!(Workflow.workflow_file_path(), prompt: prompt)
    Cache.clear()
  end

  defp hold(id), do: WorkflowRenderHold.hold(@repo_key, ticket(id), @fault)

  defp reasons(id) do
    case Pauses.get({:ticket, @repo_key, id}) do
      {:ok, %{reasons: reasons}} -> reasons
      {:ok, nil} -> []
    end
  end

  defp ticket(id), do: %Issue{id: id, identifier: "TP-" <> id, title: "Ticket", state: "In Progress", repo_key: @repo_key, labels: []}
end
