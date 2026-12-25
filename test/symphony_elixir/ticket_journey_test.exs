defmodule SymphonyElixir.TicketJourneyTest do
  use SymphonyElixir.TestSupport

  alias SymphonyElixir.PhaseSteps.LocalSink
  alias SymphonyElixir.{TicketChecks, TicketEvents, TicketJourney, TicketPlan}

  @repo_key "journey-repo"
  @issue_id "journey-issue"

  @outcome %{id: "c1", kind: "outcome", statement: "The page shows\nthe plan.", proof: "test"}
  @walk %{id: "c2", kind: "qa", statement: "The panel folds.", proof: "qa", state: "A groomed ticket", action: "Fold it", expect: "One line", size: "wide"}
  @attached %{id: "c3", kind: "evidence", statement: "The design was compared.", proof: "test"}
  @design %{id: "c4", kind: "qa", statement: "The panel matches the design.", proof: "design", action: "Open it", expect: "It matches"}
  @plan %{
    reason: "Grooming",
    by: "grooming",
    shape: "single",
    layers: ["engine"],
    summary: "The ticket page shows the plan.",
    text: "Read the plan from the ledger and draw it.",
    checks: [@outcome, @walk, @attached, @design],
    size: %{tokens: 200_000, runs: 2}
  }

  @description """
  Intro.

  ## User walkthrough

  Nothing changes on screen.

  1. Open the page.
  2. Fold the panel.

  ## Acceptance criteria

  - It folds.
  """

  setup do
    :ok = RunStore.clear()
    :ok = RunStore.put_ticket_state(%{repo_key: @repo_key, issue_id: @issue_id, issue_identifier: "JRN-1"})
    :ok
  end

  defp issue(description \\ @description), do: %Issue{id: @issue_id, identifier: "JRN-1", description: description}
  defp plan!(plan \\ @plan), do: TicketPlan.write(@repo_key, @issue_id, plan) |> elem(1)
  defp prove!(proof), do: TicketChecks.prove(@repo_key, @issue_id, proof, actor: {:agent, "run-1", "implementation"}, head_sha: "abc1234") |> elem(1)

  defp proof!(step, test) do
    {:ok, _event} = TicketEvents.record(@repo_key, @issue_id, "evidence", %{caption: "proof", proof: %{step: step, test: test}}, actor: {:agent, "run-1", "implementation"})
  end

  describe "a ticket that is not groomed" do
    test "is read from its description, as before plans" do
      refute TicketJourney.groomed?(issue())
      refute TicketJourney.groomed?(@issue_id)
      refute TicketJourney.groomed?(nil)
      refute TicketJourney.groomed?(%{id: nil})

      assert [%{number: 1, text: "Open the page.", proof: %{by: :qa}}, %{number: 2, text: "Fold the panel.", proof: %{by: :qa}}] = TicketJourney.steps(issue())
      assert TicketJourney.steps(issue("No walkthrough.")) == []
      assert TicketJourney.steps(nil) == []

      assert TicketJourney.journey(issue()) == nil
      assert TicketJourney.plan_text(issue()) == nil
      assert TicketJourney.plan_text(nil) == nil
      assert TicketJourney.body(issue(), fn -> "the description" end) == "the description"
      refute TicketJourney.on_screen?(issue())
      refute TicketJourney.on_screen?(nil)
      assert TicketJourney.unproved(issue()) == []
      assert TicketJourney.unproved(nil) == []
      assert TicketJourney.record_walked(@repo_key, issue(), [%{name: "[c2] folds", status: :pass}]) == :ok
      assert TicketJourney.record_walked(@repo_key, nil, [%{name: "[c2] folds", status: :pass}]) == :ok
      assert RunStore.list_ticket_events(@issue_id, []) == []
    end

    test "its recorded proofs are laid over the walkthrough's steps, each proved as recorded" do
      assert TicketJourney.proof_steps(issue()) == []
      assert TicketJourney.walked_text(issue()) == "Open the page.\nFold the panel."

      proof!(2, "folds the panel")

      assert [%{number: 1, proof: %{by: :qa}}, %{number: 2, proof: %{by: :test, test: "folds the panel"}}] = TicketJourney.steps(issue())
      assert [%{number: 2, text: "", proof: %{by: :test, test: "folds the panel"}}] = TicketJourney.proof_steps(issue())

      assert TicketJourney.walked_text(issue()) == "Open the page."
      assert TicketJourney.walked_text(issue("## User walkthrough\n\nLook at it.")) == "Look at it."
      assert TicketJourney.walked_text(issue("Nothing.")) == nil
      assert TicketJourney.walked_text(nil) == nil

      proof!(1, "opens the page")
      assert TicketJourney.walked_text(issue()) == ""
    end

    test "whether it has a walkthrough and its acceptance list are the caller's to parse" do
      assert TicketJourney.walkthrough?(issue())
      refute TicketJourney.walkthrough?(issue("Nothing."))
      refute TicketJourney.walkthrough?(nil)
      refute TicketJourney.walkthrough?(issue(), fn _description -> false end)

      assert TicketJourney.acceptance(issue()) == []
      assert TicketJourney.acceptance(issue(), fn description -> [String.length(description)] end) == [String.length(@description)]
      assert TicketJourney.acceptance(nil, fn description -> [description] end) == [nil]
    end
  end

  describe "a groomed ticket" do
    setup do
      {:ok, _ask} = TicketPlan.record_ask(@repo_key, @issue_id, "Show the plan on the ticket page.\n")
      {:ok, _ask} = TicketPlan.record_ask(@repo_key, @issue_id, "And fold it.", source: "message")
      plan!()
      :ok
    end

    test "its QA checks are the steps, numbered by their place in the plan, and its description is not read" do
      assert TicketJourney.groomed?(issue())
      assert TicketJourney.groomed?(@issue_id)

      assert [
               %{number: 2, check_id: "c2", proof: %{by: :qa}, text: "[c2] The panel folds.\nState: A groomed ticket\nAction: Fold it\nExpect: One line\nSize: wide"},
               %{number: 4, check_id: "c4", proof: %{by: :qa}, text: "[c4] The panel matches the design.\nAction: Open it\nExpect: It matches"}
             ] = TicketJourney.steps(issue())

      assert TicketJourney.steps(@issue_id) == TicketJourney.steps(issue())
      assert TicketJourney.walkthrough?(issue("Nothing."))
      assert TicketJourney.walkthrough?(issue(), fn _description -> false end)
      assert TicketJourney.acceptance(issue(), fn _description -> ["read"] end) == ["[c1] The page shows the plan."]

      assert %{source: "the QA checks of the ticket's plan", text: text, steps: [%{number: 2}, %{number: 4}]} = TicketJourney.journey(issue())
      assert text =~ "2. [c2] The panel folds.\nState: A groomed ticket"
      assert text =~ "\n4. [c4] The panel matches the design."
      assert %{source: "the QA checks of the epic's plan"} = TicketJourney.journey(issue(), "the epic")
    end

    test "a check a test proves is proved as recorded and not walked, whatever kind it is" do
      prove!(%{check_id: "c1", by: "test", test: "test/plan_test.exs › shows the plan"})
      prove!(%{check_id: "c2", by: "test", test: "test/plan_test.exs: folds"})
      prove!(%{check_id: "c3", by: "attached"})
      prove!(%{check_id: "c4", by: "qa"})

      assert [%{number: 2, check_id: "c2", proof: %{by: :test, test: "test/plan_test.exs: folds"}}, %{number: 4, proof: %{by: :qa}}] =
               TicketJourney.steps(issue())

      assert [
               %{number: 1, check_id: "c1", text: "[c1] The page shows the plan.", proof: %{by: :test, test: "test/plan_test.exs › shows the plan"}},
               %{number: 2, check_id: "c2", proof: %{by: :test}}
             ] = TicketJourney.proof_steps(issue())

      assert TicketJourney.walked_text(issue()) == "[c4] The panel matches the design.\nAction: Open it\nExpect: It matches"
    end

    test "the prompt's text keeps every check whole: a long ask is what gets cut, and the plan's text only after it" do
      limit = SymphonyElixir.PromptSafety.ticket_plan_limit()
      checks = for n <- 1..30, do: %{kind: "evidence", statement: String.duplicate("s", 590) <> " end #{n}", proof: "test"}
      {:ok, _ask} = TicketPlan.record_ask(@repo_key, @issue_id, String.duplicate("a", 99_000) <> " ask end")
      plan!(%{@plan | checks: [@outcome | Enum.drop(checks, 1)], text: String.duplicate("p", 11_000) <> " plan end"})

      text = TicketJourney.plan_text(@issue_id)
      assert String.length(text) < limit
      assert text =~ "end 30"
      assert String.ends_with?(text, "end 30")
      refute text =~ "ask end"
      assert text =~ "aaa\n\n[Cut here to fit the prompt. The tool that reads the ticket's plan gives it whole.]\n\n## Plan"
      # The wrapped text is whole too: nothing after the fit is cut.
      refute TicketJourney.body(@issue_id, fn -> "" end) =~ "truncated by Symphony"
      assert text =~ "plan end"
    end

    test "QA walks every check it proves, whatever its kind: an outcome proved by QA is walked from its statement" do
      seen = %{kind: "outcome", statement: "The page\nshows the summary.", proof: "qa"}
      {:ok, _ask} = TicketPlan.record_ask(@repo_key, @issue_id, "And the summary.", source: "message")
      plan!(%{@plan | checks: [@outcome, seen]})

      assert [%{number: 2, check_id: "c5", text: "[c5] The page shows the summary.", proof: %{by: :qa}}] = TicketJourney.steps(issue())
      assert TicketJourney.walkthrough?(issue())
      assert [%{id: "c5"}] = TicketJourney.owed_by_qa(issue())
      assert TicketJourney.owed_by_qa(nil) == []
      refute TicketJourney.qa_checks?(nil)

      # The pass that saw it proves it, so it is not open for good.
      :ok = TicketJourney.record_walked(@repo_key, issue(), [%{name: "c5", status: "pass", details: "Seen."}])
      assert TicketJourney.owed_by_qa(issue()) == []
    end

    test "a waived check is no step and no criterion, and a plan with no QA check has nothing to walk" do
      {:ok, _waived} = TicketChecks.waive(@repo_key, @issue_id, "c1", "Nothing can test it.", by: :person)
      {:ok, _waived} = TicketChecks.waive(@repo_key, @issue_id, "c2", "Nothing to fold.")

      assert [%{number: 4}] = TicketJourney.steps(issue())
      assert TicketJourney.acceptance(issue()) == []

      plan!(%{@plan | checks: [@outcome]})
      assert TicketJourney.steps(issue()) == []
      refute TicketJourney.walkthrough?(issue())
      assert TicketJourney.walked_text(issue()) == nil
      assert %{text: "The plan names no QA check: no step is yours to walk.", steps: []} = TicketJourney.journey(issue())
    end

    test "a QA check's setting rides on its step, and the live ones QA still walks are what ask for the server" do
      live = %{source: "live", page: %{view: "overview"}, window: %{width: 1440, height: 900}, appearance: "light"}

      fixture = %{
        source: "fixture",
        fixture: "macos/Tests/Fixtures/director-app",
        page: %{ticket: "SHOP-410", view: "tickets"},
        window: %{width: 2560, height: 1440},
        appearance: "dark"
      }

      # A plan written before settings, and a ticket with no plan, ask for nothing.
      refute Enum.any?(TicketJourney.steps(issue()), &Map.has_key?(&1, :setting))
      assert TicketJourney.live_checks(issue()) == []
      assert TicketJourney.live_checks(nil) == []
      assert TicketJourney.qa_checks?(issue())

      plan!(%{@plan | checks: [@outcome, Map.put(@walk, :setting, live), @attached, Map.put(@design, :setting, fixture)]})

      assert [%{check_id: "c2", setting: ^live}, %{check_id: "c4", setting: ^fixture}] = TicketJourney.steps(issue())
      assert TicketJourney.live_checks(issue()) == ["c2"]

      prove!(%{check_id: "c2", by: "test", test: "test/home_test.exs"})
      assert TicketJourney.live_checks(issue()) == []
    end

    test "a check's place rides on its step, its params by name whether stored with atoms or texts" do
      setting = %{source: "fixture", window: %{width: 1440, height: 900, name: "minimum"}, appearance: "dark"}
      at = &Map.put(setting, :place, &1)
      plan!(%{@plan | checks: [@outcome, Map.put(@walk, :setting, at.(%{name: "ticket", params: %{id: "SHOP-410"}})), @attached, Map.put(@design, :setting, at.(%{name: "home"}))]})

      assert [%{setting: %{place: %{name: "ticket", params: %{"id" => "SHOP-410"}}}}, %{setting: %{place: %{name: "home", params: params}}}] = TicketJourney.steps(issue())
      assert params == %{}
    end

    test "a stored plan's free-text page is read once into where the walk starts, and nothing is refused (TP-1695)" do
      setting = %{source: "fixture", fixture: "macos/Tests/Fixtures/director-app/ticket-steps", window: %{width: 2560, height: 1440}, appearance: "dark"}
      at = &Map.put(setting, :page, &1)

      plan!(%{@plan | checks: [@outcome, Map.put(@walk, :setting, at.("SHOP-410's page")), @attached, Map.put(@design, :setting, at.("the Home page"))]})
      assert [%{check_id: "c2", setting: %{page: %{ticket: "SHOP-410"}}}, %{check_id: "c4", setting: %{page: %{view: "overview"}}}] = TicketJourney.steps(issue())

      # Text that names neither a page nor a ticket gives no start place, and is kept as written so the
      # walk's brief still names it: the walk opens as before.
      plan!(%{@plan | checks: [@outcome, Map.put(@walk, :setting, at.("Ticket page")), @attached, @design]})
      assert [%{check_id: "c2", setting: walked}, %{check_id: "c4"}] = TicketJourney.steps(issue())
      assert walked == at.("Ticket page")
    end

    test "the checks QA still walks carry the state they are walked on, as the plan holds them" do
      # The groomed plan's checks carry no walked-on state until a plan names it.
      assert [%{id: "c2"} = c2, %{id: "c4"}] = TicketJourney.walked_checks(issue())
      refute Map.has_key?(c2, :walked_on)
      assert TicketJourney.walked_checks(nil) == []

      walked_on = [%{path: "priv/qa_seed/demo/seed.json", holds: "present"}]
      plan!(%{@plan | checks: [@outcome, Map.put(@walk, :walked_on, walked_on), @attached, @design]})

      assert [%{id: "c2", walked_on: ^walked_on}, %{id: "c4"}] = TicketJourney.walked_checks(issue())

      prove!(%{check_id: "c2", by: "test", test: "test/home_test.exs"})
      assert [%{id: "c4"}] = TicketJourney.walked_checks(issue())
    end

    test "the plan's layers say whether the change shows on screen" do
      refute TicketJourney.on_screen?(issue())
      plan!(%{@plan | layers: ["engine", "gallery"]})
      assert TicketJourney.on_screen?(issue())
      plan!(%{@plan | layers: ["screen"]})
      assert TicketJourney.on_screen?(@issue_id)
    end

    test "the prompt carries the ask, the plan and the checks" do
      prove!(%{check_id: "c1", by: "test", test: "plan_test.exs › shows the plan"})
      prove!(%{check_id: "c4", by: "design"})
      {:ok, _waived} = TicketChecks.waive(@repo_key, @issue_id, "c3", "Nothing can be attached.")

      assert TicketJourney.plan_text(issue()) == """
             ## Ask

             Show the plan on the ticket page.

             And fold it.

             ## Plan

             Read the plan from the ledger and draw it.

             ## Checks

             - [c1] outcome, test, proved by test (plan_test.exs › shows the plan): The page shows the plan.
             - [c2] qa, qa_step, open: The panel folds.
               State: A groomed ticket
               Action: Fold it
               Expect: One line
             - [c3] evidence, test, waived: The design was compared.
             - [c4] qa, design_match, proved by design: The panel matches the design.
               Action: Open it
               Expect: It matches\
             """

      body = TicketJourney.body(issue(), fn -> flunk("the description is not read") end)
      assert body =~ "<linear_ticket_plan>\n## Ask"
      assert String.ends_with?(body, "</linear_ticket_plan>")
    end

    test "a plan with no ask and no check still reads" do
      :ok = RunStore.clear()
      plan!(%{@plan | checks: []})
      assert TicketJourney.plan_text(@issue_id) == "## Ask\n\nNo ask was recorded.\n\n## Plan\n\nRead the plan from the ledger and draw it.\n\n## Checks\n\nThe plan has no check."
    end

    test "a plan's stated limits follow its checks, in the run's prompt and in Linear's projection, and nothing waits on them" do
      :ok = RunStore.clear()
      limits = [%{statement: "The update on a person's Mac", because: "runner ships with server, server with mac-app (release)"}]
      plan!(Map.put(%{@plan | checks: []}, :limits, limits))

      assert String.ends_with?(
               TicketJourney.plan_text(@issue_id),
               "## Checks\n\nThe plan has no check.\n\n## Limits\n\n- The update on a person's Mac, because runner ships with server, server with mac-app (release)"
             )

      {:ok, _ask} = TicketPlan.record_ask(@repo_key, @issue_id, "Retry the push.")
      assert SymphonyElixir.TicketProjection.render(RunStore.list_ticket_events(@issue_id, [])) =~ "\n\n## Limits\n\n- The update on a person's Mac, because"
      assert SymphonyElixir.TicketProjection.limits(%{limits: []}) == ""
    end

    test "check_proofs/2 takes a test for a `test` check of the plan" do
      assert TicketJourney.check_proofs(@issue_id, [%{"step" => " c1 ", "test" => " plan_test.exs › shows the plan "}, %{"check" => "c3", "test" => "attached_test.exs"}]) ==
               {:ok,
                [
                  %{check_id: "c1", proof: %{"test" => " plan_test.exs › shows the plan "}},
                  %{check_id: "c3", proof: %{"test" => "attached_test.exs"}}
                ]}

      tests = [%{"file" => "a.test.ts", "name" => "keeps `a`"}, %{"file" => "b.test.ts"}]
      by_tests = [%{"step" => "c1", "tests" => tests}]
      assert TicketJourney.check_proofs(@issue_id, by_tests) == {:ok, [%{check_id: "c1", proof: %{"tests" => tests}}]}

      unknown = [%{"check" => "c9", "test" => "x"}]
      assert {:error, {:invalid_walkthrough_proof, message}} = TicketJourney.check_proofs(@issue_id, unknown)
      assert message == "`c9` is not a check of this ticket's plan. Its checks are: c1, c2, c3, c4"

      assert {:error, {:invalid_walkthrough_proof, "check c2 is proved by QA (a `qa_step` check in the plan): leave it for QA"}} =
               TicketJourney.check_proofs(@issue_id, [%{"check" => "c1", "test" => "x"}, %{"check" => "c2", "test" => "x"}])

      assert {:error, {:invalid_walkthrough_proof, "check c4 is proved by QA (a `design_match` check in the plan): leave it for QA"}} =
               TicketJourney.check_proofs(@issue_id, [%{"check" => "c4", "test" => "x"}])

      # A batch is refused whole, before its first proof is recorded.
      gone = %{id: "c5", kind: "outcome", statement: "The old page is gone.", type: "removed", proof: "search", search: "OldPage"}
      plan!(%{@plan | checks: [@outcome, gone]})

      assert {:error, {:invalid_walkthrough_proof, "check c5 is proved by Symphony's own search (a `removed` check in the plan): leave it out"}} =
               TicketJourney.check_proofs(@issue_id, [%{"check" => "c1", "test" => "x"}, %{"check" => "c5", "test" => "x"}])

      for proof <- [%{"step" => 1, "test" => "x"}, %{"step" => "c1"}, "c1"] do
        assert {:error, {:invalid_walkthrough_proof, "this ticket has a plan: each proof needs the id of the check it proves as `step` (`c1`) and its `tests`, each with a `file` and a `name`"}} =
                 TicketJourney.check_proofs(@issue_id, [proof])
      end

      for proofs <- [[], nil, %{}] do
        assert {:error, {:invalid_walkthrough_proof, "`proofs` must be a non-empty list of objects, each with a check's id as `step` and its `tests`"}} =
                 TicketJourney.check_proofs(@issue_id, proofs)
      end
    end

    test "record_walked/4 proves a walked check through the step the pass's own plan gave it, whatever its words (TP-1679)" do
      # TP-1642's pass named its steps "Step 5: ..." and never the check's id.
      results = [
        %{name: "Step 2: the panel folds to one line", status: "pass", details: "It folded."},
        %{name: "Step 4: Open the panel", status: "pass", details: "It matches."}
      ]

      opts = [actor: {:agent, "qa-1", "qa"}, run_id: "qa-1", head_sha: "def5678"]
      assert TicketJourney.record_walked(@repo_key, issue(), results, opts) == :ok

      assert %{state: :proved, proved_by: %{by: "qa", details: "It folded."}} = Enum.find(TicketChecks.list(@issue_id), &(&1.id == "c2"))
      assert %{state: :proved, proved_by: %{by: "design"}} = Enum.find(TicketChecks.list(@issue_id), &(&1.id == "c4"))
      assert TicketJourney.owed_by_qa(issue()) == []
    end

    test "record_walked/4 never proves through a step number a check a test or an attachment proves" do
      # c1 is a `proof: test` outcome and c3 a `attached` check: QA never walks them, so a
      # verdict step that only carries their number proves neither.
      results = [%{name: "Step 1: the page shows the plan", status: "pass"}, %{name: "Step 3: compared", status: "pass"}]
      assert TicketJourney.record_walked(@repo_key, issue(), results, run_id: "qa-1", head_sha: "def5678") == :ok

      assert %{state: :open} = Enum.find(TicketChecks.list(@issue_id), &(&1.id == "c1"))
      assert %{state: :open} = Enum.find(TicketChecks.list(@issue_id), &(&1.id == "c3"))
    end

    test "record_walked/4 proves nothing for a check whose steps did not all pass" do
      results = [%{name: "Walkthrough step 2 (check c2)", status: "pass"}, %{name: "Step 2", status: "fail", details: "It did not fold."}]
      assert TicketJourney.record_walked(@repo_key, issue(), results, run_id: "qa-1", head_sha: "def5678") == :ok
      assert %{state: :open} = Enum.find(TicketChecks.list(@issue_id), &(&1.id == "c2"))
    end

    test "record_walked/4 proves the design checks a passing Design check judged, by their id, whatever it wrote (TP-1679)" do
      # TP-1688: the walk named nothing of c4, and the Design check passed, judging it.
      opts = [actor: {:agent, "qa-1", "qa"}, run_id: "qa-1", head_sha: "def5678"]
      design = %{status: "pass", checks: [" c4 ", "c2", 7], details: "The panel matches the approved design."}

      assert TicketJourney.record_walked(@repo_key, issue(), [], opts ++ [design: design, design_evidence: "01EVENT"]) == :ok

      checks = TicketChecks.list(@issue_id)
      assert %{state: :proved, proved_by: %{by: "design", evidence: "01EVENT", details: "The panel matches the approved design."}} = Enum.find(checks, &(&1.id == "c4"))
      # A check the plan proves by QA is not the Design check's to prove.
      assert %{state: :open} = Enum.find(checks, &(&1.id == "c2"))
    end

    test "record_walked/4 proves no design check when the Design check failed, did not run or did not judge it" do
      opts = [run_id: "qa-1", head_sha: "def5678"]
      assert TicketJourney.record_walked(@repo_key, issue(), [], opts ++ [design: %{status: "fail", checks: ["c4"]}]) == :ok
      assert TicketJourney.record_walked(@repo_key, issue(), [], opts ++ [design: %{status: "pass", checks: []}]) == :ok
      assert TicketJourney.record_walked(@repo_key, issue(), [], opts ++ [design: %{status: "pass"}]) == :ok
      assert TicketJourney.record_walked(@repo_key, issue(), [], opts ++ [design: nil]) == :ok
      assert %{state: :open} = Enum.find(TicketChecks.list(@issue_id), &(&1.id == "c4"))
    end

    test "design_checks/1 lists the plan's design checks no test proves and nobody waived" do
      assert [%{id: "c4"}] = TicketJourney.design_checks(issue())
      assert TicketJourney.design_checks(nil) == []

      {:ok, _waived} = TicketChecks.waive(@repo_key, @issue_id, "c4", "Nothing to compare.")
      assert TicketJourney.design_checks(issue()) == []
    end

    test "record_walked/4 proves the checks QA saw pass, by their id in the step's name" do
      prove!(%{check_id: "c1", by: "test", test: "plan_test.exs"})
      {:ok, _waived} = TicketChecks.waive(@repo_key, @issue_id, "c3", "Nothing can be attached.")

      results = [
        %{name: "[c1] The page shows the plan", status: :pass, details: "Linked."},
        %{name: "Step 2 [c2] The panel folds", status: :pass, details: "It folded to one line."},
        %{name: "c3: compared", status: :pass, details: ""},
        %{name: "[c4] matches", status: :fail, details: "It does not."},
        %{name: "abc4d", status: :pass},
        %{status: :pass}
      ]

      opts = [actor: {:agent, "qa-1", "qa"}, run_id: "qa-1", head_sha: "def5678"]
      assert TicketJourney.record_walked(@repo_key, issue(), results, opts) == :ok

      assert [%{id: "c1", proved_by: %{by: "test"}}, %{id: "c2", state: :proved, proved_by: proved}, %{id: "c3", state: :waived}, %{id: "c4", state: :open}] = TicketChecks.list(@issue_id)
      assert %{by: "qa", details: "It folded to one line.", head: "def5678", run_id: "qa-1"} = proved

      assert TicketJourney.record_walked(@repo_key, issue(), [%{name: "[c4] matches", status: "pass"}], opts) == :ok
      assert %{state: :proved, proved_by: %{by: "design", details: nil}} = Enum.find(TicketChecks.list(@issue_id), &(&1.id == "c4"))

      # The same check on the same head is one proof.
      before = length(RunStore.list_ticket_events(@issue_id, types: ["check.proved"]))
      assert TicketJourney.record_walked(@repo_key, issue(), results, opts) == :ok
      assert length(RunStore.list_ticket_events(@issue_id, types: ["check.proved"])) == before
    end

    test "unproved/1 lists the open checks a test or an attachment proves, and its message names them" do
      assert [%{id: "c1"}, %{id: "c3"}] = unproved = TicketJourney.unproved(issue())
      message = TicketJourney.unproved_message(unproved, nil)

      assert message =~ "The plan has 2 open check(s) that the coding work proves, so the ticket is not handed off yet:"
      refute message =~ "removed` check"
      assert message =~ "- [c1] The page shows the plan. (test)\n- [c3] The design was compared. (test)"
      assert message =~ "`linear_record_walkthrough_proofs` with the check's id as `step` and every test that proves it in `tests`"
      assert message =~ "ask the Conductor to waive it: record `check.waiver_requested`"

      # The run that reads it in its prompt reads each tool as its harness calls it.
      for_claude = TicketJourney.unproved_message(unproved, "claude")

      assert for_claude =~
               "record it (`mcp__symphony__linear_record_walkthrough_proofs` with the check's id as `step` and every test that proves it in `tests`, by its `file` and its `name` as `mcp__symphony__list_tests` gives it)"

      assert for_claude =~ "it counts while this checkout holds each of them."
      assert SymphonyElixir.BareToolNames.in_text(for_claude) == []
      assert TicketJourney.unproved_message(unproved, "codex") == message
      refute message =~ "—"

      prove!(%{check_id: "c1", by: "test", test: "plan_test.exs"})
      {:ok, _waived} = TicketChecks.waive(@repo_key, @issue_id, "c3", "Nothing can be attached.")
      assert TicketJourney.unproved(@issue_id) == []
    end

    test "a removed check is owed before the handoff, shown to the run with its search, and proved by Symphony's search once per head" do
      removed = %{kind: "evidence", statement: "The workpad is gone.", type: "removed", proof: "search", search: "workpad"}
      plan = %{shape: "single", layers: ["logic"], summary: "s", text: "t", size: %{tokens: 1, runs: 1}, reason: "The person asked.", by: "recalibration"}
      {:ok, _plan} = SymphonyElixir.TicketPlan.write(@repo_key, @issue_id, Map.put(plan, :checks, [%{kind: "outcome", statement: "It works.", proof: "qa"}, removed]), change_outcomes: true)

      assert [%{type: "removed", search: "workpad"} = open] = TicketJourney.unproved(issue())
      message = TicketJourney.unproved_message([Map.put(open, :found, "the search for `workpad` still finds it in: lib/pad.ex.")], nil)
      assert message =~ "(removed). Not proved yet: the search for `workpad` still finds it in: lib/pad.ex."
      assert message =~ "A `removed` check: Symphony searches the checkout for the check's text at this step and proves the check itself"
      refute message =~ "linear_record_walkthrough_proofs"

      assert TicketJourney.plan_text(issue()) =~ "evidence, removed, open: The workpad is gone. (Symphony searches the repository for `workpad`)"

      sink = %{repo_key: @repo_key, issue_id: @issue_id, changes: %{head: String.duplicate("a", 40)}}
      assert LocalSink.prove_searched(sink, [open]) == :ok
      assert TicketJourney.prove_searched(@repo_key, @issue_id, [open], head_sha: String.duplicate("a", 40)) == :ok
      assert [%{payload: %{by: "search", details: "Symphony searched the repository for `workpad` and found nothing."}}] = RunStore.list_ticket_events(@issue_id, types: ["check.proved"])
      assert TicketJourney.unproved(issue()) == []
      assert [%{rests_on: %{search: "workpad"}}] = TicketJourney.proof_claims(issue())
    end

    test "proof_claims/1 are the proved checks whose proof is a run's claim, with what it rests on; a reopened check's message says why" do
      assert TicketJourney.proof_claims(nil) == []
      assert TicketJourney.proof_claims(issue()) == []

      prove!(%{check_id: "c1", by: "test", test: "test/plan_test.exs: shows the plan"})
      prove!(%{check_id: "c3", by: "attached", evidence: "docs/design.md"})

      claims = TicketJourney.proof_claims(@issue_id)
      assert [%{id: "c1", state: :proved, rests_on: on_test}, %{id: "c3", rests_on: on_file}] = claims
      assert {on_test, on_file} == {%{test: "test/plan_test.exs", tests: ["test/plan_test.exs: shows the plan"]}, %{file: "docs/design.md"}}

      {:ok, _reopened} = TicketChecks.reopen(@repo_key, @issue_id, "c1", %{reason: "never_ran", text: "never ran: nothing ran it."})
      assert [%{id: "c3"}] = TicketJourney.proof_claims(@issue_id)
      assert [%{id: "c1"}] = unproved = TicketJourney.unproved(@issue_id)
      assert TicketJourney.unproved_message(unproved, nil) =~ "- [c1] The page shows the plan. (test). Its proof did not hold: never ran: nothing ran it."
    end

    test "a stored check that still carries after_merge is an open check like any other" do
      marked = %{id: "c5", kind: "outcome", statement: "The release shows.", proof: "test"}
      walked = %{id: "c6", kind: "qa", statement: "The release opens.", proof: "qa", action: "Open it", expect: "It opens"}
      assert {:ok, written} = TicketPlan.write(@repo_key, @issue_id, %{@plan | checks: @plan.checks ++ [marked, walked]}, new_ask: true)

      # A plan stored while the marker existed still carries it on its checks.
      checks = Enum.map(written.payload.checks, &if(&1.id in ["c5", "c6"], do: Map.put(&1, :after_merge, true), else: &1))
      stored = %{written | id: "evt-marked", seq: nil, idempotency: nil, payload: %{written.payload | checks: checks}}
      assert {:ok, _stored} = RunStore.append_ticket_event(stored)

      assert Enum.map(TicketJourney.unproved(issue()), & &1.id) == ["c1", "c3", "c5"]
      assert Enum.map(TicketJourney.owed_by_qa(issue()), & &1.id) == ["c2", "c4", "c6"]
      assert Enum.map(TicketJourney.steps(issue()), & &1.check_id) == ["c2", "c4", "c6"]
      assert Enum.map(TicketChecks.open(@issue_id), & &1.id) == ["c1", "c2", "c3", "c4", "c5", "c6"]
      assert TicketJourney.plan_text(issue()) =~ "- [c5] outcome, test, open: The release shows."
    end

    test "a stored check that fits no type, proved by ci or something attached, is not a check: nothing lists it or waits on it" do
      assert {:ok, written} = TicketPlan.write(@repo_key, @issue_id, @plan)

      # A plan stored while the proof `ci` existed (the pull request's own CI run) still carries it.
      ci = %{id: "c1", kind: "outcome", statement: "The tests run faster than on main.", proof: "ci", ci_check: "backend-ci"}
      attached = %{id: "c2", kind: "evidence", statement: "A note says why.", proof: "attached"}
      stored = %{written | id: "evt-ci", seq: nil, idempotency: nil, payload: %{written.payload | checks: [ci, attached]}}
      assert {:ok, _stored} = RunStore.append_ticket_event(stored)

      assert TicketPlan.current(@issue_id).checks == []
      assert TicketChecks.list(@issue_id) == []
      assert TicketChecks.open(@issue_id) == []
      assert {:error, {:unknown_check, "c2"}} = TicketChecks.waive(@repo_key, @issue_id, "c2", "No note.")

      # A later version need not list them, outcome or not, and never reuses their ids.
      kept = %{kind: "outcome", statement: "The tests pass.", proof: "test"}
      assert {:ok, %{payload: %{checks: [%{id: id}]}}} = TicketPlan.write(@repo_key, @issue_id, %{@plan | checks: [kept]})
      assert id not in ["c1", "c2"]
      {:ok, _waived} = TicketChecks.waive(@repo_key, @issue_id, id, "x", by: :person)
      assert TicketJourney.owed_before_merge(issue()) == []
      assert TicketJourney.unproved(issue()) == []
      assert TicketJourney.owed_by_qa(issue()) == []
    end
  end

  describe "a QA check's client" do
    test "routes its step to the pass of that client and platform; one that names none is every pass's, and one no pass drives is not covered" do
      walk = &Map.merge(%{kind: "qa", statement: "Walked.", proof: "qa", action: "Open it", expect: "It opens"}, &1)
      on_mac = walk.(%{id: "c2", part: "mac", platform: "macos"})
      plan!(%{@plan | checks: [@outcome, on_mac, walk.(%{id: "c3", part: "cli"}), walk.(%{id: "c4"})]})
      journey = TicketJourney.journey(@issue_id)
      mac = %{part: "mac", platform: :macos, catalogs: []}
      cli = %{part: "cli", platform: nil, catalogs: []}

      assert %{steps: [%{check_id: "c2", part: "mac", platform: "macos"}, %{check_id: "c4"}]} = TicketJourney.for_pass(journey, mac)
      assert %{steps: [%{check_id: "c3"}, %{check_id: "c4"}]} = TicketJourney.for_pass(journey, cli)
      assert %{steps: [%{check_id: "c4"}]} = TicketJourney.for_pass(journey, nil)
      assert TicketJourney.not_covered(journey, [mac, cli]) == []
      assert [%{check_id: "c3"}] = TicketJourney.not_covered(journey, [mac])

      # A pass no check is for walks nothing, and a journey read from a description is every pass's whole.
      plan!(%{@plan | checks: [@outcome, on_mac]})
      assert %{steps: [], text: "No QA check of the plan drives the client of this pass: no step is yours to walk."} = TicketJourney.for_pass(TicketJourney.journey(@issue_id), cli)
      described = %{source: "the ticket's `## User walkthrough`", text: "1. Open it.", steps: []}
      assert TicketJourney.for_pass(described, cli) == described
      assert TicketJourney.not_covered(described, []) == []
    end
  end

  describe "what the merge waits on (TP-1589)" do
    defp started!(kind), do: put_dispatch(@repo_key, @issue_id, kind: kind)

    # A new plan version whose code check asks something else: the code is behind it.
    defp rewrite!(statement \\ "The page shows the whole plan."), do: write_over!(%{@plan | checks: [%{@outcome | statement: statement} | tl(@plan.checks)]})

    defp write_over!(plan), do: TicketPlan.write(@repo_key, @issue_id, plan, change_outcomes: true) |> elem(1)

    defp held! do
      {:ok, _event} = TicketEvents.record(@repo_key, @issue_id, "conductor.instructions", %{junction: "before_merge", text: "Hold it.", route: "hold"})
    end

    test "owed_before_merge/1 lists every open check whatever proves it" do
      assert TicketJourney.owed_before_merge(issue()) == []
      assert TicketJourney.owed_before_merge(nil) == []

      plan!()
      assert Enum.map(TicketJourney.owed_before_merge(issue()), & &1.id) == ["c1", "c2", "c3", "c4"]

      prove!(%{check_id: "c1", by: "test", test: "plan_test.exs"})
      {:ok, _waived} = TicketChecks.waive(@repo_key, @issue_id, "c3", "Nothing to attach.")
      assert Enum.map(TicketJourney.owed_before_merge(@issue_id), & &1.id) == ["c2", "c4"]
    end

    test "outdated/1: a plan version or a Conductor hold after the newest coding run started outdates the code" do
      assert TicketJourney.outdated(issue()) == nil
      assert TicketJourney.outdated(nil) == nil

      # The plan the code is written from: grooming writes it before the first run starts.
      plan!()
      assert TicketJourney.outdated(@issue_id) == nil
      started!(:implementation)
      assert TicketJourney.outdated(@issue_id) == nil

      # A review or a CI Fix run writes no code against the plan.
      rewrite!()
      started!(:code_review)
      started!(:ci_fix)
      assert TicketJourney.outdated(issue()) == :rewritten

      # A rework run codes the new plan.
      started!(:rework)
      assert TicketJourney.outdated(@issue_id) == nil

      held!()
      plan!()
      assert TicketJourney.outdated(@issue_id) == :held

      started!(:rework)
      assert TicketJourney.outdated(@issue_id) == nil
    end

    test "outdated/1: a plan version a steer delivered to the newest coding run is the one its code is written from" do
      plan!()
      run_id = "run-coding-1"
      put_dispatch(@repo_key, @issue_id, kind: :implementation, run_id: run_id)
      rewrite!()

      steered = fn run_id, delivered, version ->
        payload = %{text: "Plan changed.", when: "next_turn", trigger: "message", plan_version: version}
        payload = if delivered, do: Map.put(payload, :delivered, %{how: "next_turn", at: "2026-12-02T10:00:00Z"}), else: payload
        {:ok, _event} = TicketEvents.record(@repo_key, @issue_id, "conductor.steer", payload, run_id: run_id)
      end

      # The run ended before its next turn: nothing was delivered, so the code is behind the plan.
      steered.(run_id, false, 2)
      assert TicketJourney.outdated(@issue_id) == :rewritten

      # A delivery to another run, or of an older version, covers nothing.
      steered.("run-other", true, 2)
      steered.(run_id, true, 1)
      assert TicketJourney.outdated(@issue_id) == :rewritten

      steered.(run_id, true, 2)
      assert TicketJourney.outdated(@issue_id) == nil

      # A version written after the delivery is not covered; a rework run codes it.
      rewrite!("The page shows the plan, later.")
      assert TicketJourney.outdated(@issue_id) == :rewritten
      started!(:rework)
      assert TicketJourney.outdated(@issue_id) == nil
    end

    test "outdated/1: a version written while the run works is the code's once a steer names it, whatever made the steer, or the run's plan checks passed on it" do
      plan!()
      run_id = "run-coding-2"
      put_dispatch(@repo_key, @issue_id, kind: :rework, run_id: run_id)
      assert TicketJourney.told_version(@issue_id, run_id) == 1
      assert TicketJourney.told_version(@issue_id, "run-unknown") == nil
      rewrite!()
      # Written, nothing delivered, no plan checks passed on it.
      assert TicketJourney.outdated(@issue_id) == :rewritten
      assert TicketJourney.told_version(@issue_id, run_id) == 1

      ended = fn run_id, outcome, fields ->
        payload = Map.merge(%{step_id: "plan_checks", title: "The plan's checks", mode: "machine", outcome: outcome}, fields)
        %TicketEvents.Event{type: "step.completed", run_id: run_id, payload: payload, seq: 999_999}
      end

      events = RunStore.list_ticket_events(@issue_id, types: ["run.started", "plan.written"])

      # A pass on the earlier version, one that names none, a failure and another run's pass cover nothing.
      passed = %{plan_version: 2}

      for other <- [
            ended.(run_id, "passed", %{plan_version: 1}),
            ended.(run_id, "passed", %{}),
            ended.(run_id, "failed", Map.merge(passed, %{returns_to: "code", returns_to_title: "Write the code"})),
            ended.("run-other", "passed", passed)
          ],
          do: assert(TicketJourney.outdated(events ++ [other]) == :rewritten)

      assert TicketJourney.outdated(events ++ [ended.(run_id, "passed", passed)]) == nil

      # The watch's steer of a failed step, delivered: the code is written from the version it names.
      steer = %{text: "Read the check.", when: "next_turn", trigger: "step_failed", plan_version: 2, delivered: %{how: "next_turn", at: "2026-12-24T00:29:25Z"}}
      {:ok, _event} = TicketEvents.record(@repo_key, @issue_id, "conductor.steer", steer, run_id: run_id)
      assert TicketJourney.outdated(@issue_id) == nil
      assert TicketJourney.told_version(@issue_id, run_id) == 2
    end

    test "outdated/1: a pass on a version that dropped a code check the run was told of covers nothing, for it never proves that work is gone" do
      check = fn id -> %{"id" => id, "kind" => "outcome", "statement" => "#{id} holds.", "proof" => "test"} end
      plan = fn seq, version, ids -> %TicketEvents.Event{type: "plan.written", payload: %{"version" => version, "checks" => Enum.map(ids, check)}, seq: seq} end
      started = %TicketEvents.Event{type: "run.started", run_id: "run-1", payload: %{"run_kind" => "implementation"}, seq: 2}
      passed = fn version -> %TicketEvents.Event{type: "step.completed", run_id: "run-1", payload: %{"outcome" => "passed", "plan_version" => version}, seq: 9} end
      told = [plan.(1, 1, ["c1", "c2"]), started]

      assert TicketJourney.outdated(told ++ [plan.(3, 2, ["c1", "c2", "c3"]), passed.(2)]) == nil
      assert TicketJourney.outdated(told ++ [plan.(3, 2, ["c1", "c3"]), passed.(2)]) == :rewritten
      # A version Symphony has no record of proves nothing, and one first written under the run drops nothing.
      assert TicketJourney.outdated(told ++ [plan.(3, 2, ["c1", "c3"]), passed.(7)]) == :rewritten
      assert TicketJourney.outdated([started, plan.(3, 1, ["c1"]), passed.(1)]) == nil
    end

    test "outdated/1: a plan first written after the coding run started is a rewrite of code written from none" do
      started!(:implementation)
      assert TicketJourney.outdated(@issue_id) == nil
      plan!()
      assert TicketJourney.outdated(@issue_id) == :rewritten
    end

    test "outdated/1: a plan version the QA state check wrote only corrects where a check is walked, and outdates nothing (TP-1679)" do
      plan!()
      started!(:implementation)
      corrected = %TicketEvents.Event{type: "plan.written", payload: %{signal: "qa_state"}, seq: 999_999}
      events = RunStore.list_ticket_events(@issue_id, types: ["run.started", "plan.written", "conductor.instructions"])
      assert TicketJourney.outdated(events ++ [corrected]) == nil
      assert TicketJourney.outdated(events ++ [%{corrected | payload: %{}}]) == :rewritten
    end

    test "outdated/1: a check handed to QA in the same words outdates nothing; one worded anew does" do
      check = fn id, proof, statement -> %{"id" => id, "kind" => "outcome", "statement" => statement, "proof" => proof} end
      plan = fn seq, checks -> %TicketEvents.Event{type: "plan.written", payload: %{"version" => seq, "checks" => checks}, seq: seq} end
      started = %TicketEvents.Event{type: "run.started", payload: %{"run_kind" => "implementation"}, seq: 2}
      kept = check.("c1", "test", "The list keeps its filter.")
      written_from = plan.(1, [kept, check.("c2", "test", "Every story draws.")])

      assert TicketJourney.outdated([written_from, started, plan.(3, [kept, check.("c2", "qa", "Every story draws.")])]) == nil
      assert TicketJourney.outdated([written_from, started, plan.(3, [kept, check.("c2", "qa", "Every story draws in dark too.")])]) == :rewritten
      assert TicketJourney.outdated([written_from, started, plan.(3, [kept])]) == :rewritten
    end

    test "outdated/1: a hold counts with no coding run, a plan version does not" do
      plan!()
      assert TicketJourney.outdated(@issue_id) == nil
      held!()
      assert TicketJourney.outdated(@issue_id) == :held

      # Instructions routed elsewhere, events with no sequence and other events hold nothing.
      routed = %TicketEvents.Event{type: "conductor.instructions", payload: %{"route" => "rework"}, seq: 9}
      unsequenced = %TicketEvents.Event{type: "plan.written", payload: %{}, seq: nil}
      started = %TicketEvents.Event{type: "run.started", payload: %{"run_kind" => "rework"}, seq: 1}
      note = %TicketEvents.Event{type: "note", payload: %{}, seq: 5}
      assert TicketJourney.outdated([started, routed, unsequenced, note]) == nil
    end
  end
end
