defmodule SymphonyElixir.Linear.IssueTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.Linear.Issue

  @terminal ["Done", "Canceled"]

  defp parent(label, attrs) do
    struct!(%Issue{id: "p", identifier: "MT-1", title: "Parent", state: "In Progress", labels: [label]}, attrs)
  end

  test "an issue carries no blocker: Linear's blocker links are not part of it" do
    refute Map.has_key?(%Issue{}, :blocked_by)
    refute function_exported?(Issue, :open_blockers, 2)
    refute function_exported?(Issue, :blocked?, 2)
  end

  describe "breakdown_label?/1" do
    test "accepts `plan` and `breakdown`, its older name, ignoring case and surrounding spaces" do
      for label <- ["plan", "Plan", " PLAN ", "breakdown", "Breakdown", " BREAKDOWN "] do
        assert Issue.breakdown_label?(label), "expected #{inspect(label)} to mark a plan parent"
      end

      for label <- ["planning", "plans", "feature", "", nil, :plan] do
        refute Issue.breakdown_label?(label)
      end
    end
  end

  describe "a `plan` parent is the same as a `breakdown` one" do
    for label <- ["plan", "breakdown"] do
      test "#{label}: waits on its open sub-issues, Backlog ones too, and closes out once all ended" do
        label = unquote(label)
        backlog = [%{id: "c1", identifier: "MT-2", state: "Backlog"}, %{id: "c2", identifier: "MT-3", state: "Backlog"}]
        finished = [%{id: "c1", identifier: "MT-2", state: "Done"}, %{id: "c2", identifier: "MT-3", state: "Canceled"}]

        no_subs = parent(label, sub_issues: [])
        assert Issue.breakdown?(no_subs)
        refute Issue.waiting_on_sub_issues?(no_subs, @terminal)
        refute Issue.close_out_ready?(no_subs, @terminal)

        # No approval is read: a sub-issue in Backlog is open, and the parent waits on it.
        waiting = parent(label, state: "Waiting on sub-tickets", sub_issues: backlog)
        assert Issue.waiting_on_sub_issues?(waiting, @terminal)
        refute Issue.close_out_ready?(waiting, @terminal)

        assert Issue.close_out_ready?(parent(label, state: "Waiting on sub-tickets", sub_issues: finished), @terminal)
        refute function_exported?(Issue, :unapproved_plan?, 2)
        refute function_exported?(Issue, :replanning?, 1)
      end
    end

    test "anything but an issue is no parent" do
      refute Issue.breakdown?(nil)
      refute Issue.waiting_on_sub_issues?(nil, @terminal)
      refute Issue.close_out_ready?(nil, @terminal)
      assert Issue.open_sub_issues(nil, @terminal) == []
    end

    test "a ticket with neither label is no parent" do
      issue = parent("feature", sub_issues: [%{id: "c1", identifier: "MT-2", state: "Todo"}])

      refute Issue.breakdown?(issue)
      refute Issue.waiting_on_sub_issues?(issue, @terminal)
    end
  end
end
