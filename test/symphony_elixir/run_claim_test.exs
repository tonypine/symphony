defmodule SymphonyElixir.RunClaimTest do
  use SymphonyElixir.TestSupport

  alias SymphonyElixir.RunClaim

  setup do
    :ok = RunStore.clear()
    write_workflow_file!(Workflow.workflow_file_path(), agent_kind: "claude")
    Application.put_env(:symphony_elixir, :memory_tracker_recipient, self())
    :ok
  end

  defp issue(fields \\ []) do
    issue = struct(%Issue{id: "issue-claim", identifier: "TP-1", title: "Claim me", state: "Todo", repo_key: Config.repo_key!()}, fields)
    Application.put_env(:symphony_elixir, :memory_tracker_issues, [issue])
    issue
  end

  test "a Todo ticket moves to In Progress, the claim is recorded as a signal, and no comment is posted" do
    assert {:ok, %Issue{state: "In Progress"}} = RunClaim.ensure_in_progress(issue(state: " todo "), [])

    assert_received {:memory_tracker_state_update, "issue-claim", "In Progress"}
    refute_received {:memory_tracker_comment, _issue_id, _body}
    assert [%{name: "claim", details: %{from: " todo ", to: "In Progress"}}] = ticket_signals("issue-claim")
  end

  test "a ticket in another state, one with no id, and a pull request run are left as they are" do
    left = [
      {issue(state: "In Progress"), []},
      {issue(state: nil), []},
      {issue(id: nil), []},
      {issue(), [prompt_mode: :pr]},
      {issue(), [prompt_mode: "pr"]}
    ]

    for {issue, opts} <- left do
      assert RunClaim.ensure_in_progress(issue, opts) == {:ok, issue}
    end

    refute_received {:memory_tracker_state_update, _issue_id, _state}
  end

  test "a claim Linear can't take now stands on the record, so the run starts" do
    rate_limited = {:error, {:linear_rate_limited, 1_791_000_030_000}}
    Application.put_env(:symphony_elixir, :memory_tracker_update_issue_state_result, rate_limited)

    capture_log(fn -> assert {:ok, %Issue{state: "In Progress"}} = RunClaim.ensure_in_progress(issue(), []) end)

    assert %{phase: "In Progress", pending_projection: [%{type: :phase}]} = RunStore.get_ticket_state("issue-claim")
    assert [%{name: "claim"}] = ticket_signals("issue-claim")
  end

  test "a claim the guard refuses fails and records no signal" do
    Application.put_env(:symphony_elixir, :memory_tracker_update_issue_state_result, {:error, :state_not_found})

    assert RunClaim.ensure_in_progress(issue(), []) == {:error, {:run_claim_failed, :state_not_found}}
    assert ticket_signals("issue-claim") == []
  end
end
