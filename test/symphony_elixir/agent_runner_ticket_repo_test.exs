defmodule SymphonyElixir.AgentRunnerTicketRepoTest do
  use SymphonyElixir.TestSupport

  alias SymphonyElixir.AgentTools.TicketRepo
  alias SymphonyElixir.Codex.DynamicTool
  alias SymphonyElixir.PrRun

  defmodule UnreachableAgent do
    def start_session(_workspace, _opts), do: raise("a run without its ticket's repository must not start a session")
    def run_turn(_session, _prompt, _issue, _opts), do: raise("a run without its ticket's repository must not take a turn")
  end

  defmodule PrRunAgent do
    # Reports the workspace it starts in and, in its one turn, what the run's ticket_repo tool answers.
    def start_session(workspace, _opts) do
      send(Application.fetch_env!(:symphony_elixir, :pr_run_agent_recipient), {:pr_run_session, workspace})
      {:ok, %{}}
    end

    def run_turn(_session, _prompt, issue, _opts) do
      response = DynamicTool.execute("ticket_repo", %{}, issue: issue)
      send(Application.fetch_env!(:symphony_elixir, :pr_run_agent_recipient), {:pr_run_tool, response})
      {:ok, %{session_id: "pr-run-session"}}
    end

    def stop_session(_session), do: :ok
  end

  test "a pull request's run, which has no ticket record, starts under the repository its dispatch names and its tools resolve the same one (TP-1708)" do
    path = Workflow.workflow_file_path()
    root = Path.join(System.tmp_dir!(), "symphony-pr-run-repo-#{System.unique_integer([:positive])}")
    other = Path.join(root, "other")
    workspace = Path.join(root, "workspaces/PR-7")
    File.mkdir_p!(other)
    File.mkdir_p!(workspace)
    {_output, 0} = System.cmd("git", ["init", "-q", other])
    {_output, 0} = System.cmd("git", ["-C", other, "remote", "add", "origin", "https://github.com/acme/other.git"])
    File.cp!(path, Path.join(other, "WORKFLOW.md"))
    Application.put_env(:symphony_elixir, :pr_run_agent_recipient, self())

    on_exit(fn ->
      Application.delete_env(:symphony_elixir, :pr_run_agent_recipient)
      File.rm_rf(root)
    end)

    write_workflow_file!(path,
      workspace_root: Path.join(root, "workspaces"),
      max_turns: 1,
      repos: [
        %{"name" => "default", "path" => Path.dirname(path), "workflow" => Path.basename(path), "team" => "Test"},
        %{"name" => "other", "path" => other, "workflow" => "WORKFLOW.md", "team" => "Other", "workflow_source" => "local"}
      ]
    )

    pr_context = %{number: 7, url: "https://github.com/acme/other/pull/7", title: "Fix it", body: "", state: "OPEN", head_ref: "fix-it", base_ref: "main", intent: nil}

    issue = %Issue{
      id: PrRun.issue_id("other", 7),
      identifier: "PR-7",
      title: "Fix it",
      description: "",
      state: "In Progress",
      run_kind: :pr,
      pr_context: pr_context,
      workspace_branch: "fix-it"
    }

    assert RunStore.get_ticket_state(issue.id) == nil
    capture_log(fn -> AgentRunner.run(issue, nil, workspace_path: workspace, agent_module: PrRunAgent, prompt_mode: :pr, pr_context: pr_context) end)

    assert_received {:pr_run_session, ^workspace}
    assert_received {:pr_run_tool, %{"success" => true, "output" => output}}
    assert %{"key" => "other", "github_repository" => "acme/other"} = Jason.decode!(output)

    log =
      capture_log(fn ->
        assert {:error, {:repo_not_configured, "nope"}} = TicketRepo.resolve(%{issue_id: "pr:nope:1"})
        assert {:error, {:ticket_has_no_repo, "pr:other:x"}} = TicketRepo.resolve(%{issue_id: "pr:other:x"})
      end)

    assert log =~ "could not resolve the repository of its ticket issue_id=\"pr:nope:1\""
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
