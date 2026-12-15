defmodule SymphonyElixir.RemoteRuns.CodingScopeTest do
  # What a coding run will work on beyond its branch's files, read from the ticket's record for its
  # host placement (SymphonyElixir.RemoteRuns.CodingScope).
  use SymphonyElixir.TestSupport

  alias SymphonyElixir.RemoteRuns.CodingScope
  alias SymphonyElixir.{TicketEvents, TicketPlan}

  @repo_key "default"

  setup do
    issue_id = "issue-coding-scope-#{System.unique_integer([:positive])}"
    on_exit(fn -> RunStore.delete_ticket_state(issue_id) end)
    %{issue_id: issue_id}
  end

  defp record!(issue_id, type, payload) do
    {:ok, event} = TicketEvents.record(@repo_key, issue_id, type, payload)
    event
  end

  defp qa_verdict!(issue_id, head, outcome), do: record!(issue_id, "verdict.recorded", %{kind: "qa", outcome: outcome, head: head})

  defp traced!(issue_id, head, passes),
    do: record!(issue_id, "reach.traced", %{head: head, parts: ["mac"], passes: Enum.map(passes, &Map.put(&1, :catalogs, [])), decision: "run"})

  test "a ticket with no plan and no QA verdict has no scope beyond its files", %{issue_id: issue_id} do
    assert CodingScope.of(issue_id) == [parts: [], qa_passes: []]
  end

  test "the parts the ticket's plan names", %{issue_id: issue_id} do
    plan = %{reason: "Grooming", by: "grooming", shape: "single", layers: [], summary: "s", text: "t", parts: ["kit", "mac"]}
    {:ok, _plan} = TicketPlan.write(@repo_key, issue_id, Map.merge(plan, %{checks: [%{kind: "outcome", statement: "It works.", proof: "test"}], size: %{tokens: 1, runs: 1}}))

    assert CodingScope.of(issue_id)[:parts] == ["kit", "mac"]
  end

  test "after a failed QA verdict: the passes judged at its head that did not pass", %{issue_id: issue_id} do
    traced!(issue_id, "h1", [%{part: "cli"}, %{part: "mac", platform: "macos"}])
    record!(issue_id, "qa_pass.judged", %{head: "h1", run_id: "r-cli", part: "cli", verdict: "pass"})
    record!(issue_id, "qa_pass.judged", %{head: "h1", run_id: "r-mac", part: "mac", platform: "macos", verdict: "fail"})
    record!(issue_id, "qa_pass.judged", %{head: "h0", run_id: "r-old", part: "droid", platform: "android", verdict: "fail"})
    qa_verdict!(issue_id, "h1", "fail")

    assert CodingScope.of(issue_id)[:qa_passes] == [%{part: "mac", platform: "macos"}]
  end

  test "after a failed QA verdict of one pass: every pass the change's reach gave QA at its head", %{issue_id: issue_id} do
    traced!(issue_id, "h0", [%{part: "droid", platform: "android"}])
    traced!(issue_id, "h1", [%{part: "mac", platform: "macos"}])
    qa_verdict!(issue_id, "h1", "blocked")

    assert CodingScope.of(issue_id)[:qa_passes] == [%{part: "mac", platform: "macos"}]

    # A head QA ran on with no reach recorded gives none.
    qa_verdict!(issue_id, "h2", "inconclusive")
    assert CodingScope.of(issue_id)[:qa_passes] == []
  end

  test "a later review verdict leaves the failed QA passes; a newest QA verdict that passed leaves none", %{issue_id: issue_id} do
    traced!(issue_id, "h1", [%{part: "mac", platform: "macos"}])
    qa_verdict!(issue_id, "h1", "fail")
    record!(issue_id, "verdict.recorded", %{kind: "code_review", outcome: "approve", head: "h2"})
    assert CodingScope.of(issue_id)[:qa_passes] == [%{part: "mac", platform: "macos"}]

    qa_verdict!(issue_id, "h2", "pass")
    assert CodingScope.of(issue_id)[:qa_passes] == []
  end
end
