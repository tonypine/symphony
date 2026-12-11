defmodule SymphonyElixir.ReviewAgent.PlanTraceTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.ReviewAgent.PlanTrace
  alias SymphonyElixir.TicketEvents.Event

  defp traced(name), do: %Event{type: "plan.traced", payload: %{segments: [%{id: "p1", name: name, where: "the runner", exists: "no", owner: "c1"}]}}
  defp written, do: %Event{type: "plan.written", payload: %{}}

  test "the trace the plan was published with is the newest before its newest version" do
    assert [%{name: "Second"}] = PlanTrace.published_segments([traced("First"), traced("Second"), written(), traced("A draft's")])
    assert [%{name: "First"}] = PlanTrace.published_segments([traced("First"), written(), written()])
    assert PlanTrace.published_segments([traced("A draft's")]) == []
    assert PlanTrace.published_segments([written()]) == []
  end

  test "the section lists each segment and who makes it, and is empty with none" do
    segment = %{id: "p1", name: "The key", where: "the runner", exists: "no", owner: "c1"}
    section = PlanTrace.section([segment, %{"name" => "The page", "where" => "the app", "exists" => "yes"}])
    assert section =~ "- The key (the runner): existed: no; made by: c1\n- The page (the app): existed: yes; made by: nobody"
    assert PlanTrace.section([]) == ""
  end

  test "a ticket whose events cannot be read has no section" do
    assert PlanTrace.prompt_section(nil) == ""
  end
end
