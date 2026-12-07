defmodule SymphonyElixir.RemoteRuns.FinishedRunTest do
  # What Symphony decides once a remote run ends (SymphonyElixir.RemoteRuns.FinishedRun): the
  # scenarios of the in-app run's progress tests (agent_runner_progress_*_test.exs), each driven by
  # the run's `run.finished` report and the clone's facts it carries, with the same outcome.
  use SymphonyElixir.TestSupport
  import SymphonyElixir.AgentRunnerProgressSupport

  alias SymphonyElixir.{Handoff, Pauses, Questions, RunStore, TicketEvents}
  alias SymphonyElixir.AgentRunnerProgressSupport.ProgressGitHub
  alias SymphonyElixir.RemoteRuns.{FinishedRun, Report}

  @pr_url "https://github.com/example/repo/pull/337"
  @pending_checks [%{name: "backend-ci", status: "IN_PROGRESS", conclusion: nil}]
  @green_checks [%{name: "backend-ci", status: "COMPLETED", conclusion: "SUCCESS"}]
  @red_checks [%{name: "backend-ci", status: "COMPLETED", conclusion: "FAILURE"}]

  setup do
    Application.put_env(:symphony_elixir, :progress_agent_recipient, self())
    Application.put_env(:symphony_elixir, :memory_tracker_recipient, self())
    Application.put_env(:symphony_elixir, :progress_pr_head_result, {:ok, %{commit_sha: "sha-rework", checks: []}})
    RunStore.delete_ticket_state("issue-progress")

    on_exit(fn ->
      RunStore.delete_ticket_state("issue-progress")

      for key <- [:progress_agent_recipient, :progress_pr_head_result, :memory_tracker_update_issue_state_result, :memory_tracker_create_comment_result] do
        Application.delete_env(:symphony_elixir, key)
      end
    end)

    :ok
  end

  defp pr_head(sha, checks \\ []), do: Application.put_env(:symphony_elixir, :progress_pr_head_result, {:ok, %{commit_sha: sha, checks: checks}})

  describe "a Rework run" do
    test "whose new commits are the PR head moves to Code Review" do
      pr_head("sha-rework")

      assert finish_remote_run!("Rework", start_head: "sha-old", head: "sha-rework", handoff: "sha-rework") == :decided

      assert_received {:memory_tracker_state_update, "issue-progress", "Code Review"}
      assert_signal("handoff", %{to: "Code Review", reason: "after rework", head: "sha-rework", move: true})
      assert {"run.decided", %{result: "decided"}} = remote_decision()
    end

    test "whose head reached its PR past the tool hooks records the signal and moves to Code Review" do
      pr_head("sha-rework")

      assert finish_remote_run!("Rework", start_head: "sha-old", head: "sha-rework") == :decided

      assert_received {:memory_tracker_state_update, "issue-progress", "Code Review"}
      assert_handoff_recorded("sha-rework", "pushed_pr_head")
      assert RunStore.get_rework_base("default", "issue-progress") == nil
    end

    test "on a head that never moved, handed off by its handoff step, hands that head off (TP-1186)" do
      pr_head("sha-old")

      assert finish_remote_run!("Rework", start_head: "sha-old") == :decided

      assert_received {:memory_tracker_state_update, "issue-progress", "Code Review"}
      assert_handoff_recorded("sha-old", "machine_handoff")
    end

    test "with review comments pending emits nothing and moves nothing, in Rework or In Progress" do
      for state <- ["Rework", "In Progress"] do
        put_pending_review()
        pr_head("sha-new")

        finish_remote_run!(state, start_head: "sha-old", head: "sha-new")

        refute_received {:memory_tracker_state_update, "issue-progress", _state}
        refute Handoff.emitted?("default", "issue-progress", "sha-new")
      end
    end
  end

  describe "a run whose list ends on the handoff step" do
    test "moves the ticket and records the signal for the head it pushed" do
      pr_head("sha-new")

      assert finish_remote_run!("In Progress", start_head: "sha-old", head: "sha-new") == :decided

      assert_received {:memory_tracker_state_update, "issue-progress", "Code Review"}
      assert_signal("handoff", %{to: "Code Review", reason: "after its handoff step", head: "sha-new", move: true})
      assert_handoff_recorded("sha-new", "machine_handoff")
    end

    test "that left the PR on another head moves nothing and waits on GitHub" do
      pr_head("sha-old")

      assert finish_remote_run!("In Progress", start_head: "sha-old", head: "sha-new") == :awaiting

      refute_received {:memory_tracker_state_update, "issue-progress", _state}
      refute Handoff.emitted?("default", "issue-progress", "sha-new")
      assert {"run.awaiting", %{handed_off: true, head: "sha-new"}} = remote_decision()
    end

    test "whose move fails records the run's decision failed" do
      pr_head("sha-new")
      Application.put_env(:symphony_elixir, :memory_tracker_update_issue_state_result, {:error, :boom})

      log = capture_log(fn -> assert finish_remote_run!("In Progress", start_head: "sha-old", head: "sha-new") == :failed end)

      assert {"run.decided", %{result: "failed", error: error}} = remote_decision()
      assert error =~ "machine_handoff_failed"
      assert log =~ "could not decide the end of run"
    end

    test "a hold raised while the run ran keeps the ticket where it is" do
      pr_head("sha-new")
      {:ok, _pause} = Pauses.set({:ticket, "default", "issue-progress"}, Pauses.ticket_reason(:dependency, "TP-12"))

      assert finish_remote_run!("In Progress", start_head: "sha-old", head: "sha-new") == :decided

      refute_received {:memory_tracker_state_update, "issue-progress", _state}
    end
  end

  describe "a run that changed nothing" do
    test "on a ticket with no PR is parked in its phase with its question" do
      log = capture_log(fn -> assert finish_remote_run!("In Progress", start_head: "sha-same", pr_url: nil) == :decided end)

      refute_received {:memory_tracker_state_update, "issue-progress", _state}
      assert [%{options: [%{label: "Run it again"} | _]}] = Questions.open({:ticket, "default", "issue-progress"})
      assert {:ok, %{reasons: reasons}} = Pauses.get({:ticket, "default", "issue-progress"})
      assert Enum.any?(reasons, &match?(%{waits_on: %{condition: "idle_park"}}, &1))
      assert log =~ "Symphony has no open PR recorded for it, so CI on its head was not checked"
    end
  end

  test "a failed or stopped run is not decided: its work waits in the sandbox for the ticket's next run" do
    for outcome <- ["failed", "stopped"] do
      assert finish_remote_run!("In Progress", start_head: "sha-old", head: "sha-new", outcome: outcome) == :skipped
      refute_received {:memory_tracker_state_update, "issue-progress", _state}
    end
  end

  test "a run.finished applied for a run with a kept spec is decided in a task, from the spec's ticket and list" do
    run_id = "run-spec-#{System.unique_integer([:positive])}"
    write_workflow_file!(Workflow.workflow_file_path(), tracker_active_states: ["Todo", "In Progress", "Merging", "Rework"])
    on_ticket_record(%Issue{id: "issue-progress", identifier: "TP-337", state: "In Progress", repo_key: "default"})
    SymphonyElixir.TestSupport.put_ticket_phase("default", "issue-progress", "In Progress")
    :ok = RunStore.put_run(%{repo_key: "default", run_id: run_id, issue_id: "issue-progress", issue_identifier: "TP-337", started_at: DateTime.utc_now()})
    spec = %{run_id: run_id, ticket: %{repo_key: "default", issue_id: "issue-progress", identifier: "TP-337"}, steps: [%{id: "code"}, %{id: "handoff"}]}
    :ok = RunStore.put_run_spec(run_id, spec)

    payload = %{
      "run_id" => run_id,
      "outcome" => "passed",
      "head" => "sha-same",
      "workspace" => %{"start_head" => "sha-same", "head" => "sha-same", "clean" => true, "unpushed_commits" => 0, "took_base" => false}
    }

    capture_log(fn ->
      assert Report.apply(run_id, [%{"seq" => 1, "type" => "run.finished", "payload" => payload}]) == {:ok, 1}
      assert_eventually(fn -> match?([_], TicketEvents.query("issue-progress", types: ["run.decided"], limit: :all)) end)
    end)

    assert RunStore.get_run_spec(run_id) == nil
    assert [%{payload: %{result: "decided", run_id: ^run_id}}] = TicketEvents.query("issue-progress", types: ["run.decided"], limit: :all)
  end

  describe "a run waiting on GitHub" do
    test "is decided again when GitHub reports on its head, and once decided is not waiting any more" do
      pr_head("sha-old")
      assert finish_remote_run!("In Progress", start_head: "sha-old", head: "sha-new") == :awaiting
      assert [%{run_id: run_id}] = FinishedRun.awaiting()

      FinishedRun.redecide_head("sha-other", github: ProgressGitHub)
      refute_received {:memory_tracker_state_update, "issue-progress", _state}

      pr_head("sha-new")
      FinishedRun.redecide_head("sha-new", github: ProgressGitHub)

      assert_received {:memory_tracker_state_update, "issue-progress", "Code Review"}
      assert {"run.decided", %{result: "decided", run_id: ^run_id}} = remote_decision()
      assert FinishedRun.awaiting() == []
    end

    test "is decided again at startup" do
      pr_head("sha-old")
      assert finish_remote_run!("In Progress", start_head: "sha-old", head: "sha-new") == :awaiting

      pr_head("sha-new")
      FinishedRun.redecide_awaiting(github: ProgressGitHub)

      assert_received {:memory_tracker_state_update, "issue-progress", "Code Review"}
      assert FinishedRun.awaiting() == []
    end

    test "stops waiting once a newer run of the ticket is dispatched" do
      pr_head("sha-old")
      assert finish_remote_run!("In Progress", start_head: "sha-old", head: "sha-new") == :awaiting

      {:ok, _event} = TicketEvents.record("default", "issue-progress", "run.dispatched", %{run_id: "run-newer", host_id: "hst_1", kind: "implementation"}, run_id: "run-newer")

      assert FinishedRun.awaiting() == []
    end
  end

  defp put_pending_review do
    :ok =
      RunStore.put_pr_review(%{
        repo_key: "default",
        issue_id: "issue-progress",
        issue_identifier: "TP-337",
        pr_url: @pr_url,
        workspace_path: "/tmp",
        status: "rework_requested",
        pending_last_addressed_comment_id: "comment-337",
        pending_reviewer_comments: [%{id: "comment-337", kind: "inline_comment", author: "Reviewer", body: "Rename this."}],
        updated_at: ~U[2026-10-03 12:00:00Z]
      })
  end

  defp assert_eventually(check, tries \\ 100) do
    cond do
      check.() -> :ok
      tries == 0 -> flunk("never happened")
      true -> Process.sleep(20) && assert_eventually(check, tries - 1)
    end
  end

  # Keeps the module attributes the ported scenarios below share in use.
  def checks, do: {@pending_checks, @green_checks, @red_checks}
end
