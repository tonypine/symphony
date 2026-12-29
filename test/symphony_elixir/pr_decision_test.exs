defmodule SymphonyElixir.PrDecisionTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.PrDecision
  alias SymphonyElixir.PrDecision.{Action, Facts, NoRuleError}

  @ids Enum.map(PrDecision.rules(), & &1.id)
  @conflict_rules ["R14a", "R14", "R15", "R15a"]
  @tp948 %{issue_identifier: "TP-948", pr_number: 948, files: ["SPEC.md"]}
  @tp951 %{issue_identifier: "TP-951", pr_number: 951, files: ["SPEC.md", "lib/a.ex"]}

  # An open PR #42 with nothing going on: green, mergeable, no run, no hold.
  defp facts(attrs) do
    Facts.new(Keyword.merge([pr_number: 42, ci: :green, mergeable: :clean], attrs))
  end

  defp decide(attrs), do: attrs |> facts() |> PrDecision.decide()
  defp upkeep(attrs), do: attrs |> facts() |> PrDecision.upkeep()

  # A head bound for QA, approved in Code Review, red on a failure of the `test` check after a rerun.
  defp red(attrs), do: decide(Keyword.merge([phase: :code_review, review: :approved, ci: :red, rerun_done: true, failing_check: "test", max_red_attempts: 10], attrs))

  # The same head in Merging, where every reading of CI decides.
  defp red_in_merging(attrs), do: red([phase: :merging] ++ attrs)

  # Each of `combinations` decided once: how many, the ones no rule matches, the waits
  # without an owner or a clearing condition, and the first facts each rule fired for.
  defp check_table(combinations) do
    Enum.reduce(combinations, %{combinations: 0, unmatched: [], bad_waits: [], fired: %{}}, fn facts, report ->
      report = %{report | combinations: report.combinations + 1}

      try do
        action = PrDecision.decide(facts)
        report = if well_formed?(action), do: report, else: %{report | bad_waits: [action | report.bad_waits]}
        %{report | fired: Map.put_new(report.fired, action.rule, facts)}
      rescue
        error in NoRuleError -> %{report | unmatched: [error.facts | report.unmatched]}
      end
    end)
  end

  # The table's domains with `field`'s values passed through `fun`.
  defp domains(field, fun) do
    Enum.map(Facts.domains(), fn
      {^field, values} -> {field, fun.(values)}
      {^field, values, condition} -> {field, fun.(values), condition}
      domain -> domain
    end)
  end

  defp well_formed_upkeep?(%Action{rule: rule, kind: kind, reason: reason}) do
    rule in ["U1", "U2"] and kind in [:update_branch, :rerun_failed] and is_binary(reason)
  end

  defp well_formed?(%Action{rule: rule, kind: kind, reason: reason} = action) do
    rule in @ids and kind in Action.kinds() and is_binary(reason) and
      (not Action.waiting?(action) or (action.owner in Action.owners() and is_binary(action.clears_when)))
  end

  describe "TP-1204: Code Review reads the code first, and CI's state applies after the verdict" do
    @not_green [
      [ci: :pending],
      [ci: :required_missing, missing_checks: ["build"]],
      [ci: :red, red_kind: :failure, rerun_done: false],
      [ci: :red, red_kind: :failure, rerun_done: true],
      [ci: :red, red_kind: :failure, rerun_done: true, red_attempts: 10],
      [ci: :red, red_kind: :cancelled],
      [ci: :red, red_kind: :cancelled, cancel_reruns: 2],
      [ci: :red, red_kind: :run_in_progress],
      [ci: :red, red_kind: :human_only],
      [ci: :red, red_kind: :also_red_on_base],
      [ci: :red, red_kind: :runner_failure]
    ]

    test "a clean PR with no approval on its head is dispatched to the reviewer, whatever CI says" do
      for ci <- [[ci: :green], [ci: :none]] ++ @not_green do
        action = decide([phase: :code_review] ++ ci)
        assert %Action{rule: "R27", kind: :dispatch, args: %{phase: :code_review}} = action, inspect(ci)
      end

      assert decide(phase: :code_review, ci: :pending).reason == "The reviewer reads PR #42 without waiting on CI; checks still running, applied after the verdict"

      assert decide(phase: :code_review, ci: :red, failing_check: "macos build").reason ==
               "The reviewer reads PR #42 without waiting on CI; CI red on `macos build`, applied after the verdict"
    end

    test "while the review runs, CI's state is a fact beside it and interrupts nothing" do
      words = [
        {[ci: :red, failing_check: "macos build"], "CI red on `macos build`"},
        {[ci: :red], "CI red"},
        {[ci: :pending], "checks still running"},
        {[ci: :green], "CI green"},
        {[ci: :none], "no CI on the head"},
        {[ci: :required_missing], "a required check has not reported"}
      ]

      for {ci, word} <- words do
        action = decide([phase: :code_review, run: :active] ++ ci)
        assert %Action{rule: "R9", kind: :wait, owner: :agent} = action
        assert action.reason == "The reviewer is reading PR #42; #{word}"
        assert upkeep([phase: :code_review, run: :active, mergeable: :behind] ++ ci) == []
      end

      # No PR to read: nothing to say of a review or of CI.
      assert decide(phase: :code_review, run: :active, pr: :missing).reason == "A run is working on the ticket"
      assert decide(phase: :qa, run: :active).reason == "A run is working on the ticket"
    end

    test "a QA pass runs beside CI, in QA as on an approved head: only a failure of its own is rerun or fixed first" do
      for phase <- [:code_review, :qa] do
        facts = [phase: phase, review: :approved, failing_check: "test"]

        for ci <- [[ci: :green], [ci: :none]] ++ @not_green, ci[:ci] != :red or ci[:red_kind] != :failure do
          assert %Action{rule: "R27", kind: :dispatch, args: %{phase: ^phase}} = decide(facts ++ ci), inspect(ci)
        end

        assert %Action{rule: "R22"} = decide(facts ++ [ci: :red])

        assert %Action{rule: "R21", kind: :ci_fix, args: %{origin: ^phase, cause: :red}} =
                 decide(facts ++ [ci: :red, rerun_done: true])

        assert %Action{rule: "R20"} = decide(facts ++ [ci: :red, red_attempts: 10])
      end

      assert decide(phase: :qa, ci: :pending).reason == "The QA agent tests PR #42 while CI runs beside it; checks still running, and the merge needs it green"

      assert decide(phase: :qa, ci: :red, red_kind: :cancelled, failing_check: "macos build").reason ==
               "The QA agent tests PR #42 while CI runs beside it; CI red on `macos build`, and the merge needs it green"
    end

    test "a failure that arrives while QA runs waits for the pass to end: no rerun, no CI Fix, no backstop" do
      for ci <- [[ci: :red], [ci: :red, rerun_done: true], [ci: :red, red_attempts: 10]] do
        assert %Action{rule: "R9", kind: :wait, owner: :agent} = decide([phase: :qa, run: :active] ++ ci)
        assert upkeep([phase: :qa, run: :active] ++ ci) == []
      end
    end

    test "the merge needs CI green: every CI rule acts in Merging, with a QA pass on record or not" do
      facts = [phase: :merging, failing_check: "test"]
      assert %Action{rule: "R17"} = decide(facts ++ [ci: :required_missing, missing_checks: ["build"]])
      assert %Action{rule: "R21", kind: :ci_fix, args: %{origin: :merging}} = decide(facts ++ [ci: :red, rerun_done: true])
      assert %Action{rule: "R22"} = decide(facts ++ [ci: :red])
      assert %Action{rule: "R23"} = decide(facts ++ [ci: :red, red_kind: :also_red_on_base])
      assert %Action{rule: "R29", kind: :merge_now} = decide(facts ++ [ci: :green])
    end

    test "CI Fix returns an approved head to Code Review, which carries the approval on" do
      assert %Action{rule: "R25", kind: :return_to_origin, args: %{origin: :code_review}} =
               decide(phase: :ci_fix, origin: :code_review)

      assert %Action{rule: "R27", kind: :dispatch, reason: "Code Review's approval carries on, with no second review; CI green"} =
               decide(phase: :code_review, review: :approved)

      assert %Action{rule: "R27", kind: :dispatch} = decide(phase: :code_review, review: :approved, ci: :none)
    end

    test "a conflict still comes first: a review needs a clean PR" do
      assert %Action{rule: "R14", kind: :ci_fix, args: %{cause: :conflict}} =
               decide(phase: :code_review, mergeable: :dirty, ci: :pending)

      assert %Action{rule: "R10"} = decide(phase: :code_review, pr: :draft, ci: :pending)
      assert %Action{rule: "R13"} = decide(phase: :code_review, review_comments: :unaddressed, ci: :red)
    end

    test "a review waits only for the update the upkeep makes on the same read" do
      # U1 updates the branch on this read: reading the old head would be wasted.
      updated_first = [
        [ci: :green],
        [ci: :pending],
        [ci: :required_missing],
        [ci: :red, red_kind: :human_only],
        [ci: :red, red_kind: :also_red_on_base]
      ]

      for ci <- updated_first do
        facts = [phase: :code_review, mergeable: :behind] ++ ci
        assert [%Action{rule: "U1"}] = upkeep(facts), inspect(ci)
        assert %Action{rule: "R28", kind: :wait, owner: :symphony} = decide(facts), inspect(ci)
      end

      # No update is coming: a red failure takes CI Fix after the verdict, and a PR ahead holds it.
      for ci <- [[ci: :red, red_kind: :failure], [ci: :red, red_kind: :cancelled]] do
        assert %Action{rule: "R27", kind: :dispatch} = decide([phase: :code_review, mergeable: :behind] ++ ci), inspect(ci)
      end

      assert %Action{rule: "R27", kind: :dispatch} =
               decide(phase: :code_review, mergeable: :behind, ahead: [@tp948], ci: :red)
    end

    test "Merging never arms auto-merge or merges on a red head" do
      for attrs <- @not_green, attrs[:ci] == :red do
        action = decide([phase: :merging, mergeable: :clean] ++ attrs)
        refute action.kind in [:dispatch, :arm, :merge_now], inspect({attrs, action})
      end
    end

    test "the review fact means nothing outside Code Review and Rework" do
      assert decide(phase: :ci_fix, ci: :pending, review: :pending).rule == "R24"
      assert decide(phase: :ci_fix, ci: :pending, review: :approved).rule == "R24"
    end

    test "a Rework head no changes verdict or QA fail stands on keeps the CI rules" do
      assert decide(phase: :rework, ci: :red, review: :pending).rule == "R22"
      assert decide(phase: :rework, ci: :red, rerun_done: true, review: :pending).rule == "R21"
      assert decide(phase: :rework, ci: :required_missing, review: :pending).rule == "R17"
      assert [%Action{rule: "U1"}] = upkeep(phase: :rework, mergeable: :behind, ci: :green)
      assert [%Action{rule: "U2"}] = upkeep(phase: :rework, ci: :red, red_kind: :cancelled, cancel_reruns: 1)
    end

    test "a changes verdict or a QA fail standing in Rework spends no CI work: R26 dispatches whatever CI says" do
      changes = [phase: :rework, review: :changes_requested]

      exhausted = [ci: :red, red_attempts: 10, max_red_attempts: 10]

      for ci <- @not_green ++ [[ci: :green], [ci: :none], [ci: :red, rerun_done: true], exhausted],
          mergeable <- [:clean, :behind, :unstable, :blocked] do
        facts = changes ++ [mergeable: mergeable] ++ ci
        assert %Action{rule: "R26", kind: :dispatch} = decide(facts), inspect(facts)
        assert upkeep(facts) == [], inspect(facts)
      end

      # A PR GitHub has not computed yet is not known to be conflict-free: the rework run waits for it (TP-1518).
      assert %Action{rule: "R16", owner: :github} = decide(changes ++ [mergeable: :unknown, ci: :red])

      assert upkeep(changes ++ [ci: :red, red_kind: :cancelled, cancel_reruns: 1]) == []
    end

    test "a changes verdict leaves what is not CI's to the rules that act before it" do
      changes = [phase: :rework, review: :changes_requested, ci: :red]

      assert decide(changes ++ [run: :active]).rule == "R9"
      assert decide(changes ++ [hold: :blocked]).rule == "R4"
      assert %Action{rule: "R14", kind: :ci_fix} = decide(changes ++ [mergeable: :dirty])
    end
  end

  describe "R9b: the Conductor works on the ticket in Merging" do
    test "nothing merges, repairs or moves its PR while the turn runs, and each goes on once it ended" do
      late = [ci: :pending, mergeable: :blocked, landing_timed_out: true]

      held = [
        {"R10", [pr: :draft]},
        {"R11", [head_origin: :person]},
        {"R14", [mergeable: :dirty]},
        {"R21", [ci: :red, new_test_failure: true]},
        {"R22", [ci: :red]},
        {"R29", []},
        {"R30", [ci: :pending]},
        {"R31", late},
        {"R32", [ci: :pending, auto_merge: :armed]}
      ]

      for {rule, facts} <- held do
        assert decide([phase: :merging] ++ facts).rule == rule, inspect(facts)
        action = decide([phase: :merging, conductor_turn: :active] ++ facts)
        assert %Action{rule: "R9b", kind: :wait, owner: :agent, clears_when: "its turn ends"} = action, inspect(facts)
      end

      assert %Action{reason: "The Conductor reads the ticket before PR #42 goes on"} = decide(phase: :merging, conductor_turn: :active)
    end

    test "a hold it already wrote acts at once, and so does every other phase" do
      merging = [phase: :merging, conductor_turn: :active]
      assert decide(merging ++ [hold: :question]).rule == "R4"
      assert decide(merging ++ [run: :active]).rule == "R9"
      assert decide(merging ++ [merge_guard: :held]).rule == "R9a"
      assert decide(phase: :code_review, conductor_turn: :active).rule == decide(phase: :code_review).rule
    end
  end

  describe "R9a: the plan holds the merge (TP-1589)" do
    test "a plan rewritten after the code, a Conductor hold or an open check holds the merge from every phase it leads to" do
      for phase <- [:code_review, :qa, :ci_fix, :merging], guard <- [:open_checks, :rewritten, :held] do
        action = decide(phase: phase, origin: :code_review, review: :approved, merge_guard: guard)
        assert %Action{rule: "R9a", kind: :hold_merge, args: %{why: ^guard}} = action, inspect({phase, guard})
      end

      assert %Action{reason: "PR #42 does not merge: its plan has open checks"} = decide(phase: :merging, merge_guard: :open_checks)
      assert %Action{reason: "PR #42 does not merge: the Conductor held it"} = decide(phase: :merging, merge_guard: :held)

      assert %Action{reason: "PR #42 does not merge: the plan was rewritten after its code was written, so no approval of it counts"} =
               decide(phase: :ci_fix, origin: :code_review, merge_guard: :rewritten)
    end

    test "it ranks above the merge, auto-merge, CI Fix's return with its approvals and the approved head's carry-on" do
      assert %Action{rule: "R29"} = decide(phase: :merging)
      assert %Action{rule: "R9a"} = decide(phase: :merging, merge_guard: :rewritten)
      assert %Action{rule: "R30"} = decide(phase: :merging, ci: :pending)
      assert %Action{rule: "R9a"} = decide(phase: :merging, ci: :pending, merge_guard: :open_checks)
      assert %Action{rule: "R9a"} = decide(phase: :merging, ci: :pending, auto_merge: :armed, merge_guard: :held)
      assert %Action{rule: "R25"} = decide(phase: :ci_fix, origin: :code_review)
      assert %Action{rule: "R9a"} = decide(phase: :ci_fix, origin: :code_review, merge_guard: :rewritten)
      assert %Action{rule: "R27"} = decide(phase: :code_review, review: :approved)
      assert %Action{rule: "R9a"} = decide(phase: :code_review, review: :approved, merge_guard: :rewritten)
    end

    test "it waits for a hold and a run, and acts nowhere a coding run is next" do
      assert %Action{rule: "R4"} = decide(phase: :merging, hold: :question, merge_guard: :rewritten)
      assert %Action{rule: "R9"} = decide(phase: :ci_fix, run: :active, merge_guard: :rewritten)
      assert %Action{rule: "R26"} = decide(phase: :rework, merge_guard: :rewritten)
      assert %Action{rule: "R12"} = decide(phase: :in_progress, merge_guard: :rewritten)
    end

    test "the Rework it sends a ticket to spends no CI work on the head: the rework run is next, whatever CI says" do
      for guard <- [:open_checks, :rewritten, :held],
          ci <- @not_green ++ [[ci: :green], [ci: :red, rerun_done: true]] do
        facts = [phase: :rework, merge_guard: guard, mergeable: :clean] ++ ci
        assert %Action{rule: "R26", kind: :dispatch} = decide(facts), inspect(facts)
        assert upkeep(facts) == [], inspect(facts)
      end

      # A conflict keeps its own rules: no check runs on a PR that conflicts.
      assert %Action{rule: "R14"} = decide(phase: :rework, merge_guard: :held, mergeable: :dirty)
    end
  end

  describe "the whole table" do
    test "every combination of fact values gets exactly one rule, every wait has an owner and a clearing condition, and every rule fires" do
      report = check_table(Facts.combinations())
      IO.puts("\nPrDecision: #{report.combinations} fact combinations checked against #{length(@ids)} rules")

      assert report.combinations > 100_000
      assert report.unmatched == []
      assert report.bad_waits == []
      assert @ids -- Map.keys(report.fired) == []

      # The rule that built each action is the first one that matches its facts.
      for {id, facts} <- report.fired do
        assert Enum.find(PrDecision.rules(), &PrDecision.matches?(&1, facts)).id == id
      end
    end

    test "a fact value no rule handles fails the table check" do
      for {field, fake} <- [mergeable: :merge_queue, ci: :skipped, phase: :triage] do
        report = field |> domains(&(&1 ++ [fake])) |> Facts.combinations() |> check_table()
        assert report.unmatched != [], "#{field}: #{inspect(fake)} should have no rule"
        assert Enum.all?(report.unmatched, &(Map.fetch!(&1, field) == fake))
      end
    end

    test "a gap raises NoRuleError naming the facts" do
      error = assert_raise NoRuleError, fn -> decide(phase: :code_review, mergeable: :merge_queue) end
      assert Exception.message(error) =~ "no PR decision rule matches phase: :code_review"
      assert Exception.message(error) =~ "mergeable: :merge_queue"
    end

    test "rule ids are unique and each rule names its phases and a line for the docs" do
      assert Enum.uniq(@ids) == @ids
      assert length(@ids) == 41

      for rule <- PrDecision.rules() do
        assert rule.phases != [] and rule.phases -- Facts.phases() == []
        assert rule.when != "" and rule.then != ""
      end
    end

    test "deciding is pure: no GitHub, Linear, store, clock, config or process calls" do
      forbidden = [DateTime, NaiveDateTime, System, File, Process, Application, Logger]
      forbidden = forbidden ++ [:os, :ets, :persistent_term, :logger, :rand]
      impure_erlang = [:system_time, :monotonic_time, :now, :timestamp, :send, :get, :put, :whereis]

      for module <- [PrDecision, Facts, Action] do
        # The .beam on disk, which a cover-compiled module still has.
        {^module, beam, _path} = :code.get_object_code(module)
        {:ok, {^module, [imports: imports]}} = :beam_lib.chunks(beam, [:imports])

        for {callee, function, _arity} <- imports do
          name = inspect(callee)
          refute callee in forbidden, "#{inspect(module)} calls #{name}.#{function}"
          refute String.starts_with?(name, "SymphonyElixir.") and not String.starts_with?(name, "SymphonyElixir.PrDecision"), "#{inspect(module)} calls #{name}"
          refute callee == :erlang and function in impure_erlang
        end
      end
    end

    test "the same facts give the same action" do
      facts = facts(phase: :merging, mergeable: :dirty, ahead: [@tp948])
      assert PrDecision.decide(facts) == PrDecision.decide(facts)
    end
  end

  describe "TP-1518: unknown mergeability is never conflict-free" do
    @ci_readings [
      [ci: :green],
      [ci: :none],
      [ci: :pending],
      [ci: :required_missing, missing_checks: ["build"]],
      [ci: :red, red_kind: :failure],
      [ci: :red, red_kind: :failure, rerun_done: true],
      [ci: :red, red_kind: :cancelled],
      [ci: :red, red_kind: :human_only]
    ]

    test "in every PR phase an unknown reading waits on GitHub and is read again, whatever CI and the review say" do
      phases = [:code_review, :qa, :rework, :ci_fix, :merging]

      for phase <- phases, ci <- @ci_readings, review <- [:pending, :approved, :changes_requested] do
        facts = [phase: phase, mergeable: :unknown, review: review, origin: :qa] ++ ci
        action = decide(facts)

        assert %Action{rule: "R16", kind: :wait, owner: :github, clears_when: "GitHub reports whether the PR can merge"} = action, inspect(facts)
        assert action.reason == "GitHub is still computing whether PR #42 can merge: Symphony reads it again"
      end
    end

    test "no rule written for a clean PR matches an unknown reading: a return from CI Fix, a review, QA, a rework run, a merge" do
      clean_rules = ["R17", "R18", "R19", "R19a", "R19b", "R19c", "R20a", "R20", "R21", "R22", "R23", "R24", "R25", "R26", "R27", "R28", "R29", "R30", "R31", "R32", "R33"]

      for %Facts{mergeable: :unknown} = facts <- Facts.combinations(), rule <- PrDecision.rules(), rule.id in clean_rules do
        refute PrDecision.matches?(rule, facts), "#{rule.id} matched #{inspect(Map.take(facts, [:phase, :ci, :review, :run, :pr]))}"
      end
    end

    test "R25 returns a ticket to its origin only on a reading that says the PR can merge" do
      for mergeable <- [:clean, :behind, :unstable, :blocked] do
        assert %Action{rule: "R25", kind: :return_to_origin} = decide(phase: :ci_fix, origin: :qa, mergeable: mergeable)
      end

      refute decide(phase: :ci_fix, origin: :qa, mergeable: :unknown).rule == "R25"
      refute decide(phase: :ci_fix, origin: :qa, mergeable: :dirty).rule == "R25"
    end

    test "the TP-1508 reading after a long pause: green checks, unknown mergeability, in CI Fix, then dirty" do
      after_pause = [phase: :ci_fix, origin: :qa, ci: :green, mergeable: :unknown, conflict_attempts: 0]
      assert %Action{rule: "R16", kind: :wait} = decide(after_pause)

      assert %Action{rule: "R14", kind: :ci_fix, args: %{origin: :qa, cause: :conflict}, reason: "PR #42 conflicts with main: conflict fix run 1 of 3"} =
               decide(Keyword.put(after_pause, :mergeable, :dirty))
    end
  end

  describe "Discovery gaps the table closes" do
    test "G1: no CI configured counts as green, so Code Review dispatches the reviewer (R27, D2)" do
      action = decide(phase: :code_review, ci: :none)
      assert %Action{rule: "R27", kind: :dispatch, args: %{phase: :code_review}} = action
      assert action.reason == "No CI configured on the base: counts as green, so the reviewer runs"
      assert decide(phase: :code_review, ci: :none, base_ref: "main").reason == "No CI configured on main: counts as green, so the reviewer runs"

      assert decide(phase: :qa, ci: :none, no_ci: :not_reported).reason ==
               "No check reported on the head within the wait: counts as green, so the QA agent runs"

      assert %Action{rule: "R27", reason: "The head is green, so the QA agent runs"} = decide(phase: :qa)

      assert decide(phase: :code_review, ci: :green, mergeable: :clean, set_aside: ["install script"]).reason ==
               "The head is green on the checks the base requires, so the reviewer runs; `install script`, cancelled again after 2 reruns, is set aside"
    end

    test "G2: a required check that never reports asks a person (R17, D3)" do
      action = decide(phase: :merging, ci: :required_missing, missing_checks: ["build"])
      assert %Action{rule: "R17", kind: :decision, owner: :person} = action
      assert action.args.question == "Required check build never reported on PR #42"
      assert action.args.options == ["Proceed without it for this PR", "Rerun the checks", "Fix the workflow in Rework"]
    end

    test "G3: a conflict back after 3 fix runs never parks silently: it waits on its competitors or goes to Rework" do
      competed = decide(phase: :merging, mergeable: :dirty, conflict_attempts: 3, competing: [@tp951])
      assert %Action{rule: "R15", kind: :wait_for_competitors} = competed
      assert %Action{rule: "R15a", kind: :to_rework} = decide(phase: :merging, mergeable: :dirty, conflict_attempts: 3)
    end

    test "G4: a PR closed without merging leaves no active phase without a run (R8, D5)" do
      for phase <- [:code_review, :qa, :ci_fix, :merging] do
        assert %Action{rule: "R8", kind: :to_rework, reason: "PR #42 was closed without merging"} = decide(phase: phase, pr: :closed)
      end
    end

    test "G5: a PR merged outside Symphony closes the ticket out in any phase (R2)" do
      for phase <- Facts.phases() do
        assert %Action{rule: "R2", kind: :close_ticket, reason: "PR #42 was merged"} = decide(phase: phase, pr: :merged, run: :active)
      end
    end

    test "G6: in Merging a red head or a conflict goes to CI Fix with origin Merging, auto-merge armed or not" do
      for auto_merge <- [:off, :armed] do
        red = decide(phase: :merging, auto_merge: auto_merge, ci: :red, rerun_done: true, failing_check: "test")
        assert %Action{rule: "R21", kind: :ci_fix, args: %{origin: :merging, cause: :red}} = red
        assert red.reason == "The `test` check failed on PR #42: CI Fix run 1 of 10"

        conflict = decide(phase: :merging, auto_merge: auto_merge, mergeable: :dirty)
        assert %Action{rule: "R14", kind: :ci_fix, args: %{origin: :merging, cause: :conflict}} = conflict
        assert conflict.reason == "PR #42 conflicts with main: conflict fix run 1 of 3"
      end
    end

    test "G7: Rework with a red head and no run goes to CI Fix (R21)" do
      action = decide(phase: :rework, ci: :red, rerun_done: true)
      assert %Action{rule: "R21", kind: :ci_fix, args: %{origin: :rework, cause: :red}} = action
      assert %Action{rule: "R26", kind: :dispatch} = decide(phase: :rework)
    end

    test "G8: a hold pauses the ticket whatever its PR does (R4)" do
      needs_decision = decide(phase: :code_review, hold: :question, ci: :red, rerun_done: true)
      assert %Action{rule: "R4", kind: :wait, owner: :person, clears_when: "a person answers and the hold clears"} = needs_decision

      blocked = decide(phase: :merging, hold: :blocked, mergeable: :dirty)
      assert %Action{rule: "R4", kind: :wait, owner: :symphony} = blocked
    end

    test "G10: only protected paths red asks a person instead of waiting silently (R18)" do
      action = decide(phase: :merging, ci: :red, red_kind: :human_only, failing_check: "protected-paths-check")
      assert %Action{rule: "R18", kind: :decision, owner: :person} = action
      assert action.args.options == ["Allow the change", "Drop the change in Rework"]
    end

    test "TP-1271: protected paths red beside a cancelled check dispatches the reviewer, never CI Fix or a rerun" do
      # Fetch reads the head `red_kind: :human_only, past_human_only: :green`; before Merging the
      # watcher reads it as its other checks, so the reviewer runs whatever was rerun or spent.
      for rerun_done <- [false, true], red_attempts <- [0, 1] do
        facts = [phase: :code_review, red_kind: :human_only, failing_check: "protected-paths-check", rerun_done: rerun_done]
        facts = [red_attempts: red_attempts] ++ facts
        reason = "The head is green, so the reviewer runs"

        assert %Action{rule: "R27", kind: :dispatch, args: %{phase: :code_review}, reason: ^reason} =
                 decide([ci: :green] ++ facts)

        # Still red on it (in Merging, before an unlock): a person decides, never CI Fix or a rerun.
        assert %Action{rule: "R18", kind: :decision} = decide([ci: :red] ++ Keyword.put(facts, :phase, :merging))
      end
    end

    test "G11: a draft waits on a person, a changed base asks one, a deleted branch counts as closed" do
      assert %Action{rule: "R10", kind: :wait, owner: :person, clears_when: "the PR is marked ready for review"} = decide(phase: :merging, pr: :draft)
      assert %Action{rule: "R7", kind: :decision} = decide(phase: :qa, base: :changed)
      assert %Action{rule: "R8", kind: :to_rework} = decide(phase: :qa, pr: :closed)
    end

    test "G12: review comments send the ticket to In Progress on the same PR (R13, D8)" do
      for phase <- [:code_review, :qa, :merging] do
        assert %Action{rule: "R13", kind: :to_in_progress} = decide(phase: phase, review_comments: :unaddressed)
      end
    end

    test "G14: a ticket out of Merging never keeps auto-merge armed (R3)" do
      for phase <- Facts.phases() -- [:merging] do
        assert %Action{rule: "R3", kind: :disarm} = decide(phase: phase, auto_merge: :armed, hold: :blocked)
      end

      assert %Action{rule: "R29", kind: :merge_now} = decide(phase: :merging, auto_merge: :armed)
    end
  end

  describe "a closed PR (R8, D5)" do
    test "in QA with no run goes to Rework" do
      assert %Action{rule: "R8", kind: :to_rework, reason: "PR #42 was closed without merging"} = decide(phase: :qa, pr: :closed)
    end

    test "in Rework or In Progress with no run dispatches the run that opens a new PR" do
      for phase <- [:rework, :in_progress] do
        assert %Action{rule: "R8", kind: :dispatch, args: %{phase: ^phase}} = decide(phase: phase, pr: :closed)
      end
    end

    test "with a run active waits on the agent" do
      action = decide(phase: :qa, pr: :closed, run: :active)
      assert %Action{rule: "R8", kind: :wait, owner: :agent, clears_when: "the run ends"} = action
    end

    test "never builds a decision" do
      for phase <- Facts.phases(), run <- [:none, :active] do
        refute decide(phase: phase, pr: :closed, run: run).kind == :decision
      end
    end
  end

  describe "a conflict waits on who competes, never a question (D14, D16)" do
    test "R14a: in Merging with TP-948 ahead it waits on TP-948 and spends no CI Fix run" do
      action = decide(phase: :merging, mergeable: :dirty, ahead: [@tp948])

      assert %Action{rule: "R14a", kind: :wait_for_competitors, owner: :symphony} = action
      assert action.args == %{prs: [@tp948], step_behind: false}
      assert action.reason == "Lands after TP-948: they change the same files (SPEC.md)"
      refute action.kind == :ci_fix
    end

    test "R14: nobody ahead and no conflict fix run yet goes to CI Fix for the conflict" do
      action = decide(phase: :merging, mergeable: :dirty, conflict_attempts: 0)
      assert %Action{rule: "R14", kind: :ci_fix, args: %{cause: :conflict}} = action
    end

    test "R15: back after 3 fix runs with TP-951 competing waits on it, stepping behind" do
      action = decide(phase: :merging, mergeable: :dirty, conflict_attempts: 3, competing: [@tp951])

      assert %Action{rule: "R15", kind: :wait_for_competitors, args: %{prs: [@tp951], step_behind: true}} = action
      assert action.reason =~ "waiting on TP-951 to land, they change the same files (SPEC.md, lib/a.ex)"
      assert action.clears_when == "every competing PR lands or leaves the race"
    end

    test "R15a: back after 3 fix runs with nobody competing goes to Rework" do
      action = decide(phase: :merging, mergeable: :dirty, conflict_attempts: 3, competing: [])
      assert %Action{rule: "R15a", kind: :to_rework} = action
      assert action.reason == "The conflict with main came back after 3 fix runs and no open PR competes"

      in_rework = decide(phase: :rework, mergeable: :dirty, conflict_attempts: 3)
      assert %Action{rule: "R15a", kind: :dispatch, args: %{phase: :rework}} = in_rework
    end

    test "competitors without a ticket are named by their PR" do
      action = decide(phase: :qa, mergeable: :dirty, ahead: [%{pr_number: 7, files: ["a.ex"]}, %{files: ["b.ex"]}])
      assert action.reason == "Lands after PR #7 and an open PR: they change the same files (a.ex, b.ex)"
    end

    test "no conflict rule ever builds a decision" do
      kinds =
        for facts <- Facts.combinations(domains(:mergeable, fn _values -> [:dirty] end)), action = PrDecision.decide(facts), action.rule in @conflict_rules, uniq: true, do: {action.rule, action.kind}

      assert Enum.sort(kinds) == Enum.sort([{"R14a", :wait_for_competitors}, {"R14", :ci_fix}, {"R15", :wait_for_competitors}, {"R15a", :to_rework}, {"R15a", :dispatch}])
    end
  end

  describe "failed checks: a backstop that files a fix ticket, never a question (D15 (c))" do
    test "R21 below the backstop, R20 at it" do
      assert %Action{rule: "R21", kind: :ci_fix} = red(red_attempts: 3)
      assert %Action{rule: "R20", kind: :file_fix_ticket} = red(red_attempts: 10)
      assert %Action{rule: "R21", kind: :ci_fix} = red(same_failure_streak: 2)
      assert %Action{rule: "R20", kind: :file_fix_ticket} = red(same_failure_streak: 3)
    end

    test "a known flake is rerun whatever the counts say, then answered as any failure (R22, R21, R20)" do
      words = "a test known to fail now and then: adds, seen 3 times since 2026-12-20"
      known = [flake: :known, known_flake: %{tests: ["adds"], words: words, ticket: nil}]

      for counts <- [[], [red_attempts: 10], [same_failure_streak: 3]] do
        assert %Action{rule: "R22", kind: :rerun_failed, reason: rerun} = red([rerun_done: false] ++ counts ++ known)
        assert rerun == "The `test` check failed on PR #42 on #{words}: rerunning it once before CI Fix"
      end

      assert %Action{rule: "R21", kind: :ci_fix, reason: reason} = red(known)
      assert reason == "The `test` check failed on PR #42 on #{words}: CI Fix run 1 of 10"
      assert %Action{rule: "R20"} = red([red_attempts: 10] ++ known)
      assert %Action{rule: "R20"} = red([same_failure_streak: 3] ++ known)
    end

    test "tests that fail for the first time on the PR go to CI Fix with no rerun, and to the backstop at its limit (R21, R20)" do
      new = [rerun_done: false, new_test_failure: true]
      assert %Action{rule: "R21", kind: :ci_fix, reason: "The `test` check failed on PR #42: CI Fix run 1 of 10"} = red(new)
      assert %Action{rule: "R20"} = red([red_attempts: 10] ++ new)
      assert %Action{rule: "R20a"} = red([base_held: true] ++ new)
    end

    test "R20 names the failing check and each fix run's failure as evidence, owned by symphony" do
      evidence = [%{check: "test", error: "** (MatchError) no match"}, %{check: "test", error: "** (MatchError) no match"}]
      action = red(same_failure_streak: 3, fix_failures: evidence)

      assert action.args == %{check: "test", evidence: evidence, red_attempts: 0, max_red_attempts: 10, same_failure_streak: 3}
      assert action.owner == :symphony
      assert action.reason == "CI keeps failing: waiting on a fix ticket for the `test` check"
      assert action.clears_when == "the fix ticket is terminal"
    end

    test "R20 never builds a decision" do
      kinds = for facts <- Facts.combinations(domains(:ci, fn _values -> [:red] end)), action = PrDecision.decide(facts), action.rule == "R20", uniq: true, do: action.kind

      assert kinds == [:file_fix_ticket]
    end

    test "a first red is rerun once, a cancelled run is rerun, a base that is red too is waited on" do
      assert %Action{rule: "R22", kind: :rerun_failed} = red(rerun_done: false)
      assert %Action{rule: "R19", kind: :wait, owner: :ci} = red_in_merging(red_kind: :cancelled)
      assert [%Action{rule: "U2", kind: :rerun_failed}] = upkeep(phase: :code_review, ci: :red, red_kind: :cancelled)
      assert %Action{rule: "R23", kind: :wait, owner: :ci} = red_in_merging(red_kind: :also_red_on_base)
    end

    test "TP-1587: a head held red on the base too takes the base's fix by a branch update once the base is green (R20a)" do
      for phase <- [:qa, :rework, :ci_fix, :merging], rerun_done <- [false, true], attempts <- [0, 10] do
        facts = [phase: phase, origin: :qa, ci: :red, red_kind: :failure, base_held: true]
        facts = facts ++ [rerun_done: rerun_done, red_attempts: attempts, failing_check: "audit", base_ref: "main"]

        assert %Action{rule: "R20a", kind: :update_branch, reason: reason} = decide(facts), inspect(facts)
        assert reason == "The `audit` check is no longer red on main, which held PR #42: Symphony updates the branch from it instead of rerunning the check or sending it to CI Fix"
      end

      # Approved in Code Review, with no base branch named.
      assert %Action{rule: "R20a", reason: "The `test` check is no longer red on the base branch, which held PR #42: " <> _rest} = red(base_held: true, rerun_done: false)
    end

    test "TP-1587: without the mark, or while the base is still red, the rules stay as they were" do
      assert %Action{rule: "R22", kind: :rerun_failed} = red(rerun_done: false)
      assert %Action{rule: "R21", kind: :ci_fix} = red([])
      assert %Action{rule: "R23", kind: :wait} = red_in_merging(red_kind: :also_red_on_base, base_held: true)

      # Code Review yet to judge the head, and a changes verdict in Rework, stand back as for every CI rule.
      assert %Action{rule: "R27", kind: :dispatch} = decide(phase: :code_review, ci: :red, base_held: true)

      assert %Action{rule: "R26", kind: :dispatch} =
               decide(phase: :rework, review: :changes_requested, ci: :red, base_held: true)

      # The updated head: green continues in its phase, still red goes to CI Fix (no mark on a new head).
      assert %Action{rule: "R25", kind: :return_to_origin, args: %{origin: :qa}} =
               decide(phase: :ci_fix, origin: :qa, ci: :green)

      assert %Action{rule: "R29", kind: :merge_now} = decide(phase: :merging, ci: :green)
      assert %Action{rule: "R21", kind: :ci_fix, args: %{origin: :qa}} = decide(phase: :qa, ci: :red, rerun_done: true)
    end

    @full "The job's Docker disk was full: 17.0 of 17.0 GB."

    defp runner_failure(attrs), do: Map.merge(%{checks: ["images"], reason: @full, no_rerun: nil}, attrs)

    test "a check that failed for Symphony's runner and is run again waits on CI, saying so (R24, R32, R19b)" do
      again = "The `images` check on PR #42 failed for the runner, not for the code, and Symphony has GitHub run it again. #{@full}"
      awaited = [ci: :pending, runner_failure: runner_failure(%{})]

      in_ci_fix = decide([phase: :ci_fix] ++ awaited)
      assert %Action{rule: "R24", kind: :wait, owner: :ci, reason: ^again, clears_when: "the rerun reports"} = in_ci_fix
      in_merging = decide([phase: :merging, auto_merge: :armed] ++ awaited)
      assert %Action{rule: "R32", kind: :wait, owner: :ci, reason: merging} = in_merging
      assert merging == "#{again} Auto-merge lands it when its checks pass"

      two = runner_failure(%{checks: ["images", "e2e"]})
      assert decide(phase: :ci_fix, ci: :pending, runner_failure: two).reason =~ "and Symphony has GitHub run them again."

      assert %Action{rule: "R24", owner: :ci, clears_when: "the VM says how the runner ended, or two minutes pass", reason: unknown} =
               decide(phase: :ci_fix, ci: :pending, runner_failure: runner_failure(%{reason: nil}))

      assert unknown =~ "The `images` check"
      assert unknown =~ "the VM has not said yet how the runner ended"

      beside = red_in_merging(red_kind: :run_in_progress, failing_check: "gate", runner_failure: runner_failure(%{}))
      assert %Action{rule: "R19b", owner: :ci, clears_when: "the workflow run finishes"} = beside
      assert beside.reason == "#{again} The `gate` check failed too: Symphony acts on it once its workflow run finishes"
    end

    test "a check that failed for Symphony's runner and is not run again asks a person, with no rerun and no CI Fix (R19c)" do
      failure = runner_failure(%{no_rerun: "it had been run again already"})

      for phase <- [:rework, :ci_fix, :merging] do
        facts = [phase: phase, ci: :red, red_kind: :runner_failure, failing_check: "images", red_attempts: 10]
        action = decide(facts ++ [runner_failure: failure])
        assert %Action{rule: "R19c", kind: :decision, owner: :person, clears_when: "a person answers", args: args} = action
        assert args.options == ["Run it again", "Leave it to me"]

        assert action.reason ==
                 "The `images` check on PR #42 failed for the runner, not for the code. #{@full} Symphony does not run it again: it had been run again already"

        assert %Action{rule: "R19c", reason: "The `images` check on PR #42 failed for the runner" <> _rest} = decide(facts)
      end
    end

    test "TP-1196: a failed check in a run still going waits on CI in every phase CI decides in, naming the check (R19b)" do
      for phase <- [:rework, :ci_fix, :merging], rerun_done <- [false, true] do
        facts = [
          phase: phase,
          review: :approved,
          ci: :red,
          red_kind: :run_in_progress,
          failing_check: "coverage (4/4)",
          pr_number: 655
        ]

        action = decide(facts ++ [rerun_done: rerun_done, mergeable: :clean])

        assert %Action{rule: "R19b", kind: :wait, owner: :ci, clears_when: "the workflow run finishes", reason: reason} = action
        assert reason == "Checks are still running on PR #655's head, and the `coverage (4/4)` check already failed: Symphony acts once its workflow run finishes"
      end

      # Neither the backstop nor the count of fix runs bears on it, and the branch isn't updated under it.
      assert %Action{rule: "R19b"} = red_in_merging(red_kind: :run_in_progress, red_attempts: 10, same_failure_streak: 3)
      assert upkeep(phase: :code_review, ci: :red, red_kind: :run_in_progress, mergeable: :behind) == []
    end

    test "a cancelled run is rerun twice on a head, spending nothing, then a person is asked (R19, R19a)" do
      assert PrDecision.max_cancel_reruns() == 2

      cancelled = [phase: :qa, ci: :red, red_kind: :cancelled, failing_check: "install script"]
      assert [%Action{rule: "U2", kind: :rerun_failed, reason: reason}] = upkeep(cancelled)
      assert reason == "Every run of the `install script` check was cancelled: rerunning it (rerun 1 of 2), no attempt spent"
      assert [%Action{reason: "Every run of a check was cancelled: rerunning it (rerun 2 of 2), no attempt spent"}] = upkeep(phase: :qa, ci: :red, red_kind: :cancelled, cancel_reruns: 1)
      assert upkeep(phase: :qa, ci: :red, red_kind: :cancelled, cancel_reruns: 2) == []

      action = red_in_merging(red_kind: :cancelled, failing_check: "install script")
      assert %Action{rule: "R19", kind: :wait, owner: :ci, clears_when: "the rerun reports", reason: reason} = action
      assert reason == "Every run of the `install script` check was cancelled: Symphony reruns each new cancellation, up to 2 times on the head, with no attempt spent"

      # Neither the red count nor the rerun of R22 bears on a cancellation.
      cancelled_again = [red_kind: :cancelled, red_attempts: 10, rerun_done: true, same_failure_streak: 3]
      assert %Action{rule: "R19"} = red_in_merging(cancelled_again)

      action = red_in_merging(red_kind: :cancelled, cancel_reruns: 2, failing_check: "install script", pr_number: 640)
      assert %Action{rule: "R19a", kind: :decision, owner: :person, clears_when: "a person answers"} = action
      assert action.args == %{question: "GitHub cancelled the `install script` check on PR #640 again after 2 reruns", options: ["Keep retrying", "Wait"]}
    end

    test "R23 names the base's run and commit it compared the check with, and how" do
      base_red = %{check: "test", sha: "c1c4ae62d2b0d1f6", run_id: "38988095659", basis: :tests}

      assert red_in_merging(red_kind: :also_red_on_base, base_ref: "main", base_red: base_red).reason ==
               "The `test` check is red on the base branch too: it failed the same tests on main at c1c4ae62 (run 38988095659)"

      assert red_in_merging(red_kind: :also_red_on_base, base_red: %{base_red | basis: :name, sha: nil}).reason ==
               "The `test` check is red on the base branch too: the check of that name failed on the base branch (run 38988095659), compared by name only"

      assert red_in_merging(red_kind: :also_red_on_base).reason == "The `test` check is red on the base branch too"
    end

    test "TP-920: a red head in Code Review goes to CI Fix instead of waiting for green" do
      assert %Action{rule: "R21", kind: :ci_fix, args: %{origin: :code_review}} = red([])
    end
  end

  describe "CI Fix and Merging" do
    test "a green CI Fix head returns to its origin, and to Code Review when the origin is unknown" do
      action = decide(phase: :ci_fix, origin: :merging)
      assert %Action{rule: "R25", kind: :return_to_origin, args: %{origin: :merging}} = action
      assert %Action{rule: "R25", args: %{origin: :code_review}} = decide(phase: :ci_fix)
      assert %Action{rule: "R21", args: %{origin: :qa}} = decide(phase: :ci_fix, origin: :qa, ci: :red, rerun_done: true)
    end

    test "a person's push in Merging goes back to Code Review (D4)" do
      assert %Action{rule: "R11", kind: :to_code_review} = decide(phase: :merging, head_origin: :person)
    end

    test "BEHIND waits while the upkeep updates the branch, or waits on the PR ahead (R28)" do
      action = decide(phase: :merging, mergeable: :behind)
      assert %Action{rule: "R28", kind: :wait, owner: :symphony, clears_when: "the branch is updated with main", reason: reason} = action
      assert reason == "PR #42 is behind main: Symphony updates the branch, and CI runs on the new head"

      action = decide(phase: :merging, mergeable: :behind, ahead: [@tp948])
      assert %Action{rule: "R28", kind: :wait, owner: :symphony, args: %{prs: [@tp948]}} = action
    end

    test "landing: arm, wait on the armed merge, then the landing agent past the merge wait" do
      assert %Action{rule: "R30", kind: :arm} = decide(phase: :merging, ci: :pending)
      assert %Action{rule: "R32", kind: :wait, owner: :ci} = decide(phase: :merging, ci: :pending, auto_merge: :armed)
      blocked = [phase: :merging, mergeable: :blocked]
      assert %Action{rule: "R33", kind: :wait, owner: :github} = decide([auto_merge: :armed] ++ blocked)
      assert %Action{rule: "R31", kind: :land_agent} = decide([landing_timed_out: true] ++ blocked)
      assert %Action{rule: "R16", kind: :wait, owner: :github} = decide(phase: :merging, mergeable: :unknown)
    end

    test "GitHub's rate limit and an In Progress ticket" do
      assert %Action{rule: "R1", kind: :wait, owner: :github} = decide(phase: :merging, github: :rate_limited)
      assert %Action{rule: "R5", kind: :wait, owner: :agent} = decide(pr: :missing)
      assert %Action{rule: "R12", kind: :dispatch} = decide(phase: :in_progress)
      assert %Action{rule: "R6", kind: :decision} = decide(phase: :qa, pr: :missing)
      assert %Action{rule: "R9", kind: :wait, owner: :agent} = decide(phase: :code_review, run: :active)
      assert %Action{rule: "R24", kind: :wait, owner: :ci} = decide(phase: :ci_fix, ci: :pending)
    end
  end

  describe "branch upkeep, before the flow rules (TP-1160)" do
    test "the upkeep table is its own group: well-formed, never on a read it can't trust, and never under a run" do
      ids = Enum.map(PrDecision.upkeep_rules(), & &1.id)
      assert ids == ["U1", "U2"]
      assert ids -- @ids == ids

      fired =
        Enum.reduce(Facts.combinations(), MapSet.new(), fn facts, fired ->
          actions = PrDecision.upkeep(facts)
          flow = PrDecision.decide(facts)

          for action <- actions do
            assert well_formed_upkeep?(action), inspect(action)
            assert facts.github == :ok and facts.run == :none and facts.pr in [:open, :draft]
          end

          # A reviewer or QA agent never starts on the head the upkeep replaces on the same read.
          if Enum.any?(actions, &(&1.rule == "U1")), do: refute(match?(%Action{rule: "R27"}, flow))

          Enum.reduce(actions, fired, &MapSet.put(&2, &1.rule))
        end)

      assert MapSet.to_list(fired) == ids
    end

    test "a Merging PR behind main on a Needs Decision hold is updated; the hold's wait stands" do
      held = [phase: :merging, mergeable: :behind, hold: :question]
      assert [%Action{rule: "U1", kind: :update_branch, reason: "PR #42 is behind main"}] = upkeep(held)
      assert %Action{rule: "R4", owner: :person} = decide(held)
    end

    test "a Merging PR behind main whose only red check a person clears (R18) is updated; the question stands" do
      attrs = [phase: :merging, mergeable: :behind, ci: :red, red_kind: :human_only, failing_check: "protected-paths-check"]
      assert [%Action{rule: "U1"}] = upkeep(attrs)
      assert %Action{rule: "R18", kind: :decision} = decide(attrs)
    end

    test "a PR behind main waiting on CI is updated; the CI wait stands in Merging, and QA waits for the updated head" do
      on_base = [phase: :merging, mergeable: :behind, ci: :red, red_kind: :also_red_on_base, failing_check: "test"]
      assert [%Action{rule: "U1"}] = upkeep(on_base)
      assert %Action{rule: "R23", owner: :ci} = decide(on_base)

      running = [phase: :qa, mergeable: :behind, ci: :pending]
      assert [%Action{rule: "U1"}] = upkeep(running)
      assert %Action{rule: "R28", kind: :wait, owner: :symphony} = decide(running)
    end

    test "a Merging PR behind main waiting on its competitors, with no PR ahead sharing its files, is updated" do
      assert [%Action{rule: "U1"}] = upkeep(phase: :merging, mergeable: :behind, hold: :blocked, competing: [@tp951])
      assert %Action{rule: "R4", owner: :symphony} = decide(phase: :merging, mergeable: :behind, hold: :blocked)
    end

    test "a PR behind main with a PR ahead sharing its files keeps the landing order: not updated" do
      for phase <- Facts.phases() do
        assert upkeep(phase: phase, mergeable: :behind, ahead: [@tp948]) == [], inspect(phase)
      end

      behind_tp948 = [phase: :merging, mergeable: :behind, ahead: [@tp948]]
      assert %Action{rule: "R28", kind: :wait, args: %{prs: [@tp948]}} = decide(behind_tp948)
      # The reviewer and QA run on that head: no update is coming.
      assert %Action{rule: "R27", kind: :dispatch} = decide(phase: :code_review, mergeable: :behind, ahead: [@tp948])
    end

    test "in Code Review and QA a PR behind main is updated and its reviewer waits for the new head" do
      for phase <- [:code_review, :qa] do
        assert [%Action{rule: "U1"}] = upkeep(phase: phase, mergeable: :behind)
        assert %Action{rule: "R28", kind: :wait, owner: :symphony} = decide(phase: phase, mergeable: :behind)
      end

      assert [%Action{rule: "U1"}] = upkeep(phase: :in_progress, mergeable: :behind)
      assert [%Action{rule: "U1"}] = upkeep(phase: :merging, mergeable: :behind, pr: :draft)
    end

    test "a run active defers the upkeep: none while it runs, the update on the read that sees it end" do
      for phase <- Facts.phases() do
        assert upkeep(phase: phase, mergeable: :behind, run: :active) == []
        assert upkeep(phase: phase, mergeable: :behind, run: :none) != []
      end

      assert upkeep(phase: :qa, ci: :red, red_kind: :cancelled, run: :active) == []
    end

    test "no upkeep on a red failure, a conflict, another base, a closed or merged PR, or an unread one" do
      assert upkeep(phase: :code_review, mergeable: :behind, ci: :red, red_kind: :failure) == []
      assert upkeep(phase: :code_review, mergeable: :behind, ci: :red, red_kind: :cancelled) |> Enum.map(& &1.rule) == ["U2"]
      assert upkeep(phase: :code_review, mergeable: :dirty, ci: :red, red_kind: :cancelled) == []
      assert upkeep(phase: :merging, mergeable: :behind, base: :changed) == []
      assert upkeep(phase: :merging, mergeable: :behind, pr: :closed) == []
      assert upkeep(phase: :merging, mergeable: :behind, pr: :merged) == []
      assert upkeep(phase: :merging, mergeable: :behind, github: :rate_limited) == []
      assert upkeep(phase: :merging, mergeable: :clean) == []
    end
  end

  describe "user walkthrough" do
    test "step 3: Code Review, red after a rerun, 3 of 10 attempts → R21 CI Fix from Code Review" do
      action = PrDecision.decide(%Facts{phase: :code_review, review: :approved, mergeable: :clean, ci: :red, rerun_done: true, red_attempts: 3, max_red_attempts: 10})
      assert %Action{rule: "R21", kind: :ci_fix, args: %{origin: :code_review}} = action
    end

    test "step 4: Merging, dirty, TP-948 ahead sharing SPEC.md → R14a naming TP-948" do
      action = PrDecision.decide(%Facts{phase: :merging, mergeable: :dirty, ahead: [@tp948]})
      assert %Action{rule: "R14a", kind: :wait_for_competitors} = action
      assert action.reason =~ "TP-948"
    end

    test "step 5: Merging, dirty, 3 conflict runs, nobody competing → R15a to Rework" do
      action = PrDecision.decide(%Facts{phase: :merging, mergeable: :dirty, ahead: [], conflict_attempts: 3, competing: []})
      assert %Action{rule: "R15a", kind: :to_rework} = action
    end

    test "step 6: Code Review, red after a rerun, same failure 3 times → R20 fix ticket owned by symphony" do
      action = PrDecision.decide(%Facts{phase: :code_review, review: :approved, mergeable: :clean, ci: :red, rerun_done: true, same_failure_streak: 3, failing_check: "test"})
      assert %Action{rule: "R20", kind: :file_fix_ticket, owner: :symphony, args: %{check: "test"}} = action
    end

    test "step 7: QA, closed PR, no run → R8 to Rework" do
      action = PrDecision.decide(%Facts{phase: :qa, pr: :closed, run: :none, pr_number: 77})
      assert %Action{rule: "R8", kind: :to_rework, reason: "PR #77 was closed without merging"} = action
    end
  end
end
