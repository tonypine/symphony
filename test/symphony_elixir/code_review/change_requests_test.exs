defmodule SymphonyElixir.CodeReview.ChangeRequestsTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.CodeReview.ChangeRequests
  alias SymphonyElixir.TicketEvents.Event

  @finding %{summary: "The error path is untested.", file: "lib/a.ex", line_range: %{start: 3, end: 4}, quoted_snippet: "x", suggested_fix: "Test it."}
  @gap %{id: "g1", segment: "p1", missing: "The runner never gets the key.", would_cause: "It stops.", suggested_fix: "Grant it.", severity: "major", needs_director: false}

  defp verdict(outcome, fields \\ %{}), do: event("verdict.recorded", Map.merge(%{kind: "code_review", outcome: outcome}, fields))
  defp qa(outcome), do: event("verdict.recorded", %{kind: "qa", outcome: outcome})
  defp event(type, payload), do: %Event{id: "event-#{System.unique_integer([:positive])}", type: type, payload: payload}

  defp request(fields \\ %{findings: [@finding]}), do: verdict("request_changes", fields)

  # A change request at that place among the ticket's events.
  defp request_at(seq, fields), do: %{request(fields) | seq: seq}

  defp trace(gaps, earlier \\ []), do: %{segments: [], gaps: gaps, earlier: earlier}

  describe "standing/1" do
    test "is the change requests since the change was last approved or judged by QA, oldest first" do
      [first, second] = [request(), request()]

      assert ChangeRequests.standing([]) == []
      assert ChangeRequests.standing([first, verdict("inconclusive"), event("note", %{}), second]) == [first, second]
      assert ChangeRequests.standing([first, verdict("approve"), second]) == [second]
      assert ChangeRequests.standing([first, qa("fail")]) == []
      assert ChangeRequests.standing([first, event("phase.entered", %{signal: "restart", to: "In Progress"}), second]) == [second]
    end

    test "leaves out a signal that says a verdict" do
      assert ChangeRequests.standing([request(%{signal: "code_review_deepened"})]) == []
    end
  end

  describe "open/1" do
    test "is each request's findings and major gaps, with ids of their own" do
      minor = %{@gap | severity: "minor"}

      assert [finding, gap] = ChangeRequests.open([request_at(7, %{findings: [@finding], trace: trace([@gap, minor])})])
      assert finding == %{id: "r7f1", severity: "major", missing: "The error path is untested.", segment: "lib/a.ex:3-4", suggested_fix: "Test it."}
      assert gap == %{id: "r7g1", severity: "major", missing: "The runner never gets the key.", suggested_fix: "Grant it."}
    end

    test "is the comments of a request with neither, but not of one that only names what is still open" do
      still_open = trace([], [%{id: "r1g1", state: "open", proof: "Not touched."}])
      requests = [request_at(1, %{trace: trace([@gap])}), request_at(2, %{comments: ["Still open."], trace: still_open})]
      assert [%{id: "r1g1"}] = ChangeRequests.open(requests)

      assert [%{id: "r1c1", missing: "Rename it."}] = ChangeRequests.open([request_at(1, %{comments: ["Rename it."]})])
    end

    test "is the findings of a request that could not be placed too, beside those that could" do
      comments = ["The error path is untested. (lib/a.ex:3-4) Suggested fix: Test it.", "[could not be placed] The lock leaks. (lib/b.ex:1-1) Suggested fix: Free it."]
      assert [%{id: "r1f1"}, %{id: "r1c1", missing: "[could not be placed] The lock leaks." <> _rest}] = ChangeRequests.open([request_at(1, %{findings: [@finding], comments: comments})])
      assert [%{id: "r1g1"}, %{id: "r1c1"}] = ChangeRequests.open([request_at(1, %{comments: comments, trace: trace([@gap])})])
    end

    test "leaves out what a later request marked closed, and keeps the rest with its id" do
      marks = [%{id: "r1f1", state: "closed", proof: "Read it."}, %{id: "r1g1", state: "partly", proof: "Half."}]
      first = request_at(1, %{findings: [@finding], trace: trace([@gap])})
      requests = [first, request_at(2, %{findings: [@finding], trace: trace([], marks)})]

      assert Enum.map(ChangeRequests.open(requests), & &1.id) == ["r1g1", "r2f1"]
    end

    test "reads a verdict whose keys are strings, cut to what an event holds" do
      payload = %{"kind" => "code_review", "outcome" => "request_changes", "findings" => [%{"summary" => String.duplicate("a", 5_001), "file" => "lib/a.ex"}]}
      assert [%{id: "r1f1", missing: missing, segment: "lib/a.ex"}] = ChangeRequests.open([%{event("verdict.recorded", payload) | seq: 1}])
      assert String.length(missing) == 5_000
    end
  end

  describe "unsettled_count/1" do
    test "counts the change requests since the last approval or decision of the Director" do
      decision = event("phase.entered", %{signal: "decision returned", to: "Rework"})

      assert ChangeRequests.unsettled_count([request(), request(), qa("fail"), request()]) == 3
      assert ChangeRequests.unsettled_count([request(), verdict("approve"), request()]) == 1
      assert ChangeRequests.unsettled_count([request(), decision, request(), request()]) == 2
    end
  end

  test "render/1 says each change on a line of its own" do
    assert [@finding] |> then(&[request_at(1, %{findings: &1, trace: trace([@gap])})]) |> ChangeRequests.open() |> ChangeRequests.render() ==
             "- [r1f1] The error path is untested. (lib/a.ex:3-4) Suggested fix: Test it.\n- [r1g1] The runner never gets the key. Suggested fix: Grant it."

    assert ChangeRequests.render([%{id: "r1c1", missing: "Rename it."}]) == "- [r1c1] Rename it."
  end

  test "events/1 of a ticket that cannot be read says so" do
    assert ChangeRequests.events(nil) == {:error, :invalid_issue_id}
  end
end
