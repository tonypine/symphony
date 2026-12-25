defmodule SymphonyElixir.AgentTools.TicketRepoTest do
  use SymphonyElixir.TestSupport

  alias SymphonyElixir.AgentTools.TicketRepo
  alias SymphonyElixir.Codex.DynamicTool

  # Two repositories: the test's default one and `other`, a checkout whose origin is
  # github.com/acme/other, whose base branch is `develop` and whose WORKFLOW.md Symphony reads from
  # the checkout itself. A ticket belongs to `other` only through its record: no session, option or
  # ticket copy names it.
  setup do
    path = Workflow.workflow_file_path()
    other = Path.join(System.tmp_dir!(), "symphony-ticket-repo-other-#{System.unique_integer([:positive])}")
    File.mkdir_p!(other)
    {_output, 0} = System.cmd("git", ["init", "-q", other])
    {_output, 0} = System.cmd("git", ["-C", other, "remote", "add", "origin", "https://github.com/acme/other.git"])
    File.cp!(path, Path.join(other, "WORKFLOW.md"))
    on_exit(fn -> File.rm_rf(other) end)

    write_workflow_file!(path,
      repos: [
        %{"name" => "default", "path" => Path.dirname(path), "workflow" => Path.basename(path), "team" => "Test"},
        %{"name" => "other", "path" => other, "workflow" => "WORKFLOW.md", "team" => "Other", "base_branch" => "develop", "workflow_source" => "local"}
      ]
    )

    issue_id = "issue-ticket-repo-#{System.unique_integer([:positive])}"
    :ok = put_ticket_record(issue_id, "other")
    issue = %Issue{id: issue_id, identifier: "OT-1", title: "Other repo", state: "In Progress"}
    %{issue: issue, workflow: Path.join(other, "WORKFLOW.md")}
  end

  describe "the ticket_repo tool" do
    test "returns the key, GitHub repository, base branch and workflow source of the repository the ticket's record belongs to, with no repo argument (TP-1708)", ctx do
      response = DynamicTool.execute("ticket_repo", %{}, issue: ctx.issue)

      assert response["success"] == true

      assert Jason.decode!(response["output"]) == %{
               "key" => "other",
               "github_repository" => "acme/other",
               "base_branch" => "develop",
               "workflow" => %{"file" => ctx.workflow, "source" => "local", "read_from" => ctx.workflow}
             }

      refused = DynamicTool.execute("ticket_repo", %{"repo_key" => "default"}, issue: ctx.issue)
      assert refused["success"] == false
      assert "ticket_repo" in Enum.map(DynamicTool.tool_specs(nil), & &1["name"])
    end

    # A Conductor turn that answers a message runs in an empty folder: no checkout names a repository.
    test "the CI tools of a session with no checkout read the repository of its ticket", ctx do
      gh_runner = fn
        ["api", "repos/acme/other/actions/runs?per_page=10"], _opts -> {~s({"total_count": 0, "workflow_runs": []}), 0}
        ["api", "repos/acme/other/actions/runs/7"], _opts -> {~s({"id": 7, "html_url": "https://github.com/acme/other/actions/runs/7"}), 0}
        ["api", "repos/acme/other/actions/runs/7/attempts/1/jobs?per_page=100"], _opts -> {~s({"jobs": []}), 0}
      end

      opts = [issue_id: ctx.issue.id, tool_scope: :conductor, gh_runner: gh_runner]
      assert %{"repo" => "acme/other", "runs" => []} = Jason.decode!(DynamicTool.execute("github_ci_runs", %{}, opts)["output"])
      assert %{"error" => %{"code" => "no_failed_jobs"}} = Jason.decode!(DynamicTool.execute("github_ci_log", %{"run_id" => 7}, opts)["output"])

      unknown = DynamicTool.execute("github_ci_runs", %{}, Keyword.put(opts, :issue_id, "issue-with-no-record"))
      assert unknown["success"] == false
      assert unknown["output"] =~ "missing_github_origin_repo"
    end

    test "names the remote base branch a repository's workflow is read from by default" do
      :ok = put_ticket_record("issue-ticket-repo-default", "default")

      assert {:ok, %{"key" => "default", "base_branch" => "main", "workflow" => %{"source" => "ref", "read_from" => "origin/main"}}} =
               TicketRepo.attributes(%{issue_id: "issue-ticket-repo-default"})
    end

    test "is a logged error when the ticket's record names no repository, one not configured, or the session no ticket (TP-1708)" do
      :ok = put_ticket_record("issue-ticket-repo-unconfigured", "repo-unconfigured")

      log =
        capture_log(fn ->
          for {issue_id, reason} <- [
                {"issue-ticket-repo-unrecorded", "The run's ticket names no repository."},
                {"issue-ticket-repo-unconfigured", "The repository of the run's ticket is not set up in Symphony."}
              ] do
            response = DynamicTool.execute("ticket_repo", %{}, issue: %Issue{id: issue_id})
            assert response["success"] == false
            assert %{"error" => %{"reason" => "no_repo", "message" => message}} = Jason.decode!(response["output"])
            assert message == reason
          end

          response = DynamicTool.execute("ticket_repo", %{}, [])
          assert %{"error" => %{"reason" => "no_ticket"}} = Jason.decode!(response["output"])
          assert {:error, :missing_issue_id} = TicketRepo.resolve(%{})
          assert {:error, :missing_issue_id} = TicketRepo.issue_id(%{issue: "not a ticket"})
        end)

      assert log =~ "could not resolve the repository of its ticket issue_id=\"issue-ticket-repo-unrecorded\""
      assert log =~ "repo_not_configured"
      assert log =~ "issue_id=nil: :missing_issue_id"
    end
  end

  describe "the repository block of a run's prompt" do
    test "an implementation or a rework run carries it in the part every turn shares; other kinds do not (TP-1708)", ctx do
      for kind <- ["implementation", "rework"] do
        first = PromptBuilder.build_prompt(ctx.issue, run_kind: kind, step_runner: false, extra_prompt: "First turn.")
        later = PromptBuilder.build_prompt(ctx.issue, run_kind: kind, step_runner: false, extra_prompt: "A later turn, with the step's output.")
        shared = common_prefix(first, later)

        assert shared =~ "Repository (this ticket's, from Symphony's record; the `ticket_repo` tool reads the same):"
        assert shared =~ "- Repo key: `other`"
        assert shared =~ "- GitHub repository: `acme/other`"
        assert shared =~ "- Base branch: `develop`"
        assert shared =~ "- Workflow: `#{ctx.workflow}`, read from `#{ctx.workflow}`"

        # The default repository's attributes are stated nowhere.
        refute first =~ "Repo key: `default`"
        refute first =~ "origin/main"
      end

      for kind <- ["code_review", "qa", nil] do
        refute PromptBuilder.build_prompt(ctx.issue, run_kind: kind) =~ "Repository (this ticket's"
      end

      assert PromptBuilder.build_compact_prompt(ctx.issue, run_kind: "implementation") =~ "- GitHub repository: `acme/other`"
      refute PromptBuilder.build_compact_prompt(ctx.issue, run_kind: "qa") =~ "Repository (this ticket's"
    end

    test "a ticket whose record names no configured repository gets no block" do
      issue = %Issue{id: "issue-ticket-repo-none", identifier: "OT-2", title: "No record", state: "In Progress"}
      refute PromptBuilder.build_prompt(issue, run_kind: "implementation") =~ "Repository (this ticket's"
      assert PromptBuilder.repo_block(%{identifier: "OT-3"}, %{kind: "rework"}) == nil
    end
  end

  defp common_prefix(left, right) do
    left
    |> String.graphemes()
    |> Enum.zip(String.graphemes(right))
    |> Enum.take_while(fn {a, b} -> a == b end)
    |> Enum.map_join(fn {a, _b} -> a end)
  end
end
