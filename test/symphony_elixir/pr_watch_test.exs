defmodule SymphonyElixir.PrWatchTest do
  use SymphonyElixir.TestSupport

  alias SymphonyElixir.{IdlePark, Pauses, PrWatch, PrWatchSupport, TicketEvents, TicketPullRequest, TicketState}
  alias SymphonyElixir.PrWatch.{Attempts, Competitors, Repo}

  @repo_key "default"
  @now ~U[2026-10-16 12:00:00Z]

  defmodule FailingStore do
    def get_ticket_state(_issue_id), do: {:error, :store_down}
    def list_ticket_states(_repo_key), do: {:error, :store_down}
    def list_watched_ticket_states(_repo_key), do: {:error, :store_down}
    def list_all_ticket_states, do: {:error, :store_down}
  end

  setup do
    write_workflow_file!(Workflow.workflow_file_path(), pr_review_mode: "polling")
    :ok
  end

  defp issue(id, state), do: %Issue{id: id, identifier: "TP-#{id}", title: "Ticket", state: state, repo_key: @repo_key}

  describe "silent_waits/1 for a held ticket with no watcher record (TP-1175)" do
    defp held_without_watch!(repo_key, id, phase) do
      attrs = %{issue_identifier: "TP-#{id}", phase: phase}
      :ok = RunStore.put_ticket_state(TicketState.new(repo_key, id, attrs))
      :ok = IdlePark.hold({:ticket, repo_key, id}, "TP-#{id}", phase || "In Progress", :changed_nothing, nil)
    end

    test "a held plan parent with no PR is listed with its phase, the reason and since when" do
      held_without_watch!(@repo_key, "7", "In Progress")

      assert [
               %{
                 issue_id: "7",
                 issue_identifier: "TP-7",
                 repo_key: @repo_key,
                 phase: "in_progress",
                 pr_url: nil,
                 rule: nil,
                 bound: "no_progress",
                 since: %DateTime{},
                 reason: "No progress: the run in In Progress" <> _rest
               }
             ] = PrWatch.silent_waits(repo_key: @repo_key)
    end

    test "a record with no phase is listed with none, and an unknown repository's terminal states don't hide it" do
      held_without_watch!(@repo_key, "8", nil)
      assert [%{issue_identifier: "TP-8", phase: nil}] = PrWatch.silent_waits(repo_key: @repo_key)

      held_without_watch!("no-such-repo", "9", "Done")
      assert [%{issue_identifier: "TP-9", phase: "done"}] = PrWatch.silent_waits(repo_key: "no-such-repo")
    end

    test "a ticket closed while it was held is not listed, and neither is one with no hold" do
      held_without_watch!(@repo_key, "10", "Done")
      :ok = RunStore.put_ticket_state(TicketState.new(@repo_key, "11", %{issue_identifier: "TP-11", phase: "In Progress"}))

      assert PrWatch.silent_waits(repo_key: @repo_key) == []
    end
  end

  describe "dispatch_reason/2" do
    test "failed_on?/3 reads a failure of the head's own in the watcher's newest read of it" do
      PrWatchSupport.put_watch!(@repo_key, "1", head_sha: "sha-1", facts: %{ci: :red})

      assert PrWatch.failed_on?("1", "sha-1")
      refute PrWatch.failed_on?("1", "sha-0")
      refute PrWatch.failed_on?("1", nil)
      refute PrWatch.failed_on?("unwatched", "sha-1")

      for facts <- [%{ci: :pending}, %{ci: :red, red_kind: :cancelled}, %{ci: :red, red_kind: :also_red_on_base}] do
        PrWatchSupport.put_watch!(@repo_key, "1", head_sha: "sha-1", facts: facts)
        refute PrWatch.failed_on?("1", "sha-1")
      end
    end

    test "a Code Review or QA run starts only on the watcher's decision to dispatch" do
      settings = Config.settings!()

      for state <- ["Code Review", "QA"] do
        clear_run_store!()
        assert PrWatch.dispatch_reason(issue("1", state), settings) == "the PR watcher hasn't read its PR yet"

        PrWatchSupport.put_watch!(@repo_key, "1", decision: nil)
        assert PrWatch.dispatch_reason(issue("1", state), settings) == "the PR watcher hasn't decided on its PR yet"

        PrWatchSupport.put_watch!(@repo_key, "1", decision: %{rule: "R24", kind: :wait, reason: "Checks are running on PR #1's head"})
        assert PrWatch.dispatch_reason(issue("1", state), settings) == "the PR watcher (R24): Checks are running on PR #1's head"

        PrWatchSupport.put_watch!(@repo_key, "1", decision: :dispatch)
        assert PrWatch.dispatch_reason(issue("1", state), settings) == nil
      end

      # Other phases aren't gated by the watcher.
      for state <- ["In Progress", "Rework", "CI Fix", "Todo", nil] do
        assert PrWatch.dispatch_reason(issue("1", state), settings) == nil
      end
    end

    test "a CI Fix run holds back while the watcher waits on CI or reruns a check, and starts on any other decision (TP-1175)" do
      settings = Config.settings!()
      ci_fix = issue("3", "CI Fix")

      # No decision on it: the run starts, as with the watcher off.
      assert PrWatch.dispatch_reason(ci_fix, settings) == nil

      PrWatchSupport.put_watch!(@repo_key, "3",
        phase: :ci_fix,
        head_sha: "sha-pending",
        facts: %{ci: :pending},
        decision: %{rule: "R24", kind: :wait, owner: :ci, reason: "Checks are running on PR #3's head"}
      )

      assert PrWatch.dispatch_reason(ci_fix, settings) == "the PR watcher (R24): Checks are running on PR #3's head"

      PrWatchSupport.put_watch!(@repo_key, "3", decision: %{rule: "R22", kind: :rerun_failed, reason: "specs failed: rerunning it once"})
      assert PrWatch.dispatch_reason(ci_fix, settings) == "the PR watcher (R22): specs failed: rerunning it once"

      # TP-1587: the branch updated from the base whose fix the head lacked: CI runs on the new head.
      PrWatchSupport.put_watch!(@repo_key, "3", decision: %{rule: "R20a", kind: :update_branch, reason: "specs is no longer red on main"})
      assert PrWatch.dispatch_reason(ci_fix, settings) == "the PR watcher (R20a): specs is no longer red on main"

      # The only failure is Symphony's runner's: there is no code to repair.
      PrWatchSupport.put_watch!(@repo_key, "3", decision: %{rule: "R19c", kind: :wait, owner: :person, reason: "images failed for the runner"})
      assert PrWatch.dispatch_reason(ci_fix, settings) == "the PR watcher (R19c): images failed for the runner"

      for decision <- [%{rule: "R21", kind: :ci_fix, reason: "specs failed"}, %{rule: "R1", kind: :wait, owner: :github, reason: "GitHub's limit"}] do
        PrWatchSupport.put_watch!(@repo_key, "3", decision: decision)
        assert PrWatch.dispatch_reason(ci_fix, settings) == nil
      end
    end

    test "a pause that ended because the checks went green starts no CI Fix run before the watcher read the PR" do
      ci_fix = issue("3", "CI Fix")
      paused = %{rule: "R4", kind: :wait, owner: :symphony, reason: "A Blocked hold pauses the ticket"}

      PrWatchSupport.put_watch!(@repo_key, "3", phase: :ci_fix, facts: %{ci: :green}, decision: paused)
      assert PrWatch.dispatch_reason(ci_fix, Config.settings!()) == "its pause just ended; the PR watcher reads its PR first"
    end

    test "TP-1518: in CI Fix, GitHub's unknown mergeability holds the run back unless a fix is pending on the head" do
      settings = Config.settings!()
      ci_fix = issue("3", "CI Fix")
      reading = "GitHub is still computing whether PR #3 can merge: Symphony reads it again"
      unknown = %{rule: "R16", kind: :wait, owner: :github, reason: reading}

      PrWatchSupport.put_watch!(@repo_key, "3", phase: :ci_fix, facts: %{mergeable: :unknown}, decision: unknown)
      assert PrWatch.dispatch_reason(ci_fix, settings) == "the PR watcher (R16): " <> reading

      pending = Attempts.pending(Attempts.new(), "sha-head", :conflict, nil, ~U[2026-11-16 18:02:00Z])
      facts = %{mergeable: :unknown}
      PrWatchSupport.put_watch!(@repo_key, "3", phase: :ci_fix, facts: facts, decision: unknown, attempts: pending)
      assert PrWatch.dispatch_reason(ci_fix, settings) == nil
    end

    test "once the CI Fix run sent on a decision ended, no other starts on it before the watcher's next read" do
      ci_fix = issue("3", "CI Fix")
      pending = Attempts.pending(Attempts.new(), "sha-head", :red, nil, ~U[2026-11-16 18:02:00Z])
      facts = %{ci: :red, new_test_failure: true}
      decision = %{rule: "R21", kind: :ci_fix, reason: "specs failed"}
      PrWatchSupport.put_watch!(@repo_key, "3", phase: :ci_fix, facts: facts, decision: decision, attempts: pending)
      assert PrWatch.dispatch_reason(ci_fix, Config.settings!()) == nil

      # The check's one rerun follows that run on this head only.
      assert PrWatch.rerun_after_fix?("3", "sha-head")
      refute PrWatch.rerun_after_fix?("3", "sha-other")
      refute PrWatch.rerun_after_fix?("3", nil)

      run = %{run_id: "fix-3", run_kind: "ci_fix"}
      {:ok, _event} = TicketEvents.record(@repo_key, "3", "run.started", Map.put(run, :state, "CI Fix"), run_id: "fix-3")
      assert PrWatch.dispatch_reason(ci_fix, Config.settings!()) == nil
      {:ok, _event} = TicketEvents.record(@repo_key, "3", "run.ended", Map.merge(run, %{exit: "ended normally", counted: true}), run_id: "fix-3")
      assert PrWatch.dispatch_reason(ci_fix, Config.settings!()) == "its last CI Fix run ended; the PR watcher reads its PR first"
    end

    test "a Code Review or QA run doesn't start on a decision made before the Conductor held the merge" do
      settings = Config.settings!()

      for {state, id} <- [{"Code Review", "21"}, {"QA", "22"}] do
        PrWatchSupport.put_watch!(@repo_key, id, decision: :dispatch)
        assert PrWatch.dispatch_reason(issue(id, state), settings) == nil

        {:ok, _event} = TicketEvents.record(@repo_key, id, "conductor.instructions", %{junction: "message", text: "The address changes first.", route: "hold"})

        assert PrWatch.dispatch_reason(issue(id, state), settings) ==
                 "what is asked changed since the code was written; the PR watcher reads it first"
      end
    end

    test "a Merging landing agent runs only when the watcher hands the PR to one, with auto-merge on" do
      settings = Config.settings!()
      merging = issue("2", "Merging")

      # No PR: no landing agent; a person decides how it goes on (R6).
      assert PrWatch.dispatch_reason(merging, settings) == "the PR watcher hasn't read its PR yet"

      PrWatchSupport.put_watch!(@repo_key, "2",
        phase: :merging,
        facts: %{pr: :missing},
        decision: %{rule: "R6", kind: :decision, reason: "no PR"}
      )

      assert PrWatch.dispatch_reason(merging, settings) == "the PR watcher (R6): no PR"

      :ok = TicketPullRequest.record_created(@repo_key, "3", "https://github.com/acme/app/pull/3", "auto/TP-3")
      assert PrWatch.dispatch_reason(issue("3", "Merging"), settings) == "the PR watcher hasn't read its PR yet"

      PrWatchSupport.put_watch!(@repo_key, "2", phase: :merging, decision: %{rule: "R32", kind: :wait, reason: "auto-merge lands it"})
      assert PrWatch.dispatch_reason(merging, settings) == "the PR watcher (R32): auto-merge lands it"

      PrWatchSupport.put_watch!(@repo_key, "2", phase: :merging, decision: %{rule: "R31", kind: :land_agent, reason: "blocked"})
      assert PrWatch.dispatch_reason(merging, settings) == nil

      # With auto-merge off, the landing agent always lands it.
      write_workflow_file!(Workflow.workflow_file_path(),
        pr_review_mode: "polling",
        pr_review_auto_merge: false
      )

      PrWatchSupport.put_watch!(@repo_key, "2", phase: :merging, decision: %{rule: "R32", kind: :wait, reason: "auto-merge lands it"})
      assert PrWatch.dispatch_reason(merging, Config.settings!()) == nil
    end
  end

  test "pending_ci_failure/2, pending_pr_conflict/2 and rerun_pending?/4 read the watcher's record" do
    failure = %{commit_sha: "head-1", failed_checks: [%{name: "specs"}], log_excerpt: "boom", approved: false}
    conflict = %{head_sha: "head-1", base_sha: "base-1", approved: true}
    attempts = %{Attempts.new() | reruns: %{"head-1" => ["specs"]}}
    PrWatchSupport.put_watch!(@repo_key, "4", ci_failure: failure, pr_conflict: conflict, attempts: attempts)

    assert PrWatch.pending_ci_failure("4") == failure
    assert PrWatch.pending_pr_conflict("4", repo_key: @repo_key) == conflict
    assert PrWatch.rerun_pending?("4", "head-1", ["lint"])
    refute PrWatch.rerun_pending?("4", "head-1", ["lint", "specs"])

    assert %{fix: %{ci_failure: ^failure}} = PrWatch.watch("4")
    assert PrWatch.pending_ci_failure("unknown") == nil
    assert PrWatch.pending_pr_conflict(nil) == nil
    refute PrWatch.rerun_pending?("unknown", "head-1", [])
    assert PrWatch.watch("4", run_store: FailingStore) == nil
  end

  test "open_pr_overlap/2 names the other open PRs that share files, and every open PR before the ticket has one" do
    landing = fn files, state, waits_for ->
      %{
        files: files,
        head_sha: "h",
        state: state,
        state_since: @now,
        progress_at: @now,
        waits_for: waits_for,
        waits_since: nil
      }
    end

    wait = %{issue_id: "11", issue_identifier: "TP-11", pr_url: "https://github.com/acme/app/pull/11", state: "QA", shared_files: 1, files: ["lib/b.ex"]}
    PrWatchSupport.put_watch!(@repo_key, "10", identifier: "TP-10", pr_url: "https://github.com/acme/app/pull/10", landing: landing.(["lib/a.ex", "lib/b.ex"], "Rework", wait))
    PrWatchSupport.put_watch!(@repo_key, "11", identifier: "TP-11", pr_url: "https://github.com/acme/app/pull/11", landing: landing.(["lib/b.ex"], "QA", nil))
    PrWatchSupport.put_watch!(@repo_key, "12", identifier: "TP-12", pr_url: "https://github.com/acme/app/pull/12", landing: landing.(["lib/c.ex"], "QA", nil))
    PrWatchSupport.put_watch!(@repo_key, "13", identifier: "TP-13", landing: nil)

    assert %{
             waits_for: ^wait,
             shared: [%{issue_identifier: "TP-11", state: "QA", files: ["lib/b.ex"]}],
             open: []
           } = PrWatch.open_pr_overlap("10")

    # A PR that shares no file has no overlap; a ticket without a PR sees every open one.
    assert PrWatch.open_pr_overlap("12") == nil
    assert %{waits_for: nil, shared: [], open: open} = PrWatch.open_pr_overlap("no-pr-yet")
    assert Enum.map(open, & &1.issue_identifier) |> Enum.sort() == ["TP-10", "TP-11", "TP-12"]

    clear_run_store!()
    PrWatchSupport.put_watch!(@repo_key, "10", landing: landing.(["lib/a.ex"], "QA", nil))
    assert PrWatch.open_pr_overlap("10") == nil
    assert PrWatch.open_pr_overlap("10", run_store: FailingStore) == nil
  end

  test "landing_waits/1 lists the PRs waiting for another, with the watcher's reason; auto_merge_statuses/1 the Merging PRs" do
    wait = %{issue_id: "21", issue_identifier: "TP-21", pr_url: "https://github.com/acme/app/pull/21", state: "QA", shared_files: 2, files: ["a.ex", "b.ex"]}

    landing = %{
      files: ["a.ex", "b.ex"],
      head_sha: "h",
      state: "Merging",
      state_since: @now,
      progress_at: @now,
      waits_for: wait,
      waits_since: @now
    }

    decision = %{rule: "R14a", kind: :wait_for_competitors, reason: "Lands after TP-21: they change the same files (a.ex, b.ex)"}

    PrWatchSupport.put_watch!(@repo_key, "20",
      identifier: "TP-20",
      phase: :merging,
      landing: landing,
      decision: decision,
      facts: %{auto_merge: :armed}
    )

    PrWatchSupport.put_watch!(@repo_key, "22",
      identifier: "TP-22",
      phase: :merging,
      landing: landing,
      decision: %{rule: "R29", kind: :merge_now, reason: "green"}
    )

    PrWatchSupport.put_watch!(@repo_key, "23", identifier: "TP-23", phase: :qa, landing: %{landing | waits_for: nil})

    assert [
             %{
               issue_identifier: "TP-20",
               state: "Merging",
               waits_for: %{issue_identifier: "TP-21", state: "QA"},
               shared_files: 2,
               reason: "Lands after TP-21" <> _,
               since: @now
             },
             %{issue_identifier: "TP-22", reason: "waits for TP-21 to land (shares 2 files)"}
           ] = PrWatch.landing_waits()

    assert [
             %{issue_identifier: "TP-20", state: "armed", status: "Lands after TP-21" <> _, pr_url: "https://github.com/acme/app/pull/1"},
             %{issue_identifier: "TP-22", state: "off", status: "green"}
           ] = PrWatch.auto_merge_statuses(repo_key: @repo_key)

    assert PrWatch.landing_waits(run_store: FailingStore) == []
  end

  test "landing_waits/1 reads a wait on competitors: its line, and its first competitor when the landing order names none (TP-989)" do
    person = %{
      issue_id: nil,
      issue_identifier: nil,
      pr_number: 50,
      pr_url: "https://github.com/acme/app/pull/50",
      title: "Docs",
      files: ["SPEC.md"],
      linked: false,
      step_behind: true,
      released: false
    }

    released = %{person | pr_number: 51, released: true}

    landing = %{
      files: ["SPEC.md"],
      head_sha: "h",
      state: "Merging",
      state_since: @now,
      progress_at: @now,
      waits_for: nil,
      waits_since: nil
    }

    wait = %{issue_id: "21", issue_identifier: "TP-21", pr_url: "https://github.com/acme/app/pull/21", state: "QA", shared_files: 1, files: ["SPEC.md"]}
    wait_on_person = fn issue_id -> for reason <- Competitors.landing_reasons([person]), do: Pauses.set({:ticket, @repo_key, issue_id}, reason) end

    PrWatchSupport.put_watch!(@repo_key, "30", identifier: "TP-30", landing: landing, links: [released, person])
    wait_on_person.("30")
    waiting = %{landing | waits_for: wait, waits_since: @now}
    PrWatchSupport.put_watch!(@repo_key, "31", identifier: "TP-31", landing: waiting, links: [person])
    wait_on_person.("31")
    PrWatchSupport.put_watch!(@repo_key, "32", identifier: "TP-32", landing: %{landing | waits_for: wait}, decision: :dispatch)
    {:ok, _pause} = Pauses.set({:ticket, @repo_key, "32"}, %{kind: :environment, waits_on: %{condition: "access"}, releasable: true})
    PrWatchSupport.put_watch!(@repo_key, "33", identifier: "TP-33", landing: landing, links: [released])
    wait_on_person.("33")

    reason = "Waiting on PR #50 (Docs) to land: they change the same files (SPEC.md)"

    assert [
             %{
               issue_identifier: "TP-30",
               waits_for: %{issue_identifier: "PR #50", pr_url: "https://github.com/acme/app/pull/50"},
               shared_files: 1,
               reason: ^reason,
               since: %DateTime{}
             },
             %{issue_identifier: "TP-31", waits_for: %{issue_identifier: "TP-21"}, reason: ^reason, since: @now},
             %{issue_identifier: "TP-32", reason: "waits for TP-21 to land (shares 1 file)", since: nil}
           ] = PrWatch.landing_waits()

    watch = PrWatch.watch("30", repo_key: @repo_key)
    assert PrWatch.competitor_waits(watch) == [%{identifier: "PR #50", kind: "competitor", pr_url: "https://github.com/acme/app/pull/50", shared_files: 1, files: ["SPEC.md"]}]
    assert PrWatch.competitor_waits(nil) == []
  end

  test "release_competitors/3 releases in the repo's running watcher, or directly without one" do
    link = %{issue_id: "i1", issue_identifier: "TP-1", pr_number: 1, pr_url: nil, title: nil, files: ["SPEC.md"]}
    links = [Map.merge(link, %{linked: false, step_behind: false, released: false})]
    PrWatchSupport.put_watch!(@repo_key, "40", links: links)

    assert PrWatch.release_competitors(@repo_key, "40") == :ok
    assert [%{released: true}] = PrWatch.watch("40", repo_key: @repo_key).links

    start_supervised!({Repo, repo_key: @repo_key, auto: false})
    PrWatchSupport.put_watch!(@repo_key, "41", links: links)
    assert PrWatch.release_competitors(@repo_key, "41") == :ok
    assert [%{released: true}] = PrWatch.watch("41", repo_key: @repo_key).links
  end

  test "red_bases/1 lists each check red on a base branch once, with the tickets waiting for it" do
    red_on_base = fn base, check ->
      decision = %{rule: "R23", kind: :wait, reason: "red on the base"}
      [phase: :qa, decision: decision, facts: %{ci: :red, base_ref: base, failing_check: check}]
    end

    PrWatchSupport.put_watch!(@repo_key, "31", [identifier: "TP-31"] ++ red_on_base.("main", "specs"))
    PrWatchSupport.put_watch!(@repo_key, "30", [identifier: "TP-30"] ++ red_on_base.("main", "specs"))
    PrWatchSupport.put_watch!(@repo_key, "32", red_on_base.("release", "lint"))
    PrWatchSupport.put_watch!(@repo_key, "33", identifier: "TP-33", decision: %{rule: "R22", kind: :rerun_failed, reason: "rerun"})
    PrWatchSupport.put_watch!(@repo_key, "34", [identifier: "TP-34"] ++ red_on_base.(nil, nil))

    assert PrWatch.red_bases() == [
             %{base: nil, check: nil, issue_identifiers: ["TP-34"]},
             %{base: "main", check: "specs", issue_identifiers: ["TP-30", "TP-31"]},
             %{base: "release", check: "lint", issue_identifiers: ["32"]}
           ]

    assert PrWatch.red_bases(run_store: FailingStore) == []
  end

  test "read_ticket/2 is a no-op with no repository key or no watcher of it" do
    assert PrWatch.read_ticket(nil, "1") == :ok
    assert PrWatch.read_ticket("", "1") == :ok
    assert PrWatch.read_ticket("no-such-repo", "1") == :ok
  end

  test "read_ticket/2 asks the repository's watcher only" do
    {:ok, _owner} = Registry.register(SymphonyElixir.Repo.Registry, {:pr_watch, "read-ticket-test"}, nil)

    assert PrWatch.read_ticket("read-ticket-test", "1") == :ok
    assert_receive {:"$gen_cast", {:read_ticket, "1"}}

    assert PrWatch.read_ticket("read-ticket-other", "2") == :ok
    refute_receive {:"$gen_cast", {:read_ticket, "2"}}, 10
  end

  test "rate_limit/0 reads the app's own store, and is nil before any read reported a limit" do
    :ok = RunStore.put_ticket_state(TicketState.new(@repo_key, "9", %{issue_identifier: "TP-9", phase: "In Review"}))

    assert PrWatch.rate_limit() == nil
  end

  test "poll_now/0 asks every running watcher to tick, and is a no-op without one" do
    assert PrWatch.poll_now() == :ok

    {:ok, _owner} = Registry.register(SymphonyElixir.Repo.Registry, {:pr_watch, "poll-now-test"}, nil)
    assert PrWatch.poll_now() == :ok
    assert_receive :tick_now

    assert Repo.poll_now(:no_such_watcher) == :ok
  end
end
