defmodule SymphonyElixir.PrWatch.AttemptsTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.GitHub.FailedLog
  alias SymphonyElixir.PrWatch.Attempts

  @now ~U[2026-10-16 12:00:00Z]
  @settings %{flaky_retry: true, merging_wait_timeout_ms: 30 * 60_000}

  defp read(attrs \\ %{}), do: Map.merge(%{pr: :open, head_sha: "head-1", ci: :red, mergeable: :clean, check_names: ["make all"]}, Map.new(attrs))
  defp ticket(attrs \\ %{}), do: Map.merge(%{phase: :code_review, hold: :none, run: :none}, Map.new(attrs))
  defp red(attempts, n), do: Enum.reduce(1..n, attempts, fn _n, acc -> Attempts.spend(acc, :red, %{check: "make all", error: "boom"}) end)

  test "new/0 and normalize/1 read a record's attempts, filling what it lacks" do
    assert Attempts.normalize(nil) == Attempts.new()

    assert %{
             red: 2,
             conflict: 0,
             reruns: %{"head-1" => ["specs"]},
             fix_failures: [%{check: "specs", error: ""}],
             fix_ticket: "TP-1",
             head_origin: :person
           } =
             Attempts.normalize(%{
               red: 2,
               conflict: -1,
               reruns: %{"head-1" => ["specs", nil], nil => ["x"], "head-2" => :bad},
               fix_failures: [%{check: "specs"}, %{error: "no check"}, :bad],
               fix_ticket: "TP-1",
               blocked: %{since: :bad},
               updated_from: "",
               head_origin: :person
             })
  end

  test "red and conflict runs keep separate counts: 2 red + 1 conflict is red 2 and conflict 1" do
    attempts = Attempts.new() |> red(2) |> Attempts.spend(:conflict)

    assert %{red_attempts: 2, conflict_attempts: 1, fix_failures: [%{check: "make all"}, %{check: "make all"}]} =
             Attempts.facts(attempts, read(), @settings, @now)
  end

  test "both counts reset only when the PR is green and conflict-free" do
    attempts = Attempts.new() |> red(2) |> Attempts.spend(:conflict)

    # A conflicting PR keeps its last green checks: GitHub runs no workflow while it conflicts.
    for mergeable <- [:dirty, :unknown] do
      assert %{red: 2, conflict: 1} = Attempts.observe(attempts, read(ci: :green, mergeable: mergeable), ticket(), @now)
    end

    assert %{red: 2, conflict: 1} = Attempts.observe(attempts, read(ci: :pending), ticket(), @now)
    assert %{red: 2, conflict: 1} = Attempts.observe(attempts, read(ci: :green, pr: :closed), ticket(), @now)
    assert %{red: 2, conflict: 1} = Attempts.observe(attempts, nil, ticket(), @now)

    for ci <- [:green, :none], mergeable <- [:clean, :behind, :unstable, :blocked] do
      observed = Attempts.observe(attempts, read(ci: ci, mergeable: mergeable), ticket(), @now)
      assert %{red: 0, conflict: 0, fix_failures: []} = observed
    end
  end

  test "the red count restarts once the backstop's fix ticket hold clears, and not while it is set" do
    attempts = Attempts.new() |> red(10) |> Attempts.spend(:conflict) |> Attempts.filed("TP-9")

    assert %{red: 10, fix_ticket: "TP-9"} = Attempts.observe(attempts, read(), ticket(hold: :blocked), @now)
    observed = Attempts.observe(attempts, read(), ticket(), @now)
    assert %{red: 0, conflict: 1, fix_ticket: nil, fix_failures: []} = observed
    assert %{red: 0, fix_ticket: nil} = Attempts.restart_red(attempts)
    assert %{fix_ticket: nil} = Attempts.filed(attempts, nil)
  end

  test "TP-1587: a head read red on the base too is marked until it moves on or GitHub can't update its branch" do
    held = Attempts.observe(Attempts.new(), read(red_kind: :also_red_on_base), ticket(), @now)
    assert %{base_held: "head-1"} = held
    assert %{base_held: false} = Attempts.facts(Attempts.new(), read(), @settings, @now)

    # The base went green: the same head now reads as a plain failure, and keeps its mark.
    green_base = Attempts.observe(held, read(red_kind: :failure), ticket(), @now)
    assert %{base_held: "head-1"} = green_base
    assert %{base_held: true} = Attempts.facts(green_base, read(red_kind: :failure), @settings, @now)
    assert %{base_held: "head-1"} = Attempts.normalize(green_base)

    # The head the update made, a read with no PR, and an update GitHub refused carry no mark.
    assert %{base_held: nil} = Attempts.observe(green_base, read(head_sha: "head-2"), ticket(), @now)
    assert %{base_held: false} = Attempts.facts(green_base, read(head_sha: "head-2"), @settings, @now)
    assert %{base_held: nil} = Attempts.observe(green_base, nil, ticket(), @now)
    assert %{base_held: false} = Attempts.facts(Attempts.base_taken(green_base), read(), @settings, @now)
  end

  test "a head's failed checks are rerun once, and a rerun whose checks left the rollup is still pending" do
    attempts = Attempts.rerun(Attempts.new(), "head-1", ["specs", nil])

    assert %{rerun_done: true} = Attempts.facts(attempts, read(), @settings, @now)
    assert %{rerun_done: false} = Attempts.facts(attempts, read(head_sha: "head-2"), @settings, @now)
    assert %{rerun_done: false} = Attempts.facts(attempts, nil, @settings, @now)
    # With `flaky_retry` off, every head counts as rerun.
    assert %{rerun_done: true} = Attempts.facts(Attempts.new(), read(), %{@settings | flaky_retry: false}, @now)

    assert Attempts.rerun_pending?(attempts, read(check_names: ["make all"]))
    refute Attempts.rerun_pending?(attempts, read(check_names: ["make all", "specs"]))
    refute Attempts.rerun_pending?(attempts, read(head_sha: "head-2"))
    refute Attempts.rerun_pending?(attempts, nil)
    refute Attempts.rerun_pending?(Attempts.new(), read())

    # A new head drops the old head's rerun; no head drops them all.
    assert %{reruns: %{}} = Attempts.observe(attempts, read(head_sha: "head-2"), ticket(), @now)
    assert %{reruns: %{"head-1" => ["specs"]}} = Attempts.observe(attempts, read(), ticket(), @now)
    assert %{reruns: %{}} = Attempts.observe(attempts, nil, ticket(), @now)
    assert Attempts.rerun(Attempts.new(), nil, ["specs"]) == Attempts.new()
  end

  test "tests that fail for the first time on the pull request need no rerun, before their run ends too" do
    failure = %{check: "checks", error: "boom", head_sha: "head-1", tests: [%{name: "adds", file: nil, job: "checks"}], job_ids: ["7"]}
    red = read(red_kind: :failure, base_red: nil, failure: failure)
    running = %{red | red_kind: :run_in_progress}
    learn = &Attempts.put_first_red_heads/2
    observed = &Attempts.observe(learn.(&1, &2), &2, ticket(), @now)
    new? = fn attempts, read -> Attempts.facts(attempts, read, @settings, @now).new_test_failure end
    kind = fn read, attempts, settings -> Attempts.act_before_run_ends(read, attempts, settings).red_kind end

    first = observed.(Attempts.new(), running)
    assert new?.(first, running)
    assert kind.(running, first, @settings) == :failure
    assert Attempts.normalize(first) == first

    # A known flake among them, a test that failed on an earlier head and a failure with no test wait for the run.
    flaky = Map.put(running, :flake_among_tests, true)
    earlier = observed.(%{Attempts.new() | first_red_heads: %{"adds" => "head-0"}}, running)
    unnamed = %{running | failure: Map.delete(failure, :tests)}
    no_log = %{running | failure: nil}

    for {attempts, read} <- [{first, flaky}, {earlier, running}, {observed.(Attempts.new(), unnamed), unnamed}, {observed.(Attempts.new(), no_log), no_log}] do
      refute new?.(attempts, read)
      assert kind.(read, attempts, @settings) == :run_in_progress
    end

    # So does a head red on the base too. Once rerun, only a failure with no test still waits for the run.
    on_base = %{running | base_red: %{check: "checks"}}
    assert Attempts.act_before_run_ends(on_base, first, @settings) == on_base
    rerun = Attempts.observe(%{earlier | reruns: %{"head-1" => ["checks"]}}, running, ticket(), @now)
    assert kind.(running, rerun, @settings) == :failure
    assert kind.(unnamed, observed.(rerun, unnamed), @settings) == :run_in_progress
    assert kind.(running, earlier, %{@settings | flaky_retry: false}) == :failure

    # Its CI Fix, once decided, stands whatever else fails, until its run ended on the same head: the rerun is next.
    pending = Attempts.pending(first, "head-1", :red, failure, @now)
    refute Map.has_key?(pending.pending.failure, :job_ids)
    assert new?.(pending, flaky)
    runs = [%{run_id: "r", head: "head-1", at: @now, ended: true, counted: true}]
    refute Attempts.pending_run_ended?(first, runs)
    refute Attempts.pending_run_ended?(pending, [%{hd(runs) | ended: false}])
    assert Attempts.pending_run_ended?(pending, runs)
    ended = Attempts.observe(pending, running, ticket(fix_runs: runs), @now)
    refute new?.(ended, running)
    assert kind.(running, ended, @settings) == :run_in_progress
  end

  test "a head on a known flake is rerun though `flaky_retry` is off" do
    off = %{@settings | flaky_retry: false}
    assert %{rerun_done: false} = Attempts.facts(Attempts.new(), Map.put(read(), :flake, :known), off, @now)
  end

  test "the tests that failed are kept over new heads, a stored one of another shape is left out" do
    red_test = %{name: "adds", file: "a.test.ts", job: "checks", head_sha: "head-1"}
    attempts = Attempts.put_red_tests(Attempts.new(), [red_test])
    assert %{red_tests: [^red_test]} = Attempts.observe(attempts, read(head_sha: "head-2"), ticket(), @now)
    stored = [%{name: "adds", head_sha: "head-1"}, %{name: "no head"}, :bad]
    assert %{red_tests: [%{name: "adds", file: nil, job: nil}]} = Attempts.normalize(%{red_tests: stored})
    assert %{red_tests: []} = Attempts.normalize(%{red_tests: :bad})

    # The head's failure keeps its tests; the fix run it starts does not.
    failure = %{check: "checks", error: "boom", head_sha: "head-1", tests: [%{name: "adds", file: "a.test.ts", job: "checks"}, %{name: nil}]}
    assert %{failure: %{tests: [%{name: "adds", file: "a.test.ts", job: "checks"}]} = kept} = Attempts.normalize(%{failure: failure})
    refute Map.has_key?(Attempts.pending(Attempts.new(), "head-1", :red, kept, @now).pending.failure, :tests)
  end

  test "the merge wait runs while a Merging head is blocked on green checks, per head" do
    blocked = read(ci: :green, mergeable: :blocked)
    merging = ticket(phase: :merging)

    attempts = Attempts.observe(Attempts.new(), blocked, merging, @now)
    assert %{blocked: %{head_sha: "head-1", since: @now}} = attempts
    assert %{landing_timed_out: false} = Attempts.facts(attempts, blocked, @settings, DateTime.add(@now, 29, :minute))
    assert %{landing_timed_out: true} = Attempts.facts(attempts, blocked, @settings, DateTime.add(@now, 30, :minute))

    # The same head keeps its clock; a new head, a red head or another phase stops it.
    later = DateTime.add(@now, 10, :minute)
    assert %{blocked: %{since: @now}} = Attempts.observe(attempts, blocked, merging, later)
    observed = Attempts.observe(attempts, %{blocked | head_sha: "head-2"}, merging, later)
    assert %{blocked: %{head_sha: "head-2", since: ^later}} = observed
    assert %{blocked: nil} = Attempts.observe(attempts, %{blocked | ci: :pending}, merging, later)
    assert %{blocked: nil} = Attempts.observe(attempts, blocked, ticket(), later)
  end

  test "a Merging head Symphony didn't put there is a person's push" do
    merging = ticket(phase: :merging)

    attempts = Attempts.observe(Attempts.new(), read(), Map.put(merging, :new_stay, true), @now)
    assert %{trusted_head: "head-1", head_origin: :symphony} = attempts
    assert %{head_origin: :symphony} = Attempts.observe(attempts, read(), merging, @now)

    # A head pushed while a run worked on the ticket, or one a run left, is Symphony's.
    observed = Attempts.observe(attempts, read(head_sha: "head-2"), %{merging | run: :active}, @now)
    assert %{trusted_head: "head-2", head_origin: :symphony} = observed
    assert %{trusted_head: "head-2"} = Attempts.observe(attempts, read(head_sha: "head-2"), Map.put(merging, :run_heads, ["head-2"]), @now)

    # So is the head an update-branch made from the trusted one.
    updated = Attempts.updated_from(attempts, "head-1")
    assert %{trusted_head: "head-2", head_origin: :symphony} = Attempts.observe(updated, read(head_sha: "head-2"), merging, @now)

    # Any other head is a person's, and stays one until a new stay trusts a head again.
    pushed = Attempts.observe(attempts, read(head_sha: "head-3"), merging, @now)
    assert %{trusted_head: "head-1", head_origin: :person} = pushed
    assert %{red_attempts: 0, head_origin: :person} = Attempts.facts(pushed, read(head_sha: "head-3"), @settings, @now)

    # Outside Merging, or with no head, nothing is a person's.
    assert %{trusted_head: nil, head_origin: :symphony} = Attempts.observe(pushed, read(head_sha: "head-3"), ticket(), @now)
    assert %{trusted_head: nil, head_origin: :symphony} = Attempts.observe(pushed, nil, merging, @now)
    assert %{trusted_head: "head-5"} = Attempts.observe(%{Attempts.new() | head_origin: :person}, read(head_sha: "head-5"), merging, @now)
  end

  describe "the same failure again (D15 (c))" do
    defp failure(head, error \\ "ERROR: boom"), do: %{check: "test", error: error, head_sha: head}

    # Each fix run sent for `head`'s failure, then the read of the head it pushed.
    defp runs(failures), do: Enum.reduce(failures, Attempts.new(), &Attempts.spend(&2, :red, &1))

    defp streak(attempts, head, error \\ "ERROR: boom") do
      read = read(head_sha: head, failure: failure(head, error))
      attempts |> Attempts.observe(read, ticket(), @now) |> Attempts.facts(read, @settings, @now) |> Map.fetch!(:same_failure_streak)
    end

    test "counts the fix runs before the head that failed the same way, on earlier heads, in a row" do
      assert streak(Attempts.new(), "h1") == 0
      assert streak(runs([failure("h1")]), "h2") == 1
      assert streak(runs([failure("h1"), failure("h2")]), "h3") == 2
      assert streak(runs([failure("h1"), failure("h2"), failure("h3")]), "h4") == 3

      # A different failure in between, or now, breaks it.
      assert streak(runs([failure("h1"), failure("h2", "ERROR: other"), failure("h3")]), "h4") == 1
      assert streak(runs([failure("h1"), failure("h2")]), "h3", "ERROR: other") == 0

      # A run that pushed nothing: its own head's failure doesn't count.
      assert streak(runs([failure("h1"), failure("h2")]), "h2") == 1

      # No failure read for the head, or no head.
      attempts = runs([failure("h1")])
      assert %{same_failure_streak: 0} = Attempts.facts(Attempts.observe(attempts, read(head_sha: "h2"), ticket(), @now), read(head_sha: "h2"), @settings, @now)
      assert %{same_failure_streak: 0} = Attempts.facts(attempts, nil, @settings, @now)
    end

    test "the same error in real job logs builds the streak, though each run's timestamps differ" do
      # Each line of a job's log starts with a timestamp.
      log_failure = fn head, minute ->
        stamp = "2026-10-16T21:#{minute}:11.44#{minute}Z"

        log =
          Enum.map_join(
            ["##[group]Run mix test", "  1) test sums (MathTest)", "     ** (ExUnit.AssertionError) expected 2, got 3", "##[error]Process completed with exit code 2."],
            "\n",
            &"#{stamp} #{&1}"
          )

        failure(head, FailedLog.error_line(log))
      end

      read = read(head_sha: "h4", failure: log_failure.("h4", 40))
      attempts = runs([log_failure.("h1", 10), log_failure.("h2", 20), log_failure.("h3", 30)])
      assert %{same_failure_streak: 3} = attempts |> Attempts.observe(read, ticket(), @now) |> Attempts.facts(read, @settings, @now)
    end

    test "a green head, a green and conflict-free PR or a cleared fix ticket resets it; the evidence stays on a conflicting green head" do
      attempts = runs([failure("h1"), failure("h2")])

      conflicting_green = read(ci: :green, mergeable: :dirty)
      assert %{streak: [], fix_failures: [_, _]} = Attempts.observe(attempts, conflicting_green, ticket(), @now)
      assert %{streak: [], fix_failures: []} = Attempts.observe(attempts, read(ci: :green), ticket(), @now)
      assert %{streak: [_, _]} = Attempts.observe(attempts, read(ci: :pending), ticket(), @now)
      assert %{streak: []} = attempts |> Attempts.filed("TP-9") |> Attempts.observe(read(), ticket(), @now)
      assert %{streak: []} = Attempts.restart_red(attempts)
    end

    test "keeps the head's failure until the head moves or its checks are rerun" do
      kept = Attempts.observe(Attempts.new(), read(head_sha: "h1", failure: failure("h1")), ticket(), @now)
      assert %{failure: %{head_sha: "h1"}} = kept
      assert %{failure: %{head_sha: "h1"}} = Attempts.observe(kept, read(head_sha: "h1"), ticket(), @now)
      assert %{failure: nil} = Attempts.observe(kept, read(head_sha: "h2"), ticket(), @now)
      assert %{failure: nil} = Attempts.observe(kept, nil, ticket(), @now)
      assert %{failure: nil} = Attempts.rerun(kept, "h1", ["test"])
      assert %{failure: %{check: "test", head_sha: "h1"}} = Attempts.normalize(%{failure: failure("h1")})
      assert %{failure: nil} = Attempts.normalize(%{failure: :bad})
    end

    test "the signature is the self-heal lane's for the outcome the backstop builds" do
      assert Attempts.cause(failure("h1")) == {:ci_check_failed, "test", "ERROR: boom"}
      assert Attempts.cause(%{check: "test"}) == {:ci_check_failed, "test", ""}
      assert Attempts.signature(failure("h1")) == SymphonyElixir.SelfHeal.signature(%{cause: {:ci_check_failed, "test", "ERROR: boom"}})
      assert Attempts.signature(failure("h1")) == Attempts.signature(failure("h2"))
      refute Attempts.signature(failure("h1")) == Attempts.signature(failure("h1", "ERROR: other"))
    end
  end

  describe "a check that never reports (D3)" do
    @timeout 30 * 60_000

    defp missing(attrs \\ %{}), do: read(Map.merge(%{ci: :required_missing, missing_checks: ["build"]}, Map.new(attrs)))
    defp settle(attempts, read, minutes), do: Attempts.settle(read, attempts, @timeout, DateTime.add(@now, minutes, :minute))

    test "a required check reads as running until the wait passes, per head, in any phase" do
      attempts = Attempts.observe(Attempts.new(), missing(), ticket(phase: :qa), @now)
      assert %{unreported: %{head_sha: "head-1", since: @now, asked: nil, answer: nil}} = attempts

      assert %{ci: :pending} = settle(attempts, missing(), 29)
      assert %{ci: :required_missing} = settle(attempts, missing(), 30)

      # The same head keeps its clock; a new head starts again; a head that reported stops it.
      later = DateTime.add(@now, 10, :minute)
      assert %{unreported: %{since: @now}} = Attempts.observe(attempts, missing(), ticket(), later)
      moved = Attempts.observe(attempts, missing(head_sha: "head-2"), ticket(), later)
      assert %{unreported: %{head_sha: "head-2", since: ^later}} = moved
      assert %{unreported: nil} = Attempts.observe(attempts, missing(ci: :green), ticket(), later)
      assert %{unreported: nil} = Attempts.observe(attempts, nil, ticket(), later)

      # A clock for another head, or none, keeps it running.
      assert %{ci: :pending} = settle(attempts, missing(head_sha: "head-2"), 60)
      assert %{ci: :pending} = settle(Attempts.new(), missing(), 60)
    end

    test "a head with no check at all while the base has workflows reads as having no CI once the wait passed" do
      awaiting = read(ci: :pending, awaiting_checks: true, check_names: [])
      attempts = Attempts.observe(Attempts.new(), awaiting, ticket(), @now)

      assert %{ci: :pending} = settle(attempts, awaiting, 29)
      assert %{ci: :none, no_ci: :not_reported} = settle(attempts, awaiting, 30)
      assert %{ci: :pending} = settle(Attempts.new(), awaiting, 60)
      assert settle(attempts, read(ci: :green), 60) == read(ci: :green)
      assert settle(attempts, nil, 60) == nil
    end

    test "the person's answer: proceed waives the head, Rework asks nothing more, a rerun restarts the wait" do
      attempts = Attempts.new() |> Attempts.observe(missing(), ticket(), @now) |> Attempts.asked("head-1", "Check build never reported on TP-1", 2)
      assert Attempts.open_question(attempts) == %{title: "Check build never reported on TP-1", prior: 2}

      proceed = Attempts.answer(attempts, :proceed, @now)
      assert Attempts.open_question(proceed) == nil
      assert %{ci: :green} = settle(proceed, missing(), 60)
      # Only for that head.
      next = Attempts.observe(proceed, missing(head_sha: "head-2"), ticket(), DateTime.add(@now, 60, :minute))
      assert %{ci: :pending} = Attempts.settle(missing(head_sha: "head-2"), next, @timeout, DateTime.add(@now, 61, :minute))

      assert %{ci: :pending} = settle(Attempts.answer(attempts, :rework, @now), missing(), 60)

      later = DateTime.add(@now, 45, :minute)
      rerun = Attempts.answer(attempts, :rerun, later)
      assert %{unreported: %{since: ^later, asked: nil, answer: nil}} = rerun
      assert %{ci: :pending} = settle(rerun, missing(), 60)
      assert %{unreported: %{asked: nil}} = Attempts.answer(attempts, :other, later)

      # Nothing to ask about or answer without a clock on the head.
      assert Attempts.asked(Attempts.new(), "head-1", "t", 0) == Attempts.new()
      assert Attempts.asked(attempts, "head-9", "t", 0) == attempts
      assert Attempts.answer(Attempts.new(), :proceed, @now) == Attempts.new()
      assert Attempts.open_question(Attempts.new()) == nil
    end

    test "normalize keeps a well-formed clock and drops the rest" do
      clock = %{head_sha: "h", since: @now, asked: %{title: "t", prior: -1}, answer: :proceed}

      assert %{unreported: %{head_sha: "h", asked: %{title: "t", prior: 0}, answer: :proceed}} =
               Attempts.normalize(%{unreported: clock})

      malformed = %{clock | asked: :bad, answer: :bad}
      assert %{unreported: %{asked: nil, answer: nil}} = Attempts.normalize(%{unreported: malformed})
      assert %{unreported: nil} = Attempts.normalize(%{unreported: %{since: :bad}})
    end
  end

  describe "cancelled runs Symphony reran (R19, R19a)" do
    @e2e %{name: "e2e", run_id: "21", job_id: 201, conclusion: "CANCELLED"}
    @install %{name: "install script", run_id: "22", job_id: "202", conclusion: "CANCELLED"}

    defp cancelled(checks, attrs \\ %{}), do: read(Map.merge(%{red_kind: :cancelled, failed_checks: checks, check_names: ["make all", "e2e", "install script"]}, Map.new(attrs)))

    test "each cancellation is new until Symphony reruns it, and a rerun cancelled again is new once more" do
      read = cancelled([@e2e, @install, %{name: "make all", run_id: "23", conclusion: "FAILURE"}])
      assert Attempts.new_cancellations(Attempts.new(), read) == [@e2e, @install]
      assert Attempts.cancel_reruns(Attempts.new(), read) == 0

      attempts = Attempts.cancel_rerun(Attempts.new(), "head-1", [@e2e])
      assert Attempts.new_cancellations(attempts, read) == [@install]
      assert Attempts.cancel_reruns(attempts, read) == 0
      assert Attempts.cancels_due(attempts, read, 2) == [@install]

      # Both reran: nothing is new, and nothing is due.
      attempts = Attempts.cancel_rerun(attempts, "head-1", [@install])
      assert Attempts.new_cancellations(attempts, read) == []
      assert Attempts.cancel_reruns(attempts, read) == 0

      # The e2e rerun is cancelled again: new job ids, one rerun spent on its run.
      again = cancelled([%{@e2e | job_id: 211}, @install])
      assert Attempts.new_cancellations(attempts, again) == [%{@e2e | job_id: 211}]
      assert Attempts.cancel_reruns(attempts, again) == 1

      attempts = Attempts.cancel_rerun(attempts, "head-1", [%{@e2e | job_id: 211}])
      third = cancelled([%{@e2e | job_id: 221}])
      assert Attempts.cancel_reruns(attempts, third) == 2
      assert Attempts.cancels_due(attempts, third, 2) == []
      assert %{"21" => %{reruns: 2, jobs: ["201", "211"], checks: ["e2e"]}, "22" => %{reruns: 1, jobs: ["202"]}} = attempts.cancels.runs

      # The fewest reruns among the new ones: a run under the bound is rerun before a person is asked.
      mixed = cancelled([%{@e2e | job_id: 221}, %{@install | job_id: "203"}])
      assert Attempts.cancel_reruns(attempts, mixed) == 1
      assert Attempts.cancels_due(attempts, mixed, 2) == [%{@install | job_id: "203"}]

      assert %{cancel_reruns: 2} = Attempts.facts(attempts, third, @settings, @now)
    end

    test "a check outside GitHub Actions, or with no job id, is known by its name" do
      status = %{name: "deploy", run_id: nil, conclusion: "CANCELLED"}
      attempts = Attempts.cancel_rerun(Attempts.new(), "head-1", [status, %{@e2e | job_id: ""}])
      assert %{"check:deploy" => %{jobs: ["check:deploy"]}, "21" => %{jobs: ["check:e2e"]}} = attempts.cancels.runs
      assert Attempts.new_cancellations(attempts, cancelled([status, %{@e2e | job_id: nil}])) == []
    end

    test "only the current head's reruns are kept, and a read without a head has none" do
      attempts = Attempts.cancel_rerun(Attempts.new(), "head-1", [@e2e])
      assert %{cancels: %{head_sha: "head-1"}} = Attempts.observe(attempts, cancelled([@e2e]), ticket(), @now)
      assert %{cancels: nil} = Attempts.observe(attempts, cancelled([@e2e], head_sha: "head-2"), ticket(), @now)
      assert %{cancels: nil} = Attempts.observe(attempts, nil, ticket(), @now)

      assert Attempts.new_cancellations(attempts, nil) == []
      assert Attempts.cancel_reruns(attempts, nil) == 0
      assert Attempts.cancels_due(attempts, nil, 2) == []
      assert Attempts.cancel_rerun(Attempts.new(), nil, [@e2e]) == Attempts.new()
      assert Attempts.cancel_asked(Attempts.new(), nil, "title", 0) == Attempts.new()
    end

    test "a rerun whose checks dropped out of the rollup keeps the head running" do
      attempts = Attempts.cancel_rerun(Attempts.new(), "head-1", [@install])
      assert Attempts.rerun_pending?(attempts, read(check_names: ["make all"]))
      refute Attempts.rerun_pending?(attempts, read(check_names: ["make all", "install script"]))
      refute Attempts.rerun_pending?(attempts, read(head_sha: "head-2"))
      # Not R22's rerun: a later failure still gets its one rerun before CI Fix.
      assert %{rerun_done: false} = Attempts.facts(attempts, read(), @settings, @now)
    end

    test "R19a's question and its answer: keep retrying starts the counts again, wait leaves them" do
      attempts = Attempts.cancel_rerun(Attempts.new(), "head-1", [@e2e])
      attempts = Attempts.cancel_rerun(attempts, "head-1", [%{@e2e | job_id: 211}])
      assert Attempts.cancel_question(attempts) == nil

      asked = Attempts.cancel_asked(attempts, "head-1", "Check e2e keeps being cancelled on TP-1", 1)
      assert Attempts.cancel_question(asked) == %{title: "Check e2e keeps being cancelled on TP-1", prior: 1}

      retried = Attempts.cancel_answer(asked, :rerun)
      assert %{runs: %{"21" => %{reruns: 0, jobs: ["201", "211"]}}, asked: nil, answer: nil} = retried.cancels
      assert Attempts.cancel_reruns(retried, cancelled([%{@e2e | job_id: 221}])) == 0

      for pick <- [:wait, :other] do
        waited = Attempts.cancel_answer(asked, pick)
        assert %{runs: %{"21" => %{reruns: 2}}, answer: :wait} = waited.cancels
        assert Attempts.cancel_question(waited) == nil
      end

      assert Attempts.cancel_answer(Attempts.new(), :rerun) == Attempts.new()
    end

    test "normalize/1 keeps well-formed reruns and drops the rest" do
      runs = %{"21" => %{reruns: 1, jobs: ["201", 7], checks: :bad}, nil => %{}, "22" => :bad}
      cancels = %{head_sha: "head-1", runs: runs, asked: %{title: "t"}, answer: :maybe}

      assert %{cancels: %{head_sha: "head-1", runs: runs, asked: %{title: "t", prior: 0}, answer: nil}} =
               Attempts.normalize(%{cancels: cancels})

      assert runs == %{"21" => %{reruns: 1, jobs: ["201"], checks: []}}
      assert %{cancels: nil} = Attempts.normalize(%{cancels: %{runs: :bad}})
      assert %{cancels: %{answer: :wait}} = Attempts.normalize(%{cancels: %{cancels | answer: :wait}})
    end
  end

  describe "TP-1518: a fix spends its count when its run ends, never at the move" do
    @later DateTime.add(~U[2026-10-16 12:00:00Z], 60, :second)

    defp fix_run(attrs), do: Map.merge(%{run_id: "run-1", head: "head-1", at: @later, ended: true, counted: true}, Map.new(attrs))
    defp conflicting(attrs \\ %{}), do: read(Map.merge(%{ci: :green, mergeable: :dirty}, Map.new(attrs)))

    test "a pending fix spends nothing until a CI Fix run started after it ends, counted" do
      pending = Attempts.pending(Attempts.new(), "head-1", :conflict, nil, @now)
      assert %{conflict: 0, pending: %{head_sha: "head-1", cause: :conflict, since: @now, prepaid: false}} = pending
      assert Attempts.pending?(pending, "head-1", :conflict)
      refute Attempts.pending?(pending, "head-1", :red)
      refute Attempts.pending?(pending, "head-2", :conflict)

      # No run, a run still going, a run a restart cut short, a run a usage limit ended uncounted,
      # a run from before the decision.
      unended = [
        [],
        [fix_run(ended: false)],
        [fix_run(ended: false, counted: false)],
        [fix_run(counted: false)],
        [fix_run(at: DateTime.add(@now, -1, :second))]
      ]

      for runs <- unended do
        observed = Attempts.observe(pending, conflicting(), ticket(phase: :ci_fix, fix_runs: runs), @later)
        assert %{conflict: 0, pending: %{since: @now}} = observed, inspect(runs)
      end

      # Its run ended: one conflict fix run spent, the fix no longer pending.
      ended = ticket(phase: :ci_fix, fix_runs: [fix_run([])])
      assert %{conflict: 1, pending: nil} = Attempts.observe(pending, conflicting(), ended, @later)
      assert %{conflict_attempts: 0} = Attempts.facts(pending, conflicting(), @settings, @later)
    end

    test "a red fix spends its count and its failure once its run ends" do
      failure = %{check: "make all", error: "boom", head_sha: "head-1"}
      pending = Attempts.pending(Attempts.new(), "head-1", :red, failure, @now)
      observed = Attempts.observe(pending, read(), ticket(phase: :ci_fix, fix_runs: [fix_run([])]), @later)
      assert %{red: 1, fix_failures: [^failure], streak: [^failure], pending: nil} = observed
    end

    test "a fix decided again on the same head keeps since when it is pending; another head or cause starts afresh" do
      pending = Attempts.pending(Attempts.new(), "head-1", :conflict, nil, @now)
      assert %{pending: %{since: @now}} = Attempts.pending(pending, "head-1", :conflict, nil, @later)
      assert %{pending: %{since: @later, head_sha: "head-2"}} = Attempts.pending(pending, "head-2", :conflict, nil, @later)
      assert %{pending: %{since: @later, cause: :red}} = Attempts.pending(pending, "head-1", :red, nil, @later)
    end

    test "a green, conflict-free PR leaves nothing pending" do
      pending = Attempts.pending(Attempts.new(), "head-1", :conflict, nil, @now)
      assert %{pending: nil} = Attempts.observe(pending, read(ci: :green), ticket(), @later)
      assert %{pending: %{}} = Attempts.observe(pending, read(ci: :green, mergeable: :unknown), ticket(), @later)
    end

    test "a record from before TP-1518 spent its count at the move: it gives it back while its run never ended" do
      failures = [%{check: "a", error: "x"}]
      legacy = %{conflict: 1, red: 1, fix_failures: failures, streak: failures, sent: %{head_sha: "head-1", cause: :conflict}}
      assert %{pending: %{head_sha: "head-1", cause: :conflict, since: nil, prepaid: true}} = Attempts.normalize(legacy)

      # No run on its head ended: the count comes back and the fix waits for its run.
      given_back = Attempts.observe(legacy, conflicting(), ticket(fix_runs: []), @now)
      assert %{conflict: 0, red: 1, pending: %{prepaid: false, since: nil}} = given_back

      # Its run ends later, on that head: spent once more, as it should be.
      ended = ticket(fix_runs: [fix_run([])])
      assert %{conflict: 1, pending: nil} = Attempts.observe(given_back, conflicting(), ended, @later)
      other_head = ticket(fix_runs: [fix_run(head: "head-0")])
      assert %{conflict: 0, pending: %{}} = Attempts.observe(given_back, conflicting(), other_head, @later)

      # A run on its head had ended already: what was spent stays spent.
      assert %{conflict: 1, pending: nil} = Attempts.observe(legacy, conflicting(), ended, @now)

      # A red one gives back its count and the failure it recorded.
      red = %{legacy | sent: %{head_sha: "head-1", cause: :red}}
      given_back_red = Attempts.observe(red, conflicting(), ticket(fix_runs: []), @now)
      assert %{red: 0, conflict: 1, fix_failures: [], streak: []} = given_back_red
    end

    test "normalize/1 keeps a well-formed pending fix and drops the rest" do
      failure = %{check: "a", error: "x", head_sha: "head-1"}
      pending = %{head_sha: "head-1", cause: :red, since: @now, failure: failure, prepaid: true}
      assert %{pending: ^pending} = Attempts.normalize(%{pending: pending})
      malformed = %{pending: %{cause: :conflict, since: :bad, failure: :bad}}
      assert %{pending: %{since: nil, failure: nil, prepaid: false}} = Attempts.normalize(malformed)
      assert %{pending: nil} = Attempts.normalize(%{pending: %{cause: :other}})
      assert %{pending: nil} = Attempts.normalize(%{sent: %{cause: :other}})
    end
  end
end
