defmodule SymphonyElixir.GitHub.PullRequestTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.CiPoller
  alias SymphonyElixir.GitHub.Hosts
  alias SymphonyElixir.GitHub.PullRequest

  test "GitHub host helper allowlists public and configured enterprise hosts exactly" do
    assert Hosts.allowed_github_hosts(github_enterprise_hosts: [" GHE.EXAMPLE.COM "]) == ["github.com", "www.github.com", "ghe.example.com"]

    assert Hosts.github_host?("GITHUB.COM")
    assert Hosts.github_host?(" www.github.com ")
    assert Hosts.github_host?("ghe.example.com", github_enterprise_hosts: ["GHE.EXAMPLE.COM"])

    refute Hosts.github_host?(nil)
    refute Hosts.github_host?("github.evil.tld", github_enterprise_hosts: [])

    assert {:ok, "github.com"} = Hosts.canonical_github_host("www.github.com")
    assert {:ok, "ghe.example.com"} = Hosts.canonical_github_host("ghe.example.com", github_enterprise_hosts: ["GHE.EXAMPLE.COM"])
    assert :error = Hosts.canonical_github_host(nil)
  end

  test "fetch_activity separates review timestamps from PR updates and supports enterprise hosts" do
    pr_url = "https://github.example.com/org/repo/pull/42"

    runner = fn
      ["pr", "view", ^pr_url, "--json", fields], opts ->
        assert fields ==
                 "id,number,state,reviewDecision,mergeable,mergeStateStatus,autoMergeRequest,headRefName,baseRefName,headRefOid,baseRefOid,isCrossRepository,updatedAt,comments,reviews,title,body,url,author"

        assert opts[:stderr_to_stdout]

        {Jason.encode!(%{
           "number" => 42,
           "title" => "Ship review polling",
           "body" => "PR body",
           "author" => %{"login" => "pr-author"},
           "state" => "OPEN",
           "reviewDecision" => "APPROVED",
           "mergeable" => "CONFLICTING",
           "mergeStateStatus" => "DIRTY",
           "headRefName" => "feature/review-polling",
           "baseRefName" => "main",
           "headRefOid" => "head-sha",
           "baseRefOid" => "base-sha",
           "isCrossRepository" => false,
           "updatedAt" => "2026-05-01T10:00:00Z",
           "comments" => [],
           "reviews" => [
             %{
               "id" => "PRR_kw1",
               "author" => %{"login" => "reviewer"},
               "body" => "Looks good.",
               "url" => "#{pr_url}#pullrequestreview-1",
               "state" => "APPROVED",
               "submittedAt" => "2026-05-01T09:00:00Z"
             }
           ],
           "url" => pr_url
         }), 0}

      ["api", "--hostname", "github.example.com", "repos/org/repo/pulls/42/comments"], opts ->
        assert opts[:stderr_to_stdout]

        {Jason.encode!([
           %{
             "id" => 123,
             "user" => %{"login" => "reviewer"},
             "body" => "Nit fixed separately.",
             "html_url" => "#{pr_url}#discussion_r1",
             "path" => "lib/example.ex",
             "line" => 42,
             "created_at" => "2026-05-01T09:03:00Z",
             "updated_at" => "2026-05-01T09:05:00Z"
           }
         ]), 0}
    end

    assert {:ok, activity} = PullRequest.fetch_activity(pr_url, gh_runner: runner, github_enterprise_hosts: ["github.example.com"])

    assert activity.pr_url == pr_url
    assert activity.pr_number == 42
    assert activity.pr_title == "Ship review polling"
    assert activity.pr_description == "PR body"
    assert activity.pr_author == "pr-author"
    assert activity.state == "OPEN"
    assert activity.review_decision == "APPROVED"
    assert activity.mergeable == "CONFLICTING"
    assert activity.merge_state_status == "DIRTY"
    assert activity.head_ref_name == "feature/review-polling"
    assert activity.base_ref_name == "main"
    assert activity.head_ref_oid == "head-sha"
    assert activity.base_ref_oid == "base-sha"
    assert activity.is_cross_repository == false
    assert activity.latest_activity_at == ~U[2026-05-01 10:00:00Z]
    assert activity.latest_review_activity_at == ~U[2026-05-01 09:05:00Z]
    assert Enum.map(activity.comments, & &1.kind) == ["review", "inline_comment"]
    assert Enum.map(activity.comments, & &1.id) == ["PRR_kw1", "123"]
    assert List.last(activity.comments).path == "lib/example.ex"
    assert List.last(activity.comments).line == 42
  end

  test "current_user returns the authenticated gh login and falls back gracefully" do
    success_runner = fn ["api", "user", "--jq", ".login"], opts ->
      assert opts[:stderr_to_stdout]
      {"symphony-operator\n", 0}
    end

    assert {:ok, "symphony-operator"} = PullRequest.current_user(gh_runner: success_runner)

    empty_runner = fn ["api", "user", "--jq", ".login"], _opts -> {"", 0} end
    assert {:error, :empty_current_user} = PullRequest.current_user(gh_runner: empty_runner)

    failing_runner = fn ["api", "user", "--jq", ".login"], _opts -> {"not authenticated", 4} end

    assert {:error, {:gh_failed, ["api", "user", "--jq", ".login"], 4, "not authenticated"}} =
             PullRequest.current_user(gh_runner: failing_runner)
  end

  test "fetch_activity ignores a stale cwd when the workspace was already removed" do
    pr_url = "https://github.com/org/repo/pull/17"
    missing_cwd = Path.join(System.tmp_dir!(), "missing-symphony-workspace-#{System.unique_integer([:positive])}")

    runner = fn
      ["pr", "view", ^pr_url, "--json", _fields], opts ->
        refute Keyword.has_key?(opts, :cd)

        {Jason.encode!(%{
           "number" => 17,
           "state" => "MERGED",
           "reviewDecision" => nil,
           "updatedAt" => "2026-05-05T09:34:09Z",
           "comments" => [],
           "reviews" => [],
           "url" => pr_url
         }), 0}

      ["api", "repos/org/repo/pulls/17/comments"], opts ->
        refute Keyword.has_key?(opts, :cd)

        {Jason.encode!([]), 0}
    end

    assert {:ok, activity} = PullRequest.fetch_activity(pr_url, cwd: missing_cwd, gh_runner: runner)
    assert activity.state == "MERGED"
  end

  test "fetch_ci_status reads status rollup and failed GitHub Actions run ids" do
    pr_url = "https://github.com/org/repo/pull/17"

    runner = fn
      ["pr", "view", ^pr_url, "--json", fields], opts ->
        assert fields == "id,number,state,title,url,headRefName,headRefOid,baseRefName,isCrossRepository,headRepository,mergeable,mergeStateStatus,autoMergeRequest,statusCheckRollup"
        assert opts[:stderr_to_stdout]

        {Jason.encode!(%{
           "id" => "PR_kwDO17",
           "state" => "OPEN",
           "title" => "Fix CI",
           "url" => pr_url,
           "headRefName" => "feature/fix-ci",
           "headRefOid" => "abc123",
           "isCrossRepository" => false,
           "headRepository" => %{"nameWithOwner" => "org/repo"},
           "baseRefName" => "main",
           "mergeable" => "CONFLICTING",
           "mergeStateStatus" => "DIRTY",
           "autoMergeRequest" => %{"mergeMethod" => "SQUASH"},
           "statusCheckRollup" => [
             %{
               "name" => "test",
               "status" => "COMPLETED",
               "conclusion" => "FAILURE",
               "detailsUrl" => "https://github.com/org/repo/actions/runs/987/jobs/654",
               "workflowName" => "CI"
             }
           ]
         }), 0}
    end

    assert {:ok, status} = PullRequest.fetch_ci_status(pr_url, gh_runner: runner)
    assert status.pr_url == pr_url
    assert status.pr_title == "Fix CI"
    assert status.head_ref_name == "feature/fix-ci"
    assert status.commit_sha == "abc123"
    assert status.is_cross_repository == false
    assert status.head_repository == %{"nameWithOwner" => "org/repo"}
    assert status.base_ref_name == "main"
    assert status.mergeable == "CONFLICTING"
    assert status.merge_state_status == "DIRTY"
    assert status.pr_node_id == "PR_kwDO17"
    assert status.auto_merge_enabled
    assert [%{name: "test", conclusion: "FAILURE", run_id: "987"}] = status.checks
  end

  test "conflicting? reads mergeable and mergeStateStatus" do
    assert PullRequest.conflicting?(%{mergeable: "CONFLICTING", merge_state_status: "DIRTY"})
    assert PullRequest.conflicting?(%{mergeable: " conflicting ", merge_state_status: nil})
    assert PullRequest.conflicting?(%{mergeable: "UNKNOWN", merge_state_status: "dirty"})
    refute PullRequest.conflicting?(%{mergeable: "MERGEABLE", merge_state_status: "CLEAN"})
    refute PullRequest.conflicting?(%{mergeable: "UNKNOWN", merge_state_status: "UNKNOWN"})
    refute PullRequest.conflicting?(%{})
  end

  test "fetch_ci_status maps status context state into status and conclusion" do
    pr_url = "https://github.com/org/repo/pull/17"

    runner = fn [
                  "pr",
                  "view",
                  ^pr_url,
                  "--json",
                  "id,number,state,title,url,headRefName,headRefOid,baseRefName,isCrossRepository,headRepository,mergeable,mergeStateStatus,autoMergeRequest,statusCheckRollup"
                ],
                _opts ->
      {Jason.encode!(%{
         "state" => "OPEN",
         "title" => "Fix legacy contexts",
         "url" => pr_url,
         "headRefOid" => "abc123",
         "statusCheckRollup" => [
           %{"context" => "ci/failure", "state" => "FAILURE", "targetUrl" => "https://ci.example.test/failure"},
           %{"context" => "ci/error", "state" => "ERROR", "targetUrl" => "https://ci.example.test/error"},
           %{"context" => "ci/pending", "state" => "PENDING", "targetUrl" => "https://ci.example.test/pending"},
           %{"context" => "ci/success", "state" => "SUCCESS", "targetUrl" => "https://ci.example.test/success"}
         ]
       }), 0}
    end

    assert {:ok, status} = PullRequest.fetch_ci_status(pr_url, gh_runner: runner)
    assert status.pr_node_id == nil
    refute status.auto_merge_enabled

    assert [
             %{name: "ci/failure", status: "FAILURE", conclusion: "FAILURE", details_url: "https://ci.example.test/failure"},
             %{name: "ci/error", status: "ERROR", conclusion: "ERROR", details_url: "https://ci.example.test/error"},
             %{name: "ci/pending", status: "PENDING", conclusion: "PENDING", details_url: "https://ci.example.test/pending"},
             %{name: "ci/success", status: "SUCCESS", conclusion: "SUCCESS", details_url: "https://ci.example.test/success"}
           ] = status.checks
  end

  test "fetch_ci_status reads the head's workflow runs when every check reported passed" do
    pr_url = "https://github.com/org/repo/pull/17"
    runs_endpoint = "repos/org/repo/actions/runs?head_sha=abc123&per_page=100"

    runner = fn runs_response ->
      fn
        ["pr", "view", ^pr_url, "--json", _fields], _opts ->
          {Jason.encode!(%{
             "state" => "OPEN",
             "url" => pr_url,
             "headRefOid" => "abc123",
             "statusCheckRollup" => [
               %{"name" => "lint", "status" => "COMPLETED", "conclusion" => "SUCCESS", "detailsUrl" => "https://github.com/org/repo/actions/runs/987/job/1"}
             ]
           }), 0}

        ["api", ^runs_endpoint], _opts ->
          runs_response
      end
    end

    # The failed jobs of run 987 are being rerun: they left the rollup, and the run's new attempt is queued.
    rerunning = {Jason.encode!(%{"workflow_runs" => [%{"id" => 987, "status" => "queued", "conclusion" => nil}, "ignored"]}), 0}
    assert {:ok, status} = PullRequest.fetch_ci_status(pr_url, gh_runner: runner.(rerunning))
    assert status.workflow_runs == [%{id: "987", status: "QUEUED", conclusion: nil, updated_at: nil}]
    assert CiPoller.ci_action(status) == :pending

    finished = {Jason.encode!(%{"workflow_runs" => [%{"id" => 987, "status" => "completed", "conclusion" => "success"}]}), 0}
    assert {:ok, status} = PullRequest.fetch_ci_status(pr_url, gh_runner: runner.(finished))
    assert CiPoller.ci_action(status) == :success

    assert {:error, :invalid_workflow_runs_payload} = PullRequest.fetch_ci_status(pr_url, gh_runner: runner.({"[]", 0}))

    assert {:error, {:gh_failed, ["api", ^runs_endpoint], 1, "HTTP 502"}} =
             PullRequest.fetch_ci_status(pr_url, gh_runner: runner.({"HTTP 502", 1}))
  end

  test "TP-1426: a check run that says how or when it ended is finished, whatever its status says" do
    concluded_at = "2026-11-05T23:45:43Z"
    normalize = fn check -> [check] |> PullRequest.normalize_checks() |> hd() end

    # GitHub left `changes` in_progress with a conclusion and a completion time.
    stuck = %{"name" => "changes", "status" => "in_progress", "conclusion" => "success", "completedAt" => concluded_at}
    assert %{status: "COMPLETED", conclusion: "success", stale: true, stale_since: ~U[2026-11-05 23:45:43Z]} = closed = normalize.(stuck)
    assert PullRequest.check_result(closed) == :passed
    assert CiPoller.ci_action(%{checks: [closed]}) == :success
    assert PullRequest.checks_outcome([closed]) == "passed"

    # The conclusion decides: one that failed is red, and no completion time is needed.
    assert %{status: "COMPLETED", stale: true, stale_since: nil} = failed = normalize.(%{"name" => "x", "status" => "IN_PROGRESS", "conclusion" => "FAILURE"})
    assert PullRequest.check_result(failed) == :failed

    # A completion time alone: it finished and has nothing to say.
    open_check = %{"name" => "x", "status" => "IN_PROGRESS", "conclusion" => "", "completedAt" => concluded_at}
    assert %{status: "COMPLETED", conclusion: "NEUTRAL", stale: true} = neutral = normalize.(open_check)
    assert PullRequest.check_result(neutral) == :passed

    # A check still running: gh's zero time and an empty conclusion, or null for both.
    for running <- [%{"conclusion" => "", "completedAt" => "0001-01-01T00:00:00Z"}, %{"conclusion" => nil, "completedAt" => nil}] do
      check = normalize.(Map.merge(%{"name" => "x", "status" => "IN_PROGRESS"}, running))
      assert PullRequest.check_result(check) == :pending
      refute Map.has_key?(check, :stale)
    end

    # A finished check and a status context are left as they are.
    refute Map.has_key?(normalize.(%{"name" => "x", "status" => "COMPLETED", "conclusion" => "SUCCESS", "completedAt" => concluded_at}), :stale)
    assert %{status: "PENDING"} = pending = normalize.(%{"context" => "ext", "state" => "PENDING"})
    refute Map.has_key?(pending, :stale)
    assert PullRequest.check_result(pending) == :pending
  end

  test "TP-1196: a failed check whose run reads as still going: the run is read, and an open check of a run that ended is closed, not failed" do
    open = %{name: "e2e", status: "IN_PROGRESS", conclusion: nil, run_id: "9"}
    failed = %{name: "ci", status: "COMPLETED", conclusion: "FAILURE", run_id: "9"}
    other = %{name: "lint", status: "COMPLETED", conclusion: "FAILURE", run_id: "8"}
    status = %{pr_url: "https://github.com/acme/app/pull/1", commit_sha: "abc", checks: [failed, open]}

    assert PullRequest.failed_run_in_progress?([failed, open])
    refute PullRequest.failed_run_in_progress?([failed, %{open | run_id: "7"}])
    refute PullRequest.failed_run_in_progress?([other, %{failed | conclusion: "SUCCESS"}, open])
    refute PullRequest.failed_run_in_progress?([%{failed | run_id: nil}, %{open | run_id: nil}])

    runs = fn run -> [gh_runner: fn _args, _opts -> {Jason.encode!(%{"workflow_runs" => [run]}), 0} end] end
    ended = %{"id" => 9, "status" => "completed", "conclusion" => "failure", "updated_at" => "2026-11-05T23:54:00Z"}

    ExUnit.CaptureLog.capture_log(fn ->
      assert %{checks: [^failed, %{status: "COMPLETED", conclusion: "NEUTRAL", stale: true, stale_since: ~U[2026-11-05 23:54:00Z]} = closed]} =
               PullRequest.close_stale_checks(status, runs.(ended))

      assert PullRequest.check_result(closed) == :passed
    end)

    # A run still going leaves the check running.
    assert PullRequest.close_stale_checks(status, runs.(%{ended | "status" => "in_progress", "conclusion" => nil})) == status
  end

  test "TP-1426: close_stale_checks/2 closes a check open in a run that passed, reading the runs only when it can matter" do
    pr_url = "https://github.com/acme/app/pull/1"
    open = %{name: "changes", status: "IN_PROGRESS", conclusion: nil, run_id: "9"}
    passed = %{name: "ci", status: "COMPLETED", conclusion: "SUCCESS", run_id: "9"}
    status = fn checks -> %{pr_url: pr_url, commit_sha: "abc", checks: checks} end
    test_pid = self()

    runner = fn response ->
      fn args, _opts ->
        send(test_pid, {:gh, args})
        response
      end
    end

    run = %{"id" => 9, "status" => "completed", "conclusion" => "success", "updated_at" => "2026-11-05T23:54:00Z"}

    ExUnit.CaptureLog.capture_log(fn ->
      assert %{checks: [%{conclusion: "SUCCESS"}, %{status: "COMPLETED", conclusion: "SUCCESS", stale: true, stale_since: ~U[2026-11-05 23:54:00Z]}]} =
               PullRequest.close_stale_checks(status.([passed, open]), gh_runner: runner.({Jason.encode!(%{"workflow_runs" => [run]}), 0}))
    end)

    assert_received {:gh, ["api", "repos/acme/app/actions/runs?head_sha=abc&per_page=100"]}

    # A read that fails leaves the check open, and says so.
    log =
      ExUnit.CaptureLog.capture_log(fn ->
        input = status.([passed, open])
        assert PullRequest.close_stale_checks(input, gh_runner: runner.({"boom", 1})) == input
      end)

    assert log =~ "Could not read the workflow runs of a head waiting on its checks pr_url=#{pr_url} commit_sha=abc"
    flush_gh()

    # Nothing open, a failure in another run beside it, a check from outside GitHub Actions, or no
    # head: no read.
    for checks <- [[passed], [open, %{passed | conclusion: "FAILURE", run_id: "8"}], [%{open | run_id: nil}]] do
      input = status.(checks)
      assert PullRequest.close_stale_checks(input, gh_runner: runner.({"boom", 1})) == input
    end

    no_head = %{status.([open]) | commit_sha: nil}
    assert PullRequest.close_stale_checks(no_head, gh_runner: runner.({"boom", 1})) == no_head
    refute_received {:gh, _args}
  end

  test "fetch_ci_status reads a check left in progress in a completed workflow run as finished" do
    pr_url = "https://github.com/org/repo/pull/70"
    runs_endpoint = "repos/org/repo/actions/runs?head_sha=5e19a91&per_page=100"
    run_url = "https://github.com/org/repo/actions/runs/37391815662"
    test_pid = self()

    runner = fn rollup, runs ->
      fn
        ["pr", "view", ^pr_url, "--json", _fields], _opts ->
          {Jason.encode!(%{"state" => "OPEN", "url" => pr_url, "headRefOid" => "5e19a91", "mergeStateStatus" => "UNSTABLE", "statusCheckRollup" => rollup}), 0}

        ["api", ^runs_endpoint], _opts ->
          send(test_pid, :listed_runs)
          {Jason.encode!(%{"workflow_runs" => runs}), 0}
      end
    end

    ci = %{"name" => "ci", "status" => "COMPLETED", "conclusion" => "SUCCESS", "detailsUrl" => "#{run_url}/job/1"}
    server_test = %{"name" => "server-test", "status" => "IN_PROGRESS", "conclusion" => "", "detailsUrl" => "#{run_url}/job/2"}
    finished = [%{"id" => 37_391_815_662, "status" => "completed", "conclusion" => "success"}]

    # The required `ci` job passed and the run completed, but GitHub never closed `server-test`.
    log =
      ExUnit.CaptureLog.capture_log(fn ->
        assert {:ok, status} = PullRequest.fetch_ci_status(pr_url, gh_runner: runner.([ci, server_test], finished))
        assert [%{name: "ci", conclusion: "SUCCESS"}, %{name: "server-test", status: "COMPLETED", conclusion: "SUCCESS", stale: true}] = status.checks
        assert CiPoller.ci_action(status) == :success
      end)

    assert log =~ "Ignoring stale check server-test in completed run 37391815662 pr_url=#{pr_url} commit_sha=5e19a91"

    # A required check still running in a run that is still running holds the head.
    running = [%{"id" => 37_391_815_662, "status" => "in_progress", "conclusion" => nil}]
    assert {:ok, status} = PullRequest.fetch_ci_status(pr_url, gh_runner: runner.([ci, server_test], running))
    assert [_ci, %{name: "server-test", status: "IN_PROGRESS"} = check] = status.checks
    refute Map.has_key?(check, :stale)
    assert CiPoller.ci_action(status) == :pending

    # A run that failed, or one the head's runs don't list, leaves its unfinished check pending.
    failed = [%{"id" => 37_391_815_662, "status" => "completed", "conclusion" => "failure"}]
    other = [%{"id" => 1, "status" => "completed", "conclusion" => "success"}]

    for runs <- [failed, other] do
      assert {:ok, status} = PullRequest.fetch_ci_status(pr_url, gh_runner: runner.([ci, server_test], runs))
      assert CiPoller.ci_action(status) == :pending
    end

    # A failed check, or a pending check from outside GitHub Actions, needs no runs.
    red = Map.merge(ci, %{"conclusion" => "FAILURE"})
    external = %{"context" => "deploy/preview", "state" => "PENDING", "targetUrl" => "https://ci.example.test/1"}

    for rollup <- [[red, server_test], [ci, server_test, external]] do
      assert {:ok, status} = PullRequest.fetch_ci_status(pr_url, gh_runner: runner.(rollup, finished))
      refute Map.has_key?(status, :workflow_runs)
    end

    for _listing <- 1..4, do: assert_received(:listed_runs)
    refute_received :listed_runs
  end

  test "fetch_ci_status leaves out a cancelled run that another run of its workflow on the head supersedes" do
    pr_url = "https://github.com/org/repo/pull/98"
    runs_endpoint = "repos/org/repo/actions/runs?head_sha=460a3f6&per_page=100"

    runner = fn rollup, runs ->
      fn
        ["pr", "view", ^pr_url, "--json", _fields], _opts ->
          {Jason.encode!(%{"state" => "OPEN", "url" => pr_url, "headRefOid" => "460a3f6", "statusCheckRollup" => rollup}), 0}

        ["api", ^runs_endpoint], _opts ->
          {Jason.encode!(%{"workflow_runs" => runs}), 0}
      end
    end

    check = fn name, run_id, status, conclusion ->
      %{
        "name" => name,
        "status" => status,
        "conclusion" => conclusion,
        "workflowName" => "ci",
        "detailsUrl" => "https://github.com/org/repo/actions/runs/#{run_id}/job/#{name}"
      }
    end

    # GitHub cancelled every job of run 37483418928 as a duplicate of run 37483170247, still running.
    cancelled = for name <- ["server-static", "android", "macos"], do: check.(name, 37_483_418_928, "COMPLETED", "CANCELLED")
    passed = [check.("server-static", 37_483_170_247, "COMPLETED", "SUCCESS"), check.("android", 37_483_170_247, "COMPLETED", "SUCCESS")]
    running = check.("macos", 37_483_170_247, "IN_PROGRESS", "")

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        rollup = passed ++ [running | cancelled]
        assert {:ok, status} = PullRequest.fetch_ci_status(pr_url, gh_runner: runner.(rollup, []))
        assert Enum.map(status.checks, & &1.run_id) == ["37483170247", "37483170247", "37483170247"]
        assert CiPoller.ci_action(status) == :pending
      end)

    assert log =~ "Ignoring the checks of superseded run(s) 37483418928: only the newest run of their workflow counts pr_url=#{pr_url} commit_sha=460a3f6"

    # Once the other run is green, so is the head.
    green = passed ++ [check.("macos", 37_483_170_247, "COMPLETED", "SUCCESS")]
    finished = [%{"id" => 37_483_170_247, "status" => "completed", "conclusion" => "success"}, %{"id" => 37_483_418_928, "status" => "completed", "conclusion" => "cancelled"}]
    assert {:ok, status} = PullRequest.fetch_ci_status(pr_url, gh_runner: runner.(cancelled ++ green, finished))
    assert length(status.checks) == 3
    assert CiPoller.ci_action(status) == :success

    # A job that really failed in the other run still fails the head.
    red = [check.("server-static", 37_483_170_247, "COMPLETED", "FAILURE") | tl(green)]
    assert {:ok, status} = PullRequest.fetch_ci_status(pr_url, gh_runner: runner.(cancelled ++ red, []))
    assert {:failure, [%{name: "server-static", conclusion: "FAILURE", run_id: "37483170247"}]} = CiPoller.ci_action(status)

    # With every run of the workflow cancelled, or a cancelled job beside live ones in its own run,
    # or no other run of that workflow, the cancelled checks still fail the head.
    all_cancelled = for name <- ["server-static", "android", "macos"], do: check.(name, 37_483_170_247, "COMPLETED", "CANCELLED")
    fail_fast = [check.("macos", 37_483_170_247, "COMPLETED", "CANCELLED") | passed]
    other_workflow = Enum.map(cancelled, &Map.put(&1, "workflowName", "release")) ++ green

    for rollup <- [cancelled ++ all_cancelled, fail_fast, cancelled, other_workflow] do
      assert {:ok, status} = PullRequest.fetch_ci_status(pr_url, gh_runner: runner.(rollup, []))
      assert {:failure, [%{conclusion: "CANCELLED"} | _]} = CiPoller.ci_action(status)
    end
  end

  test "fetch_ci_status leaves out a completed run that a newer run of the same workflow superseded" do
    pr_url = "https://github.com/org/repo/pull/379"
    runs_endpoint = "repos/org/repo/actions/runs?head_sha=b21d68d&per_page=100"

    runner = fn rollup ->
      fn
        ["pr", "view", ^pr_url, "--json", _fields], _opts ->
          {Jason.encode!(%{"state" => "OPEN", "url" => pr_url, "headRefOid" => "b21d68d", "statusCheckRollup" => rollup}), 0}

        ["api", ^runs_endpoint], _opts ->
          {Jason.encode!(%{"workflow_runs" => []}), 0}
      end
    end

    check = fn workflow, name, run_id, conclusion ->
      %{
        "name" => name,
        "status" => "COMPLETED",
        "conclusion" => conclusion,
        "workflowName" => workflow,
        "detailsUrl" => "https://github.com/org/repo/actions/runs/#{run_id}/job/#{name}"
      }
    end

    # An edited PR body re-ran the workflow on the same head: the old FAILURE (38158828206) sits
    # beside the new SUCCESS (38159202288), and only the newest run counts.
    failed = check.("pr-description-check", "pr-description-check", 38_158_828_206, "FAILURE")
    passed = check.("pr-description-check", "pr-description-check", 38_159_202_288, "SUCCESS")

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        assert {:ok, status} = PullRequest.fetch_ci_status(pr_url, gh_runner: runner.([failed, passed]))
        assert Enum.map(status.checks, & &1.run_id) == ["38159202288"]
        assert CiPoller.ci_action(status) == :success
      end)

    assert log =~ "Ignoring the checks of superseded run(s) 38158828206: only the newest run of their workflow counts pr_url=#{pr_url} commit_sha=b21d68d"

    # The newest run is authoritative even when it is the one that failed.
    new_failed = check.("pr-description-check", "pr-description-check", 38_159_202_288, "FAILURE")
    assert {:ok, status} = PullRequest.fetch_ci_status(pr_url, gh_runner: runner.([failed, new_failed]))
    assert {:failure, [%{run_id: "38159202288"}]} = CiPoller.ci_action(status)

    # Another workflow's failure is untouched by the supersession.
    other = check.("release", "smoke", 38_159_999_999, "FAILURE")
    assert {:ok, status} = PullRequest.fetch_ci_status(pr_url, gh_runner: runner.([failed, passed, other]))
    assert {:failure, [%{name: "smoke"}]} = CiPoller.ci_action(status)
  end

  test "TP-1154: only the newest attempt of a run counts, and a run with a queued attempt is pending" do
    check = fn name, url, status, conclusion ->
      %{"name" => name, "status" => status, "conclusion" => conclusion, "workflowName" => "macos", "detailsUrl" => "https://github.com/org/repo/actions/runs/#{url}"}
    end

    drop = fn rollup ->
      PullRequest.drop_superseded(%{pr_url: "u", commit_sha: "abc", checks: PullRequest.normalize_checks(rollup)})
    end

    # A rerun of run 300 keeps its id: attempt 1's cancelled jobs (1, 2) sit beside attempt 2's
    # build (3), still waiting for a runner, whose test job isn't created yet.
    attempt_1 = [check.("build", "300/job/1", "COMPLETED", "CANCELLED"), check.("test", "300/job/2", "COMPLETED", "CANCELLED")]
    queued = check.("build", "300/job/3", "QUEUED", nil)

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        assert %{checks: [%{name: "build", job_id: 3, run_id: "300", run_attempt: nil}] = checks} = drop.(attempt_1 ++ [queued])
        assert PullRequest.checks_outcome(checks) == "pending"
      end)

    assert log =~ "Ignoring 1 check(s) of earlier attempts of run(s) 300: only the newest attempt of a run counts pr_url=u commit_sha=abc"
    assert log =~ "Ignoring the cancelled checks of run(s) 300: an attempt of the run is queued or running pr_url=u commit_sha=abc"

    # Once attempt 2 finished green, attempt 1's cancelled jobs don't count either.
    green = [check.("build", "300/job/3", "COMPLETED", "SUCCESS"), check.("test", "300/job/4", "COMPLETED", "SUCCESS")]
    assert %{checks: checks} = drop.(attempt_1 ++ green)
    assert Enum.map(checks, & &1.job_id) == [3, 4]
    assert PullRequest.checks_outcome(checks) == "passed"

    # A newest attempt whose every check was cancelled, with nothing queued, still fails the head.
    cancelled_again = [check.("build", "300/job/3", "COMPLETED", "CANCELLED"), check.("test", "300/job/4", "COMPLETED", "CANCELLED")]
    assert %{checks: checks} = drop.(attempt_1 ++ cancelled_again)
    assert Enum.map(checks, &{&1.job_id, &1.conclusion}) == [{3, "CANCELLED"}, {4, "CANCELLED"}]
    assert PullRequest.checks_outcome(checks) == "failed"

    # A details URL that names the run's attempt orders the checks by it.
    by_attempt = [check.("macos", "301/attempts/1", "COMPLETED", "CANCELLED"), check.("macos", "301/attempts/2", "IN_PROGRESS", nil)]
    assert %{checks: [%{run_id: "301", run_attempt: 2, job_id: nil}]} = drop.(by_attempt)

    # A pending check of another run, or one outside GitHub Actions, leaves the cancelled checks.
    other_run = [check.("build", "302/job/9", "COMPLETED", "CANCELLED"), %{"context" => "deploy", "state" => "PENDING"}]

    assert %{checks: [%{run_id: "302", conclusion: "CANCELLED"}, %{name: "deploy", job_id: nil}, %{run_id: "300", status: "QUEUED"}]} =
             drop.(other_run ++ [Map.put(queued, "workflowName", "release")])
  end

  test "parse_url, required_checks, normalize_checks, drop_superseded and check_result" do
    assert {:ok, %{host: "github.com", owner: "org", repo: "repo", number: 7}} = PullRequest.parse_url("https://github.com/org/repo/pull/7")
    assert PullRequest.parse_url("https://example.com/org/repo/pull/7") == :error
    assert PullRequest.parse_url(nil) == :error

    assert {:error, :invalid_pr_url} = PullRequest.required_checks("https://example.com/org/repo/pull/7", "main")

    runner = fn
      ["api", "repos/org/repo/rules/branches/main?per_page=100"], _opts -> {"[]", 0}
      ["api", "repos/org/repo/branches/main"], _opts -> {Jason.encode!(%{"protection" => %{"required_status_checks" => %{"contexts" => ["lint"]}}}), 0}
    end

    assert {:ok, ["lint"]} = PullRequest.required_checks("https://github.com/org/repo/pull/7", "main", gh_runner: runner)

    checks =
      PullRequest.normalize_checks([
        %{"name" => "test", "status" => "COMPLETED", "conclusion" => "FAILURE", "workflowName" => "ci", "detailsUrl" => "https://github.com/org/repo/actions/runs/1/job/1"},
        %{"name" => "test", "status" => "COMPLETED", "conclusion" => "SUCCESS", "workflowName" => "ci", "detailsUrl" => "https://github.com/org/repo/actions/runs/2/job/1"},
        %{"context" => "deploy", "state" => "PENDING"}
      ])

    assert PullRequest.normalize_checks(nil) == []
    kept = PullRequest.drop_superseded(%{pr_url: "u", commit_sha: "abc", checks: checks})
    assert %{checks: [%{run_id: "2"}, %{name: "deploy"}]} = kept
    assert Enum.map(checks, &PullRequest.check_result/1) == [:failed, :passed, :pending]
  end

  test "fetch_ci_status reads the base branch's required checks for a landing still waiting on a check" do
    pr_url = "https://github.com/org/repo/pull/71"
    rules_endpoint = "repos/org/repo/rules/branches/release%2F1.x?per_page=100"
    branch_endpoint = "repos/org/repo/branches/release%2F1.x"
    runs_endpoint = "repos/org/repo/actions/runs?head_sha=abc123&per_page=100"
    test_pid = self()

    rules =
      Jason.encode!([
        %{"type" => "required_status_checks", "parameters" => %{"required_status_checks" => [%{"context" => "make all"}, %{"context" => "lint"}, %{}]}},
        %{"type" => "pull_request", "parameters" => %{}}
      ])

    protected = fn level ->
      Jason.encode!(%{"name" => "release/1.x", "protection" => %{"required_status_checks" => %{"enforcement_level" => level, "contexts" => ["lint", "e2e", 7]}}})
    end

    runner = fn rollup, responses ->
      fn
        ["pr", "view", ^pr_url, "--json", _fields], _opts ->
          {Jason.encode!(%{"state" => "OPEN", "url" => pr_url, "headRefOid" => "abc123", "baseRefName" => "release/1.x", "statusCheckRollup" => rollup}), 0}

        ["api", endpoint], _opts ->
          send(test_pid, {:api, endpoint})
          Map.fetch!(responses, endpoint)
      end
    end

    landing_read = fn rollup, responses ->
      PullRequest.fetch_ci_status(pr_url, gh_runner: runner.(rollup, responses), required_checks: true)
    end

    make_all = %{"name" => "make all", "status" => "COMPLETED", "conclusion" => "SUCCESS"}
    preview = %{"context" => "deploy/preview", "state" => "PENDING"}
    read = %{rules_endpoint => {rules, 0}, branch_endpoint => {protected.("non_admins"), 0}}

    assert {:ok, status} = landing_read.([make_all, preview], read)
    assert status.required_checks == ["make all", "lint", "e2e"]
    assert_received {:api, ^rules_endpoint}
    assert_received {:api, ^branch_endpoint}

    # Protection whose required checks are switched off, or a branch without protection, adds none.
    for branch <- [protected.("off"), Jason.encode!(%{"name" => "release/1.x", "protection" => %{"enabled" => false}})] do
      responses = %{rules_endpoint => {"[]", 0}, branch_endpoint => {branch, 0}}
      assert {:ok, %{required_checks: []}} = landing_read.([make_all, preview], responses)
    end

    # Every check passed, but a workflow run of the head is still going: its later jobs may be required.
    actions_check = Map.put(make_all, "detailsUrl", "https://github.com/org/repo/actions/runs/987/job/1")
    queued = {Jason.encode!(%{"workflow_runs" => [%{"id" => 987, "status" => "queued", "conclusion" => nil}]}), 0}

    assert {:ok, %{required_checks: ["make all", "lint", "e2e"]}} =
             landing_read.([actions_check], Map.put(read, runs_endpoint, queued))

    # A read that fails leaves the required checks out, so the landing waits on every check.
    failed_reads = [
      %{rules_endpoint => {"HTTP 404: Not Found", 1}},
      %{rules_endpoint => {"not json", 0}},
      %{rules_endpoint => {Jason.encode!(%{"message" => "Not Found"}), 0}, branch_endpoint => {protected.("everyone"), 0}}
    ]

    for responses <- failed_reads do
      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert {:ok, status} = landing_read.([make_all, preview], responses)
          refute Map.has_key?(status, :required_checks)
        end)

      assert log =~ "Could not read the required checks of release/1.x; waiting on every check pr_url=#{pr_url} commit_sha=abc123"
    end

    # Other reads, a failed check, or a head with nothing left to wait on don't read them: the
    # runner has no response for those endpoints.
    red = %{"context" => "ci/test", "state" => "FAILURE"}

    assert {:ok, status} = PullRequest.fetch_ci_status(pr_url, gh_runner: runner.([make_all, preview], %{}))
    refute Map.has_key?(status, :required_checks)

    for rollup <- [[red, preview], [make_all]] do
      assert {:ok, status} = landing_read.(rollup, %{})
      refute Map.has_key?(status, :required_checks)
    end
  end

  test "fetch_failed_log and rerun_failed use gh run commands" do
    runner = fn
      ["run", "view", "987", "--log-failed"], opts ->
        assert opts[:stderr_to_stdout]
        {"failed log", 0}

      ["run", "rerun", "987", "--failed"], opts ->
        assert opts[:stderr_to_stdout]
        {"", 0}
    end

    assert {:ok, "failed log"} = PullRequest.fetch_failed_log("987", gh_runner: runner)
    assert :ok = PullRequest.rerun_failed("987", gh_runner: runner)

    other_repo = fn ["run", "view", "987", "--log-failed", "-R", "acme/cycle"], _opts -> {"other log", 0} end
    assert {:ok, "other log"} = PullRequest.fetch_failed_log("987", gh_runner: other_repo, repo: "acme/cycle")
  end

  test "rerun reruns every job of a run, in the named repository" do
    runner = fn
      ["run", "rerun", "987", "-R", "acme/app"], _opts -> {"", 0}
      ["run", "rerun", "988"], _opts -> {"run 988 cannot be rerun", 1}
    end

    assert :ok = PullRequest.rerun("987", gh_runner: runner, repo: "acme/app")
    assert {:error, {:gh_failed, _args, 1, "run 988 cannot be rerun"}} = PullRequest.rerun(988, gh_runner: runner)
    assert {:error, :invalid_run_id} = PullRequest.rerun(nil, [])
  end

  test "workflow_files? says whether the base branch has workflow files" do
    pr_url = "https://github.com/acme/app/pull/7"
    endpoint = "repos/acme/app/contents/.github/workflows?ref=release%2F1.0"
    runner = fn output -> fn ["api", ^endpoint], _opts -> output end end
    listing = fn entries -> {Jason.encode!(entries), 0} end

    assert {:ok, true} = PullRequest.workflow_files?(pr_url, "release/1.0", gh_runner: runner.(listing.([%{"type" => "file", "name" => "ci.yml"}])))
    assert {:ok, true} = PullRequest.workflow_files?(pr_url, "release/1.0", gh_runner: runner.(listing.([%{"type" => "file", "name" => "lint.yaml"}])))

    for entries <- [[], [%{"type" => "file", "name" => "README.md"}], [%{"type" => "dir", "name" => "x.yml"}], [:bad]] do
      assert {:ok, false} = PullRequest.workflow_files?(pr_url, "release/1.0", gh_runner: runner.(listing.(entries)))
    end

    assert {:ok, false} = PullRequest.workflow_files?(pr_url, "release/1.0", gh_runner: runner.({"gh: Not Found (HTTP 404)", 1}))
    assert {:error, {:gh_failed, _args, 1, "gh: boom"}} = PullRequest.workflow_files?(pr_url, "release/1.0", gh_runner: runner.({"gh: boom", 1}))
    assert {:error, :invalid_workflows_payload} = PullRequest.workflow_files?(pr_url, "release/1.0", gh_runner: runner.({"{}", 0}))
    assert {:error, :invalid_workflows_payload} = PullRequest.workflow_files?(pr_url, "release/1.0", gh_runner: runner.({"nope", 0}))
    assert {:error, :invalid_pr_url} = PullRequest.workflow_files?("https://example.com/acme/app/pull/7", "main")

    unavailable = fn _args, _opts -> raise ErlangError, original: :enoent end
    assert {:error, {:gh_unavailable, _message}} = PullRequest.workflow_files?(pr_url, "main", gh_runner: unavailable)
  end

  test "list_branch_runs reads the latest workflow runs on a branch in one request" do
    runner = fn
      ["run", "list", "-R", "acme/cycle", "--branch", "main", "--limit", "50", "--json", "databaseId,workflowName,status,conclusion,url,createdAt"], opts ->
        assert opts[:stderr_to_stdout]

        {Jason.encode!([
           %{
             "databaseId" => 12,
             "workflowName" => "Release",
             "status" => "completed",
             "conclusion" => "failure",
             "url" => "https://github.com/acme/cycle/actions/runs/12",
             "createdAt" => "2026-10-04T10:00:00Z"
           },
           %{"databaseId" => 11, "workflowName" => "CI", "status" => "in_progress", "conclusion" => ""},
           "not a run"
         ]), 0}

      ["run", "list", "-R", "acme/web", "--branch", "trunk", "--limit", "5" | _rest], _opts ->
        {"not json", 0}
    end

    assert {:ok, [release, ci]} = PullRequest.list_branch_runs("acme/cycle", "main", gh_runner: runner)

    assert release == %{
             id: "12",
             workflow_name: "Release",
             status: "COMPLETED",
             conclusion: "FAILURE",
             url: "https://github.com/acme/cycle/actions/runs/12",
             created_at: ~U[2026-10-04 10:00:00Z]
           }

    assert %{id: "11", status: "IN_PROGRESS", conclusion: "", created_at: nil} = ci
    assert {:error, :invalid_workflow_runs_payload} = PullRequest.list_branch_runs("acme/web", "trunk", gh_runner: runner, limit: 5)

    failing = fn _args, _opts -> {"HTTP 404", 1} end
    assert {:error, {:gh_failed, _args, 1, "HTTP 404"}} = PullRequest.list_branch_runs("acme/cycle", "main", gh_runner: failing)
  end

  test "run_jobs reads a run's commit and the jobs of its latest attempt" do
    runner = fn
      ["run", "view", "12", "--json", "headSha,jobs", "-R", "acme/cycle"], _opts ->
        {Jason.encode!(%{
           "headSha" => "c1c4ae62",
           "jobs" => [%{"databaseId" => 7, "name" => "coverage (4/4)", "conclusion" => "success"}, %{"name" => "coverage (3/4)", "conclusion" => "failure"}, "not a job"]
         }), 0}

      ["run", "view", "13", "--json", "headSha,jobs"], _opts ->
        {Jason.encode!(%{"headSha" => "abc"}), 0}

      ["run", "view", "14" | _rest], _opts ->
        {"HTTP 404", 1}
    end

    assert {:ok, %{head_sha: "c1c4ae62", jobs: [success, failure]}} = PullRequest.run_jobs("12", gh_runner: runner, repo: "acme/cycle")
    assert success == %{id: "7", name: "coverage (4/4)", conclusion: "SUCCESS"}
    assert failure == %{id: nil, name: "coverage (3/4)", conclusion: "FAILURE"}
    assert {:error, :invalid_run_jobs_payload} = PullRequest.run_jobs("13", gh_runner: runner)
    assert {:error, {:gh_failed, _args, 1, "HTTP 404"}} = PullRequest.run_jobs("14", gh_runner: runner)
  end

  test "attempt_jobs reads one attempt's jobs from the jobs API, and job_log one job's whole log" do
    runner = fn
      ["api", "repos/acme/symphony/actions/runs/41/attempts/1/jobs?per_page=100"], _opts ->
        jobs = [
          %{
            "id" => 7001,
            "name" => "coverage (2/4)",
            "conclusion" => "failure",
            "html_url" => "https://github.com/acme/symphony/actions/runs/41/job/7001",
            "started_at" => "2026-12-11T03:34:44Z",
            "completed_at" => "2026-12-11T03:37:59Z",
            "steps" => [%{"name" => "Run coverage partition", "number" => 8, "conclusion" => "failure"}]
          },
          "not a job"
        ]

        {Jason.encode!(%{"total_count" => 1, "jobs" => jobs}), 0}

      ["api", "--hostname", "ghe.acme.dev", "repos/acme/symphony/actions/runs/41/jobs?per_page=100"], _opts ->
        {Jason.encode!(%{"message" => "Not Found"}), 0}

      ["api", "repos/acme/symphony/actions/jobs/7001/logs"], _opts ->
        {"2026-12-11T03:35:02.7Z line", 0}
    end

    assert {:ok, [job]} = PullRequest.attempt_jobs("acme/symphony", "41", 1, gh_runner: runner)

    assert %{
             id: "7001",
             name: "coverage (2/4)",
             conclusion: "FAILURE",
             url: "https://github.com/acme/symphony/actions/runs/41/job/7001",
             started_at: "2026-12-11T03:34:44Z",
             completed_at: "2026-12-11T03:37:59Z",
             steps: [%{name: "Run coverage partition", number: 8, conclusion: "FAILURE"}]
           } = job

    # No attempt reads the latest one.
    assert PullRequest.attempt_jobs("ghe.acme.dev/acme/symphony", "41", nil, gh_runner: runner) == {:error, :invalid_run_jobs_payload}
    assert PullRequest.attempt_jobs("acme", "41", 1, gh_runner: runner) == {:error, :invalid_github_repo}

    assert PullRequest.job_log("acme/symphony", "7001", gh_runner: runner) == {:ok, "2026-12-11T03:35:02.7Z line"}
    assert PullRequest.job_log("acme", "7001", gh_runner: runner) == {:error, :invalid_github_repo}
  end

  test "run_steps reads each job of the run with the steps it ran, and refuses an answer without jobs" do
    runner = fn
      ["run", "view", "21", "--json", "jobs"], _opts ->
        jobs = [
          %{"name" => "release", "conclusion" => "failure", "steps" => [%{"name" => "Checkout", "conclusion" => "success"}, %{"name" => "Build", "conclusion" => "failure"}, "no step"]},
          %{"name" => "notes"},
          "not a job"
        ]

        {Jason.encode!(%{"jobs" => jobs}), 0}

      ["run", "view", "23", "--json", "jobs"], _opts ->
        {Jason.encode!(%{"headSha" => "abc"}), 0}
    end

    assert PullRequest.run_steps("21", gh_runner: runner) ==
             {:ok,
              [
                %{name: "release", conclusion: "FAILURE", steps: [step("Checkout", "SUCCESS"), step("Build", "FAILURE")]},
                %{name: "notes", conclusion: nil, steps: []}
              ]}

    assert PullRequest.run_steps("23", gh_runner: runner) == {:error, :invalid_run_jobs_payload}
  end

  defp step(name, conclusion), do: %{name: name, number: nil, conclusion: conclusion, started_at: nil, completed_at: nil}

  test "branch_workflow_run reads the newest push run of a workflow on a branch, with its commit" do
    fields = "databaseId,number,attempt,status,conclusion,url,createdAt,updatedAt,headSha"

    runner = fn
      ["run", "list", "-R", "acme/symphony", "--branch", "main", "--workflow", "release", "--event", "push", "--limit", "1", "--json", ^fields], _opts ->
        {Jason.encode!([%{"databaseId" => 41, "number" => 785, "attempt" => 2, "status" => "queued", "headSha" => "C90734A1"}]), 0}

      ["run", "list", "-R", "acme/symphony", "--branch", "main", "--workflow", "release", "--event", "push", "--limit", "20", "--json", ^fields], _opts ->
        {Jason.encode!([%{"databaseId" => 41, "number" => 785, "updatedAt" => "2026-12-17T18:50:05Z"}, %{"databaseId" => 40, "number" => 784}]), 0}

      ["run", "list", "-R", "acme/empty", "--branch", "main" | _rest], _opts ->
        {"[]", 0}

      ["run", "list", "-R", "acme/odd", "--branch", "main" | _rest], _opts ->
        {"{}", 0}
    end

    assert {:ok, %{id: "41", number: 785, attempt: 2, status: "QUEUED", head_sha: "C90734A1"}} =
             PullRequest.branch_workflow_run("acme/symphony", "main", "release", gh_runner: runner)

    assert {:ok, [%{number: 785, updated_at: ~U[2026-12-17 18:50:05Z]}, %{number: 784, updated_at: nil}]} =
             PullRequest.branch_workflow_runs("acme/symphony", "main", "release", gh_runner: runner)

    assert {:ok, nil} = PullRequest.branch_workflow_run("acme/empty", "main", "release", gh_runner: runner)
    assert {:error, :invalid_workflow_runs_payload} = PullRequest.branch_workflow_run("acme/odd", "main", "release", gh_runner: runner)
  end

  test "list_commit_runs reads the workflow runs on one commit, of the repo given or the checkout's" do
    runner = fn
      ["run", "list", "--commit", "abc123", "--limit", "100", "--json", "databaseId,workflowName,status,conclusion,url,createdAt"], opts ->
        assert opts[:stderr_to_stdout]
        {Jason.encode!([%{"databaseId" => 21, "workflowName" => "macos", "status" => "in_progress", "conclusion" => ""}]), 0}

      ["run", "list", "--commit", "def456", "--limit", "5", "--json", _fields, "-R", "acme/cycle"], _opts ->
        {"{}", 0}
    end

    assert {:ok, [%{id: "21", workflow_name: "macos", status: "IN_PROGRESS"}]} = PullRequest.list_commit_runs("abc123", gh_runner: runner)

    assert {:error, :invalid_workflow_runs_payload} =
             PullRequest.list_commit_runs("def456", gh_runner: runner, limit: 5, repo: "acme/cycle")
  end

  test "fetch_pr_comments reads paginated top-level PR comments" do
    pr_url = "https://github.example.com/org/repo/pull/42"

    runner = fn
      ["api", "--hostname", "github.example.com", "--paginate", "--slurp", "repos/org/repo/issues/42/comments"], opts ->
        assert opts[:stderr_to_stdout]

        {Jason.encode!([
           [
             %{
               "id" => 1,
               "node_id" => "IC_1",
               "user" => %{"login" => "reviewer"},
               "author_association" => "MEMBER",
               "body" => "Please update the docs.",
               "html_url" => "#{pr_url}#issuecomment-1",
               "created_at" => "2026-05-01T09:00:00Z",
               "updated_at" => "2026-05-01T09:01:00Z"
             }
           ],
           [
             %{
               "id" => 2,
               "user" => %{"login" => "bot"},
               "body" => "CI note.",
               "html_url" => "#{pr_url}#issuecomment-2"
             }
           ]
         ]), 0}
    end

    assert {:ok, comments} =
             PullRequest.fetch_pr_comments(pr_url,
               gh_runner: runner,
               github_enterprise_hosts: ["github.example.com"]
             )

    assert Enum.map(comments, & &1.id) == ["1", "2"]
    assert List.first(comments).kind == "comment"
    assert List.first(comments).author == "reviewer"
    assert List.first(comments).author_association == "MEMBER"
  end

  test "fetch_pr_review_comments preserves file position and review id" do
    pr_url = "https://github.com/org/repo/pull/17"

    runner = fn
      ["api", "--paginate", "--slurp", "repos/org/repo/pulls/17/comments"], opts ->
        assert opts[:stderr_to_stdout]

        {Jason.encode!([
           [
             %{
               "id" => 123,
               "node_id" => "PRRC_123",
               "user" => %{"login" => "reviewer"},
               "body" => "Use the helper here.",
               "html_url" => "#{pr_url}#discussion_r123",
               "path" => "lib/example.ex",
               "position" => 8,
               "original_position" => 6,
               "line" => 42,
               "pull_request_review_id" => 987,
               "commit_id" => "abc123",
               "diff_hunk" => "@@ -1 +1 @@",
               "created_at" => "2026-05-01T09:03:00Z",
               "updated_at" => "2026-05-01T09:05:00Z"
             }
           ]
         ]), 0}
    end

    assert {:ok, [comment]} = PullRequest.fetch_pr_review_comments(pr_url, gh_runner: runner)
    assert comment.kind == "inline_comment"
    assert comment.path == "lib/example.ex"
    assert comment.position == 8
    assert comment.original_position == 6
    assert comment.review_id == "987"
  end

  test "fetch_pr_reviews reads paginated review summaries" do
    pr_url = "https://github.com/org/repo/pull/17"

    runner = fn
      ["api", "--paginate", "--slurp", "repos/org/repo/pulls/17/reviews"], _opts ->
        {Jason.encode!([
           [
             %{
               "id" => 987,
               "node_id" => "PRR_987",
               "user" => %{"login" => "reviewer"},
               "state" => "CHANGES_REQUESTED",
               "body" => "One issue.",
               "html_url" => "#{pr_url}#pullrequestreview-987",
               "commit_id" => "abc123",
               "submitted_at" => "2026-05-01T09:00:00Z"
             }
           ]
         ]), 0}
    end

    assert {:ok, [review]} = PullRequest.fetch_pr_reviews(pr_url, gh_runner: runner)
    assert review.id == "987"
    assert review.author == "reviewer"
    assert review.state == "CHANGES_REQUESTED"
    assert review.submitted_at == ~U[2026-05-01 09:00:00Z]
  end

  test "reply_to_comment posts inline replies and request_review re-requests reviewers" do
    pr_url = "https://github.example.com/org/repo/pull/42"

    runner = fn
      ["api", "--hostname", "github.example.com", "repos/org/repo/pulls/42/comments/123/replies", "-f", "body=Addressed.\n\n<!-- symphony:agent -->"], opts ->
        assert opts[:stderr_to_stdout]
        {"{}", 0}

      ["pr", "edit", ^pr_url, "--add-reviewer", "reviewer", "--add-reviewer", "maintainer"], opts ->
        assert opts[:stderr_to_stdout]
        {"", 0}
    end

    assert :ok =
             PullRequest.reply_to_comment(
               pr_url,
               %{id: "123", kind: "inline_comment"},
               "Addressed.",
               gh_runner: runner,
               github_enterprise_hosts: ["github.example.com"]
             )

    assert :ok =
             PullRequest.request_review(pr_url, ["reviewer", "reviewer", "maintainer"],
               gh_runner: runner,
               github_enterprise_hosts: ["github.example.com"]
             )
  end

  test "reply_to_comment can fall back to an inline comment node id" do
    pr_url = "https://github.example.com/org/repo/pull/42"

    runner = fn
      ["api", "--hostname", "github.example.com", "repos/org/repo/pulls/42/comments/PRRC_kwDO/replies", "-f", "body=Addressed.\n\n<!-- symphony:agent -->"], opts ->
        assert opts[:stderr_to_stdout]
        {"{}", 0}
    end

    assert :ok =
             PullRequest.reply_to_comment(
               pr_url,
               %{node_id: "PRRC_kwDO", kind: "inline_comment"},
               "Addressed.",
               gh_runner: runner,
               github_enterprise_hosts: ["github.example.com"]
             )
  end

  test "fetch_activity rejects non-allowlisted github-like hosts before gh commands" do
    pr_url = "https://github-evil.attacker.tld/org/repo/pull/42"

    runner = fn args, _opts ->
      send(self(), {:gh_called, args})
      {"", 1}
    end

    assert {:error, :invalid_pr_url} =
             PullRequest.fetch_activity(pr_url, gh_runner: runner, github_enterprise_hosts: [])

    refute_receive {:gh_called, _args}
  end

  test "fetch_activity accepts www.github.com through the public GitHub API host" do
    pr_url = "https://www.github.com/org/repo/pull/42"

    runner = fn
      ["pr", "view", ^pr_url, "--json", _fields], _opts ->
        {Jason.encode!(%{
           "number" => 42,
           "state" => "OPEN",
           "updatedAt" => "2026-05-01T10:00:00Z",
           "comments" => [],
           "reviews" => []
         }), 0}

      ["api", "repos/org/repo/pulls/42/comments"], _opts ->
        send(self(), :used_public_github_api_host)
        {Jason.encode!([]), 0}
    end

    assert {:ok, _activity} = PullRequest.fetch_activity(pr_url, gh_runner: runner)
    assert_receive :used_public_github_api_host
  end

  test "reply and review commands reject non-allowlisted github-like hosts" do
    pr_url = "https://www.github.com.evil.tld/org/repo/pull/42"

    runner = fn args, _opts ->
      send(self(), {:gh_called, args})
      {"", 1}
    end

    assert {:error, :invalid_pr_url} =
             PullRequest.reply_to_comment(pr_url, %{id: "123", kind: "inline_comment"}, "Addressed.",
               gh_runner: runner,
               github_enterprise_hosts: []
             )

    assert {:error, :invalid_pr_url} =
             PullRequest.reply_to_comment(pr_url, %{id: "123", kind: "comment"}, "Addressed.",
               gh_runner: runner,
               github_enterprise_hosts: []
             )

    assert {:error, :invalid_pr_url} =
             PullRequest.request_review(pr_url, ["reviewer"], gh_runner: runner, github_enterprise_hosts: [])

    refute_receive {:gh_called, _args}
  end

  describe "auto-merge" do
    @request %{pr_node_id: "PR_node", head_sha: "head-1", pr_number: 42, pr_title: "Ship it", pr_description: "Body"}

    test "enable_auto_merge sends a squash auto-merge for the observed head with the PR title and body" do
      pr_url = "https://github.example.com/org/repo/pull/42"

      runner = fn ["api", "--hostname", "github.example.com", "graphql" | fields], opts ->
        assert opts[:stderr_to_stdout]
        assert ["-f", "query=" <> query | rest] = fields
        assert query =~ "enablePullRequestAutoMerge"
        assert query =~ "mergeMethod: SQUASH"

        assert rest == [
                 "-f",
                 "pullRequestId=PR_node",
                 "-f",
                 "expectedHeadOid=head-1",
                 "-f",
                 "commitHeadline=Ship it (#42)",
                 "-f",
                 "commitBody=Body"
               ]

        {~s({"data":{}}), 0}
      end

      assert :ok = PullRequest.enable_auto_merge(pr_url, @request, gh_runner: runner, github_enterprise_hosts: ["github.example.com"])
    end

    test "enable_auto_merge reports a PR that can already merge, and other failures as they are" do
      pr_url = "https://github.com/org/repo/pull/42"
      clean = fn ["api", "graphql" | _fields], _opts -> {"gh: Pull request Pull request is in clean status (enablePullRequestAutoMerge)", 1} end
      denied = fn ["api", "graphql" | _fields], _opts -> {"gh: Auto merge is not allowed for this repository", 1} end

      assert {:error, :clean_status} = PullRequest.enable_auto_merge(pr_url, @request, gh_runner: clean)

      moved = fn ["api", "graphql" | _fields], _opts ->
        {~s(gh: Failed to add PR #164: expected head oid does not match the current head oid \(enablePullRequestAutoMerge\)), 1}
      end

      assert {:error, :head_moved} = PullRequest.enable_auto_merge(pr_url, @request, gh_runner: moved)

      assert {:error, {:gh_failed, _args, 1, "gh: Auto merge is not allowed" <> _}} =
               PullRequest.enable_auto_merge(pr_url, @request, gh_runner: denied)

      assert {:error, :invalid_pr_url} = PullRequest.enable_auto_merge("https://example.com/nope", @request, gh_runner: clean)
    end

    test "list_open_pull_requests reads the repository's open PRs and their files in one query" do
      pr_url = "https://github.com/org/repo/pull/42"
      test_pid = self()

      payload =
        Jason.encode!(%{
          "data" => %{
            "repository" => %{
              "pullRequests" => %{
                "nodes" => [
                  %{
                    "number" => 7,
                    "url" => "https://github.com/org/repo/pull/7",
                    "title" => "Human change",
                    "headRefOid" => "abc123",
                    "headRefName" => "auto/TP-7",
                    "files" => %{"nodes" => [%{"path" => "lib/app.ex"}, %{"path" => nil}, %{"path" => "README.md"}]}
                  },
                  %{"number" => "8", "url" => nil, "title" => nil, "headRefOid" => nil, "files" => nil},
                  "not a node"
                ]
              }
            }
          }
        })

      runner = fn ["api", "graphql", "-f", "query=" <> query, "-f", "owner=org", "-f", "name=repo"], _opts ->
        send(test_pid, {:query, query})
        {payload, 0}
      end

      assert {:ok, [first, second]} = PullRequest.list_open_pull_requests(pr_url, gh_runner: runner)

      assert first == %{
               number: 7,
               url: "https://github.com/org/repo/pull/7",
               title: "Human change",
               head_sha: "abc123",
               head_branch: "auto/TP-7",
               files: ["lib/app.ex", "README.md"]
             }

      assert second == %{number: nil, url: nil, title: nil, head_sha: nil, head_branch: nil, files: []}
      assert_received {:query, query}
      assert query =~ "pullRequests(states: OPEN, first: 100"
      assert query =~ "headRefName"
      assert query =~ "files(first: 100)"
    end

    test "list_repo_open_pull_requests reads a repository named by its slug, on github.com or an enterprise host" do
      payload = ~s({"data":{"repository":{"pullRequests":{"nodes":[{"number":3,"url":"https://github.com/org/repo/pull/3","headRefName":"tony/tp-3"}]}}}})

      github_com = fn ["api", "graphql", "-f", "query=" <> _query, "-f", "owner=org", "-f", "name=repo"], _opts -> {payload, 0} end

      enterprise = fn ["api", "--hostname", "git.example.com", "graphql", "-f", "query=" <> _query, "-f", "owner=org", "-f", "name=repo"], _opts ->
        {payload, 0}
      end

      denied = fn ["api", "graphql" | _fields], _opts -> {"gh: Bad credentials", 1} end

      list = &PullRequest.list_repo_open_pull_requests(&1, gh_runner: &2)

      assert {:ok, [%{number: 3, head_branch: "tony/tp-3"}]} = list.("org/repo", github_com)
      assert {:ok, [%{number: 3}]} = list.("git.example.com/org/repo", enterprise)
      assert {:error, {:gh_failed, _args, 1, "gh: Bad credentials" <> _}} = list.("org/repo", denied)
      assert {:error, :invalid_github_repo} = list.("repo", denied)
    end

    test "list_open_pull_requests reports a bad URL, a gh failure and an unexpected answer" do
      pr_url = "https://github.com/org/repo/pull/42"
      answer = fn output -> fn ["api", "graphql" | _fields], _opts -> {output, 0} end end
      denied = fn ["api", "graphql" | _fields], _opts -> {"gh: Resource not accessible by integration", 1} end

      list = &PullRequest.list_open_pull_requests(pr_url, gh_runner: &1)

      assert {:error, :invalid_pr_url} = PullRequest.list_open_pull_requests("https://example.com/nope", gh_runner: denied)
      assert {:error, {:gh_failed, _args, 1, "gh: Resource not accessible" <> _}} = list.(denied)
      assert {:error, {:invalid_open_pull_requests_payload, "not json"}} = list.(answer.("not json"))
      assert {:error, :invalid_open_pull_requests_payload} = list.(answer.(~s({"data":{"repository":null}})))
    end

    test "disable_auto_merge turns auto-merge off for the PR node, and reports failures as they are" do
      pr_url = "https://github.com/org/repo/pull/42"

      runner = fn ["api", "graphql", "-f", "query=" <> query, "-f", "pullRequestId=PR_node"], _opts ->
        assert query =~ "disablePullRequestAutoMerge"
        {~s({"data":{}}), 0}
      end

      denied = fn ["api", "graphql" | _fields], _opts -> {"gh: Resource not accessible by integration", 1} end

      assert :ok = PullRequest.disable_auto_merge(pr_url, "PR_node", gh_runner: runner)
      assert {:error, {:gh_failed, _args, 1, "gh: Resource not accessible" <> _}} = PullRequest.disable_auto_merge(pr_url, "PR_node", gh_runner: denied)
      assert {:error, :invalid_pr_url} = PullRequest.disable_auto_merge("https://example.com/nope", "PR_node", gh_runner: runner)
    end

    test "squash_merge merges the observed head and falls back to the bare title or an empty headline" do
      pr_url = "https://github.com/org/repo/pull/42"
      test_pid = self()

      runner = fn ["api", "graphql", "-f", "query=" <> query | fields], _opts ->
        send(test_pid, {:mutation, query, fields})
        {"{}", 0}
      end

      assert :ok = PullRequest.squash_merge(pr_url, %{@request | pr_number: nil}, gh_runner: runner)
      assert_received {:mutation, query, fields}
      assert query =~ "mergePullRequest"
      assert "commitHeadline=Ship it" in fields

      assert :ok = PullRequest.squash_merge(pr_url, %{pr_node_id: "PR_node", head_sha: "head-1"}, gh_runner: runner)
      assert_received {:mutation, _query, fields}
      assert "commitHeadline=" in fields
      assert "commitBody=" in fields
    end

    test "close patches the pull request to the closed state" do
      pr_url = "https://github.com/org/repo/pull/42"

      runner = fn ["api", "repos/org/repo/pulls/42", "--method", "PATCH", "-f", "state=closed"], _opts ->
        {~s({"state":"closed"}), 0}
      end

      assert :ok = PullRequest.close(pr_url, gh_runner: runner)
      assert {:error, :invalid_pr_url} = PullRequest.close("https://example.com/nope", gh_runner: runner)

      denied = fn _args, _opts -> {"gh: Resource not accessible by integration", 1} end
      assert {:error, {:gh_failed, _args, 1, "gh: Resource not accessible" <> _}} = PullRequest.close(pr_url, gh_runner: denied)
    end

    test "close with a comment posts it on the pull request first, and a refused comment leaves it open" do
      pr_url = "https://github.com/org/repo/pull/42"
      test_pid = self()

      runner = fn args, _opts ->
        send(test_pid, {:gh, args})
        {"{}", 0}
      end

      assert :ok = PullRequest.close(pr_url, gh_runner: runner, comment: "Cancelled: superseded")
      assert_received {:gh, ["api", "repos/org/repo/issues/42/comments", "--method", "POST", "-f", "body=Cancelled: superseded"]}
      assert_received {:gh, ["api", "repos/org/repo/pulls/42", "--method", "PATCH", "-f", "state=closed"]}

      denied = fn args, _opts ->
        send(test_pid, {:gh, args})
        {"gh: Resource not accessible by integration", 1}
      end

      assert {:error, {:gh_failed, _args, 1, _output}} = PullRequest.close(pr_url, gh_runner: denied, comment: "Cancelled")
      assert_received {:gh, ["api", "repos/org/repo/issues/42/comments" | _rest]}
      refute_received {:gh, ["api", "repos/org/repo/pulls/42" | _rest]}
    end

    test "change_base retargets the pull request to another base branch" do
      pr_url = "https://github.com/org/repo/pull/42"

      runner = fn ["api", "repos/org/repo/pulls/42", "--method", "PATCH", "-f", "base=main"], _opts -> {~s({"base":{"ref":"main"}}), 0} end

      assert :ok = PullRequest.change_base(pr_url, "main", gh_runner: runner)
      assert {:error, :invalid_pr_url} = PullRequest.change_base("https://example.com/nope", "main", gh_runner: runner)

      denied = fn _args, _opts -> {"gh: Resource not accessible by integration", 1} end
      assert {:error, {:gh_failed, _args, 1, "gh: Resource not accessible" <> _}} = PullRequest.change_base(pr_url, "main", gh_runner: denied)
    end

    test "update_branch asks GitHub to merge the base in for the expected head" do
      pr_url = "https://github.com/org/repo/pull/42"

      ok = fn ["api", "repos/org/repo/pulls/42/update-branch", "--method", "PUT", "-f", "expected_head_sha=head-1"], _opts -> {~s({"message":"Updating pull request branch."}), 0} end
      conflict = fn _args, _opts -> {"{\"message\":\"merge conflict between base and head\"}\ngh: merge conflict between base and head (HTTP 422)", 1} end
      stale = fn _args, _opts -> {"gh: expected head sha didn't match current head ref. (HTTP 422)", 1} end
      unavailable = fn _args, _opts -> {:error, :enoent} end

      assert :ok = PullRequest.update_branch(pr_url, "head-1", gh_runner: ok)
      assert {:error, :conflict} = PullRequest.update_branch(pr_url, "head-1", gh_runner: conflict)
      assert {:error, {:gh_failed, _args, 1, _output}} = PullRequest.update_branch(pr_url, "head-1", gh_runner: stale)
      assert {:error, :enoent} = PullRequest.update_branch(pr_url, "head-1", gh_runner: unavailable)
      assert {:error, :invalid_pr_url} = PullRequest.update_branch("https://github.com/org/repo/issues/42", "head-1", gh_runner: ok)
    end

    test "cancel_stale_runs cancels the head's unfinished workflow runs and names them" do
      pr_url = "https://github.com/org/repo/pull/42"
      parent = self()

      runs =
        Jason.encode!(%{
          "workflow_runs" => [
            %{"id" => 1, "status" => "in_progress"},
            %{"id" => 2, "status" => "queued"},
            %{"id" => 3, "status" => "completed"}
          ]
        })

      runner = fn
        ["api", "repos/org/repo/actions/runs?head_sha=head-1&per_page=100"], _opts -> {runs, 0}
        ["api", "repos/org/repo/actions/runs/" <> _ = endpoint, "--method", "POST"], _opts -> send(parent, {:cancel, endpoint}) && {"", 0}
      end

      assert {:ok, [1, 2]} = PullRequest.cancel_stale_runs(pr_url, "head-1", gh_runner: runner)
      assert_received {:cancel, "repos/org/repo/actions/runs/1/cancel"}
      assert_received {:cancel, "repos/org/repo/actions/runs/2/cancel"}

      refused = fn
        ["api", "repos/org/repo/actions/runs?" <> _], _opts -> {runs, 0}
        _cancel, _opts -> {"gh: Cannot cancel a workflow run that is completed. (HTTP 409)", 1}
      end

      assert {:error, {:gh_failed, _args, 1, "gh: Cannot cancel" <> _}} = PullRequest.cancel_stale_runs(pr_url, "head-1", gh_runner: refused)
      not_runs = fn _args, _opts -> {"[]", 0} end
      unavailable = fn _args, _opts -> {:error, :enoent} end
      assert {:error, :invalid_workflow_runs_payload} = PullRequest.cancel_stale_runs(pr_url, "head-1", gh_runner: not_runs)
      assert {:error, :enoent} = PullRequest.cancel_stale_runs(pr_url, "head-1", gh_runner: unavailable)
      assert {:error, :invalid_pr_url} = PullRequest.cancel_stale_runs("https://github.com/org/repo/issues/42", "head-1", gh_runner: runner)
    end
  end

  describe "merge_commit_sha/2" do
    test "returns the merge commit of a merged pull request and nil for an open one" do
      runner = fn
        ["api", "repos/acme/symphony/pulls/132"], _opts -> {~s({"merged": true, "merge_commit_sha": "9f54098b96666e6e"}), 0}
        ["api", "repos/acme/symphony/pulls/133"], _opts -> {~s({"merged": false, "merge_commit_sha": "abc"}), 0}
        ["api", "--hostname", "ghe.example.com", "repos/acme/symphony/pulls/7"], _opts -> {~s({"merged": true, "merge_commit_sha": "def"}), 0}
      end

      assert {:ok, "9f54098b96666e6e"} = PullRequest.merge_commit_sha("https://github.com/acme/symphony/pull/132", gh_runner: runner)
      assert {:ok, nil} = PullRequest.merge_commit_sha("https://github.com/acme/symphony/pull/133", gh_runner: runner)

      assert {:ok, "def"} =
               PullRequest.merge_commit_sha("https://ghe.example.com/acme/symphony/pull/7", gh_runner: runner, github_enterprise_hosts: ["ghe.example.com"])
    end

    test "reports a bad URL, payload or gh failure" do
      pr_url = "https://github.com/a/b/pull/1"
      answer = fn output, status -> [gh_runner: fn _args, _opts -> {output, status} end] end

      assert {:error, :invalid_pr_url} = PullRequest.merge_commit_sha("https://github.com/acme/symphony", answer.("", 0))
      assert {:error, :invalid_pr_payload} = PullRequest.merge_commit_sha(pr_url, answer.("[]", 0))
      assert {:error, {:invalid_pr_payload, _message}} = PullRequest.merge_commit_sha(pr_url, answer.("nope", 0))
      assert {:error, {:gh_failed, _args, 1, "boom"}} = PullRequest.merge_commit_sha(pr_url, answer.("boom", 1))
    end
  end

  describe "commit_included?/4" do
    test "compares the commit with the head in the pull request's repository" do
      pr_url = "https://github.com/acme/symphony/pull/132"

      runner = fn args, _opts ->
        assert ["api", "repos/acme/symphony/compare/" <> range, "--jq", ".status"] = args

        case range do
          "m1...b" -> {"ahead\n", 0}
          "m2...b" -> {"identical\n", 0}
          "m3...b" -> {"behind\n", 0}
          "m4...b" -> {"diverged\n", 0}
          "m5...b" -> {"sideways\n", 0}
          "m6...b" -> {"Not Found", 1}
        end
      end

      assert {:ok, true} = PullRequest.commit_included?(pr_url, "m1", "b", gh_runner: runner)
      assert {:ok, true} = PullRequest.commit_included?(pr_url, "m2", "b", gh_runner: runner)
      assert {:ok, false} = PullRequest.commit_included?(pr_url, "m3", "b", gh_runner: runner)
      assert {:ok, false} = PullRequest.commit_included?(pr_url, "m4", "b", gh_runner: runner)

      assert {:error, {:unexpected_compare_status, "sideways"}} =
               PullRequest.commit_included?(pr_url, "m5", "b", gh_runner: runner)

      assert {:error, {:gh_failed, _args, 1, "Not Found"}} = PullRequest.commit_included?(pr_url, "m6", "b", gh_runner: runner)
      assert {:error, :invalid_pr_url} = PullRequest.commit_included?("not a url", "m1", "b", gh_runner: runner)
    end
  end

  describe "compare_to_branch/4" do
    test "reads how the branch stands to the commit, its changed files and the commits the commit lacks" do
      runner = fn
        ["api", "repos/acme/symphony/compare/b1...main", "--jq", _jq], _opts ->
          {~s({"status":"ahead","total":2,"files":["lib/a.ex",null],"commits":["ABC1234",null,"def5678"]}\n), 0}

        ["api", "--hostname", "ghe.example", "repos/acme/symphony/compare/b1...release%2F1", "--jq", _jq], _opts ->
          {~s({"status":"identical","total":0,"files":[],"commits":[]}\n), 0}
      end

      assert PullRequest.compare_to_branch("acme/symphony", "b1", "main", gh_runner: runner) ==
               {:ok, %{status: "ahead", files: ["lib/a.ex"], commits: ["abc1234", "def5678"], total_commits: 2}}

      assert {:ok, %{status: "identical", commits: []}} = PullRequest.compare_to_branch("ghe.example/acme/symphony", "b1", "release/1", gh_runner: runner)
    end

    test "reports an unreadable compare or repository" do
      output = fn output -> fn _args, _opts -> output end end

      compare = fn repo, result -> PullRequest.compare_to_branch(repo, "b1", "main", gh_runner: output.(result)) end

      assert {:error, :invalid_compare_payload} = compare.("acme/symphony", {~s({"status":1}), 0})
      assert {:error, :invalid_compare_payload} = compare.("acme/symphony", {"not json", 0})
      assert {:error, {:gh_failed, _args, 1, "Not Found"}} = compare.("acme/symphony", {"Not Found", 1})
      assert {:error, :invalid_github_repo} = compare.("symphony", {"", 0})
    end
  end

  describe "branch_head/3" do
    test "reads the commit the branch is at, lowercase" do
      sha = "B98572E58594A4F0C3B1E2D3C4B5A69788796A5B"

      runner = fn
        ["api", "repos/acme/symphony/commits/main", "--jq", ".sha"], _opts -> {sha <> "\n", 0}
        ["api", "--hostname", "ghe.example", "repos/acme/symphony/commits/release%2F1", "--jq", ".sha"], _opts -> {sha, 0}
      end

      assert PullRequest.branch_head("acme/symphony", "main", gh_runner: runner) == {:ok, String.downcase(sha)}
      assert PullRequest.branch_head("ghe.example/acme/symphony", "release/1", gh_runner: runner) == {:ok, String.downcase(sha)}
    end

    test "reports an unreadable head or repository" do
      head = fn repo, result -> PullRequest.branch_head(repo, "main", gh_runner: fn _args, _opts -> result end) end

      assert {:error, :invalid_branch_head_payload} = head.("acme/symphony", {"null\n", 0})
      assert {:error, {:gh_failed, _args, 1, "Not Found"}} = head.("acme/symphony", {"Not Found", 1})
      assert {:error, :invalid_github_repo} = head.("symphony", {"", 0})
    end
  end

  describe "fetch_diff/2" do
    test "reads the pull request's head and base branch, then counts the files the compare changes" do
      pr_url = "https://github.com/acme/symphony/pull/132"

      runner = fn
        ["api", "repos/acme/symphony/pulls/132", "--jq", _jq], _opts -> {~s({"head":"h1","base_ref":"release/1"}\n), 0}
        ["api", "repos/acme/symphony/compare/release%2F1...h1", "--jq", _jq], _opts -> {~s({"base":"b1","changed_files":3}\n), 0}
      end

      assert {:ok, diff} = PullRequest.fetch_diff(pr_url, gh_runner: runner)
      assert diff == %{head: "h1", base: "b1", base_ref: "release/1", changed_files: 3}
    end

    test "reports an unreadable pull request, compare or url" do
      pr_url = "https://github.com/acme/symphony/pull/132"
      pr = fn output -> fn ["api", "repos/acme/symphony/pulls/132" | _rest], _opts -> {output, 0} end end

      compare = fn output ->
        fn
          ["api", "repos/acme/symphony/pulls/132" | _rest], _opts -> {~s({"head":"h1","base_ref":"main"}), 0}
          ["api", "repos/acme/symphony/compare/main...h1" | _rest], _opts -> output
        end
      end

      assert {:error, :invalid_diff_payload} = PullRequest.fetch_diff(pr_url, gh_runner: pr.(~s({"head":null})))
      assert {:error, :invalid_diff_payload} = PullRequest.fetch_diff(pr_url, gh_runner: pr.("nope"))
      assert {:error, :invalid_diff_payload} = PullRequest.fetch_diff(pr_url, gh_runner: compare.({~s({"base":"b1"}), 0}))
      assert {:error, {:gh_failed, _args, 1, "Not Found"}} = PullRequest.fetch_diff(pr_url, gh_runner: compare.({"Not Found", 1}))
      assert {:error, :invalid_pr_url} = PullRequest.fetch_diff("not a url", gh_runner: pr.(""))
    end
  end

  describe "fetch_summary/2" do
    test "reads a pull request's title, body, state, review decision, size and checks in one gh call" do
      test_pid = self()
      pr_url = "https://github.com/acme/app/pull/448"

      runner = fn args, _opts ->
        send(test_pid, {:gh, args})

        {Jason.encode!(%{
           "number" => 448,
           "url" => pr_url,
           "title" => "TP-892 Retire two review steps",
           "body" => "## This PR\n\nGone.",
           "state" => "OPEN",
           "reviewDecision" => "",
           "changedFiles" => 12,
           "additions" => 120,
           "deletions" => 480,
           "headRefName" => "auto/TP-892",
           "headRefOid" => "abc",
           "statusCheckRollup" => [
             %{"name" => "test", "status" => "COMPLETED", "conclusion" => "SUCCESS"},
             %{"name" => "lint", "status" => "IN_PROGRESS", "conclusion" => nil}
           ]
         }), 0}
      end

      assert {:ok,
              %{
                number: 448,
                url: ^pr_url,
                title: "TP-892 Retire two review steps",
                body: "## This PR\n\nGone.",
                state: "OPEN",
                review_decision: nil,
                changed_files: 12,
                additions: 120,
                deletions: 480,
                head_ref_name: "auto/TP-892",
                checks: "pending"
              }} = PullRequest.fetch_summary(pr_url, gh_runner: runner)

      assert_received {:gh, ["pr", "view", ^pr_url, "--json", fields]}
      assert fields =~ "statusCheckRollup"
    end

    test "answers an error for a bad URL, a failed gh call or an unreadable payload" do
      pr_url = "https://github.com/acme/app/pull/448"
      assert {:error, :invalid_pr_url} = PullRequest.fetch_summary("https://example.com/x", gh_runner: fn _args, _opts -> flunk("no call") end)

      answering = fn output, status ->
        PullRequest.fetch_summary(pr_url, gh_runner: fn _args, _opts -> {output, status} end)
      end

      assert {:error, {:gh_failed, _args, 1, "Not Found"}} = answering.("Not Found", 1)
      assert {:error, :invalid_pr_payload} = answering.("[]", 0)
      assert {:error, {:invalid_pr_payload, _message}} = answering.("not json", 0)
      assert {:ok, %{url: ^pr_url, checks: nil}} = answering.("{}", 0)
    end
  end

  describe "fetch_description/2" do
    test "reads the pull request's number, url, title and description in one gh call" do
      test_pid = self()
      pr_url = "https://github.com/acme/app/pull/1236"

      runner = fn args, _opts ->
        send(test_pid, {:gh, args})
        {Jason.encode!(%{"number" => 1236, "url" => pr_url, "title" => "SY-17: random failures", "body" => "## This PR\n\nWhy each was random."}), 0}
      end

      assert {:ok, %{number: 1236, url: ^pr_url, title: "SY-17: random failures", body: "## This PR\n\nWhy each was random."} = pr} =
               PullRequest.fetch_description(pr_url, gh_runner: runner)

      assert Map.keys(pr) |> Enum.sort() == [:body, :number, :title, :url]
      assert_received {:gh, ["pr", "view", ^pr_url, "--json", "number,url,title,body"]}
    end

    test "a pull request GitHub doesn't have is not found, and a failed read is the error" do
      pr_url = "https://github.com/acme/app/pull/9999"

      answering = fn output, status ->
        PullRequest.fetch_description(pr_url, gh_runner: fn _args, _opts -> {output, status} end)
      end

      assert {:error, :not_found} = answering.("GraphQL: Could not resolve to a PullRequest with the number of 9999.\n", 1)
      assert {:error, {:gh_failed, _args, 1, "HTTP 502"}} = answering.("HTTP 502", 1)
      assert {:ok, %{title: nil, body: nil, url: ^pr_url}} = answering.("{}", 0)
    end
  end

  describe "fetch_page/2" do
    test "reads the summary plus dates, changed files, commits and check counts in one gh call" do
      test_pid = self()
      pr_url = "https://github.com/acme/app/pull/448"

      runner = fn args, _opts ->
        send(test_pid, {:gh, args})

        {Jason.encode!(%{
           "number" => 448,
           "url" => pr_url,
           "title" => "TP-892 Retire two review steps",
           "body" => "## This PR\n\nGone.",
           "state" => "MERGED",
           "reviewDecision" => "APPROVED",
           "changedFiles" => 2,
           "additions" => 12,
           "deletions" => 48,
           "headRefName" => "auto/TP-892",
           "headRefOid" => "c2",
           "createdAt" => "2026-10-12T09:00:00Z",
           "mergedAt" => "2026-10-13T15:00:00Z",
           "files" => [%{"path" => "lib/a.ex", "additions" => 10, "deletions" => 8}, %{"path" => "README.md", "additions" => 2}, %{"additions" => 1}],
           "commits" => [
             %{"oid" => "c1", "committedDate" => "2026-10-12T09:00:00Z"},
             %{"oid" => "c2", "committedDate" => "2026-10-13T08:00:00Z"},
             %{"oid" => "c3", "committedDate" => "not a date"},
             %{"committedDate" => "2026-10-14T08:00:00Z"}
           ],
           "statusCheckRollup" => [
             %{"name" => "test", "status" => "COMPLETED", "conclusion" => "SUCCESS"},
             %{"name" => "lint", "status" => "COMPLETED", "conclusion" => "FAILURE"},
             %{"name" => "docs", "status" => "IN_PROGRESS", "conclusion" => nil}
           ]
         }), 0}
      end

      assert {:ok, page} = PullRequest.fetch_page(pr_url, gh_runner: runner)

      assert %{
               number: 448,
               title: "TP-892 Retire two review steps",
               state: "MERGED",
               review_decision: "APPROVED",
               changed_files: 2,
               checks: "failed",
               created_at: ~U[2026-10-12 09:00:00Z],
               merged_at: ~U[2026-10-13 15:00:00Z],
               last_pushed_at: ~U[2026-10-13 08:00:00Z],
               commits: ["c1", "c2", "c3"],
               check_counts: %{passed: 1, failed: 1, pending: 1}
             } = page

      assert page.files == [%{path: "lib/a.ex", additions: 10, deletions: 8}, %{path: "README.md", additions: 2, deletions: 0}]
      assert_received {:gh, ["pr", "view", ^pr_url, "--json", fields]}
      assert fields =~ "files,commits"
    end

    test "a pull request GitHub doesn't have is not found, without dates it has none" do
      pr_url = "https://github.com/acme/app/pull/9999"
      missing = "GraphQL: Could not resolve to a PullRequest with the number of 9999. (repository.pullRequest)\n"

      answering = fn output, status ->
        PullRequest.fetch_page(pr_url, gh_runner: fn _args, _opts -> {output, status} end)
      end

      assert {:error, :not_found} = answering.(missing, 1)
      assert {:error, {:gh_failed, _args, 1, "HTTP 502"}} = answering.("HTTP 502", 1)
      assert {:ok, %{created_at: nil, merged_at: nil, last_pushed_at: nil} = page} = answering.("{}", 0)
      assert %{files: [], commits: []} = page
      assert page.check_counts == %{passed: 0, failed: 0, pending: 0}
      assert {:error, :timeout} = PullRequest.fetch_page(pr_url, gh_runner: fn _args, _opts -> {:error, :timeout} end)
    end
  end

  test "a head's checks fail when one finished without passing, else wait while one runs, else pass" do
    assert PullRequest.checks_outcome([]) == nil
    assert PullRequest.checks_outcome([%{status: "COMPLETED", conclusion: "SUCCESS"}, %{status: "COMPLETED", conclusion: "SKIPPED"}]) == "passed"
    assert PullRequest.checks_outcome([%{status: "COMPLETED", conclusion: "SUCCESS"}, %{status: "QUEUED", conclusion: nil}]) == "pending"
    assert PullRequest.checks_outcome([%{status: "COMPLETED", conclusion: "FAILURE"}, %{status: "QUEUED", conclusion: nil}]) == "failed"
  end

  defp flush_gh do
    receive do
      {:gh, _args} -> flush_gh()
    after
      0 -> :ok
    end
  end
end
