defmodule SymphonyElixir.RunClaimTest do
  use SymphonyElixir.TestSupport

  alias SymphonyElixir.RunClaim

  @rate_limited {:error, {:linear_rate_limited, 1_791_000_030_000}}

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

  test "a rate limit is waited out, and the wait is told to the run" do
    Application.put_env(:symphony_elixir, :memory_tracker_update_issue_state_result, [@rate_limited])
    parent = self()

    retry_opts = [
      now_ms_fun: fn -> 1_791_000_000_000 end,
      sleep_fun: &send(parent, {:slept, &1}),
      on_wait: fn _reason, delay_ms -> send(parent, {:waiting, delay_ms}) end
    ]

    capture_log(fn ->
      assert {:ok, %Issue{state: "In Progress"}} = RunClaim.ensure_in_progress(issue(), linear_retry_opts: retry_opts)
    end)

    assert_received {:waiting, 30_000}
    assert_received {:slept, 30_000}
    assert_received {:memory_tracker_state_update, "issue-claim", "In Progress"}
  end

  test "a move the tracker refuses fails the claim and records no signal" do
    Application.put_env(:symphony_elixir, :memory_tracker_update_issue_state_result, {:error, :boom})

    assert RunClaim.ensure_in_progress(issue(), []) == {:error, {:run_claim_failed, :boom}}
    assert ticket_signals("issue-claim") == []
  end
end
