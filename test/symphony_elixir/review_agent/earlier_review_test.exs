defmodule SymphonyElixir.ReviewAgent.EarlierReviewTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.ReviewAgent.EarlierReview
  alias SymphonyElixir.TestSupport.ReviewTrace

  @requested [%{id: "r1f1", missing: "A test.", severity: "major"}, %{id: "r1g1", missing: "The key.", severity: "major"}]

  defp verdict(word, marks \\ []) do
    earlier = for {id, state} <- marks, do: %{"id" => id, "state" => state, "proof" => "Read it."}
    %{verdict: word, findings: [], comments: [], trace: ReviewTrace.parsed(Map.put(ReviewTrace.trace(), "earlier", earlier))}
  end

  defp untraced(word), do: Map.delete(verdict(word), :trace)
  defp states(verdict), do: Map.new(verdict.trace.earlier, &{&1.id, &1.state})

  test "unmarked/2 names the requested changes the verdict says nothing of" do
    assert EarlierReview.unmarked(verdict(:approve, [{"r1f1", "closed"}]), @requested) == ["r1g1"]
    assert EarlierReview.unmarked(untraced(:request_changes), @requested) == ["r1f1", "r1g1"]
  end

  describe "settle/2" do
    test "an approve stands when every requested change is closed" do
      settled = EarlierReview.settle(verdict(:approve, [{"r1f1", "closed"}, {"r1g1", "closed"}]), @requested)
      assert settled.verdict == :approve
      assert [%{id: "r1f1", missing: "A test."}, %{id: "r1g1"}] = settled.trace.earlier
    end

    test "an approve that leaves one unmarked becomes a change request, and an id nobody asked for is left out" do
      settled = EarlierReview.settle(verdict(:approve, [{"r1f1", "closed"}, {"r9f9", "open"}]), @requested)
      assert settled.verdict == :request_changes
      assert states(settled) == %{"r1f1" => "closed", "r1g1" => "open"}
    end

    test "a verdict with no trace stays as it is" do
      assert EarlierReview.settle(untraced(:request_changes), @requested) == untraced(:request_changes)
    end
  end

  describe "keep_trace/2" do
    setup do: %{previous: EarlierReview.settle(verdict(:request_changes, [{"r1f1", "closed"}]), @requested)}

    test "keeps the previous trace when the answer left it out", %{previous: previous} do
      assert EarlierReview.keep_trace(untraced(:request_changes), previous).trace == previous.trace
      assert EarlierReview.keep_trace(untraced(:block), untraced(:block)) == untraced(:block)
    end

    test "keeps the marks the answer left out, and takes the ones it changed", %{previous: previous} do
      kept = EarlierReview.keep_trace(verdict(:request_changes, [{"r1g1", "closed"}]), previous)
      assert states(kept) == %{"r1f1" => "closed", "r1g1" => "closed"}
      assert [%{missing: "A test."}, %{missing: "The key.", proof: "Read it."}] = kept.trace.earlier
    end

    test "an approve that leaves one open becomes a change request", %{previous: previous} do
      assert EarlierReview.keep_trace(verdict(:approve), previous).verdict == :request_changes
      assert EarlierReview.keep_trace(verdict(:approve, [{"r1g1", "closed"}]), previous).verdict == :approve
    end
  end
end
