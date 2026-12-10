defmodule SymphonyElixir.TicketEventsTest do
  use SymphonyElixir.TestSupport

  alias SymphonyElixir.TicketEvents
  alias SymphonyElixir.TicketEvents.{Event, Summary}
  alias SymphonyElixirWeb.ObservabilityPubSub

  @repo_key "repo-a"
  @issue_id "issue-1"
  @at ~U[2026-10-20 10:00:00.000000Z]

  setup do
    :ok = RunStore.clear()
  end

  describe "attach_artifacts/2" do
    test "puts files on an event the ticket holds, once each, and tells the live channel; nothing else changes" do
      {:ok, event} = TicketEvents.record(@repo_key, @issue_id, "note", %{text: "x"}, artifacts: ["a1"])
      {:ok, other} = TicketEvents.record(@repo_key, @issue_id, "note", %{text: "y"})
      :ok = ObservabilityPubSub.subscribe_ticket_events()

      assert :ok = TicketEvents.attach_artifacts(event, ["a1", "a2"])
      event_id = event.id
      assert_receive {:ticket_event, %{event_id: ^event_id}}

      assert [%{seq: 1, artifacts: ["a1", "a2"], payload: %{text: "x"}}, %{artifacts: []}] = TicketEvents.query(@issue_id) |> Enum.sort_by(& &1.seq)
      assert :ok = RunStore.attach_ticket_event_artifacts(@issue_id, 99, ["a3"])
      assert other.seq == 2
    end
  end

  describe "record/5" do
    test "a second verdict with the same idempotency key returns the first event and writes nothing" do
      payload = %{kind: "qa", outcome: "pass", head: "abc"}

      assert {:ok, first} = TicketEvents.record(@repo_key, @issue_id, "verdict.recorded", payload, idempotency: "verdict:qa:abc")
      assert {:ok, ^first} = TicketEvents.record(@repo_key, @issue_id, "verdict.recorded", payload, idempotency: "verdict:qa:abc")

      assert [^first] = TicketEvents.query(@issue_id)
      assert first.seq == 1
      assert first.idempotency == "verdict:qa:abc"
      assert RunStore.get_ticket_state(@issue_id).event_seq == 1
    end

    test "the same key on another ticket is another event" do
      assert {:ok, %{seq: 1}} = TicketEvents.record(@repo_key, @issue_id, "note", %{text: "x"}, idempotency: "k")
      assert {:ok, %{seq: 1, issue_id: "issue-2"}} = TicketEvents.record(@repo_key, "issue-2", "note", %{text: "x"}, idempotency: "k")
    end

    test "a type's rule derives the key when the writer passes none" do
      payload = %{run_id: "run-1", run_kind: "qa"}

      assert {:ok, started} = TicketEvents.record(@repo_key, @issue_id, "run.started", payload)
      assert {:ok, ^started} = TicketEvents.record(@repo_key, @issue_id, "run.started", payload)
      assert started.idempotency == "run.started:run-1"
      assert length(TicketEvents.query(@issue_id)) == 1
    end

    test "builds the event from its options" do
      assert {:ok, event} =
               TicketEvents.record(@repo_key, @issue_id, "evidence", %{"caption" => "After"},
                 actor: {:agent, "run-7", :qa},
                 phase: "QA",
                 head_sha: "abc123",
                 parent: "01PARENT",
                 supersedes: " ",
                 artifacts: ["artifact-1"],
                 at: @at
               )

      assert %Event{
               repo_key: @repo_key,
               issue_id: @issue_id,
               type: "evidence",
               phase: "QA",
               actor: %{kind: :agent, run_id: "run-7", run_kind: "qa"},
               run_id: "run-7",
               head_sha: "abc123",
               parent: "01PARENT",
               supersedes: nil,
               idempotency: nil,
               payload: %{caption: "After"},
               summary: %{title: "Evidence recorded with 1 file", detail: "After"},
               artifacts: ["artifact-1"],
               at: @at,
               seq: 1
             } = event

      assert String.length(event.id) == 26
      assert [^event] = RunStore.list_ticket_events(@issue_id, [])
    end

    test "defaults to the machine, now, and the phase the ticket's record holds" do
      :ok = RunStore.put_ticket_state(%{repo_key: @repo_key, issue_id: @issue_id, phase: "Code Review"})

      assert {:ok, event} = TicketEvents.record(@repo_key, @issue_id, "phase.entered", %{to: "QA", from: "Code Review"}, run_id: "run-2")

      assert event.actor == %{kind: :machine}
      assert event.phase == "Code Review"
      assert event.run_id == "run-2"
      assert DateTime.diff(DateTime.utc_now(), event.at) < 60
      assert %{phase: "Code Review", event_seq: 1} = RunStore.get_ticket_state(@issue_id)
    end

    test "a recorded QA finding carries the summary Symphony renders, and reads back with it" do
      payload = %{
        class: "content clipped",
        viewport: "laptop (1440×900)",
        step: "Activity with a job open",
        severity: "major",
        description: "The job row is cut\nat the right edge"
      }

      assert {:ok, event} = TicketEvents.record(@repo_key, @issue_id, "finding.recorded", payload, actor: {:agent, "run-4", "qa"}, at: @at)

      summary = %{
        title: "QA found content clipped at laptop (1440×900): Activity with a job open",
        detail: "The job row is cut at the right edge"
      }

      assert event.summary == summary
      assert [%Event{summary: ^summary}] = TicketEvents.query(@issue_id)
    end

    test "a legacy event of a type the renderer does not know reads back with its type as the title" do
      legacy = %Event{id: "01LEGACY", repo_key: @repo_key, issue_id: @issue_id, at: @at, type: "legacy.signal"}
      assert {:ok, _event} = RunStore.append_ticket_event(legacy)

      assert [%Event{type: "legacy.signal", summary: nil} = event] = TicketEvents.query(@issue_id)
      assert Summary.render(event) == %{title: "legacy.signal", detail: nil}
    end

    test "records a person's answer" do
      assert {:ok, %{actor: %{kind: :person, name: "Tony"}}} =
               TicketEvents.record(@repo_key, @issue_id, "decision.recorded", %{answer: "Ship it"}, actor: {:person, "Tony"})

      assert {:ok, %{actor: %{kind: :person, name: "Tony"}}} =
               TicketEvents.record(@repo_key, @issue_id, "person.action", %{action: "stop"}, actor: %{kind: "person", name: "Tony"})
    end

    test "rejects an unknown type, an invalid payload, a writer outside the type's and a bad option" do
      assert {:error, {:unknown_type, "nope"}} = TicketEvents.record(@repo_key, @issue_id, "nope", %{})
      assert {:error, {:invalid_payload, [:kind]}} = TicketEvents.record(@repo_key, @issue_id, "hold.set", %{kind: "needs_decision"})

      assert {:error, {:not_allowed, _reason}} =
               TicketEvents.record(@repo_key, @issue_id, "verdict.recorded", %{kind: "qa", outcome: "pass"}, actor: {:agent, "run-1", "qa"})

      assert {:error, {:invalid_actor, {:agent, "run-1", nil}}} =
               TicketEvents.record(@repo_key, @issue_id, "note", %{text: "x"}, actor: {:agent, "run-1", nil})

      assert {:error, {:invalid_option, :run_id}} = TicketEvents.record(@repo_key, @issue_id, "note", %{text: "x"}, run_id: 7)
      assert {:error, {:invalid_option, :artifacts}} = TicketEvents.record(@repo_key, @issue_id, "note", %{text: "x"}, artifacts: [""])
      assert {:error, {:invalid_option, :artifacts}} = TicketEvents.record(@repo_key, @issue_id, "note", %{text: "x"}, artifacts: "a")
      assert {:error, {:invalid_option, :at}} = TicketEvents.record(@repo_key, @issue_id, "note", %{text: "x"}, at: "now")
      assert {:error, :invalid_repo_key} = TicketEvents.record(" ", @issue_id, "note", %{text: "x"})
      assert {:error, :invalid_ticket_event} = TicketEvents.record(@repo_key, nil, "note", %{text: "x"})

      assert TicketEvents.query(@issue_id) == []
    end
  end

  describe "record/5's notice" do
    defmodule FailingPubSubAdapter do
      def broadcast(_adapter_name, _topic, _message, _dispatcher), do: {:error, :forced_failure}
    end

    setup do
      :ok = ObservabilityPubSub.subscribe_ticket_events()
    end

    test "a written event sends its notice, with the ticket's identifier when its record knows it" do
      :ok = RunStore.put_ticket_state(%{repo_key: @repo_key, issue_id: @issue_id, issue_identifier: "TP-1"})

      assert {:ok, event} = TicketEvents.record(@repo_key, @issue_id, "note", %{text: "x"}, at: @at)

      assert_receive {:ticket_event, notice}

      assert notice == %{
               repo_key: @repo_key,
               issue_id: @issue_id,
               issue_identifier: "TP-1",
               event_id: event.id,
               type: "note",
               at: @at
             }

      assert {:ok, _event} = TicketEvents.record(@repo_key, "issue-2", "note", %{text: "y"})
      assert_receive {:ticket_event, %{issue_id: "issue-2", issue_identifier: nil}}
    end

    test "a duplicate or a refused write sends no notice" do
      assert {:ok, _first} = TicketEvents.record(@repo_key, @issue_id, "note", %{text: "x"}, idempotency: "k")
      assert_receive {:ticket_event, %{issue_id: @issue_id}}

      assert {:ok, _first} = TicketEvents.record(@repo_key, @issue_id, "note", %{text: "x"}, idempotency: "k")
      assert {:error, {:unknown_type, "nope"}} = TicketEvents.record(@repo_key, @issue_id, "nope", %{})
      assert {:error, :invalid_repo_key} = TicketEvents.record(" ", @issue_id, "note", %{text: "x"})

      refute_receive {:ticket_event, _notice}, 100
    end

    test "a broadcast that fails is logged and does not fail the write" do
      {:ok, original_meta} = Registry.meta(SymphonyElixir.PubSub, :pubsub)
      on_exit(fn -> :ok = Registry.put_meta(SymphonyElixir.PubSub, :pubsub, original_meta) end)
      failing_meta = original_meta |> put_elem(0, FailingPubSubAdapter) |> put_elem(1, :failing_adapter)
      :ok = Registry.put_meta(SymphonyElixir.PubSub, :pubsub, failing_meta)

      log =
        capture_log(fn ->
          assert {:ok, event} = TicketEvents.record(@repo_key, @issue_id, "note", %{text: "x"})
          assert [^event] = TicketEvents.query(@issue_id)
        end)

      assert log =~ "failed to broadcast ticket event: :forced_failure"
      refute_received {:ticket_event, _notice}
    end
  end

  describe "query/3" do
    test "a decision request is open until a decision recorded names it" do
      assert {:ok, request} = TicketEvents.record(@repo_key, @issue_id, "decision.requested", %{question: "Ship it?", title: "Ship"})
      assert {:ok, _note} = TicketEvents.record(@repo_key, @issue_id, "note", %{text: "waiting"})

      assert [^request] = TicketEvents.query(@issue_id, open_decisions: true)

      assert {:ok, _ruling} =
               TicketEvents.record(@repo_key, @issue_id, "decision.recorded", %{answer: "No", key: "ruling-c9"}, actor: {:person, "Tony"})

      assert [^request] = TicketEvents.query(@issue_id, open_decisions: true)

      assert {:ok, _answer} =
               TicketEvents.record(@repo_key, @issue_id, "decision.recorded", %{answer: "Yes", key: "c1", request: request.id}, actor: {:person, "Tony"})

      assert TicketEvents.query(@issue_id, open_decisions: true) == []
    end

    test "a Question's request is open until its answer or withdrawal, or a decision recorded, names it" do
      asked = fn id -> TicketEvents.record(@repo_key, @issue_id, "question.asked", %{question_id: id, title: "Ship #{id}", question: "Ship #{id}?"}) end
      assert {:ok, answered} = asked.("q-1")
      assert {:ok, withdrawn} = asked.("q-2")
      assert {:ok, recorded} = asked.("q-3")
      assert {:ok, open} = asked.("q-4")
      assert {:ok, legacy} = TicketEvents.record(@repo_key, @issue_id, "decision.requested", %{question: "Legacy?"})

      assert [^answered, ^withdrawn, ^recorded, ^open, ^legacy] = TicketEvents.query(@issue_id, open_decisions: true)

      assert {:ok, _answer} = TicketEvents.record(@repo_key, @issue_id, "question.answered", %{question_id: "q-1", answer: "Yes"})
      assert {:ok, _withdrawal} = TicketEvents.record(@repo_key, @issue_id, "question.withdrawn", %{question_id: "q-2", reason: "Not needed"})

      assert {:ok, _decision} =
               TicketEvents.record(@repo_key, @issue_id, "decision.recorded", %{answer: "Yes", key: "c3", request: recorded.id}, actor: {:person, "Tony"})

      assert [^open, ^legacy] = TicketEvents.query(@issue_id, open_decisions: true)

      # The Director takes the first answer back: that question is open again until it is answered again.
      assert {:ok, _reopen} = TicketEvents.record(@repo_key, @issue_id, "question.reopened", %{question_id: "q-1"}, idempotency: "reopen-1")
      assert [^answered, ^open, ^legacy] = TicketEvents.query(@issue_id, open_decisions: true)
      assert {:ok, _again} = TicketEvents.record(@repo_key, @issue_id, "question.answered", %{question_id: "q-1", answer: "No"}, idempotency: "again-1")
      assert [^open, ^legacy] = TicketEvents.query(@issue_id, open_decisions: true)
    end

    test "a withdrawal closes a decision request too" do
      assert {:ok, request} = TicketEvents.record(@repo_key, @issue_id, "decision.requested", %{question: "Q?"}, actor: {:agent, nil, "implementation"})
      assert {:ok, _} = TicketEvents.record(@repo_key, @issue_id, "decision.withdrawn", %{title: "Q", request: request.id})

      assert TicketEvents.query(@issue_id, open_decisions: true) == []
    end

    test "a finding stays listed until QA confirms its resolution, and is listed again once reopened" do
      qa = {:agent, "run-qa", "qa"}
      finding = %{class: "unclassified", severity: "high", description: "Clipped label."}

      assert {:ok, finding} = TicketEvents.record(@repo_key, @issue_id, "finding.recorded", finding, actor: qa)
      assert {:ok, request} = TicketEvents.record(@repo_key, @issue_id, "decision.requested", %{question: "Q?"})
      assert [^finding] = TicketEvents.query(@issue_id, open_findings: true)

      assert {:ok, resolution} =
               TicketEvents.record(@repo_key, @issue_id, "finding.resolved", %{finding_id: finding.id, how: "Widened it"}, actor: {:agent, "run-rw", "rework"}, head_sha: "abc")

      assert [^finding] = TicketEvents.query(@issue_id, open_findings: true)

      assert {:ok, _reopen} =
               TicketEvents.record(@repo_key, @issue_id, "verdict.recorded", %{kind: "qa", outcome: "fail"}, supersedes: resolution.id)

      assert [^finding] = TicketEvents.query(@issue_id, open_findings: true)
      assert [^finding, ^request] = TicketEvents.query(@issue_id, open_findings: true, open_decisions: true)
      assert [^finding] = TicketEvents.query(@issue_id, open_findings: true, open_decisions: true, limit: 0)

      assert {:ok, again} =
               TicketEvents.record(@repo_key, @issue_id, "finding.resolved", %{finding_id: finding.id, how: "Wrapped it"}, actor: {:agent, "run-rw2", "rework"}, head_sha: "def")

      assert {:ok, _confirmed} = TicketEvents.record(@repo_key, @issue_id, "finding.confirmed", %{finding_id: finding.id, resolution: again.id, head: "def"})
      assert TicketEvents.query(@issue_id, open_findings: true) == []
      assert [^request] = TicketEvents.query(@issue_id, open_findings: true, open_decisions: true)
    end

    test "filters by types, run and since (exclusive), oldest first" do
      record_at = fn type, payload, at, opts -> TicketEvents.record(@repo_key, @issue_id, type, payload, [at: at] ++ opts) end

      assert {:ok, second} = record_at.("note", %{text: "second"}, DateTime.add(@at, 2), run_id: "run-1")
      assert {:ok, first} = record_at.("note", %{text: "first"}, @at, [])
      assert {:ok, third} = record_at.("phase.entered", %{to: "QA"}, DateTime.add(@at, 3), run_id: "run-1")

      assert [^first, ^second, ^third] = TicketEvents.query(@issue_id)
      assert [^first, ^second] = TicketEvents.query(@issue_id, types: ["note"])
      assert [^third] = TicketEvents.query(@issue_id, types: "phase.entered")
      assert [^second, ^third] = TicketEvents.query(@issue_id, run_id: "run-1")
      assert [^third] = TicketEvents.query(@issue_id, since: second.at)
      assert [^second] = TicketEvents.query(@issue_id, types: ["note", "run.started"], run_id: "run-1")
      assert [] = TicketEvents.query(@issue_id, types: [])
      assert [] = TicketEvents.query(@issue_id, types: ["note"], run_id: "run-2")
    end

    test "a read by type or run takes only those rows out of the store, and judges what is open on all of them" do
      {:ok, note} = TicketEvents.record(@repo_key, @issue_id, "note", %{text: "kept"}, run_id: "run-1")
      {:ok, request} = TicketEvents.record(@repo_key, @issue_id, "decision.requested", %{question: "Ship?", options: ["yes", "no"]})

      # A row of another type whose record cannot be read as an event: a read that took it out of
      # the store would fail on it.
      unreadable = {:symphony_run_store_ticket_events, @issue_id, @repo_key, @issue_id, "run-9", "workspace.removed", 99, :not_a_record}
      {:atomic, :ok} = :mnesia.transaction(fn -> :mnesia.write(unreadable) end)

      assert [^note] = TicketEvents.query(@issue_id, types: ["note"])
      assert [^note] = TicketEvents.query(@issue_id, run_id: "run-1")
      assert [^request] = RunStore.list_ticket_events(@issue_id, types: "decision.requested")
      assert {:error, _reason} = TicketEvents.query(@issue_id, types: ["note"], open_decisions: true)
    end

    test "pages by limit, never ending a page inside a group that shares one at" do
      later = DateTime.add(@at, 1)

      events =
        for {at, n} <- [{@at, 1}, {later, 2}, {later, 3}, {later, 4}, {DateTime.add(@at, 2), 5}] do
          {:ok, event} = TicketEvents.record(@repo_key, @issue_id, "note", %{text: "n#{n}"}, at: at)
          event
        end

      [e1, e2, e3, e4, e5] = events

      assert [^e1, ^e2, ^e3, ^e4] = TicketEvents.query(@issue_id, limit: 2)
      assert [^e5] = TicketEvents.query(@issue_id, limit: 2, since: e4.at)
      assert [^e1] = TicketEvents.query(@issue_id, limit: -3)
      assert ^events = TicketEvents.query(@issue_id, limit: :all)
    end

    test "after_seq: reads in the order the events were written, after that seq, whatever their at (SY-15)" do
      record_at = fn text, at -> TicketEvents.record(@repo_key, @issue_id, "note", %{text: text}, at: at) end

      assert {:ok, e1} = record_at.("first", DateTime.add(@at, 5))
      assert {:ok, e2} = record_at.("same at", DateTime.add(@at, 5))
      assert {:ok, e3} = record_at.("earlier at", @at)

      assert [^e1, ^e2, ^e3] = TicketEvents.query(@issue_id, after_seq: 0)
      assert [^e1, ^e2] = TicketEvents.query(@issue_id, after_seq: 0, limit: 2)
      assert [^e2, ^e3] = TicketEvents.query(@issue_id, after_seq: e1.seq, limit: :all)
      assert [] = TicketEvents.query(@issue_id, after_seq: e3.seq)
      # Without it, `at` orders: the earlier `at` comes first.
      assert [^e3, ^e1, ^e2] = TicketEvents.query(@issue_id)
    end

    test "stream/1 names each subject's own stream, apart from every ticket's" do
      assert {nil, "symphony"} = TicketEvents.stream(:symphony)
      assert {nil, "infrastructure"} = TicketEvents.stream(:infrastructure)
      assert {"repo", "repository"} = TicketEvents.stream({:repository, "repo"})
    end

    test "returns at most 50 by default and 200 at most, and every event with limit: :all" do
      for n <- 1..201 do
        assert {:ok, _} = TicketEvents.record(@repo_key, @issue_id, "note", %{text: "n#{n}"}, at: DateTime.add(@at, n))
      end

      assert length(TicketEvents.query(@issue_id)) == 50
      assert length(TicketEvents.query(@issue_id, limit: 500)) == 200
      assert length(TicketEvents.query(@issue_id, limit: :all)) == 201
      assert length(TicketEvents.query(@issue_id, limit: "many")) == 50
    end

    test "passes a store error through" do
      assert TicketEvents.query(nil) == {:error, :invalid_issue_id}
    end
  end

  describe "a finding's life" do
    @qa {:agent, "run-qa", "qa"}
    @rework {:agent, "run-rw", "rework"}

    defp found!(fields \\ %{}, opts \\ []) do
      payload = Map.merge(%{class: "clipped", severity: "major", description: "The row is cut off.", step: "Step 2"}, fields)
      {:ok, event} = TicketEvents.record(@repo_key, @issue_id, "finding.recorded", payload, [actor: @qa] ++ opts)
      event
    end

    defp resolve(id, opts \\ [head_sha: "abc1234"]),
      do: TicketEvents.record(@repo_key, @issue_id, "finding.resolved", %{finding_id: id, how: "Let it wrap"}, [actor: @rework] ++ opts)

    defp states, do: @issue_id |> RunStore.list_ticket_events([]) |> TicketEvents.findings() |> Enum.map(&{&1.finding.id, &1.state})

    test "a resolution carries the head it is recorded on, and resolves the finding awaiting QA" do
      finding = found!()
      assert [{_id, :open}] = states()

      assert {:ok, resolution} = resolve(finding.id)
      assert resolution.payload.head == "abc1234"
      assert resolution.summary == %{title: "Finding marked resolved", detail: "Let it wrap · on abc1234"}
      assert [{_id, :resolved}] = states()

      # A head the payload names is kept over the one it is recorded on.
      other = found!()

      assert {:ok, %{payload: %{head: "fff0000"}}} =
               TicketEvents.record(@repo_key, @issue_id, "finding.resolved", %{finding_id: other.id, how: "x", head: "fff0000"}, actor: @rework, head_sha: "abc1234")
    end

    test "resolving an unknown finding, an already resolved one or one with no head is refused with the reason, and writes nothing" do
      finding = found!()
      {:ok, note} = TicketEvents.record(@repo_key, @issue_id, "note", %{text: "not a finding"})

      assert {:error, {:unknown_finding, "01NOPE"}} = resolve("01NOPE")
      assert {:error, {:unknown_finding, id}} = resolve(note.id)
      assert id == note.id
      assert {:error, {:no_head, _id}} = resolve(finding.id, [])

      assert {:ok, resolution} = resolve(finding.id)
      resolution_id = resolution.id
      assert {:error, {:finding_already_resolved, _id, ^resolution_id}} = resolve(finding.id)

      {:ok, _confirmed} = TicketEvents.record(@repo_key, @issue_id, "finding.confirmed", %{finding_id: finding.id, resolution: resolution.id, head: "abc1234"})
      assert {:error, {:finding_already_resolved, _id, ^resolution_id}} = resolve(finding.id)

      assert ["finding.recorded", "note", "finding.resolved", "finding.confirmed"] = Enum.map(TicketEvents.query(@issue_id), & &1.type)
    end

    test "the same resolution recorded again with its idempotency key is the no-op, not a refusal" do
      finding = found!()
      assert {:ok, first} = resolve(finding.id, head_sha: "abc1234", idempotency: "fix-1")
      assert {:ok, ^first} = resolve(finding.id, head_sha: "abc1234", idempotency: "fix-1")
    end

    test "a later finding.recorded superseding the resolution reopens the finding, and the finding can be resolved again" do
      finding = found!()
      {:ok, resolution} = resolve(finding.id)

      reopen = found!(%{description: "Still cut off."}, supersedes: resolution.id)
      assert reopen.summary.title == "QA reopened clipped: Step 2"

      assert [%{finding: ^finding, state: :reopened, reopened_by: ^reopen, superseded: ^resolution, resolution: nil}] =
               @issue_id |> RunStore.list_ticket_events([]) |> TicketEvents.findings()

      # The reopening is the same finding seen again, not a second one.
      assert [^finding] = TicketEvents.query(@issue_id, open_findings: true)
      assert {:error, {:unknown_finding, _id}} = resolve(reopen.id)
      assert {:ok, _again} = resolve(finding.id, head_sha: "def5678")
      assert [{_id, :resolved}] = states()
    end

    test "a confirmed finding is reopened by an event superseding its resolution; a confirmation naming another resolution changes nothing" do
      finding = found!()
      {:ok, resolution} = resolve(finding.id)

      {:ok, _stale} = TicketEvents.record(@repo_key, @issue_id, "finding.confirmed", %{finding_id: finding.id, resolution: "01OTHER", head: "abc1234"})
      {:ok, _unknown} = TicketEvents.record(@repo_key, @issue_id, "finding.confirmed", %{finding_id: "01NOPE", resolution: "01ELSE", head: "abc1234"})
      assert [{_id, :resolved}] = states()

      {:ok, confirmed} = TicketEvents.record(@repo_key, @issue_id, "finding.confirmed", %{finding_id: finding.id, resolution: resolution.id, head: "abc1234"})
      assert confirmed.summary == %{title: "QA confirmed a finding fixed", detail: "on abc1234"}
      assert [{_id, :confirmed}] = states()
      assert TicketEvents.query(@issue_id, open_findings: true) == []

      _reopen = found!(%{}, supersedes: resolution.id)
      assert [{_id, :reopened}] = states()

      # A supersedes naming no standing resolution is a finding of its own.
      _other = found!(%{}, supersedes: "01NOPE")
      assert [{_id, :reopened}, {_other_id, :open}] = states()
    end

    test "findings/1 ignores a resolution of a finding the stream does not hold, or one already resolved" do
      {:ok, finding} = TicketEvents.build(@repo_key, @issue_id, "finding.recorded", %{class: "c", severity: "s", description: "d"}, actor: @qa)
      {:ok, stray} = TicketEvents.build(@repo_key, @issue_id, "finding.resolved", %{finding_id: "01NOPE", how: "x"}, actor: @rework)
      {:ok, first} = TicketEvents.build(@repo_key, @issue_id, "finding.resolved", %{finding_id: finding.id, how: "x"}, actor: @rework)
      {:ok, second} = TicketEvents.build(@repo_key, @issue_id, "finding.resolved", %{finding_id: finding.id, how: "y"}, actor: @rework)

      assert [%{state: :resolved, resolution: ^first}] = TicketEvents.findings([finding, stray, first, second])
    end
  end

  describe "Event" do
    test "normalize/1 reads a stored record into its expected shape" do
      event =
        Event.normalize(%{
          id: " 01ID ",
          seq: -1,
          at: "yesterday",
          type: "note",
          actor: %{kind: "agent", run_id: " ", run_kind: :qa},
          payload: :junk,
          summary: %{title: "Title", detail: " "},
          artifacts: ["a1", "", 3]
        })

      assert %Event{
               id: "01ID",
               seq: nil,
               at: nil,
               actor: %{kind: :agent, run_id: nil, run_kind: "qa"},
               payload: %{},
               summary: %{title: "Title", detail: nil},
               artifacts: ["a1"]
             } = event

      assert Event.normalize(event) == event

      assert %Event{actor: %{kind: :machine}, summary: nil, artifacts: []} =
               Event.normalize(%{actor: :bad, summary: "x", artifacts: "x"})

      assert %Event{actor: %{kind: :machine}} = Event.normalize(%{actor: %{kind: "machine"}})
    end

    test "normalize_actor/1 reads each actor form" do
      assert Event.normalize_actor(:machine) == %{kind: :machine}
      assert Event.normalize_actor(%{kind: :machine}) == %{kind: :machine}
      assert Event.normalize_actor({:agent, "run-1", "qa"}) == %{kind: :agent, run_id: "run-1", run_kind: "qa"}
      assert Event.normalize_actor(%{kind: :agent, run_kind: " "}) == nil
      assert Event.normalize_actor({:person, " Tony "}) == %{kind: :person, name: "Tony"}
      assert Event.normalize_actor(%{kind: :person, name: ""}) == nil
      assert Event.normalize_actor(%{kind: :robot}) == nil
      assert Event.actor_kind(%{kind: :person, name: "Tony"}) == :person
    end

    test "ulid/1 is 26 Crockford base32 characters that sort by time" do
      earlier = Event.ulid(@at)
      later = Event.ulid(DateTime.add(@at, 1, :millisecond))

      assert earlier =~ ~r/\A[0-9A-HJKMNP-TV-Z]{26}\z/
      assert earlier < later
      assert String.slice(Event.ulid(@at), 0, 10) == String.slice(earlier, 0, 10)
      assert String.starts_with?(Event.ulid(~U[1960-01-01 00:00:00Z]), "0000000000")
    end
  end
end
