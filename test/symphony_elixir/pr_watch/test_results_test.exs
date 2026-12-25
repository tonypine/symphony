defmodule SymphonyElixir.PrWatch.TestResultsTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias SymphonyElixir.{FailingTests, Handoff}
  alias SymphonyElixir.Linear.Issue
  alias SymphonyElixir.PrDecision.Action
  alias SymphonyElixir.PrWatch.{Attempts, TestResults}

  @now ~U[2026-12-24 18:00:00Z]
  @pr_url "https://github.com/acme/app/pull/52"
  @failed %{name: "src/a.test.ts > adds", file: "src/a.test.ts", job: "checks"}

  setup do
    n = System.unique_integer([:positive])
    %{ticket: %{repo_key: "test-results-#{n}", issue_id: "issue-test-results-#{n}", identifier: "TR-#{n}", issue: %Issue{id: "issue-test-results-#{n}", identifier: "TR-#{n}"}}}
  end

  # `gh` for a pull request whose commits are `own` and whose newest commit to change the file is `changed`.
  defp gh(own, changed) do
    test_pid = self()

    fn args, _opts ->
      path = List.last(args)
      send(test_pid, {:gh, path})
      commits = &Enum.map(&1, fn sha -> %{sha: sha} end)
      if path =~ "/compare/", do: {Jason.encode!(%{commits: commits.(own)}), 0}, else: {Jason.encode!(commits.(changed)), 0}
    end
  end

  defp opts(gh \\ fn args, _opts -> flunk("asked GitHub #{inspect(args)}") end), do: [now: @now, terminal_states: ["Done"], gh_runner: gh]

  defp read(attrs), do: Map.merge(%{pr: :open, pr_url: @pr_url, base_ref: "main", head_sha: "head-1", ci: :red, red_kind: :failure, passed_checks: [], run_ids: ["7"]}, Map.new(attrs))
  defp red(attrs \\ []), do: read([failure: %{check: "checks", error: "boom", head_sha: "head-1", tests: [@failed]}, failed_log: %{}] ++ attrs)
  defp learn(attempts, read, ctx, opts), do: TestResults.learn(attempts, read, ctx.ticket, opts)
  defp known(ctx), do: FailingTests.list(ctx.ticket.repo_key, opts())
  defp flakes(ctx), do: Enum.filter(Handoff.signals(ctx.ticket.repo_key, ctx.ticket.issue_id), &(&1.name == "ci_flake"))

  test "a job that passes on the commit its test failed on is a flake, for the repository and on the ticket", ctx do
    attempts = learn(Attempts.new(), red(), ctx, opts())
    assert %{red_tests: [%{name: "src/a.test.ts > adds", job: "checks", head_sha: "head-1"}]} = attempts
    assert [%{reds: reds}] = known(ctx)
    assert %{head_sha: "head-1", pr_url: @pr_url} = reds[ctx.ticket.issue_id]

    # Its rerun has not reported: nothing is learned, nor from a read GitHub did not give or a closed pull request.
    assert learn(attempts, read(ci: :pending), ctx, opts()) == attempts
    assert learn(attempts, nil, ctx, opts()) == attempts
    assert learn(attempts, read(pr: :merged, passed_checks: ["checks"]), ctx, opts()) == attempts

    green = read(pr: :draft, ci: :green, passed_checks: ["checks"])
    log = capture_log(fn -> assert %{red_tests: []} = learn(attempts, green, ctx, opts()) end)
    assert log =~ "pr_watch.flake issue_id=#{ctx.ticket.issue_id} issue_identifier=#{ctx.ticket.identifier}"
    assert [%{reds: reds, flakes: %{count: 1, seen_on: [on]}}] = known(ctx)
    assert {reds, on} == {%{}, ctx.ticket.identifier}
    assert [%{details: %{sha: "head-1", runs: ["7"], jobs: ["checks"], tests: ["src/a.test.ts > adds"]}}] = flakes(ctx)

    # The head it first failed on is kept as it passes and fails on others.
    assert %{first_red_heads: %{"src/a.test.ts > adds" => "head-1"}} = attempts
    assert %{first_red_heads: %{"src/a.test.ts > adds" => "head-1"}} = learn(learn(attempts, green, ctx, opts()), red(head_sha: "head-2"), ctx, opts())
  end

  test "a job that passes on a new commit was fixed by the pull request's own commit that changed the test", ctx do
    attempts = learn(Attempts.new(), red(), ctx, opts())
    green = read(head_sha: "head-3", ci: :green, passed_checks: ["checks"])
    gh = gh(["head-0", "head-1", "head-2", "head-3"], ["head-2"])

    log = capture_log(fn -> assert %{red_tests: []} = learn(attempts, green, ctx, opts(gh)) end)
    assert log =~ "commit=head-2 test=\"src/a.test.ts > adds\""
    assert_received {:gh, "repos/acme/app/compare/main...head-3"}
    assert_received {:gh, "repos/acme/app/commits?" <> query}
    assert URI.decode_query(query) == %{"path" => "src/a.test.ts", "per_page" => "1", "sha" => "head-3"}

    identifier = ctx.ticket.identifier
    assert [%{reds: reds, flakes: nil, fixed_by: fix}] = known(ctx)
    assert fix == %{identifier: identifier, commit: "head-2", pr_url: @pr_url, at: @now}
    assert reds == %{}
    assert flakes(ctx) == []
  end

  test "a change that came from the base, one made before the test failed, and a test with no file are no fix of the ticket's", ctx do
    green = read(head_sha: "head-2", ci: :green, passed_checks: ["checks"])
    attempts = learn(Attempts.new(), red(), ctx, opts())

    for changed <- [["from-main"], ["head-0"], []] do
      assert %{red_tests: []} = learn(attempts, green, ctx, opts(gh(["head-0", "head-1", "head-2"], changed)))
      assert [%{fixed_by: nil, flakes: nil}] = known(ctx)
    end

    nameless = Attempts.put_red_tests(attempts, [%{name: "TestFlaky", file: nil, job: "checks", head_sha: "head-1"}])
    assert %{red_tests: []} = learn(nameless, green, ctx, opts())
  end

  test "a comparison GitHub does not give is said in the log and asked again on the next read", ctx do
    attempts = learn(Attempts.new(), red(), ctx, opts())
    green = read(head_sha: "head-2", ci: :green, passed_checks: ["checks"])

    for {answer, reason} <- [{{"HTTP 502", 1}, "gh_failed"}, {{~s({"message": "no"}), 0}, "invalid_commits_payload"}] do
      gh = fn _args, _opts -> answer end
      log = capture_log(fn -> assert %{red_tests: [_kept]} = learn(attempts, green, ctx, opts(gh)) end)
      assert log =~ "could not read which commit changed src/a.test.ts"
      assert log =~ reason
    end
  end

  test "a failure every test of which is known to flake elsewhere is answered as one, though the base is red too", ctx do
    also_red = red(red_kind: :also_red_on_base, base_red: %{check: "checks"})
    refute TestResults.read_base_red?(also_red, ctx.ticket, opts())
    assert TestResults.recognize(red(), ctx.ticket, opts()) == Map.put(red(), :flake_among_tests, false)
    assert TestResults.recognize(nil, ctx.ticket, opts()) == nil

    :ok = FailingTests.flaked(ctx.ticket.repo_key, [@failed], %{on: :base, head_sha: "main-1"}, opts())
    assert TestResults.read_base_red?(also_red, ctx.ticket, opts())
    refute TestResults.read_base_red?(red(), ctx.ticket, opts())
    assert %{flake: :known, red_kind: :failure, base_red: nil, known_flake: %{seen: 1}} = TestResults.recognize(also_red, ctx.ticket, opts())
    # GitHub reruns it only once its workflow run finished.
    running = red(red_kind: :run_in_progress, base_red: nil)
    assert %{flake: :known, red_kind: :run_in_progress, flake_among_tests: true} = TestResults.recognize(running, ctx.ticket, opts())
  end

  test "a rerun and a CI Fix run the watcher started are under way on the test; another action, or one refused, is not", ctx do
    learn(Attempts.new(), red(), ctx, opts())
    step = fn -> hd(known(ctx)).reds[ctx.ticket.issue_id].step end
    rerun = Action.new!("R22", :rerun_failed, reason: "again")
    fix = Action.new!("R21", :ci_fix, reason: "fix", args: %{cause: :red, origin: :qa})

    assert :ok = TestResults.act(rerun, {:error, :gone}, red(), ctx.ticket, opts())
    assert :ok = TestResults.act(Action.new!("R19", :rerun_failed, reason: "cancelled"), :applied, red(), ctx.ticket, opts())
    assert step.() == nil
    assert :ok = TestResults.act(rerun, :applied, red(), ctx.ticket, opts())
    assert step.() == :rerun
    assert :ok = TestResults.act(fix, :applied, red(), ctx.ticket, opts())
    assert step.() == :ci_fix
  end
end
