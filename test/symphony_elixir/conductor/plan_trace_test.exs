defmodule SymphonyElixir.Conductor.PlanTraceTest do
  use SymphonyElixir.TestSupport

  alias SymphonyElixir.Conductor.PlanTrace
  alias SymphonyElixir.{DecisionRequest, TraceRecord}
  alias SymphonyElixir.TicketEvents.Event

  @go_on "Go on with this plan"
  @trace_again "Trace again"
  @try_again "Try again"

  # The record of a ticket is written as a list, oldest first: each entry is one minute after the
  # one before. A draft's turn began half a minute before its event, or `began` minutes into the list.
  defp events(entries) do
    for {entry, minute} <- Enum.with_index(entries), event = event(entry, minute) do
      drafted = entries |> Enum.take(minute) |> Enum.with_index() |> Enum.filter(&match?({:draft, _minute}, &1)) |> List.last()
      if event.type == "plan.traced" and drafted, do: put_in(event.payload.draft_id, "e#{elem(drafted, 1)}"), else: event
    end
  end

  defp at(minute), do: DateTime.add(~U[2026-12-10 10:00:00Z], round(minute * 60), :second)

  defp event(:ask, minute), do: event("ask.recorded", %{text: "Keep the filter.", source: "linear"}, minute)
  defp event(:message, minute), do: event("message.sent", %{text: "Only the list."}, minute)
  defp event(:draft, minute), do: draft(minute, minute - 0.5)
  defp event({:draft, began: began}, minute), do: draft(minute, began)
  defp event({:trace, majors}, minute), do: trace(minute, majors, [])
  defp event({:trace, majors, earlier}, minute), do: trace(minute, majors, earlier)
  defp event({:trace_read, majors}, minute), do: %{trace(minute, majors, []) | type: "plan.trace_read"}
  defp event({:refused, draft_minute}, minute), do: event("plan.publish_refused", %{draft_id: "e#{draft_minute}", reason: "its split leaves out MT-2"}, minute)
  defp event(:failed, minute), do: %{event("note", %{text: "Grooming did not finish: the turn failed.", status: true}, minute) | idempotency: "grooming.try:#{minute}"}
  defp event(:main_run, minute), do: %{event("note", %{text: "The workflow failed again."}, minute) | idempotency: "main_run:#{minute}:1:failed"}
  defp event(:plan, minute), do: event("plan.written", %{}, minute)
  # A trace that leaves `majors` major gaps, the last of them one only the Director can settle.
  defp event({:trace_for_director, majors}, minute), do: update_in(trace(minute, majors, []).payload.gaps, &List.update_at(&1, -1, fn gap -> %{gap | needs_director: true} end))
  # An answer is on the question, not the list: it only takes the minute.
  defp event(:answer, _minute), do: nil

  defp event(type, payload, minute), do: %Event{id: "e#{minute}", issue_id: "issue-1", type: type, payload: payload, at: at(minute), seq: minute}

  defp draft(minute, began), do: event("plan.drafted", %{summary: "It keeps the filter.", checks: [], began_at: DateTime.to_iso8601(at(began))}, minute)

  defp trace(minute, majors, earlier) do
    gaps = for number <- 1..majors//1, do: gap("g#{number}")
    payload = %{draft_id: nil, segments: [segment()], gaps: gaps, earlier: for({id, state} <- earlier, do: Map.merge(gap(id), %{state: state, proof: "read"}))}
    event("plan.traced", payload, minute)
  end

  defp segment, do: %{id: "p1", name: "The list", where: "app", exists: "yes", evidence: "read", owner: "c1", tested_by: "a test"}
  defp gap(id, severity \\ "major"), do: %{id: id, segment: "p1", missing: "Nothing stores it.", would_cause: "A lost filter.", suggested_fix: "Store it.", severity: severity, needs_director: false}

  defp question(state, opts \\ []) do
    label = opts[:picked]
    labels = [@go_on, @trace_again, @try_again]
    number = label && Enum.find_index(labels, &(&1 == label)) + 1

    %{
      id: "q1",
      state: state,
      asked_by: %{kind: :run, name: "Conductor", run_id: Keyword.get_lazy(opts, :run_id, &PlanTrace.asker/0)},
      options: for(label <- labels, do: %{label: label}),
      answer: if(state == :answered, do: %{text: label || "Keep the sort too.", option: number, at: at(opts[:at])})
    }
  end

  defp answered(label, minute), do: question(:answered, picked: label, at: minute)
  defp own_words(minute), do: question(:answered, at: minute)
  defp next(entries, questions \\ []), do: entries |> events() |> PlanTrace.next_step(questions)

  describe "the next step" do
    test "waits while the loop's question is open, whatever else the record holds" do
      assert next([:ask, :draft, {:trace, 0}], [question(:open)]) == :wait
      assert next([:failed, :failed], [question(:open)]) == :wait
      # A question of Grooming's own, or of another asker, is not the loop's.
      assert next([:ask], [question(:open, run_id: "conductor-1")]) == :draft
    end

    test "asks after two steps failed, counted since the last one that worked or the last answer" do
      assert next([:ask, :failed]) == :draft
      assert next([:ask, :failed, :failed]) == {:ask, :failing}
      assert next([:ask, :failed, :draft, :failed]) == :trace
      assert next([:ask, :draft, :failed, {:trace, 1}, :failed]) == :draft
      assert next([:ask, :draft, :failed, :failed]) == {:ask, :failing}
      assert next([:ask, :failed, :failed, :answer], [answered(@try_again, 3)]) == :draft
      assert next([:ask, :failed, :failed, :answer, :failed], [answered(@try_again, 3)]) == :draft
      assert next([:ask, :failed, :failed, :answer, :failed, :failed], [answered(@try_again, 3)]) == {:ask, :failing}
      # An answer to any question on the ticket is one.
      assert next([:ask, :failed, :answer, :failed], [question(:answered, at: 2, run_id: "conductor-1")]) == :draft
    end

    test "asks after two drafts were refused since the last answer" do
      assert next([:draft, {:trace, 0}, {:refused, 0}]) == :draft
      assert next([:draft, {:trace, 0}, {:refused, 0}, :draft, {:trace, 0}, {:refused, 3}]) == {:ask, :failing}
      twice = [:draft, {:trace, 0}, {:refused, 0}, :draft, {:trace, 0}, {:refused, 3}]
      assert next(twice ++ [:answer], [answered(@try_again, 6)]) == :draft
    end

    test "drafts when there is none, and again when what it rests on changed after its turn began" do
      assert next([]) == :draft
      assert next([:ask]) == :draft
      assert next([:ask, :draft]) == :trace
      assert next([:ask, :draft, :message]) == :draft
      assert next([:ask, :draft, {:trace, 0}, :ask]) == :draft
      # The message came while the draft was being written: the turn may not have read it.
      assert next([:ask, :message, {:draft, began: 0.5}]) == :draft
      assert next([:ask, :message, {:draft, began: 1.5}]) == :trace
      assert next([:ask, :draft, {:trace, 1}, :answer], [own_words(3)]) == :draft
      # An own-words answer older than the draft's turn was read.
      assert next([:ask, :answer, :draft], [own_words(1)]) == :trace
    end

    test "publishes what the Director went on with, and asks, messages and words older than that count no more" do
      assert next([:ask, :draft, {:trace, 3}, :answer], [answered(@go_on, 3)]) == :publish
      assert next([:ask, :draft, :message, :failed, :failed, :answer], [answered(@go_on, 5)]) == :publish
      assert next([:ask, :draft, {:trace, 3}, :answer, :message], [answered(@go_on, 3)]) == :draft
      # It was said of an older draft.
      assert next([:ask, :answer, :draft, {:trace, 1}], [answered(@go_on, 1)]) == :draft
      # A refused publish wins over it.
      assert next([:ask, :draft, {:trace, 3}, :answer, {:refused, 1}], [answered(@go_on, 3)]) == :draft
    end

    test "traces a draft with no trace, and the same one when the Director asked again" do
      assert next([:ask, :draft]) == :trace
      assert next([:ask, :draft, {:trace, 1}, :draft]) == :trace
      assert next([:ask, :draft, {:trace, 1}, :answer], [answered(@trace_again, 3)]) == :trace
    end

    test "a trace that was read and never marked is marked, not made again" do
      unmarked = [:ask, :draft, {:trace, 1}, :draft, {:trace_read, 0}]
      assert next(unmarked) == :mark
      assert %{state: "tracing", round: 2, majors_by_round: [1]} = PlanTrace.view(events(unmarked), [])
      # The trace that was read is a step that worked: its marks have two tries of their own.
      assert next([:ask, :draft, {:trace, 1}, :draft, :failed, {:trace_read, 0}, :failed]) == :mark
      assert next(unmarked ++ [:failed, :failed]) == {:ask, :failing}
      assert next(unmarked ++ [:failed, :failed, :answer], [answered(@try_again, 7)]) == :mark

      assert next(unmarked ++ [{:trace, 0, [{"g1", "closed"}]}]) == :publish
      assert next(unmarked ++ [:message]) == :draft
      assert next(unmarked ++ [:message, :draft]) == :trace
    end

    test "publishes a draft its newest trace left no open major on" do
      assert next([:ask, :draft, {:trace, 0}]) == :publish
      assert next([:ask, :draft, {:trace, 1}, :draft, {:trace, 0, [{"g1", "closed"}]}]) == :publish
      assert next([:ask, :draft, {:trace, 1}, :draft, {:trace, 0, [{"g1", "partly"}]}]) == :draft
      assert next([:ask, :draft, {:trace, 1}, :draft, {:trace, 0, [{"g1", "open"}]}]) == :draft
    end

    test "drafts again while majors are open, and traces that draft while the traces converge" do
      assert next([:draft, {:trace, 7}, :draft, {:trace, 3}]) == :draft
      assert next([:draft, {:trace, 3}, :draft, {:trace, 3}]) == :draft
      assert next([:draft, {:trace, 3}, :draft, {:trace, 3}, :draft]) == :trace
      ones = [:draft, {:trace, 1}, :draft, {:trace, 1}, :draft, {:trace, 1}]
      assert next(ones) == :draft
      assert next(ones ++ [:draft]) == :trace
    end

    # MA-33: three traces left 2, 3 and 3 major gaps, each with a fix the plan could take.
    test "closes the loop when the traces stop converging: one more draft, published with no trace" do
      record = [:ask, :draft, {:trace, 2}, :draft, {:trace, 3}, :draft, {:trace, 3}]
      assert next(record) == :draft
      refute PlanTrace.closing_draft?(events(record), [])

      # The same record gives the same step after a restart, and after a step that failed.
      closed = record ++ [:draft]
      assert next(closed) == :publish
      assert PlanTrace.closing_draft?(events(closed), [])
      assert next(record ++ [:failed]) == :draft

      # One refused by the time it is published is drafted again, and that one closes the loop too.
      assert next(closed ++ [{:refused, 7}]) == :draft
      assert next(closed ++ [{:refused, 7}, :draft]) == :publish
    end

    test "closes the loop after five traces, unless the fifth left no major gap" do
      five = Enum.flat_map([9, 7, 5, 3, 1], &[:draft, {:trace, &1}])
      assert next(five) == :draft
      assert next(five ++ [:draft]) == :publish

      clean = Enum.flat_map([9, 7, 5, 3, 0], &[:draft, {:trace, &1}])
      assert next(clean) == :publish
      # Nothing of a trace is worked into the draft that follows a refusal: it is traced.
      assert next(clean ++ [{:refused, 8}, :draft]) == :trace
    end

    test "asks when the traces stop converging and an open major gap needs the Director" do
      record = [:ask, :draft, {:trace, 2}, :draft, {:trace, 3}, :draft, {:trace_for_director, 3}]
      assert next(record) == {:ask, :not_converging}
      four = Enum.flat_map([9, 7, 5, 3], &[:draft, {:trace, &1}])
      assert next(four ++ [:draft, {:trace_for_director, 1}]) == {:ask, :not_converging}
      # While they converge Grooming answers the gap, or asks about it itself.
      assert next([:ask, :draft, {:trace_for_director, 2}]) == :draft
      # Only the newest trace's gaps count.
      assert next([:ask, :draft, {:trace_for_director, 2}, :draft, {:trace, 3}, :draft, {:trace, 3}]) == :draft

      assert next(record ++ [:answer], [answered(@go_on, 7)]) == :publish
      refute PlanTrace.closing_draft?(events(record ++ [:answer]), [answered(@go_on, 7)])
      assert next(record ++ [:answer], [answered(@trace_again, 7)]) == :trace
      # Any answer starts the counts again.
      assert next(record ++ [:answer], [answered(@try_again, 7)]) == :draft
      assert next(record ++ [:answer, :draft], [own_words(7)]) == :trace
    end

    test "an ask or a message starts the loop afresh, the closing draft's too" do
      record = [:ask, :draft, {:trace, 2}, :draft, {:trace, 3}, :draft, {:trace, 3}]

      for said <- [:ask, :message] do
        assert next(record ++ [:draft, said]) == :draft
        assert next(record ++ [:draft, said, :draft]) == :trace
        assert next(record ++ [:draft, said, :draft, {:trace, 3}, :draft]) == :trace
        # It came before the closing draft's turn began.
        assert next(record ++ [said, :draft]) == :trace
      end
    end

    test "drafts with another run of the red workflow, whose traces are counted from there" do
      assert next([:ask, :draft, {:trace, 0}, :main_run]) == :draft
      assert next([:ask, :main_run, :draft, {:trace, 0}]) == :publish
      four = Enum.flat_map([9, 7, 5, 3], &[:draft, {:trace, &1}])
      assert next(four ++ [:main_run, :draft, {:trace, 2}]) == :draft
      assert next([:ask, :draft, {:trace, 3}, :main_run, :answer], [answered(@go_on, 4)]) == :publish
    end
  end

  # The five answers the reviewer gave on SY-97, a red main's fix ticket. From the second on it found
  # nothing serious: the one segment left was the workflow's next run on main, which the plan stated as a
  # limit. Symphony asked the person after the fifth.
  test "a plan whose only unmade segment is the pipeline's own is published after the trace that says so" do
    [first | later] = "test/fixtures/plan_traces/red_main_rounds.json" |> File.read!() |> Jason.decode!()

    majors = fn answer ->
      assert {:ok, trace} = TraceRecord.parse(answer)
      length(TraceRecord.majors(trace))
    end

    assert majors.(first) >= 3
    assert length(later) == 4
    for answer <- later, do: assert(majors.(answer) == 0)
    closed = [{"g1", "closed"}, {"g2", "closed"}, {"g3", "closed"}]
    assert next([:ask, :draft, {:trace, majors.(first)}, :draft, {:trace, majors.(hd(later)), closed}]) == :publish
  end

  test "traces converge while there are fewer than five and two in a row are not both no better" do
    assert PlanTrace.converging?([])
    assert PlanTrace.converging?([7, 3, 2, 1])
    assert PlanTrace.converging?([3, 4])
    assert PlanTrace.converging?([3, 4, 2])
    refute PlanTrace.converging?([2, 2, 2])
    refute PlanTrace.converging?([5, 4, 3, 2, 1])
  end

  test "the next gap's number follows every gap of the ticket" do
    assert PlanTrace.next_gap([]) == 1
    assert PlanTrace.next_gap(events([:draft, {:trace, 3}, :draft, {:trace, 1}])) == 4
  end

  describe "what the ticket's page shows" do
    test "nothing before the first draft" do
      assert PlanTrace.view(events([:ask, :failed]), []) == nil
    end

    test "the state, the round, the counts, the draft, and the newest trace's segments and open gaps" do
      drafted = PlanTrace.view(events([:ask, :draft]), [])
      assert %{state: "tracing", round: 1, majors_by_round: [], segments: [], gaps: []} = drafted
      assert %{summary: "It keeps the filter.", event_id: "e1"} = drafted.draft
      refute Map.has_key?(drafted.draft, :began_at)

      second = PlanTrace.view(events([:ask, :draft, {:trace, 2}]), [])
      assert %{state: "drafting", round: 2, majors_by_round: [2], gaps: [first, _second]} = second
      assert first == %{id: "g1", segment: "p1", missing: "Nothing stores it.", severity: "major"}
      assert second.segments == [%{id: "p1", name: "The list", where: "app", exists: "yes", owner: "c1", tested_by: "a test"}]

      third = PlanTrace.view(events([:ask, :draft, {:trace, 2}, :draft, {:trace, 1, [{"g1", "open"}, {"g2", "closed"}]}]), [])
      assert %{state: "drafting", round: 3, majors_by_round: [2, 2]} = third
      assert for(gap <- third.gaps, do: gap.id) == ["g1", "g1"]
    end

    test "asking while a question is open or owed, tracing until the traced draft is the plan, then published" do
      assert %{state: "asking", round: 1} = PlanTrace.view(events([:ask, :draft, {:trace, 2}]), [question(:open)])
      assert %{state: "asking", round: 1} = PlanTrace.view(events([:ask, :draft, {:trace, 2}]), [question(:open, run_id: "conductor-1")])
      assert %{state: "asking"} = PlanTrace.view(events([:ask, :draft, :failed, :failed]), [])
      assert %{state: "tracing", round: 1} = PlanTrace.view(events([:ask, :draft, {:trace, 0}]), [])
      assert %{state: "published", round: 1} = PlanTrace.view(events([:ask, :draft, {:trace, 0}, :plan]), [])
    end
  end

  describe "the reviewer's prompts" do
    # What the engine reads of the answer is what the prompt asks for.
    test "name every field of a trace, and of an earlier gap" do
      [trace, earlier] = for file <- ~w(plan_trace_prompt earlier_gaps_prompt), do: File.read!("priv/conductor/#{file}.md")

      for {_key, {:list, {:map, fields}, _max}} <- Keyword.take(TraceRecord.event_fields(), [:segments, :gaps]), {field, _spec} <- fields do
        assert trace =~ ~s("#{field}"), "the trace prompt does not ask for #{field}"
      end

      for field <- ~w(id state proof closed partly open), do: assert(earlier =~ field)
      for prompt <- [trace, earlier], do: assert(prompt =~ "{{facts}}")
    end

    test "tell the reviewer who traces of a round before only through its segments, never its gaps" do
      trace = File.read!("priv/conductor/plan_trace_prompt.md")
      [_before, rounds] = String.split(trace, "- `earlier_round`, sometimes:", parts: 2)
      refute String.replace(rounds, ~r/`earlier_round`|an earlier trace of this plan/, "") =~ ~r/\bround \d|earlier|revis|again since|previous/i
      for words <- ["`flagged`", "re-check only the segments the plan's `changed` fields and checks", ~s("stands": true)], do: assert(trace =~ words)
    end

    test "take a plan that changes a protected path as a gap, unless it says the person must allow it" do
      trace = "priv/conductor/plan_trace_prompt.md" |> File.read!() |> String.split() |> Enum.join(" ")

      for words <- [
            "one of the `protected_paths`' `paths` is a major gap, unless it is in `unlocked`, or the plan names the path and says that the person must allow it first",
            "that way is the `suggested_fix` and `needs_director` is false. When there is none, `needs_director` is true"
          ],
          do: assert(trace =~ words)
    end

    test "walk the map's slice junction by junction, and close an unproved gap only by a proof here or a stated limit" do
      [trace, earlier] = for file <- ~w(plan_trace_prompt earlier_gaps_prompt), do: File.read!("priv/conductor/#{file}.md")

      for words <- [
            "walk the slice: one segment for each of its connections",
            "contract on both sides",
            "A junction you find on the path that the slice lacks is itself a gap",
            "An inference with no stated basis is this gap",
            "Facts about the pipeline itself are nobody's to prove",
            "A plan that names another ticket or an\n  owner to prove it has not closed it"
          ] do
        assert trace =~ words
      end

      assert earlier =~ "names another ticket or an owner to prove it\nleaves the gap `open`"
      assert earlier =~ "A gap about the pipeline itself is `closed`"
    end
  end

  describe "the loop's question" do
    test "is known by the run id it is asked under" do
      assert PlanTrace.loop_question?(%{asked_by: %{run_id: PlanTrace.asker()}})
      refute PlanTrace.loop_question?(%{asked_by: %{run_id: "conductor-1"}})
      refute PlanTrace.loop_question?(%{asked_by: %{run_id: nil}})
      refute PlanTrace.loop_question?(%{})
    end

    test "may always be asked: it says what the gaps are and how many each trace left" do
      question = PlanTrace.question(:not_converging, events([:draft, {:trace, 3}, :draft, {:trace, 3}]))
      assert DecisionRequest.check(question) == :ok
      assert question.question =~ "checked this ticket's plan 2 times"
      assert question.question =~ "3, 3"
      assert question.why =~ "- Nothing stores it."
      assert [%{label: @go_on, recommended: true}, %{label: @trace_again}] = question.options
    end

    test "says what failed, and offers to go on only with a draft there is" do
      none = PlanTrace.question(:failing, events([:ask, :failed, :failed]))
      assert DecisionRequest.check(none) == :ok
      assert none.question =~ "the turn failed"
      assert [%{label: @try_again, recommended: true}, %{action: "cancel"}] = none.options

      some = PlanTrace.question(:failing, events([:ask, :draft, {:trace, 0}, {:refused, 1}]))
      assert DecisionRequest.check(some) == :ok
      assert some.question =~ "its split leaves out MT-2"
      assert [_try, %{label: @go_on}] = some.options

      assert DecisionRequest.check(PlanTrace.question(:failing, [])) == :ok
    end

    test "leads with the gaps only the Director can settle" do
      directors = %{gap("g2") | missing: "Nobody chose the price.", needs_director: true}
      traced = event("plan.traced", %{draft_id: "e0", segments: [], gaps: [gap("g1"), directors], earlier: []}, 1)
      question = PlanTrace.question(:not_converging, [traced])
      assert DecisionRequest.check(question) == :ok
      assert question.question =~ "at least one of which only you can settle"
      assert question.why =~ "- Nobody chose the price.\n- Nothing stores it."
    end

    test "quotes code in plain words" do
      coded = %{gap("g1") | missing: "`lib/app/store.ex` never calls {{write}} on feat/x\n\nand head is 4f2a9c1d7e6b5a4f3e2d1c0b9a8f7e6d5c4b3a21."}
      traced = event("plan.traced", %{draft_id: "e0", segments: [], gaps: [coded, coded], earlier: []}, 1)
      question = PlanTrace.question(:not_converging, [traced])
      assert DecisionRequest.check(question) == :ok
      refute question.why =~ "store.ex"
    end
  end
end
