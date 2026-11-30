defmodule SymphonyElixir.TicketPullRequestTest do
  use SymphonyElixir.TestSupport

  alias SymphonyElixir.Linear.Issue
  alias SymphonyElixir.TicketPullRequest

  @repo_key "repo-a"
  @pr "https://github.com/acme/repo/pull/1"
  @next_pr "https://github.com/acme/repo/pull/2"

  setup do
    :ok = RunStore.clear()
  end

  test "records the PR Symphony opened as the ticket's open PR" do
    assert :ok = TicketPullRequest.record_created(@repo_key, "issue-1", " #{@pr} ", "auto/ACME-1")

    assert %{
             repo_key: @repo_key,
             issue_id: "issue-1",
             pr_url: @pr,
             branch: "auto/ACME-1",
             state: "open",
             source: "created",
             recorded_at: %DateTime{} = recorded_at,
             updated_at: recorded_at
           } = TicketPullRequest.get(@repo_key, "issue-1")

    assert TicketPullRequest.current_url(issue("issue-1")) == @pr
    assert TicketPullRequest.current_urls(issue("issue-1")) == [@pr]
  end

  test "a new PR replaces the record of a closed one" do
    assert :ok = TicketPullRequest.record_created(@repo_key, "issue-1", @pr, "auto/ACME-1")
    assert :ok = TicketPullRequest.mark_finished(@repo_key, @pr, "closed")
    assert TicketPullRequest.current_url(issue("issue-1")) == nil

    assert :ok = TicketPullRequest.record_created(@repo_key, "issue-1", @next_pr, "auto/ACME-1-v2")

    assert %{pr_url: @next_pr, branch: "auto/ACME-1-v2", state: "open"} = TicketPullRequest.get(@repo_key, "issue-1")
    assert TicketPullRequest.current_url(issue("issue-1")) == @next_pr
  end

  test "a finished PR is not the ticket's in-flight PR, and a finish for another PR changes nothing" do
    assert :ok = TicketPullRequest.record_created(@repo_key, "issue-1", @pr, nil)
    assert :ok = TicketPullRequest.record_created(@repo_key, "issue-2", @next_pr, nil)

    assert :ok = TicketPullRequest.mark_finished(@repo_key, @pr, "merged")

    assert %{state: "merged", branch: nil} = TicketPullRequest.get(@repo_key, "issue-1")
    assert %{state: "open"} = TicketPullRequest.get(@repo_key, "issue-2")
    assert TicketPullRequest.current_url(issue("issue-1")) == nil
    assert TicketPullRequest.current_urls(issue("issue-1")) == []

    # Seen again, or seen closed in another repo: nothing changes.
    assert :ok = TicketPullRequest.mark_finished(@repo_key, @pr, "merged")
    assert :ok = TicketPullRequest.mark_finished("repo-b", @next_pr, "closed")
    assert %{state: "open"} = TicketPullRequest.get(@repo_key, "issue-2")

    assert [%{issue_id: "issue-1"}, %{issue_id: "issue-2"}] =
             @repo_key |> TicketPullRequest.list() |> Enum.sort_by(& &1.issue_id)
  end

  test "a PR run's issue answers its own PR from its PR context" do
    pr_run = %Issue{id: "pr:#{@repo_key}:7", repo_key: @repo_key, run_kind: :pr, pr_context: %{number: 7, url: " #{@pr} "}}

    assert TicketPullRequest.current_url(pr_run) == @pr
    assert TicketPullRequest.current_urls(pr_run) == [@pr]
    assert TicketPullRequest.current_url(%{pr_run | run_kind: "pr", pr_context: %{"url" => @pr}}) == @pr
    assert TicketPullRequest.current_urls(%{pr_run | pr_context: %{url: " "}}) == []
    assert TicketPullRequest.current_urls(%{pr_run | pr_context: nil}) == []
  end

  test "a ticket with no record has no PR" do
    assert TicketPullRequest.current_url(issue("issue-1")) == nil
    assert TicketPullRequest.current_urls(issue("issue-1")) == []
    assert TicketPullRequest.current_url(%{issue("issue-1") | repo_key: nil}) == nil

    # A store that cannot be read answers none too.
    assert TicketPullRequest.current_url(%{issue("issue-1") | repo_key: "  "}) == nil
  end

  test "a lane's repo key finds the record of an issue read without its repo, never over the issue's own" do
    assert :ok = TicketPullRequest.record_created(@repo_key, "issue-1", @pr, nil)
    no_repo = %{issue("issue-1") | repo_key: nil}

    assert TicketPullRequest.current_url(no_repo, @repo_key) == @pr
    assert TicketPullRequest.current_url(%{no_repo | repo_key: ""}, @repo_key) == @pr
    assert TicketPullRequest.current_url(no_repo, nil) == nil
    assert TicketPullRequest.current_url(issue("issue-1"), "repo-b") == @pr
    assert TicketPullRequest.current_url(%{issue("issue-1") | repo_key: "repo-b"}, @repo_key) == nil
  end

  test "the recorded PR is found whatever its state, for the readers that ask what a finished ticket shipped" do
    no_repo = %{issue("issue-1") | repo_key: nil}
    assert TicketPullRequest.recorded_urls(no_repo, @repo_key) == []

    assert :ok = TicketPullRequest.record_created(@repo_key, "issue-1", @next_pr, nil)
    assert TicketPullRequest.recorded_urls(no_repo, @repo_key) == [@next_pr]

    for state <- ["merged", "closed"] do
      assert :ok = TicketPullRequest.record_created(@repo_key, "issue-1", @next_pr, nil)
      assert :ok = TicketPullRequest.mark_finished(@repo_key, @next_pr, state)
      assert TicketPullRequest.recorded_urls(no_repo, @repo_key) == [@next_pr]
      assert TicketPullRequest.current_urls(issue("issue-1")) == []
    end

    pr_run = %Issue{id: "pr:#{@repo_key}:7", repo_key: @repo_key, run_kind: :pr, pr_context: %{url: @pr}}
    assert TicketPullRequest.recorded_urls(pr_run, nil) == [@pr]
    assert TicketPullRequest.recorded_urls(%Issue{id: nil}, @repo_key) == []
    assert TicketPullRequest.recorded_urls(%{issue("issue-1") | repo_key: "  "}, nil) == []
  end

  test "refuses a record without a PR URL or with an unknown source" do
    assert {:error, :invalid_pr_url} = TicketPullRequest.put(@repo_key, "issue-1", %{pr_url: " "})
    assert {:error, :invalid_source} = TicketPullRequest.put(@repo_key, "issue-1", %{pr_url: @pr, source: "guess"})
    assert {:error, :invalid_ticket_pull_request_record} = TicketPullRequest.put(nil, "issue-1", %{pr_url: @pr})

    assert :ok = TicketPullRequest.put(@repo_key, "issue-1", %{pr_url: @pr, source: "backfill"})
    assert %{source: "backfill", state: "open"} = TicketPullRequest.get(@repo_key, "issue-1")
  end

  test "put_new writes only for a ticket with no record" do
    assert {:ok, :inserted} = TicketPullRequest.put_new(@repo_key, "issue-1", %{pr_url: @pr, branch: "auto/ACME-1", source: "backfill"})
    assert {:ok, :exists} = TicketPullRequest.put_new(@repo_key, "issue-1", %{pr_url: @next_pr, source: "backfill"})
    assert %{pr_url: @pr, branch: "auto/ACME-1", state: "open", source: "backfill"} = TicketPullRequest.get(@repo_key, "issue-1")

    assert {:error, :invalid_pr_url} = TicketPullRequest.put_new(@repo_key, "issue-2", %{pr_url: nil, source: "backfill"})
  end

  test "recording a PR without a repo key or an issue id is an error, logged, and records nothing" do
    log =
      capture_log(fn ->
        assert {:error, :missing_repo_key} = TicketPullRequest.record_created(nil, "issue-1", @pr, nil)
        assert {:error, :missing_repo_key} = TicketPullRequest.record_created("  ", "issue-1", @pr, nil)
        assert {:error, :missing_issue_id} = TicketPullRequest.record_created(@repo_key, nil, @pr, nil)
        assert {:error, :invalid_pr_url} = TicketPullRequest.record_created(@repo_key, "issue-1", " ", nil)
      end)

    assert log =~ "Failed to record the pull request #{inspect(@pr)} of issue_id=\"issue-1\": :missing_repo_key"
    assert log =~ "of issue_id=nil: :missing_issue_id"
    assert log =~ ":invalid_pr_url"
    assert TicketPullRequest.get(@repo_key, "issue-1") == nil
  end

  test "recording the PR the ticket already holds open leaves its record as it is" do
    assert :ok = TicketPullRequest.record_created(@repo_key, "issue-1", @pr, "auto/ACME-1")
    assert %{recorded_at: recorded_at} = TicketPullRequest.get(@repo_key, "issue-1")

    assert :ok = TicketPullRequest.record_created(@repo_key, "issue-1", " #{@pr} ", "auto/ACME-1")
    assert %{pr_url: @pr, state: "open", recorded_at: ^recorded_at} = TicketPullRequest.get(@repo_key, "issue-1")
  end

  test "marking without a repo key, a URL or a finished state does nothing" do
    assert :ok = TicketPullRequest.record_created(@repo_key, "issue-1", @pr, nil)
    assert :ok = TicketPullRequest.mark_finished(nil, @pr, "closed")
    assert :ok = TicketPullRequest.mark_finished(@repo_key, nil, "closed")
    assert :ok = TicketPullRequest.mark_finished(@repo_key, @pr, "open")
    assert %{state: "open"} = TicketPullRequest.get(@repo_key, "issue-1")
  end

  test "logs and swallows a store failure marking a PR finished" do
    log = capture_log(fn -> assert :ok = TicketPullRequest.mark_finished("  ", @pr, "closed") end)

    assert log =~ "Failed to mark the pull request #{@pr} closed"
  end

  defp issue(issue_id) do
    %Issue{id: issue_id, repo_key: @repo_key}
  end
end
