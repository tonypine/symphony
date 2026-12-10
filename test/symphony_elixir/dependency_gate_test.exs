defmodule SymphonyElixir.DependencyGateTest do
  use SymphonyElixir.TestSupport

  alias SymphonyElixir.DependencyAudit
  alias SymphonyElixir.DependencyGate
  alias SymphonyElixir.HumanActions.PlainWords
  alias SymphonyElixir.RunStore
  alias SymphonyElixir.Tracker.Memory

  test "build/3 defaults the audit module and invalid gates allow by default" do
    gate = DependencyGate.build("/tmp/workspace", nil, nil)

    assert gate.audit_module == DependencyAudit
    assert DependencyGate.audit(:not_a_gate) == {:ok, []}

    assert DependencyGate.github_create_pull_request_tool?("github_create_pull_request")
    assert DependencyGate.github_create_pull_request_tool?("github.create_pull_request")
    refute DependencyGate.github_create_pull_request_tool?("github_create_pull_request_comment")
  end

  test "react_to_hold logs a hold that can't be set and continues" do
    write_workflow_file!(Workflow.workflow_file_path())
    Application.put_env(:symphony_elixir, :memory_tracker_create_comment_result, {:error, :rate_limited})

    issue = %Issue{
      id: "issue-dependency-gate-failure",
      identifier: "ACME-GATE-FAILURE",
      title: "Dependency gate failure",
      description: "Exercise tracker update failure branch",
      state: "In Progress"
    }

    :ok = put_ticket_record(issue.id)
    gate = DependencyGate.build("/tmp/workspace", issue, nil)

    assert capture_log(fn ->
             assert :ok = DependencyGate.react_to_hold(gate, [])
           end) =~ "Failed to hold dependency issue issue_id=issue-dependency-gate-failure on a Needs Decision hold"
  end

  test "pause/4 asks for the package changes in plain words, whatever the audit found" do
    Application.put_env(:symphony_elixir, :memory_tracker_recipient, self())
    issue = %{id: "issue-dependency-gate-words", identifier: "ACME-GATE-WORDS", state: "In Progress"}
    :ok = RunStore.clear()
    on_exit(fn -> RunStore.delete_ticket_state(issue.id) end)

    assert :ok = DependencyGate.pause(issue, {:hold, [%{package: "left_pad", reason: "new package"}]}, "repo-dep-words", tracker: Memory)
    assert_received {:memory_tracker_comment, "issue-dependency-gate-words", body}
    assert body =~ "## Decision needed: Approve the dependency changes on ACME-GATE-WORDS"
    assert body =~ "**If unanswered:** ACME-GATE-WORDS stays where it is and its pull request is not opened."
    assert body =~ "**Why recommended:**"
    assert PlainWords.tokens(body) == []

    # The second pause asks the same question, so it is the Question already open: no second comment, one event.
    assert :ok = DependencyGate.pause(issue, {:error, {:enoent, "/tmp/mix.lock"}}, "repo-dep-words", tracker: Memory)
    refute_received {:memory_tracker_comment, "issue-dependency-gate-words", _body}

    assert [{"question.asked", %{title: "Approve the dependency changes on ACME-GATE-WORDS"}}] =
             ticket_events("repo-dep-words", issue.id, ["question.asked", "decision.requested", "hold.set"])
  end

  test "pause/4 says an audit error in plain words" do
    Application.put_env(:symphony_elixir, :memory_tracker_recipient, self())
    issue = %{id: "issue-dependency-gate-error", identifier: "ACME-GATE-ERROR", state: "In Progress"}
    :ok = RunStore.clear()
    on_exit(fn -> RunStore.delete_ticket_state(issue.id) end)

    assert :ok = DependencyGate.pause(issue, {:error, {:enoent, "/tmp/mix.lock"}}, "repo-dep-error", tracker: Memory)
    assert_received {:memory_tracker_comment, "issue-dependency-gate-error", body}
    assert body =~ "## Decision needed: Approve the dependency changes on ACME-GATE-ERROR"
    assert PlainWords.tokens(body) == []
  end

  test "react_to_hold and react_to_audit_error never move a terminal issue" do
    write_workflow_file!(Workflow.workflow_file_path())
    Application.put_env(:symphony_elixir, :memory_tracker_recipient, self())

    issue = %Issue{
      id: "issue-dependency-gate-terminal",
      identifier: "ACME-GATE-TERMINAL",
      title: "Dependency gate terminal",
      state: "In Progress"
    }

    RunStore.delete_ticket_state("issue-dependency-gate-terminal")
    on_exit(fn -> RunStore.delete_ticket_state("issue-dependency-gate-terminal") end)

    # The gate's repository is the one the ticket's record belongs to, and its phase the one the gate reads.
    :ok = put_ticket_record(issue.id)
    :ok = RunStore.update_ticket_state(issue.id, %{issue_identifier: issue.identifier, phase: "Done"})
    gate = DependencyGate.build("/tmp/workspace", issue, nil)

    assert :ok = DependencyGate.react_to_hold(gate, [])
    assert :ok = DependencyGate.react_to_audit_error(gate, :boom)
    refute_received {:memory_tracker_state_update, "issue-dependency-gate-terminal", _state}

    :ok = RunStore.update_ticket_state(issue.id, %{phase: "In Progress"})

    assert :ok = DependencyGate.react_to_hold(gate, [])
    # The question is asked under the repository of the ticket's record, as the request's writer is given it.
    assert %{request: true} = SymphonyElixir.Questions.deciding({:ticket, "default", "issue-dependency-gate-terminal"})
    refute_received {:memory_tracker_state_update, "issue-dependency-gate-terminal", _state}

    assert [%{name: "decision requested", details: %{question: true, reason: "dependency_source_requires_approval"}}] =
             ticket_signals("issue-dependency-gate-terminal")
  end

  test "the hold signal lands under the repository of the ticket's record, never the issue copy's (TP-1708)" do
    write_workflow_file!(Workflow.workflow_file_path())
    Application.put_env(:symphony_elixir, :memory_tracker_recipient, self())

    issue = %Issue{id: "issue-dependency-gate-copy", identifier: "ACME-GATE-COPY", title: "Copy", state: "In Progress", repo_key: "repo-of-the-copy"}
    on_exit(fn -> RunStore.delete_ticket_state(issue.id) end)
    Application.put_env(:symphony_elixir, :memory_tracker_issues, [issue])
    :ok = put_ticket_record(issue.id, "default")

    gate = DependencyGate.build("/tmp/workspace", issue, nil)
    assert gate.repo_key == "default"

    assert :ok = DependencyGate.react_to_hold(gate, [])

    events = RunStore.list_ticket_events(issue.id, [])
    assert events != []
    assert Enum.all?(events, &(&1.repo_key == "default"))
    assert [%{name: "decision requested"}] = ticket_signals(issue.id)
  end

  test "a ticket whose record names no configured repository refuses the pull request, holds nothing and audits nothing (TP-1708)" do
    write_workflow_file!(Workflow.workflow_file_path())
    issue = %Issue{id: "issue-dependency-gate-no-repo", identifier: "ACME-GATE-NO-REPO", state: "In Progress", repo_key: "default"}
    RunStore.delete_ticket_state(issue.id)

    {gate, log} = with_log(fn -> DependencyGate.build("/tmp/workspace", issue, nil, dependency_audit_module: :never_called) end)
    assert log =~ "could not resolve the repository"
    assert gate.repo_key == nil

    assert {:refused, {:ticket_has_no_repo, "issue-dependency-gate-no-repo"}, failure} =
             DependencyGate.evaluate_pr_create_tool("github_create_pull_request", gate)

    assert failure["success"] == false
    assert failure["output"] =~ "ticket_repo_unresolved"
    assert DependencyGate.evaluate_pr_create_tool("linear_update_state", gate) == :allow
    assert DependencyGate.enforce_pr_create("github_create_pull_request", gate, "test") == {:blocked, failure}
    assert DependencyGate.enforce_pr_create("linear_update_state", gate, "test") == :allow
    assert RunStore.list_ticket_events(issue.id, []) == []
  end

  test "issue_terminal? reads the phase of the ticket's record and treats a missing record as active" do
    write_workflow_file!(Workflow.workflow_file_path())
    issue = %Issue{id: "issue-terminal-check", state: "In Progress"}
    RunStore.delete_ticket_state(issue.id)
    on_exit(fn -> RunStore.delete_ticket_state(issue.id) end)

    refute DependencyGate.issue_terminal?(issue)

    :ok = put_ticket_record(issue.id)
    refute DependencyGate.issue_terminal?(issue)

    :ok = RunStore.update_ticket_state(issue.id, %{phase: "In Progress"})
    refute DependencyGate.issue_terminal?(issue)

    :ok = RunStore.update_ticket_state(issue.id, %{phase: " done "})
    assert DependencyGate.issue_terminal?(issue)

    refute DependencyGate.issue_terminal?(nil)
  end

  test "workspace_missing? only reports local workspaces that are gone" do
    existing = System.tmp_dir!()
    missing = Path.join(existing, "symphony-missing-#{System.unique_integer([:positive])}")

    refute DependencyGate.workspace_missing?(existing, nil)
    assert DependencyGate.workspace_missing?(missing, nil)
    refute DependencyGate.workspace_missing?(missing, "worker-1")
    refute DependencyGate.workspace_missing?(nil, nil)
  end

  test "react_to_audit_error tolerates missing issue context" do
    gate = DependencyGate.build("/tmp/workspace", nil, nil)

    assert :ok = DependencyGate.react_to_audit_error(gate, :boom)
  end
end
