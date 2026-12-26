defmodule SymphonyElixir.CiFixTest do
  use SymphonyElixir.TestSupport

  alias SymphonyElixir.{CiFix, CodeReview, Config, Handoff, RunStore}
  alias SymphonyElixir.Config.Schema
  alias SymphonyElixir.Linear.Issue

  @repo_key "default"
  @issue_id "issue-ci-fix"

  defp settings!(attrs) do
    assert {:ok, settings} = Schema.parse(attrs)
    settings
  end

  defp designed_settings(extra \\ %{}) do
    settings!(%{"tracker" => %{"kind" => "memory"}} |> Map.merge(extra))
  end

  defp issue(state), do: %Issue{id: @issue_id, identifier: "ACME-1", title: "Fix", state: state, labels: []}

  describe "state/1" do
    test "is the configured CI Fix state, defaulting to CI Fix" do
      assert CiFix.state(designed_settings()) == "CI Fix"

      renamed = designed_settings(%{"tracker" => %{"kind" => "memory", "ci_fix_state" => "  Repair  "}})
      assert CiFix.state(renamed) == "Repair"
    end

    test "defaults when the settings carry no tracker or a blank state" do
      assert CiFix.state(nil) == "CI Fix"
      assert CiFix.state(%{}) == "CI Fix"
      assert CiFix.state(%{tracker: %{ci_fix_state: "   "}}) == "CI Fix"
      assert CiFix.state(%{tracker: %{ci_fix_state: 5}}) == "CI Fix"

      blank = designed_settings(%{"tracker" => %{"kind" => "memory", "ci_fix_state" => "   "}})
      assert CiFix.state(blank) == "CI Fix"
    end
  end

  describe "in_state?/2" do
    test "is true only for a CI Fix ticket" do
      designed = designed_settings()

      assert CiFix.in_state?(issue("CI Fix"), designed)
      assert CiFix.in_state?(" ci fix ", designed)
      refute CiFix.in_state?(issue("Code Review"), designed)
      refute CiFix.in_state?(nil, designed)
      # Without settings the lane is the default `CI Fix` state.
      assert CiFix.in_state?("CI Fix", nil)
    end
  end

  describe "entry/2" do
    test "answers the edge that enters the lane from each phase, with the configured origin" do
      settings = designed_settings()

      assert CiFix.entry("Code Review", settings) == {:ok, :ci_fix_enter_code_review, "Code Review"}
      assert CiFix.entry("QA", settings) == {:ok, :ci_fix_enter_qa, "QA"}
      assert CiFix.entry("Merging", settings) == {:ok, :ci_fix_enter_merging, "Merging"}
      assert CiFix.entry("Rework", settings) == {:ok, :ci_fix_enter_rework, "Rework"}
    end

    test "records the phase's configured name, so a renamed phase returns to its own state" do
      settings =
        designed_settings(%{
          "tracker" => %{"kind" => "memory", "code_review_state" => "Review", "qa_state" => "Verification"}
        })

      assert CiFix.entry("Review", settings) == {:ok, :ci_fix_enter_code_review, "Review"}
      assert CiFix.entry("Verification", settings) == {:ok, :ci_fix_enter_qa, "Verification"}
    end

    test "is :none for every state the lane is not entered from" do
      assert CiFix.entry("In Progress", designed_settings()) == :none
      assert CiFix.entry("In Review", designed_settings()) == :none
      assert CiFix.entry(nil, designed_settings()) == :none
      assert CiFix.entry("Merging", nil) == :none
    end
  end

  describe "record_origin/4 and origin/3" do
    test "round-trips the phase the ticket's stay came from, and clears it with nil" do
      assert :ok = CiFix.record_origin(@repo_key, @issue_id, "QA")
      assert CiFix.origin(@issue_id) == "QA"

      assert :ok = CiFix.record_origin(@repo_key, @issue_id, nil)
      assert CiFix.origin(@issue_id) == nil
    end

    test "origin/3 is nil for a ticket with no record" do
      assert CiFix.origin("issue-never-seen") == nil
      assert CiFix.origin(nil) == nil
    end

    test "falls back to the configured repo when none is given" do
      assert :ok = CiFix.record_origin(nil, @issue_id, "Merging")
      assert CiFix.origin(@issue_id) == "Merging"
    end
  end

  describe "verdict_for_move/3" do
    test "is substantive for a move from CI Fix to Rework, nil otherwise" do
      designed = designed_settings()

      assert CiFix.verdict_for_move("CI Fix", "Rework", designed) == "substantive"
      assert CiFix.verdict_for_move("CI Fix", "Merging", designed) == nil
      assert CiFix.verdict_for_move("Code Review", "Rework", designed) == nil
      assert CiFix.verdict_for_move("CI Fix", nil, designed) == nil
    end
  end

  describe "hold_verdict/2" do
    test "is cannot_fix for a hold set on a CI Fix ticket, nil otherwise" do
      assert CiFix.hold_verdict("CI Fix", designed_settings()) == "cannot_fix"
      assert CiFix.hold_verdict("QA", designed_settings()) == nil
    end
  end

  describe "verdict_kind/0" do
    test "is the ledger name a fix verdict is recorded under" do
      assert CiFix.verdict_kind() == "fix verdict"
    end
  end

  describe "record_verdict/4" do
    test "records the outcome and details as the ticket's signal" do
      assert :ok = CiFix.record_verdict(@repo_key, @issue_id, "mechanical", %{to: "Merging", origin: "Merging"})

      assert [signal | _] = ticket_signals(@issue_id)
      assert signal.name == "fix verdict"
      assert signal.details == %{outcome: "mechanical", to: "Merging", origin: "Merging"}
    end

    test "takes no details when none are given" do
      assert :ok = CiFix.record_verdict(@repo_key, @issue_id, "cannot_fix")

      assert [signal | _] = ticket_signals(@issue_id)
      assert signal.details == %{outcome: "cannot_fix"}
    end
  end

  describe "return_state/5" do
    test "is the origin, but for a repair from Merging that pushed a new head under a QA pass, which returns to QA" do
      settings = designed_settings()
      # QA never judged the ticket: Merging was reached without it.
      assert CiFix.return_state(@repo_key, @issue_id, "Merging", "new-head", settings) == "Merging"

      assert :ok = put_verdict(@repo_key, @issue_id, "qa", "old-head", "pass")
      assert CiFix.return_state(@repo_key, @issue_id, "Merging", "new-head", settings) == "QA"
      assert CiFix.return_state(@repo_key, @issue_id, "Merging", "old-head", settings) == "Merging"
      assert CiFix.return_state(@repo_key, @issue_id, "Merging", nil, settings) == "Merging"

      for origin <- ["Code Review", "QA", "Rework"] do
        assert CiFix.return_state(@repo_key, @issue_id, origin, "new-head", settings) == origin
      end
    end

    test "a person's merge without a QA result is no pass to walk again" do
      assert :ok = put_verdict(@repo_key, @issue_id, "qa", "old-head", "skip")
      assert CiFix.return_state(@repo_key, @issue_id, "Merging", "new-head", designed_settings()) == "Merging"
    end
  end

  describe "carry_verdict/5" do
    test "re-binds a Code Review approve to the head the mechanical repair left" do
      assert :ok = put_verdict(@repo_key, @issue_id, "code_review", "old-head", "approve")

      assert :ok = CiFix.carry_verdict(@repo_key, @issue_id, "Code Review", "new-head", designed_settings())

      assert [%{head_sha: "new-head", outcome: "approve"} | _] = Handoff.verdicts(@repo_key, @issue_id, "code_review")
    end

    test "leaves a QA pass on the head it judged: whether it covers the repair is the QA state's to decide" do
      assert :ok = put_verdict(@repo_key, @issue_id, "qa", "old-head", "pass")

      assert :ok = CiFix.carry_verdict(@repo_key, @issue_id, "QA", "new-head", designed_settings())

      assert [%{head_sha: "old-head", outcome: "pass"}] = Handoff.verdicts(@repo_key, @issue_id, "qa")
    end

    test "carries nothing for an origin that holds no verdict" do
      assert :ok = CiFix.carry_verdict(@repo_key, @issue_id, "Merging", "new-head", designed_settings())
      assert :ok = CiFix.carry_verdict(@repo_key, @issue_id, "Rework", "new-head", designed_settings())
      assert :ok = CiFix.carry_verdict(@repo_key, @issue_id, nil, "new-head", designed_settings())

      assert Handoff.verdicts(@repo_key, @issue_id, "code_review") == []
      assert Handoff.verdicts(@repo_key, @issue_id, "qa") == []
    end

    test "carries nothing when the newest verdict is not a carrying one" do
      assert :ok = put_verdict(@repo_key, @issue_id, "code_review", "old-head", "approve")
      assert :ok = put_verdict(@repo_key, @issue_id, "code_review", "old-head", "request_changes")

      assert :ok = CiFix.carry_verdict(@repo_key, @issue_id, "Code Review", "new-head", designed_settings())

      assert [%{head_sha: "old-head", outcome: "request_changes"} | _] = Handoff.verdicts(@repo_key, @issue_id, "code_review")
    end

    test "falls back to the configured repo when none is given" do
      assert Config.repo_key_or_nil() == @repo_key
      assert :ok = CiFix.carry_verdict(nil, @issue_id, "Merging", "new-head", designed_settings())
    end
  end

  describe "CodeReview.carry_verdict/3" do
    test "re-records the newest approve against the new head" do
      assert :ok = put_verdict(@repo_key, @issue_id, "code_review", "old-head", "approve")

      assert :ok = CodeReview.carry_verdict(@repo_key, @issue_id, "new-head")

      assert [%{head_sha: "new-head", outcome: "approve"} | _] = Handoff.verdicts(@repo_key, @issue_id, "code_review")
    end

    test "is a no-op with no verdict, a non-approve newest verdict, or no head" do
      assert :ok = CodeReview.carry_verdict(@repo_key, @issue_id, "new-head")

      assert :ok = put_verdict(@repo_key, @issue_id, "code_review", "old-head", "request_changes")
      assert :ok = CodeReview.carry_verdict(@repo_key, @issue_id, "new-head")

      assert [%{head_sha: "old-head", outcome: "request_changes"} | _] = Handoff.verdicts(@repo_key, @issue_id, "code_review")

      assert :ok = put_verdict(@repo_key, "issue-no-head", "code_review", "old-head", "approve")
      assert :ok = CodeReview.carry_verdict(@repo_key, "issue-no-head", nil)
    end
  end
end
