defmodule SymphonyElixir.RemoteRuns.FinishedRunReworkTest do
  # What Symphony decides once a remote Rework run that changed no code ends
  # (SymphonyElixir.RemoteRuns.FinishedRun): the rework answered its findings, the merge gate's open
  # checks, or the QA state check, so the ticket goes on to QA or Merging on the same head; else it
  # is handed off or parked as any run that changed nothing. The scenarios of the in-app run's
  # handoff tests (agent_runner_progress_handoff_test.exs), driven by the run's `run.finished`.
  use SymphonyElixir.TestSupport
  import SymphonyElixir.AgentRunnerProgressSupport

  alias SymphonyElixir.{
    Handoff,
    IdlePark,
    Pauses,
    Questions,
    RunStore,
    TicketChecks,
    TicketEvents,
    TicketPlan,
    TicketSignals
  }

  @env_keys [
    :progress_agent_recipient,
    :progress_pr_head_result,
    :memory_tracker_update_issue_state_result,
    :memory_tracker_create_comment_result
  ]

  setup do
    Application.put_env(:symphony_elixir, :progress_agent_recipient, self())
    Application.put_env(:symphony_elixir, :memory_tracker_recipient, self())
    pr_head("sha-rework")
    RunStore.delete_ticket_state("issue-progress")

    on_exit(fn ->
      RunStore.delete_ticket_state("issue-progress")
      Enum.each(@env_keys, &Application.delete_env(:symphony_elixir, &1))
    end)

    :ok
  end

  describe "a Rework that answers every finding without a code change (TP-1579)" do
    # The Rework came from QA failing the head Code Review approved.
    setup do
      :ok = put_verdict("default", "issue-progress", "code_review", "sha-rework", "approve", %{}, ~U[2026-11-21 03:00:00Z])
      :ok = put_verdict("default", "issue-progress", "qa", "sha-rework", "fail", %{}, ~U[2026-11-21 03:10:00Z])
      :ok
    end

    test "goes back to QA on the same head, without Code Review, a park or a question" do
      found!(:resolved)
      found!(:confirmed)

      assert finish_unchanged_rework!() == :decided

      assert_received {:memory_tracker_state_update, "issue-progress", "QA"}
      refute_received {:memory_tracker_state_update, _issue_id, "Code Review"}
      assert_signal("rework answered", %{to: "QA", head: "sha-rework", move: true})
      assert [%{payload: %{to: "QA", signal: "rework answered"}, head_sha: "sha-rework"} | _] = TicketEvents.query("issue-progress", types: ["phase.entered"])
      refute in_code_review?()
      refute idle_parked?()
      assert Questions.open({:ticket, "default", "issue-progress"}) == []
      assert RunStore.get_rework_base("default", "issue-progress") == nil
    end

    test "goes back to QA even when the run's handoff step pushed the unchanged head" do
      found!(:resolved)

      assert finish_remote_run!("Rework", start_head: "sha-rework", handoff: "sha-rework") == :decided

      assert_received {:memory_tracker_state_update, "issue-progress", "QA"}
      refute_received {:memory_tracker_state_update, _issue_id, "Code Review"}
    end

    test "with a finding still open, does not go to QA" do
      found!(:resolved)
      found!(:open)

      assert_not_answered()
    end

    test "with no finding at all, does not go to QA" do
      assert_not_answered()
    end

    test "with uncommitted edits in its clone, does not go to QA" do
      found!(:resolved)

      assert_not_answered(clean: false)
    end

    test "after Code Review requested changes on that head, does not go to QA" do
      found!(:resolved)
      :ok = put_verdict("default", "issue-progress", "code_review", "sha-rework", "request_changes", %{}, ~U[2026-11-21 03:20:00Z])

      assert_not_answered()
    end

    test "when Code Review approved the head again after QA's fail, does not go to QA" do
      found!(:resolved)
      :ok = put_verdict("default", "issue-progress", "code_review", "sha-rework", "approve", %{}, ~U[2026-11-21 03:20:00Z])

      assert_not_answered()
    end

    test "when QA's newest fail is on another head, does not go to QA" do
      found!(:resolved)
      :ok = put_verdict("default", "issue-progress", "qa", "sha-other", "fail", %{}, ~U[2026-11-21 03:30:00Z])

      assert_not_answered()
    end

    test "with the PR on another head, moves nothing and waits on GitHub" do
      found!(:resolved)
      pr_head("sha-other")

      capture_log(fn -> finish_unchanged_rework!() end)

      refute_received {:memory_tracker_state_update, _issue_id, _state}
      refute Enum.any?(ticket_signals("issue-progress"), &match?(%{details: %{to: "QA"}}, &1))
    end

    test "a run whose handoff step pushed its unchanged head with a finding open still goes to Code Review" do
      found!(:open)

      assert finish_remote_run!("Rework", start_head: "sha-rework", handoff: "sha-rework") == :decided

      assert_received {:memory_tracker_state_update, "issue-progress", "Code Review"}
      refute_received {:memory_tracker_state_update, _issue_id, "QA"}
    end

    test "a pending review comment keeps the run from QA" do
      found!(:resolved)
      put_pending_review()

      capture_log(fn -> finish_unchanged_rework!() end)

      refute_received {:memory_tracker_state_update, _issue_id, "QA"}
    end

    test "a rework that moved the head with a code change still goes to Code Review" do
      found!(:resolved)

      assert finish_remote_run!("Rework", start_head: "sha-old", head: "sha-rework", handoff: "sha-rework") == :decided

      assert_received {:memory_tracker_state_update, "issue-progress", "Code Review"}
      refute_received {:memory_tracker_state_update, _issue_id, "QA"}
      assert_signal("handoff", %{to: "Code Review", reason: "after rework", head: "sha-rework", move: true})
    end

    test "records the decision failed when its move to QA fails" do
      found!(:resolved)
      Application.put_env(:symphony_elixir, :memory_tracker_update_issue_state_result, {:error, :state_not_found})

      capture_log(fn -> assert finish_unchanged_rework!() == :failed end)

      assert {"run.decided", %{result: "failed", error: error}} = remote_decision()
      assert error == "Symphony could not decide what comes after the run. Symphony could not move the ticket to its next state."
    end
  end

  describe "a Rework a person answered the idle park's own question in (TP-1596)" do
    test "is parked again, never handed back" do
      {:ok, _event} = TicketEvents.record("default", "issue-progress", "phase.entered", %{to: "Rework", from: "Code Review"})
      ticket = {:ticket, "default", "issue-progress"}
      {:ok, question} = Questions.ask(ticket, IdlePark.hold_question_attrs("TP-1", "Rework", :changed_nothing))
      {:ok, _answered} = Questions.answer(ticket, question.id, SymphonyElixir.DispatchLoop.option_label(:unblock), by: Pauses.director())

      capture_log(fn -> finish_remote_run!("Rework", start_head: "sha-rework", handed_off: false) end)

      refute_received {:memory_tracker_state_update, _issue_id, "Code Review"}
      assert idle_parked?()
    end
  end

  describe "a Rework the merge gate sent back for open checks, proved with no code change (TP-1679)" do
    @held_plan %{
      reason: "Grooming",
      by: "grooming",
      shape: "single",
      layers: ["engine"],
      summary: "s",
      text: "t",
      checks: [
        %{id: "c1", kind: "qa", statement: "The usage windows show.", proof: "qa", action: "Open it", expect: "They show"}
      ],
      size: %{tokens: 1, runs: 1}
    }

    # QA passed the head Code Review approved, and the gate held it on c1, still open.
    setup do
      :ok = put_verdict("default", "issue-progress", "code_review", "sha-rework", "approve", %{}, ~U[2026-11-25 14:40:00Z])
      :ok = put_verdict("default", "issue-progress", "qa", "sha-rework", "pass", %{}, ~U[2026-11-25 14:53:04Z])
      {:ok, _plan} = TicketPlan.write("default", "issue-progress", @held_plan)
      held_by_gate!()
      :ok
    end

    test "goes to Merging on the same head, with no park and no question" do
      prove_c1!()

      assert finish_unchanged_rework!() == :decided

      assert_received {:memory_tracker_state_update, "issue-progress", "Merging"}
      refute_received {:memory_tracker_state_update, _issue_id, "Code Review"}
      assert_signal("rework answered", %{to: "Merging", head: "sha-rework", move: true})
      refute idle_parked?()
      assert Questions.open({:ticket, "default", "issue-progress"}) == []
    end

    test "goes to Merging from the run's handoff step too, ahead of Code Review" do
      prove_c1!()

      assert finish_remote_run!("Rework", start_head: "sha-rework") == :decided

      assert_received {:memory_tracker_state_update, "issue-progress", "Merging"}
      refute_received {:memory_tracker_state_update, _issue_id, "Code Review"}
    end

    test "with the check still open, is not moved to Merging" do
      capture_log(fn -> finish_unchanged_rework!() end)

      refute_received {:memory_tracker_state_update, _issue_id, "Merging"}
    end

    test "with a finding open, is not moved to Merging" do
      prove_c1!()
      {:ok, _finding} = TicketEvents.record("default", "issue-progress", "finding.recorded", %{class: "proof", severity: "major", description: "Broken."}, actor: {:agent, "run-qa", "qa"})

      capture_log(fn -> finish_unchanged_rework!() end)

      refute_received {:memory_tracker_state_update, _issue_id, "Merging"}
    end

    test "when the plan held the merge for another reason, is not moved to Merging" do
      prove_c1!()
      # The PR watcher's hold on a rewritten plan enters Rework under its own signal.
      :ok = TicketSignals.record("default", "issue-progress", "review verdict", %{outcome: "merge_held", to: "Rework", reason: "The plan changed."})

      capture_log(fn -> finish_unchanged_rework!() end)

      refute_received {:memory_tracker_state_update, _issue_id, "Merging"}
    end

    test "records the decision failed when its move to Merging fails" do
      prove_c1!()
      Application.put_env(:symphony_elixir, :memory_tracker_update_issue_state_result, {:error, :state_not_found})

      capture_log(fn -> assert finish_unchanged_rework!() == :failed end)

      assert {"run.decided", %{error: error}} = remote_decision()
      assert error == "Symphony could not decide what comes after the run. Symphony could not move the ticket to its next state."
    end
  end

  describe "a Rework Symphony's own QA state check sent back before QA, answered with no code change (TP-1679)" do
    # Code Review approved the head; the QA state check found a path the plan said the change adds.
    setup do
      :ok = put_verdict("default", "issue-progress", "code_review", "sha-rework", "approve", %{}, ~U[2020-01-01 00:00:00Z])
      :ok
    end

    test "goes on to QA on the same head, never parked for changing nothing" do
      qa_state_finding!("sha-rework")

      assert finish_unchanged_rework!() == :decided

      assert_received {:memory_tracker_state_update, "issue-progress", "QA"}
      assert_signal("rework answered", %{to: "QA", head: "sha-rework", move: true})
      refute idle_parked?()
      assert Questions.open({:ticket, "default", "issue-progress"}) == []
    end

    test "with the finding on another head, does not go to QA" do
      qa_state_finding!("sha-other")

      capture_log(fn -> finish_unchanged_rework!() end)

      refute_received {:memory_tracker_state_update, _issue_id, "QA"}
    end

    test "with a QA verdict since the approve, does not go to QA" do
      qa_state_finding!("sha-rework")
      :ok = put_verdict("default", "issue-progress", "qa", "sha-rework", "pass", %{}, ~U[2020-01-01 01:00:00Z])

      capture_log(fn -> finish_unchanged_rework!() end)

      refute_received {:memory_tracker_state_update, _issue_id, "QA"}
    end
  end

  describe "the idle park asks the Conductor first (TP-1679)" do
    test "a Conductor turn that moved the ticket keeps it from being parked, and no question is asked" do
      test = self()

      park_conductor = fn issue, repo_key, parking ->
        send(test, {:park_conductor, issue.id, repo_key, parking})
        :moved
      end

      runner_opts = [park_conductor: park_conductor]
      log = capture_log(fn -> assert finish_unchanged_rework!(runner_opts: runner_opts) == :decided end)

      assert log =~ "the Conductor's turn before the park routed it"
      assert_received {:park_conductor, "issue-progress", "default", %{stage: "Rework", head: "sha-rework"}}
      refute idle_parked?()
      assert Questions.open({:ticket, "default", "issue-progress"}) == []
    end

    test "a Conductor turn that has the stage run again ends the run undecided by a person, so the next one starts" do
      again = fn _issue, _repo_key, _parking -> :again end
      capture_log(fn -> assert finish_unchanged_rework!(runner_opts: [park_conductor: again]) == :decided end)

      refute idle_parked?()
      assert Questions.open({:ticket, "default", "issue-progress"}) == []
      refute_received {:memory_tracker_state_update, _issue_id, _state}
    end

    test "a Conductor turn that did not route it leaves the park as it was, with its question" do
      leave = fn _issue, _repo_key, _parking -> {:none, "Leave it."} end

      capture_log(fn -> finish_unchanged_rework!(runner_opts: [park_conductor: leave]) end)

      assert idle_parked?()
      assert [%{title: "TP-337 is paused in Rework" <> _why}] = Questions.open({:ticket, "default", "issue-progress"})
    end
  end

  describe "a Rework whose findings need no code change, after a blocked QA pass the Conductor routed (TP-1655)" do
    # QA could not judge the head Code Review approved (its drag steps were blocked), and the
    # Conductor waived the check and routed the ticket to Rework with a finding.
    setup do
      :ok = put_verdict("default", "issue-progress", "code_review", "sha-rework", "approve", %{}, ~U[2026-11-24 03:00:00Z])
      :ok = put_verdict("default", "issue-progress", "qa", "sha-rework", "blocked", %{}, ~U[2026-11-24 03:10:00Z])
      :ok
    end

    test "goes back to QA on the same head, with no hold and no question" do
      routed_finding!(true)

      assert finish_unchanged_rework!() == :decided

      assert_received {:memory_tracker_state_update, "issue-progress", "QA"}
      refute_received {:memory_tracker_state_update, _issue_id, "Code Review"}
      assert_signal("rework answered", %{to: "QA", head: "sha-rework", move: true})
      refute idle_parked?()
      assert Questions.open({:ticket, "default", "issue-progress"}) == []
    end

    test "goes back to QA from the run's handoff step, ahead of Code Review" do
      routed_finding!(true)

      assert finish_remote_run!("Rework", start_head: "sha-rework") == :decided

      assert_received {:memory_tracker_state_update, "issue-progress", "QA"}
      refute_received {:memory_tracker_state_update, _issue_id, "Code Review"}
      assert_signal("rework answered", %{to: "QA", head: "sha-rework", move: true})
      refute Handoff.emitted?("default", "issue-progress", "sha-rework")
      assert RunStore.get_rework_base("default", "issue-progress") == nil
    end

    test "a hold raised while the run ran keeps the ticket in Rework" do
      routed_finding!(true)
      {:ok, _pause} = Pauses.set({:ticket, "default", "issue-progress"}, Pauses.ticket_reason(:dependency, "TP-12"))

      assert finish_remote_run!("Rework", start_head: "sha-rework") == :decided

      refute_received {:memory_tracker_state_update, "issue-progress", _state}
    end

    test "with uncommitted edits left in its clone, hands off to Code Review as before" do
      routed_finding!(true)

      assert finish_remote_run!("Rework", start_head: "sha-rework", clean: false) == :decided

      assert_received {:memory_tracker_state_update, "issue-progress", "Code Review"}
      refute_received {:memory_tracker_state_update, _issue_id, "QA"}
    end

    test "with the finding still open, is parked for no progress, with its hold and its question" do
      routed_finding!(false)

      capture_log(fn -> finish_unchanged_rework!() end)

      refute_received {:memory_tracker_state_update, _issue_id, _state}
      assert idle_parked?()
      assert [%{title: "TP-337 is paused in Rework" <> _why}] = Questions.open({:ticket, "default", "issue-progress"})
    end

    test "after Code Review requested changes on that head, does not move to QA" do
      routed_finding!(true)
      :ok = put_verdict("default", "issue-progress", "code_review", "sha-rework", "request_changes", %{}, ~U[2026-11-24 03:20:00Z])

      capture_log(fn -> finish_unchanged_rework!() end)

      refute_received {:memory_tracker_state_update, _issue_id, "QA"}
    end
  end

  # A Rework run whose head never moved and whose list did not reach its handoff step.
  defp finish_unchanged_rework!(opts \\ []), do: finish_remote_run!("Rework", [start_head: "sha-rework", handed_off: false] ++ opts)

  # The run did not answer the Rework: it is not sent to QA, and, its list ended without a handoff, it
  # is parked as any run that changed nothing.
  defp assert_not_answered(facts \\ []) do
    capture_log(fn -> finish_unchanged_rework!(facts) end)

    refute_received {:memory_tracker_state_update, _issue_id, _state}
    assert idle_parked?()
  end

  # A finding QA recorded, and `resolved` when the rework recorded its fix (`:confirmed` once a QA
  # pass confirmed it too).
  defp found!(state) do
    {:ok, finding} =
      TicketEvents.record("default", "issue-progress", "finding.recorded", %{class: "proof", severity: "major", description: "No test named c2."}, actor: {:agent, "run-qa", "qa"})

    if state in [:resolved, :confirmed] do
      {:ok, resolution} =
        TicketEvents.record("default", "issue-progress", "finding.resolved", %{finding_id: finding.id, how: "Recorded the proof again"},
          actor: {:agent, "run-rw", "rework"},
          head_sha: "sha-rework"
        )

      if state == :confirmed do
        {:ok, _confirmed} = TicketEvents.record("default", "issue-progress", "finding.confirmed", %{finding_id: finding.id, resolution: resolution.id, head: "sha-rework"})
      end
    end

    finding
  end

  defp held_by_gate! do
    reason = "QA passed, but the plan's checks c1 are still open: the ticket does not merge until they are proved"
    :ok = TicketSignals.record("default", "issue-progress", "qa", %{signal: "merge_held", target: "Rework", reason: reason})
  end

  defp prove_c1!, do: {:ok, _proved} = TicketChecks.prove("default", "issue-progress", %{check_id: "c1", by: "qa"}, head_sha: "sha-rework")

  defp qa_state_finding!(head) do
    {:ok, finding} =
      TicketEvents.record(
        "default",
        "issue-progress",
        "finding.recorded",
        %{class: "qa_state", severity: "unrated", description: "QA check c14 is walked on state the head does not hold."},
        head_sha: head
      )

    {:ok, _resolution} =
      TicketEvents.record("default", "issue-progress", "finding.resolved", %{finding_id: finding.id, how: "No change needed: the plan names the wrong path."},
        actor: {:agent, "run-rw", "rework"},
        head_sha: "sha-rework"
      )
  end

  # The Conductor's finding, as QA records it for its route; ruled by the rework run to need no
  # change when `ruled?`.
  defp routed_finding!(ruled?) do
    {:ok, finding} =
      TicketEvents.record("default", "issue-progress", "finding.recorded", %{class: "unclassified", severity: "unrated", description: "The drag check was waived."}, actor: {:agent, "run-qa", "qa"})

    if ruled? do
      {:ok, _resolution} =
        TicketEvents.record("default", "issue-progress", "finding.resolved", %{finding_id: finding.id, how: "Needs no change: the Conductor waived the drag check."},
          actor: {:agent, "run-rw", "rework"},
          head_sha: "sha-rework"
        )
    end
  end

  defp in_code_review?, do: Enum.any?(ticket_signals("issue-progress"), &match?(%{details: %{to: "Code Review"}}, &1))

  defp idle_parked? do
    case Pauses.get({:ticket, "default", "issue-progress"}) do
      {:ok, %{reasons: reasons}} -> Enum.any?(reasons, &match?(%{waits_on: %{condition: "idle_park"}}, &1))
      _no_pause -> false
    end
  end

  defp put_pending_review do
    :ok =
      RunStore.put_pr_review(%{
        repo_key: "default",
        issue_id: "issue-progress",
        issue_identifier: "TP-337",
        pr_url: "https://github.com/example/repo/pull/337",
        workspace_path: "/tmp",
        status: "rework_requested",
        pending_last_addressed_comment_id: "comment-337",
        pending_reviewer_comments: [%{id: "comment-337", kind: "inline_comment", author: "Reviewer", body: "Rename this."}],
        updated_at: ~U[2026-10-03 12:00:00Z]
      })
  end

  defp pr_head(sha), do: Application.put_env(:symphony_elixir, :progress_pr_head_result, {:ok, %{commit_sha: sha, checks: []}})
end
