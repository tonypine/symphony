defmodule SymphonyElixir.RemoteRuns.ForwardedToolsTest do
  # A runner forwards the tools that need Symphony's state or credentials; each acts on the run's
  # own ticket, whatever the arguments name.
  use SymphonyElixir.TestSupport

  alias SymphonyElixir.{McpServer, TicketEvents}
  alias SymphonyElixir.RemoteRuns.ForwardedTools

  @issue_id "issue-1"
  @other_issue_id "issue-other"

  setup do
    :ok = RunStore.clear()
    on_exit(fn -> RunStore.clear() end)
    repo_key = Config.repo_key!()
    :ok = put_ticket_record(@issue_id, repo_key)
    :ok = put_ticket_record(@other_issue_id, repo_key)

    :ok =
      RunStore.put_run_spec("run-1", %{
        run_id: "run-1",
        kind: "implementation",
        ticket: %{repo_key: repo_key, issue_id: @issue_id, identifier: "SY-1"},
        repo: %{git_url: "unused", base_commit: "unused", branch: "auto/SY-1"},
        steps: [],
        host_id: "host-1"
      })

    %{repo_key: repo_key}
  end

  defp output(%{"content" => [%{"type" => "text", "text" => text}]}), do: Jason.decode!(text)

  test "linear with another ticket's id in its arguments still acts on the run's ticket" do
    test_pid = self()

    client = fn _query, variables, _opts ->
      send(test_pid, {:linear_called, variables})
      {:ok, %{"data" => %{"commentCreate" => %{"success" => true, "comment" => %{"id" => "c1", "body" => variables.body}}}}}
    end

    arguments = %{"body" => "Done", "issue_id" => @other_issue_id, "issueId" => @other_issue_id, "identifier" => "SY-2"}

    assert {:ok, %{"isError" => false}} = ForwardedTools.call("run-1", "linear_add_comment", arguments, linear_client: client)
    assert_received {:linear_called, %{issueId: @issue_id, body: "Done"}}
    refute_received {:linear_called, _variables}
  end

  test "the agent's ledger tool records on the run's ticket as the agent, never on the ticket the arguments name" do
    arguments = %{"type" => "note", "payload" => %{"text" => "The parser is fixed"}, "issue_id" => @other_issue_id, "ticket" => @other_issue_id}

    assert {:ok, %{"isError" => false} = result} = ForwardedTools.call("run-1", "ticket_record", arguments)
    assert %{"event" => %{"type" => "note"}} = output(result)

    assert [%{actor: actor, run_id: "run-1"}] = TicketEvents.query(@issue_id, types: ["note"])
    assert actor == %{kind: :agent, run_id: "run-1", run_kind: "implementation"}
    assert TicketEvents.query(@other_issue_id, types: ["note"]) == []
  end

  test "the ledger tool keeps today's writer rules: a type a run may not record is refused and nothing is written" do
    arguments = %{"type" => "verdict.recorded", "payload" => %{"kind" => "qa", "outcome" => "pass"}}

    assert {:ok, %{"isError" => true} = result} = ForwardedTools.call("run-1", "ticket_record", arguments)
    assert %{"error" => %{"reason" => "not_allowed"}} = output(result)
    assert TicketEvents.query(@issue_id, types: ["verdict.recorded"]) == []
  end

  test "ticket_repo reads the repository of the run's ticket", %{repo_key: repo_key} do
    assert {:ok, %{"isError" => false} = result} = ForwardedTools.call("run-1", "ticket_repo", %{})
    assert %{"key" => ^repo_key} = output(result)
  end

  test "a GitHub read targets the run's branch, and a push, fetch or sync is not forwarded" do
    test_pid = self()

    gh_runner = fn args, _opts ->
      send(test_pid, {:gh, args})
      {:ok, Jason.encode!(%{"number" => 7, "state" => "OPEN", "url" => "https://github.com/acme/app/pull/7"})}
    end

    # The repository's clone names its GitHub repository by its origin.
    repo = Path.join(System.tmp_dir!(), "forwarded-tools-#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf(repo) end)
    {_output, 0} = System.cmd("git", ["init", "-q", repo])
    {_output, 0} = System.cmd("git", ["-C", repo, "remote", "add", "origin", "https://github.com/acme/app.git"])
    write_workflow_file!(Workflow.workflow_file_path(), workspace_repo: repo)

    assert {:ok, %{"isError" => false}} = ForwardedTools.call("run-1", "github_get_pull_request", %{}, gh_runner: gh_runner)
    assert_received {:gh, ["pr", "view", "auto/SY-1", "--repo", "acme/app" | _rest]}

    for name <- ~w(github_push_branch github_sync_base github_fetch_origin) do
      assert ForwardedTools.call("run-1", name, %{}) == {:error, :not_forwarded}
    end
  end

  test "a forwarded pull request opens the run's branch into its repository's base, whatever head the arguments name" do
    test_pid = self()

    gh_runner = fn args, opts ->
      send(test_pid, {:gh, args, Keyword.get(opts, :cwd)})
      {:ok, "https://github.com/acme/app/pull/8\n"}
    end

    repo = Path.join(System.tmp_dir!(), "forwarded-tools-#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf(repo) end)
    {_output, 0} = System.cmd("git", ["init", "-q", repo])
    {_output, 0} = System.cmd("git", ["-C", repo, "remote", "add", "origin", "https://github.com/acme/app.git"])
    write_workflow_file!(Workflow.workflow_file_path(), workspace_repo: repo)

    arguments = %{"title" => "SY-1: Fix the parser", "body" => "Fixes the parser.", "draft" => false, "head" => "evil", "branch" => "evil", "base" => "evil"}

    assert {:ok, %{"isError" => false} = result} = ForwardedTools.call("run-1", "github_create_pull_request", arguments, gh_runner: gh_runner)
    assert %{"url" => "https://github.com/acme/app/pull/8", "head" => "auto/SY-1", "repo" => "acme/app"} = output(result)

    assert_received {:gh, ["pr", "create", "--repo", "acme/app", "--head", "auto/SY-1", "--base", "main", "--title", "SY-1: Fix the parser" | _rest] = args, cwd}
    refute "evil" in args
    assert {:ok, %{path: ^cwd}} = Config.repo(Config.repo_key!())
  end

  test "a run whose ticket's repository is not configured has no GitHub repository: a GitHub read refuses" do
    test_pid = self()

    :ok =
      RunStore.put_run_spec("run-2", %{
        run_id: "run-2",
        kind: "implementation",
        ticket: %{repo_key: "not-configured", issue_id: @issue_id, identifier: "SY-1"},
        repo: %{branch: "auto/SY-1"}
      })

    gh_runner = fn args, _opts -> send(test_pid, {:gh, args}) && {:ok, "{}"} end

    assert {:ok, %{"isError" => true}} = ForwardedTools.call("run-2", "github_get_pull_request", %{}, gh_runner: gh_runner)
    refute_received {:gh, _args}
  end

  test "a local tool, a tool in neither list and an unknown run are refused" do
    for name <- ["run_tests", "run_checks", "qa_screenshot", "qa_build", "review_verdict", "nope"] do
      assert ForwardedTools.call("run-1", name, %{}) == {:error, :not_forwarded}
    end

    assert ForwardedTools.call("run-unknown", "ticket_repo", %{}) == {:error, :unknown_run}
    assert ForwardedTools.call("run-1", "ticket_repo", ["not", "a", "map"]) == {:error, :invalid_arguments}
  end

  test "the tools split into local and forwarded, with no name in both" do
    local = McpServer.local_tool_names()
    forwarded = McpServer.forwarded_tool_names()

    assert ["run_checks", "run_tests" | _pictures] = local
    assert "qa_screenshot" in local
    assert Enum.all?(~w(linear_add_comment ticket_record ticket_events ticket_plan ticket_repo infrastructure_status code_search github_get_pull_request), &(&1 in forwarded))
    assert "github_create_pull_request" in forwarded
    refute Enum.any?(~w(github_push_branch github_fetch_origin github_sync_base linear_attach_file run_tests), &(&1 in forwarded))
    assert MapSet.disjoint?(MapSet.new(local), MapSet.new(forwarded))
  end
end
