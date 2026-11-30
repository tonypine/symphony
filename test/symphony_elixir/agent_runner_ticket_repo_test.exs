defmodule SymphonyElixir.AgentRunnerTicketRepoTest do
  use SymphonyElixir.TestSupport

  defmodule UnreachableAgent do
    def start_session(_workspace, _opts), do: raise("a run without its ticket's repository must not start a session")
    def run_turn(_session, _prompt, _issue, _opts), do: raise("a run without its ticket's repository must not take a turn")
  end

  test "a run whose ticket's record names no repository, or one not configured, fails with that error and never takes its options', its issue's or the default repository (TP-1708)" do
    unrecorded = "issue-runner-no-record-#{System.unique_integer([:positive])}"
    unconfigured = "issue-runner-unconfigured-#{System.unique_integer([:positive])}"
    :ok = put_ticket_record(unconfigured, "runner-unconfigured-repo")
    default = Config.repo_key!()

    run = fn issue_id ->
      issue = %Issue{id: issue_id, identifier: "MT-REPO", title: "No repository", state: "In Progress", repo_key: default}
      AgentRunner.run(issue, nil, repo_key: default, agent_module: UnreachableAgent)
    end

    log =
      capture_log(fn ->
        assert_raise RuntimeError, ~r/\{:ticket_repo, \{:ticket_has_no_repo, "#{unrecorded}"\}\}/, fn -> run.(unrecorded) end
        assert_raise RuntimeError, ~r/\{:ticket_repo, \{:repo_not_configured, "runner-unconfigured-repo"\}\}/, fn -> run.(unconfigured) end
      end)

    assert log =~ "could not resolve the repository of its ticket issue_id=\"#{unrecorded}\""
    assert log =~ "could not resolve the repository of its ticket issue_id=\"#{unconfigured}\""
    assert RunStore.get_ticket_state(unrecorded) == nil
    assert RunStore.ticket_repo_key(unconfigured) == "runner-unconfigured-repo"
  end
end
