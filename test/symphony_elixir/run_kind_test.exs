defmodule SymphonyElixir.RunKindTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.Linear.Issue
  alias SymphonyElixir.RunKind

  defp issue(attrs \\ []) do
    struct!(%Issue{id: "issue-1", identifier: "TP-1", title: "Add a thing", state: "In Progress", labels: []}, attrs)
  end

  defp breakdown_parent(attrs) do
    issue(Keyword.merge([labels: ["Breakdown"]], attrs))
  end

  test "lists every kind" do
    assert RunKind.kinds() == [
             :implementation,
             :rework,
             :landing,
             :code_review,
             :epic_review,
             :ci_fix,
             :review_feedback,
             :qa,
             :conductor
           ]

    assert RunKind.names() == Enum.map(RunKind.kinds(), &Atom.to_string/1)
  end

  test "the phase kinds are every kind but the Conductor's, which takes no step list, and the coding kinds, which follow the central one" do
    assert RunKind.coding_kinds() == [:implementation, :rework, :ci_fix, :review_feedback]
    assert RunKind.host_kinds() == RunKind.coding_kinds() ++ [:qa]
    assert RunKind.phase_kinds() == RunKind.kinds() -- [:conductor | RunKind.coding_kinds()]
  end

  test "classify/2 can return every phase kind and coding kind, and never the Conductor's" do
    samples = [
      {:implementation, issue(), []},
      {:rework, issue(state: "Rework"), []},
      {:landing, issue(state: "Merging"), []},
      {:code_review, issue(state: "Code Review"), []},
      {:epic_review, breakdown_parent(sub_issues: [%{id: "s1", identifier: "TP-2", state: "Done"}]), []},
      {:ci_fix, issue(), [ci_failure: %{check: "test"}]},
      {:review_feedback, issue(), [reviewer_comments: [%{body: "Rename this"}]]},
      {:qa, issue(state: "QA"), []}
    ]

    for {kind, sample, signals} <- samples do
      assert RunKind.classify(sample, signals) == kind
    end

    assert Enum.map(samples, &elem(&1, 0)) |> Enum.sort() ==
             Enum.sort(RunKind.phase_kinds() ++ RunKind.coding_kinds())
  end

  describe "classify/2" do
    test "defaults to implementation" do
      assert RunKind.classify(issue()) == :implementation
      assert RunKind.classify(issue(state: nil, title: nil)) == :implementation
      assert RunKind.classify(issue(), ci_failure: nil, reviewer_comments: []) == :implementation
    end

    test "a plan-labelled ticket is classified like any other: no label names a run kind" do
      for labels <- [["plan"], ["Breakdown"]] do
        assert RunKind.classify(issue(labels: labels, sub_issues: [])) == :implementation
        open = [%{id: "s1", identifier: "TP-2", state: "Todo"}]
        assert RunKind.classify(issue(labels: labels, sub_issues: open)) == :implementation
        assert RunKind.classify(issue(labels: labels, state: "Rework")) == :rework
        assert RunKind.classify(issue(labels: labels, state: "Merging")) == :landing
      end

      refute "breakdown" in RunKind.names()
    end

    test "a breakdown parent whose sub-issues are all terminal is an epic review" do
      parent =
        breakdown_parent(
          sub_issues: [
            %{id: "s1", identifier: "TP-2", state: "Done"},
            %{id: "s2", identifier: "TP-3", state: "Canceled"}
          ]
        )

      assert RunKind.classify(parent) == :epic_review
    end

    test "the epic review uses the given terminal states" do
      parent = breakdown_parent(sub_issues: [%{id: "s1", identifier: "TP-2", state: "Shipped"}])

      assert RunKind.classify(parent) == :implementation
      assert RunKind.classify(parent, terminal_states: ["Shipped"]) == :epic_review
    end

    test "a Final verification: title names no run kind of its own" do
      assert RunKind.classify(issue(title: "Final verification: Run profiles")) == :implementation
      assert RunKind.classify(issue(title: "Final verification: X", state: "Rework")) == :rework
      assert RunKind.classify(breakdown_parent(title: "Final verification: X", sub_issues: [])) == :implementation
    end

    test "Merging is a landing run and Rework a rework run, whatever the case" do
      assert RunKind.classify(issue(state: "Merging")) == :landing
      assert RunKind.classify(issue(state: " merging ")) == :landing
      assert RunKind.classify(issue(state: "Rework")) == :rework
      assert RunKind.classify(issue(state: "REWORK")) == :rework
    end

    test "the Code Review state is a code review run, whatever the case" do
      assert RunKind.classify(issue(state: "Code Review")) == :code_review
      assert RunKind.classify(issue(state: " code review "), settings: %{}) == :code_review
    end

    test "the QA, Epic Review and CI Fix states are their own runs, whatever the case" do
      assert RunKind.classify(issue(state: "QA")) == :qa
      assert RunKind.classify(issue(state: " qa "), settings: %{tracker: nil}) == :qa
      assert RunKind.classify(issue(state: "Epic Review")) == :epic_review
      assert RunKind.classify(issue(state: "CI Fix")) == :ci_fix
    end

    test "a renamed Code Review state is still a code review run" do
      designed = %{tracker: %{code_review_state: "Peer Review"}}

      assert RunKind.classify(issue(state: "Peer Review"), settings: designed) == :code_review
      assert RunKind.classify(issue(state: " peer review "), settings: designed) == :code_review
      assert RunKind.classify(issue(state: "Code Review"), settings: designed) == :implementation
    end

    test "a renamed QA state is still a QA run" do
      designed = %{tracker: %{qa_state: "Verification"}}

      assert RunKind.classify(issue(state: "Verification"), settings: designed) == :qa
      assert RunKind.classify(issue(state: " verification "), settings: designed) == :qa
      assert RunKind.classify(issue(state: "QA"), settings: designed) == :implementation
    end

    test "the other states keep the run kind they had" do
      assert RunKind.classify(issue(state: "In Progress"), settings: %{}) == :implementation
      assert RunKind.classify(issue(state: "Merging"), settings: %{}) == :landing
    end

    test "a continuation after red CI is a CI fix run" do
      assert RunKind.classify(issue(), ci_failure: %{check: "test"}) == :ci_fix
    end

    test "a continuation after PR review comments is a review feedback run" do
      assert RunKind.classify(issue(), reviewer_comments: [%{body: "Rename this"}]) == :review_feedback
    end
  end

  describe "classify/2 precedence" do
    test "a plan parent ready for its close is an epic review, whatever its state" do
      closed_out = breakdown_parent(state: "Merging", sub_issues: [%{id: "s1", identifier: "TP-2", state: "Done"}])
      assert RunKind.classify(closed_out) == :epic_review
    end

    test "Merging wins over red CI and review comments" do
      assert RunKind.classify(issue(state: "Merging"), ci_failure: %{}, reviewer_comments: [%{}]) == :landing
    end

    test "Rework wins over red CI and review comments" do
      assert RunKind.classify(issue(state: "Rework"), ci_failure: %{}, reviewer_comments: [%{}]) == :rework
    end

    test "red CI wins over review comments" do
      assert RunKind.classify(issue(), ci_failure: %{}, reviewer_comments: [%{}]) == :ci_fix
    end
  end
end
