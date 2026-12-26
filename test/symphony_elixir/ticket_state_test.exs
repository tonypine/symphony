defmodule SymphonyElixir.TicketStateTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.Linear.Issue
  alias SymphonyElixir.PrDecision.Facts
  alias SymphonyElixir.PrWatch.Attempts
  alias SymphonyElixir.TicketEvents.Event
  alias SymphonyElixir.TicketState

  @at ~U[2026-01-02 03:04:05Z]

  describe "new/3" do
    test "builds a normalized record with defaults" do
      assert TicketState.new("repo-a", "issue-1") == %{
               repo_key: "repo-a",
               issue_id: "issue-1",
               issue_identifier: nil,
               references: [%{system: "linear", id: "issue-1", key: nil, url: nil}],
               phase: nil,
               phase_at: nil,
               phase_owner: :external,
               phase_unsettled: nil,
               ci_states: [],
               ci_fix_origin: nil,
               self_heal: nil,
               path_unlocks: [],
               decisions: [],
               pr_watch: nil,
               pull_request: nil,
               event_seq: 0,
               title: nil,
               description: nil,
               shown_description: nil,
               review_brief: nil,
               team: nil,
               project: nil,
               labels: [],
               priority: nil,
               assignee: nil,
               sub_issues: [],
               parent: nil,
               url: nil,
               created_at: nil,
               source_updated_at: nil,
               observed_at: nil,
               observed_from: nil,
               removed_at: nil,
               pending_projection: [],
               not_found_at: nil,
               pause: nil,
               questions: [],
               pause_backfilled_at: nil,
               projected: nil,
               looked: %{},
               sort_key: nil,
               depends_on: [],
               slot_held_since: nil,
               slot_number: nil,
               slot_lent_by: nil,
               legacy_history: nil,
               updated_at: nil
             }
    end

    test "applies the given attributes" do
      record =
        TicketState.new("repo-a", "issue-1", %{
          issue_identifier: "ACME-1",
          phase: "In Progress",
          ci_states: [%{head_sha: "abc", status: "green", updated_at: @at}]
        })

      assert record.issue_identifier == "ACME-1"
      assert record.phase == "In Progress"
      assert [%{head_sha: "abc", status: "green", updated_at: @at}] = record.ci_states
    end
  end

  describe "a ticket's sub-tickets are derived from the records that name it as parent" do
    defp sub(id, identifier, attrs) do
      TicketState.new("repo-a", id, Map.merge(%{issue_identifier: identifier, parent: %{identifier: "ACME-1", title: "Epic"}}, attrs))
    end

    test "sub_tickets/2 gives each one's id, identifier and phase, oldest first, then by identifier, one with no creation time last" do
      records = [
        TicketState.new("repo-a", "epic", %{issue_identifier: "ACME-1", sub_issues: [%{id: "stale", identifier: "ACME-9", state: "Todo"}]}),
        sub("c", "ACME-4", %{phase: "Todo"}),
        sub("b", "ACME-3", %{phase: "Done", created_at: ~U[2026-10-02 00:00:00Z]}),
        sub("a", "ACME-2", %{phase: "In Progress", created_at: ~U[2026-10-01 00:00:00Z]}),
        sub("d", "ACME-5", %{phase: "QA", created_at: ~U[2026-10-02 00:00:00Z]}),
        TicketState.new("repo-b", "other", %{issue_identifier: "ACME-7", phase: "Todo", parent: %{identifier: "ACME-6"}})
      ]

      assert TicketState.sub_tickets(records, "ACME-1") == [
               %{id: "a", identifier: "ACME-2", state: "In Progress"},
               %{id: "b", identifier: "ACME-3", state: "Done"},
               %{id: "d", identifier: "ACME-5", state: "QA"},
               %{id: "c", identifier: "ACME-4", state: "Todo"}
             ]

      # The list an older build stored on the parent's record is read by no one.
      assert TicketState.sub_tickets(records, "ACME-9") == []
      assert TicketState.sub_tickets(records, nil) == []
      assert Map.keys(TicketState.sub_tickets_by_parent(records)) == ["ACME-1", "ACME-6"]
      under = TicketState.sub_ticket_records(records)["ACME-1"]
      assert [%{issue_id: "a", title: nil}, %{issue_id: "b"}, %{issue_id: "d"}, %{issue_id: "c"}] = under
    end

    test "a sub-ticket Linear removed or no longer finds stays listed and counted, as ended: Canceled, or the terminal phase it held" do
      records = [
        sub("a", "ACME-2", %{phase: "In Progress", removed_at: @at}),
        sub("b", "ACME-3", %{phase: "Todo", not_found_at: @at}),
        sub("c", "ACME-4", %{phase: " done ", removed_at: @at}),
        sub("d", "ACME-5", %{not_found_at: @at}),
        sub("e", "ACME-6", %{phase: "Canceled"}),
        sub("f", "ACME-7", %{phase: "Todo"})
      ]

      listed = TicketState.sub_tickets(records, "ACME-1")
      assert listed == TicketState.sub_tickets_by_parent(records)["ACME-1"]

      assert Enum.map(listed, &{&1.identifier, &1.state}) == [
               {"ACME-2", "Canceled"},
               {"ACME-3", "Canceled"},
               {"ACME-4", "done"},
               {"ACME-5", "Canceled"},
               {"ACME-6", "Canceled"},
               {"ACME-7", "Todo"}
             ]

      # Only the one still open holds the parent.
      issue = %Issue{labels: ["plan"], sub_issues: listed}
      assert [%{identifier: "ACME-7"}] = Issue.open_sub_issues(issue, ["Done", "Canceled"])

      # A view built from the records reads the same ended state as each one's phase.
      under = TicketState.sub_ticket_records(records)["ACME-1"]
      assert Enum.map(under, & &1.phase) == ["Canceled", "Canceled", "done", "Canceled", "Canceled", "Todo"]
      assert %{removed_at: @at} = hd(under)
    end

    test "a record with no id, and anything that is no record, is no sub-ticket" do
      nameless = %{issue_id: nil, issue_identifier: "ACME-4", parent: %{identifier: "ACME-1"}}
      records = [nameless, {:error, :unreadable}, sub("c", "ACME-5", %{phase: "Todo"})]

      assert TicketState.sub_tickets(records, "ACME-1") == [%{id: "c", identifier: "ACME-5", state: "Todo"}]
    end
  end

  describe "the queue's sort key" do
    test "is a fractional sort key or nil, set only by put_sort_key/2, no observation writes it, and no integer place is kept" do
      record = TicketState.new("repo-a", "issue-1", %{sort_key: "a0V", queue_position: 3})
      assert record.sort_key == "a0V"
      refute Map.has_key?(record, :queue_position)
      assert TicketState.normalize(%{sort_key: "a00"}).sort_key == nil
      assert TicketState.normalize(%{sort_key: 3}).sort_key == nil

      assert TicketState.put_sort_key(record, "a1").sort_key == "a1"
      assert TicketState.put_sort_key(record, "not a key").sort_key == nil
      assert TicketState.put_sort_key(record, nil).sort_key == nil

      issue = %Issue{id: "issue-1", identifier: "ACME-1", title: "Queued", state: "Todo", priority: 1, updated_at: @at}
      assert %{sort_key: "a0V", priority: 1} = TicketState.observe(record, issue, @at)
      refute Map.has_key?(TicketState.observation(record), :sort_key)
    end

    test "a ticket's dependencies are a field of their own, the record keeps no blockers, and no read of Linear changes them" do
      done = %{issue_id: "dep-1", identifier: "ACME-2", kind: :done}
      released = %{issue_id: "dep-2", identifier: "ACME-3", kind: :released}
      record = TicketState.new("repo-a", "issue-1", %{issue_identifier: "ACME-1", phase: "Todo", depends_on: [done, released]})

      assert record.depends_on == [done, released]
      refute Map.has_key?(record, :blockers)

      # One entry per ticket depended on: a later one replaces the earlier in its place; an entry
      # without an id or a known kind is dropped.
      assert TicketState.put_dependencies(record, [done, released, %{done | kind: :released}]).depends_on ==
               [%{done | kind: :released}, released]

      junk = [%{issue_id: " ", kind: :done}, %{issue_id: "x", kind: :merged}, :junk, %{identifier: "ACME-9"}]
      assert TicketState.put_dependencies(record, junk).depends_on == []
      assert TicketState.normalize(%{depends_on: :junk}).depends_on == []
      normalized = TicketState.normalize(%{depends_on: [%{issue_id: " dep-1 ", kind: :done}]})
      assert [%{issue_id: "dep-1", identifier: nil}] = normalized.depends_on

      # The read that files the ticket leaves its dependencies as they are and writes no blocker.
      issue = %Issue{id: "issue-1", identifier: "ACME-1", title: "Depends", state: "Todo", updated_at: @at}

      assert %{depends_on: [^done, ^released]} = observed = TicketState.observe(record, issue, @at)
      refute Map.has_key?(observed, :blockers)
      refute Map.has_key?(TicketState.observation(record), :depends_on)
      refute Map.has_key?(TicketState.observation(record), :blockers)
    end

    test "a record is queued while it is open: known, not removed, found and not terminal" do
      open = TicketState.new("repo-a", "issue-1", %{issue_identifier: "ACME-1", phase: "Backlog"})
      assert TicketState.queued?(open)

      refute TicketState.queued?(%{open | phase: " Done "})
      refute TicketState.queued?(%{open | phase: "Canceled"})
      refute TicketState.queued?(%{open | phase: nil})
      refute TicketState.queued?(%{open | issue_identifier: nil})
      refute TicketState.queued?(%{open | removed_at: @at})
      refute TicketState.queued?(%{open | not_found_at: @at})
    end
  end

  describe "claim_path_unlocks/4" do
    test "marks each grant used once and returns only the ones no run used" do
      {record, claimed} = TicketState.claim_path_unlocks(TicketState.new("repo-a", "issue-1"), ["g1", "g1", "g2", nil], "run-1", @at)

      assert claimed == ["g1", "g2"]
      assert [%{id: "g1", run_id: "run-1", at: @at}, %{id: "g2", run_id: "run-1", at: @at}] = record.path_unlocks
      assert record.updated_at == @at

      assert {^record, []} = TicketState.claim_path_unlocks(record, ["g1", "g2"], "run-2", @at)

      assert {%{path_unlocks: [_, _, %{id: "g3", run_id: nil}]}, ["g3"]} =
               TicketState.claim_path_unlocks(record, ["g2", "g3"], nil, @at)
    end

    test "drops malformed used grants when normalizing" do
      record = TicketState.normalize(%{path_unlocks: [%{id: "g1", run_id: "run-1", at: @at}, %{id: 7}, :junk]})
      assert record.path_unlocks == [%{id: "g1", run_id: "run-1", at: @at}]
      assert TicketState.normalize(%{path_unlocks: :junk}).path_unlocks == []
    end
  end

  describe "decisions" do
    @decision %{key: "comment-1", date: ~D[2026-10-13], title: "Keep it", question: "Keep it?", answer: "Yes", scope: "As answered"}

    test "appends the decisions the record lacks, each once, in order" do
      entries = [@decision, @decision, %{@decision | key: "comment-2"}]
      record = TicketState.put_decisions(TicketState.new("repo-a", "issue-1"), entries, @at)

      assert [%{key: "comment-1"}, %{key: "comment-2"}] = TicketState.decisions(record)
      assert record.updated_at == @at
      assert TicketState.put_decisions(record, [@decision], ~U[2026-02-01 00:00:00Z]) == record
    end

    test "keeps the protected paths a picked option unlocks, and only text" do
      decisions = [Map.put(@decision, :unlocks, ["WORKFLOW.md", 7]), Map.put(%{@decision | key: "k2"}, :unlocks, [nil]), %{@decision | key: "k3"}]
      record = TicketState.normalize(%{decisions: decisions})

      assert [%{key: "comment-1", unlocks: ["WORKFLOW.md"]}, second, third] = record.decisions
      refute Map.has_key?(second, :unlocks)
      refute Map.has_key?(third, :unlocks)
    end

    test "drops malformed entries and fills missing text" do
      decisions = [%{key: "k", date: 3, title: nil}, %{key: "", answer: "x"}, %{answer: "x"}, "junk", %{key: "d", date: "someday"}]
      record = TicketState.normalize(%{decisions: decisions})

      assert [%{key: "k", date: "", title: "", question: "", answer: "", scope: ""}, %{key: "d", date: "someday"}] =
               record.decisions

      assert TicketState.normalize(%{decisions: :x}).decisions == []
    end
  end

  describe "normalize/1" do
    test "keeps what the pause projector applied, its labels sorted, and its :pause mark (TP-1243)" do
      record = TicketState.normalize(%{projected: %{labels: ["Needs Decision", "Blocked", 3], section: "abc"}})
      assert record.projected == %{labels: ["Blocked", "Needs Decision"], section: "abc", comments: nil}
      assert TicketState.normalize(%{projected: "junk"}).projected == nil

      comments = %{"q-1" => %{comment: "c-1", reply: "answered:2026"}, "q-2" => %{}, "q-3" => "junk", 4 => %{}}

      assert TicketState.normalize(%{projected: %{labels: [], comments: comments}}).projected.comments ==
               %{"q-1" => %{comment: "c-1", reply: "answered:2026"}, "q-2" => %{comment: nil, reply: nil}}

      marked = TicketState.mark_projection(record, :pause, :linear_down, ~U[2026-10-30 04:00:00Z])
      assert [%{type: :pause, error: ":linear_down"} = mark] = marked.pending_projection
      assert TicketState.projection_of(mark) == :pause
      assert TicketState.normalize(marked).pending_projection == marked.pending_projection
    end

    test "fills defaults for a non-map" do
      assert TicketState.normalize(:nonsense) == %{
               repo_key: nil,
               issue_id: nil,
               issue_identifier: nil,
               references: [],
               phase: nil,
               phase_at: nil,
               phase_owner: :external,
               phase_unsettled: nil,
               ci_states: [],
               ci_fix_origin: nil,
               self_heal: nil,
               path_unlocks: [],
               decisions: [],
               pr_watch: nil,
               pull_request: nil,
               event_seq: 0,
               title: nil,
               description: nil,
               shown_description: nil,
               review_brief: nil,
               team: nil,
               project: nil,
               labels: [],
               priority: nil,
               assignee: nil,
               sub_issues: [],
               parent: nil,
               url: nil,
               created_at: nil,
               source_updated_at: nil,
               observed_at: nil,
               observed_from: nil,
               removed_at: nil,
               pending_projection: [],
               not_found_at: nil,
               pause: nil,
               questions: [],
               pause_backfilled_at: nil,
               projected: nil,
               looked: %{},
               sort_key: nil,
               depends_on: [],
               slot_held_since: nil,
               slot_number: nil,
               slot_lent_by: nil,
               legacy_history: nil,
               updated_at: nil
             }
    end

    test "keeps the review brief's comment, its url nil until Linear answered, and drops one with no comment id" do
      kept = fn brief -> TicketState.normalize(%{review_brief: brief}).review_brief end

      assert kept.(%{comment_id: "c-1", url: "https://linear.app/c"}) == %{comment_id: "c-1", url: "https://linear.app/c"}
      assert kept.(%{comment_id: "c-1"}) == %{comment_id: "c-1", url: nil}
      assert kept.(%{url: "https://linear.app/c"}) == nil
    end

    test "drops malformed list entries and keeps the well-formed ones" do
      record =
        TicketState.normalize(%{
          repo_key: "repo-a",
          issue_id: "issue-1",
          phase: "  ",
          verdicts: [%{kind: "review verdict", outcome: "approve"}, %{kind: :atom}, "junk"],
          ci_states: [%{head_sha: "abc", status: "green"}, %{head_sha: 42}, "junk"],
          signals: [%{name: "handoff"}, %{name: :atom}, "junk"],
          updated_at: "not a datetime"
        })

      assert record.phase == nil
      assert [%{head_sha: "abc", status: "green"}] = record.ci_states
      assert record.updated_at == nil

      # The old fields of a record from before the event stream are its history, for the backfill.
      assert %{
               verdicts: [%{kind: "review verdict", outcome: "approve", details: %{}}],
               signals: [%{name: "handoff", details: %{}, at: nil}],
               dispatches: []
             } = record.legacy_history
    end

    test "a record stored before event_seq reads back with event_seq 0 and its other fields unchanged" do
      stored = %{
        repo_key: "repo-a",
        issue_id: "issue-1",
        issue_identifier: "ACME-1",
        phase: "QA",
        ci_fix_origin: "Code Review",
        updated_at: @at
      }

      record = TicketState.normalize(stored)

      assert record.event_seq == 0
      assert Map.delete(record, :event_seq) == Map.delete(TicketState.normalize(Map.put(stored, :event_seq, 9)), :event_seq)
      assert Map.take(record, Map.keys(stored)) == stored
    end

    test "keeps a stored event_seq and reads a malformed one as 0" do
      assert TicketState.normalize(%{event_seq: 12}).event_seq == 12
      assert TicketState.normalize(%{event_seq: -1}).event_seq == 0
      assert TicketState.normalize(%{event_seq: "3"}).event_seq == 0
    end

    test "a record stored before the observation fields reads back with them at their defaults" do
      stored = %{repo_key: "repo-a", issue_id: "issue-1", issue_identifier: "ACME-1", phase: "QA", event_seq: 3, updated_at: @at}

      record = TicketState.normalize(stored)

      assert Map.take(record, [:title, :description, :team, :project, :labels, :priority, :assignee, :sub_issues, :parent, :url, :created_at, :source_updated_at, :observed_at]) == %{
               title: nil,
               description: nil,
               team: nil,
               project: nil,
               labels: [],
               priority: nil,
               assignee: nil,
               sub_issues: [],
               parent: nil,
               url: nil,
               created_at: nil,
               source_updated_at: nil,
               observed_at: nil
             }

      assert Map.take(record, Map.keys(stored)) == stored
    end

    test "reads malformed observation fields as their defaults" do
      record =
        TicketState.normalize(%{
          title: 42,
          description: 42,
          team: "Test",
          project: :x,
          labels: ["bug", 7, "  ", " ui "],
          priority: "high",
          assignee: :someone,
          sub_issues: "ACME-2",
          parent: %{title: "No identifier"},
          url: "",
          created_at: "2026-10-01",
          source_updated_at: "yesterday",
          observed_at: 1
        })

      assert {record.title, record.labels, record.priority, record.assignee} == {nil, ["bug", "ui"], nil, nil}
      assert {record.description, record.team, record.project} == {nil, nil, nil}
      assert {record.sub_issues, record.parent} == {[], nil}
      assert {record.url, record.created_at, record.source_updated_at, record.observed_at} == {nil, nil, nil, nil}
    end

    test "keeps each sub-issue's id, identifier and state, and reads a stored identifier as a link with neither id nor state" do
      record =
        TicketState.normalize(%{
          sub_issues: [
            "ACME-5",
            %{id: "issue-6", identifier: " ACME-6 ", state: "Todo", title: "dropped"},
            %{id: "issue-7", identifier: nil, state: ""},
            %{state: "Todo"},
            7,
            " "
          ]
        })

      assert record.sub_issues == [
               %{id: nil, identifier: "ACME-5", state: nil},
               %{id: "issue-6", identifier: "ACME-6", state: "Todo"},
               %{id: "issue-7", identifier: nil, state: nil}
             ]
    end

    test "a record an older build stored with the blockers it observed from Linear loads without them, and they hold nothing" do
      stored = %{
        repo_key: "repo-a",
        issue_id: "issue-1",
        issue_identifier: "ACME-1",
        phase: "Todo",
        blockers: [%{id: "issue-6", identifier: "ACME-6", state: "Todo"}, "ACME-5"]
      }

      record = TicketState.normalize(stored)

      refute Map.has_key?(record, :blockers)
      assert record.depends_on == []
      assert TicketState.pause_reasons(record) == []
      assert record.phase == "Todo"
    end

    test "keeps a description as written, a team by key and name and a project by id, name and slug id" do
      record =
        TicketState.normalize(%{
          description: "  Why\n\nWhat you get  ",
          team: %{key: " TP ", name: "Tony", id: "dropped"},
          project: %{id: "project-1", name: " Symphony ", slug_id: ""}
        })

      assert record.description == "  Why\n\nWhat you get  "
      assert record.team == %{key: "TP", name: "Tony"}
      assert record.project == %{id: "project-1", name: "Symphony", slug_id: nil}
    end

    test "keeps a parent with an identifier, its counts read as zero when malformed" do
      parent = %{identifier: "ACME-0", title: "Epic", done: 1, total: 2, children: ["completed", "started"]}
      assert TicketState.normalize(%{parent: parent}).parent == parent

      assert TicketState.normalize(%{parent: %{identifier: "ACME-0", done: -1, total: "2", children: :x}}).parent ==
               %{identifier: "ACME-0", title: nil, done: 0, total: 0, children: []}
    end

    test "treats non-list collections as empty" do
      record = TicketState.normalize(%{holds: :x, verdicts: :x, ci_states: :x, signals: :x})
      refute Map.has_key?(record, :holds)
      assert record.ci_states == []
      assert record.legacy_history == nil
    end
  end

  describe "pause" do
    @question %{kind: :question, waits_on: %{question_id: "q-1"}, text: "Waiting for your answer", set_at: @at}
    @dependency %{kind: :ticket, waits_on: %{identifier: "TP-12"}, set_at: @at}

    test "put_pause/3 sets the ticket's pause and pause_reasons/1 lists its reasons in order" do
      pause = %{subject: {:ticket, "repo-a", "issue-1"}, reasons: [@question, @dependency]}
      record = TicketState.new("repo-a", "issue-1") |> TicketState.put_pause(pause, @at)

      assert %{set_by: %{kind: :symphony, name: "Symphony"}, since: @at} = record.pause
      assert record.updated_at == @at
      assert Enum.map(TicketState.pause_reasons(record), & &1.kind) == [:question, :ticket]
      assert Enum.map(TicketState.pause_reasons(record), & &1.text) == ["Waiting for your answer", "Waiting for TP-12 to finish"]
    end

    test "nil, a pause with no valid reason or a malformed one clears it; a record without one reads nil" do
      record = TicketState.new("repo-a", "issue-1") |> TicketState.put_pause(%{subject: {:ticket, "repo-a", "issue-1"}, reasons: [@question]})

      assert TicketState.put_pause(record, nil).pause == nil
      assert TicketState.put_pause(record, %{subject: {:ticket, "repo-a", "issue-1"}, reasons: [%{kind: :nope}]}).pause == nil
      assert TicketState.normalize(%{pause: :junk}).pause == nil
      assert TicketState.new("repo-a", "issue-1").pause == nil
      assert TicketState.pause_reasons(%{}) == []
    end
  end

  describe "questions" do
    @open %{id: "q-1", state: :open, title: "Ship it"}
    @answered %{id: "q-2", state: :answered, title: "Wait"}

    test "put_question/2 adds a question after the others, replaces the one with its id, and open_questions/1 keeps the open ones" do
      record = TicketState.new("repo-a", "issue-1") |> TicketState.put_question(@open) |> TicketState.put_question(@answered)

      assert Enum.map(record.questions, & &1.id) == ["q-1", "q-2"]
      assert [%{id: "q-1", state: :open, title: "Ship it"}] = TicketState.open_questions(record)

      record = TicketState.put_question(record, %{@open | state: :withdrawn})
      assert Enum.map(record.questions, &{&1.id, &1.state}) == [{"q-1", :withdrawn}, {"q-2", :answered}]
      assert TicketState.open_questions(record) == []
    end

    test "a malformed question changes nothing; a record without questions reads none" do
      record = TicketState.put_question(TicketState.new("repo-a", "issue-1"), @open)

      assert TicketState.put_question(record, %{id: "q-3", state: :pending}) == record
      assert TicketState.put_question(record, :junk) == record
      assert TicketState.normalize(%{questions: :junk}).questions == []
      stored = [@open, %{@open | title: "Again"}, %{id: 7, state: :open}]
      assert [%{id: "q-1", title: "Ship it"}] = TicketState.normalize(%{questions: stored}).questions
      assert TicketState.open_questions(%{}) == []
    end
  end

  describe "put_phase/4" do
    test "sets the phase and stamps the time, owned by Symphony unless said otherwise" do
      record = TicketState.new("repo-a", "issue-1") |> TicketState.put_phase("Merging", @at)
      assert record.phase == "Merging"
      assert {record.phase_at, record.phase_owner, record.updated_at} == {@at, :symphony, @at}

      assert TicketState.put_phase(record, "Done", @at, :external).phase_owner == :external
    end

    test "a record written before Symphony kept the owner reads as external; a stored owner is kept" do
      assert TicketState.normalize(%{phase: "Code Review"}).phase_owner == :external
      assert TicketState.normalize(%{phase_owner: :unknown}).phase_owner == :external
      assert TicketState.normalize(%{phase_owner: :symphony}).phase_owner == :symphony
      assert TicketState.normalize(%{phase_owner: "symphony"}).phase_owner == :symphony
    end

    test "a phase written ahead of the tracker's answer is not settled until a settled write of a phase" do
      record = TicketState.new("repo-a", "issue-1", %{phase: "In Progress"})
      assert TicketState.settled?(record)

      ahead = TicketState.put_phase_ahead(record, "Done", @at)
      assert {ahead.phase, ahead.phase_owner, ahead.phase_at, ahead.phase_unsettled} == {"Done", :symphony, @at, %{before: "In Progress"}}
      refute TicketState.settled?(ahead)
      # A second move ahead keeps the phase the first one started from; a record with no phase started from none.
      assert TicketState.put_phase_ahead(ahead, "Canceled", @at).phase_unsettled == %{before: "In Progress"}
      assert TicketState.put_phase_ahead(TicketState.new("repo-a", "issue-2"), "Done").phase_unsettled == %{before: nil}

      # The mark survives the store's normalization, and goes with the write that puts a phase for good.
      assert TicketState.normalize(ahead).phase_unsettled == %{before: "In Progress"}
      assert TicketState.normalize(%{phase_unsettled: "yes"}).phase_unsettled == nil
      assert TicketState.settled?(TicketState.put_phase(ahead, "In Progress", @at))
    end

    test "clears the phase for a blank or non-binary value" do
      record = TicketState.new("repo-a", "issue-1", %{phase: "Merging"})
      assert TicketState.put_phase(record, "  ", @at).phase == nil
      assert TicketState.put_phase(record, nil, @at).phase == nil
    end
  end

  describe "the holds a record kept from before they were retired" do
    test "are dropped, and a question an old hold carried reads as asked with a request" do
      carried = %{id: "q-1", state: :open, title: "Pick", question: "Which?", request: nil}
      other = %{id: "q-2", state: :open, title: "Other", question: "Which?", request: nil}
      already = %{id: "q-3", state: :open, title: "Known", question: "Which?", request: false}

      record =
        TicketState.normalize(%{
          repo_key: "repo-a",
          issue_id: "issue-1",
          holds: [
            %{kind: :blocked, reason: "waiting"},
            %{decision: %{question_id: "q-1"}},
            %{decision: %{question_id: "q-3"}},
            %{decision: %{question_id: 7}}
          ],
          questions: [carried, other, already]
        })

      refute Map.has_key?(record, :holds)
      assert Enum.map(record.questions, &{&1.id, &1.request}) == [{"q-1", true}, {"q-2", nil}, {"q-3", false}]
    end

    test "a record with no holds, or holds that are not a list, keeps its questions as they are" do
      question = %{id: "q-1", state: :open, title: "Pick", question: "Which?", request: nil}

      for holds <- [nil, :x] do
        assert [%{id: "q-1", request: nil}] = TicketState.normalize(%{holds: holds, questions: [question]}).questions
      end
    end
  end

  describe "legacy_history/1" do
    test "a record from before the event stream carries its old fields as its history, newest first" do
      stored = %{
        repo_key: "repo-a",
        issue_id: "issue-1",
        signals: [%{name: "handoff", details: %{to: "QA"}, at: @at}, %{name: :atom}],
        verdicts: [%{kind: "qa", head_sha: "abc", outcome: "pass", recorded_at: @at}],
        dispatches: [
          %{kind: "qa", run_id: "run-1", at: @at, outcome: %{exit: "failed (boom)", head: "a", at: @at}},
          %{kind: "qa", outcome: "junk"},
          "junk"
        ]
      }

      record = TicketState.normalize(stored)
      refute Map.has_key?(record, :signals) or Map.has_key?(record, :verdicts) or Map.has_key?(record, :dispatches)

      assert %{
               signals: [%{name: "handoff", details: %{to: "QA"}, at: @at}],
               verdicts: [%{kind: "qa", head_sha: "abc", outcome: "pass", recorded_at: @at, details: %{}}],
               dispatches: [
                 %{kind: "qa", run_id: "run-1", outcome: %{exit: "failed (boom)", head: "a", at: @at}},
                 %{kind: "qa", outcome: nil, at: nil}
               ]
             } = TicketState.legacy_history(record)

      # Normalized again (a write before the backfill ran), the record keeps it.
      assert TicketState.normalize(record) == record
      assert TicketState.legacy_history(stored) == TicketState.legacy_history(record)
      assert TicketState.normalize(%{dispatches: [%{kind: "qa", outcome: %{}}]}).legacy_history.dispatches |> hd() |> Map.fetch!(:outcome) == %{exit: "", head: nil, at: nil}
    end

    test "is empty for a record that kept none, one this release wrote, and one the backfill dropped it from" do
      empty = %{signals: [], verdicts: [], dispatches: []}

      for record <- [%{}, %{signals: [], verdicts: "junk", dispatches: nil}, TicketState.new("repo-a", "issue-1"), %{legacy_history: :junk}] do
        assert TicketState.normalize(record).legacy_history == nil
        assert TicketState.legacy_history(record) == empty
      end

      # A record carrying the key reads only it: old fields left beside a dropped history stay dropped.
      dropped = %{legacy_history: nil, signals: [%{name: "handoff", at: @at}]}
      assert TicketState.normalize(dropped).legacy_history == nil
      assert TicketState.legacy_history(dropped) == empty
    end
  end

  describe "CI states" do
    test "upserts the state of one head, newest first" do
      record = TicketState.new("repo-a", "issue-1")
      assert TicketState.ci_state(record, "abc") == nil

      record = TicketState.record_ci_state(record, "abc", "running", @at)
      assert %{head_sha: "abc", status: "running", updated_at: @at} = TicketState.ci_state(record, "abc")

      record = TicketState.record_ci_state(record, "abc", "green", @at)
      assert [%{head_sha: "abc", status: "green"}] = record.ci_states

      record = TicketState.record_ci_state(record, "def", "red", @at)
      assert [%{head_sha: "def"}, %{head_sha: "abc"}] = record.ci_states
    end

    test "accepts a nil head SHA and defaults a blank status" do
      record = TicketState.new("repo-a", "issue-1") |> TicketState.record_ci_state(nil, nil, @at)
      assert [%{head_sha: nil, status: ""}] = record.ci_states
      assert %{head_sha: nil} = TicketState.ci_state(record, nil)
    end

    test "bounds the CI states to the newest" do
      record =
        Enum.reduce(1..30, TicketState.new("repo-a", "issue-1"), fn n, record ->
          TicketState.record_ci_state(record, "sha-#{n}", "green", @at)
        end)

      assert length(record.ci_states) == 20
      assert hd(record.ci_states).head_sha == "sha-30"
    end

    test "put_ci_state/4 accepts a newer write, reports an unchanged repeat and drops a stale one" do
      record = TicketState.new("repo-a", "issue-1")
      later = DateTime.add(@at, 60, :second)

      assert {record, :changed} = TicketState.put_ci_state(record, "abc", "running", @at)
      assert %{head_sha: "abc", status: "running", updated_at: @at} = TicketState.current_ci_state(record)

      assert {^record, :unchanged} = TicketState.put_ci_state(record, "abc", "running", @at)
      assert {^record, :unchanged} = TicketState.put_ci_state(record, "abc", "running", later)

      assert {record, :changed} = TicketState.put_ci_state(record, "abc", "green", later)
      assert %{status: "green", updated_at: ^later} = TicketState.current_ci_state(record)

      assert {updated, :stale} = TicketState.put_ci_state(record, "abc", "red", @at)
      assert updated == record
      assert %{status: "green"} = TicketState.current_ci_state(record)
    end

    test "put_ci_state/4 keeps each head's own ordering, and current_ci_state/1 is nil before any write" do
      assert TicketState.current_ci_state(TicketState.new("repo-a", "issue-1")) == nil

      record = TicketState.new("repo-a", "issue-1")
      {record, :changed} = TicketState.put_ci_state(record, "abc", "green", @at)

      later = DateTime.add(@at, 60, :second)
      {record, :changed} = TicketState.put_ci_state(record, "def", "running", later)

      assert %{head_sha: "def"} = TicketState.current_ci_state(record)
      assert [%{head_sha: "def"}, %{head_sha: "abc", status: "green"}] = record.ci_states

      # A stale write for the older head is dropped, leaving the newer head current.
      {record, :stale} = TicketState.put_ci_state(record, "abc", "red", DateTime.add(@at, -60, :second))
      assert %{head_sha: "def"} = TicketState.current_ci_state(record)
    end
  end

  describe "self-heal bookkeeping" do
    test "records the broken component, the owning repo, the signature, the fix ticket and the attempts" do
      record = TicketState.new("repo-a", "issue-1")
      assert TicketState.self_heal(record) == nil

      record =
        TicketState.put_self_heal(
          record,
          %{component: "dev_server", scope: "repo-a", signature: " {:dev_server_exit, 3} ", fix_ticket: "TP-900", attempts: 2},
          @at
        )

      assert TicketState.self_heal(record) == %{
               component: "dev_server",
               scope: "repo-a",
               signature: "{:dev_server_exit, 3}",
               fix_ticket: "TP-900",
               attempts: 2,
               at: @at
             }

      assert record.updated_at == @at
    end

    test "defaults the optional fields and a bad attempt count" do
      record = TicketState.put_self_heal(TicketState.new("repo-a", "issue-1"), %{component: "qa_environment", attempts: -1}, @at)

      assert TicketState.self_heal(record) ==
               %{component: "qa_environment", scope: nil, signature: "", fix_ticket: nil, attempts: 0, at: @at}
    end

    test "a blank component records nothing, and dropping the fix ticket keeps the rest" do
      record = TicketState.put_self_heal(TicketState.new("repo-a", "issue-1"), %{component: "  "}, @at)
      assert TicketState.self_heal(record) == nil
      assert TicketState.clear_fix_ticket(record, @at) |> TicketState.self_heal() == nil

      record =
        TicketState.put_self_heal(
          record,
          %{component: "dev_server", signature: "a failure", fix_ticket: "TP-900", attempts: 2},
          @at
        )

      dropped = TicketState.clear_fix_ticket(record, @at)

      assert TicketState.self_heal(dropped) ==
               %{component: "dev_server", scope: nil, signature: "a failure", fix_ticket: nil, attempts: 2, at: @at}

      assert dropped.updated_at == @at
    end

    test "a non-map bookkeeping value normalizes to nothing" do
      assert TicketState.normalize(%{repo_key: "repo-a", issue_id: "issue-1", self_heal: "junk"}).self_heal == nil
      assert TicketState.normalize(%{repo_key: "repo-a", issue_id: "issue-1", self_heal: %{}}).self_heal == nil
    end
  end

  describe "pending projections" do
    @at ~U[2026-10-29 09:00:00Z]

    test "a mark replaces the same projection's, keeps the others, and is dropped once projected" do
      record =
        "repo"
        |> TicketState.new("issue-1")
        |> TicketState.mark_projection(:phase, {:error, :boom}, @at)
        |> TicketState.mark_projection(:pause, "label refused", @at)
        |> TicketState.mark_projection(:phase, nil, @at)

      assert record.pending_projection == [
               %{type: :phase, error: nil, at: @at},
               %{type: :pause, error: "label refused", at: @at}
             ]

      assert Enum.map(record.pending_projection, &TicketState.projection_of/1) == [:phase, :pause]
      [phase_mark, label_mark] = record.pending_projection
      cleared = TicketState.clear_projection(record, phase_mark)
      assert cleared.pending_projection == [label_mark]
      assert TicketState.normalize(record) == record
      assert %{pending_projection: [%{type: :phase, at: %DateTime{}}]} = TicketState.mark_projection(%{}, :phase, :boom)
    end

    test "a question's request comment is a mark of its own, by the question's id" do
      record =
        "repo"
        |> TicketState.new("issue-1")
        |> TicketState.mark_projection({:question_comment, "q-1"}, :linear_down, @at)
        |> TicketState.mark_projection({:question_comment, "q-2"}, :linear_down, @at)
        |> TicketState.mark_projection({:question_comment, "q-1"}, :rate_limited, @at)

      assert [%{type: :question_comment, question: "q-1", error: ":rate_limited"}, %{type: :question_comment, question: "q-2"}] =
               record.pending_projection

      assert Enum.map(record.pending_projection, &TicketState.projection_of/1) == [{:question_comment, "q-1"}, {:question_comment, "q-2"}]
      assert TicketState.normalize(record) == record

      # A stored mark that names no question is dropped.
      unnamed = %{pending_projection: [%{type: :question_comment, at: @at}]}
      assert TicketState.normalize(unnamed).pending_projection == []
    end

    test "a Director's answer Linear refused is a mark of its own, by the question and its request comment (TP-1240)" do
      record =
        "repo"
        |> TicketState.new("issue-1")
        |> TicketState.mark_projection({:question_answer, "q-1", "comment-1"}, :linear_down, @at)
        |> TicketState.mark_projection({:question_answer, "q-2", nil}, :linear_down, @at)

      assert [%{type: :question_answer, question: "q-2", comment: nil}, %{question: "q-1", comment: "comment-1"}] =
               record.pending_projection

      names = Enum.map(record.pending_projection, &TicketState.projection_of/1)
      assert names == [{:question_answer, "q-2", nil}, {:question_answer, "q-1", "comment-1"}]
      assert TicketState.normalize(record) == record

      # A stored mark that names no question is dropped.
      unnamed = %{pending_projection: [%{type: :question_answer, comment: "c", at: @at}]}
      assert TicketState.normalize(unnamed).pending_projection == []
    end

    test "a clear drops only the mark it was given: a newer mark of the same projection stays" do
      older = "repo" |> TicketState.new("issue-1") |> TicketState.mark_projection(:phase, :down, @at)
      [projected] = older.pending_projection
      newer = TicketState.mark_projection(older, :phase, :still_down, DateTime.add(@at, 60))

      assert [%{type: :phase, error: ":still_down"}] = TicketState.clear_projection(newer, projected).pending_projection
      assert TicketState.clear_projection(older, projected).pending_projection == []
    end

    test "a not-found stamp reads back as a time, and a record without one reads nil" do
      assert TicketState.normalize(%{not_found_at: @at}).not_found_at == @at
      assert TicketState.normalize(%{}).not_found_at == nil
    end

    test "a stored mark of a retired hold's label reads as a mark of the pause" do
      marks = [%{type: :hold_label, hold: :blocked, error: "down", at: @at}]
      normalized = TicketState.normalize(%{pending_projection: marks})
      assert normalized.pending_projection == [%{type: :pause, error: "down", at: @at}]
    end

    test "a stored mark of no known projection is dropped" do
      marks = [%{type: :phase, error: "  ", at: "yesterday"}, %{type: :other}, "phase"]
      normalized = TicketState.normalize(%{pending_projection: marks})
      assert normalized.pending_projection == [%{type: :phase, error: nil, at: nil}]
      assert TicketState.normalize(%{pending_projection: :phase}).pending_projection == []
    end
  end

  describe "signals_in/1" do
    test "reads the signals the machine and people recorded, newest first, with their details" do
      events = [
        event("phase.entered", %{to: "In Progress", signal: "claim", signal_details: %{from: "Todo", to: "In Progress"}}, at: at(1)),
        event("note", %{text: "agent", signal: "claim"}, actor: %{kind: :agent, run_id: "run-1", run_kind: "implementation"}, at: at(2)),
        event("note", %{text: "no signal"}, at: at(3)),
        event("person.action", %{action: "stop", signal: "stopped", signal_details: %{by: "the Director"}}, actor: %{kind: :person, name: "the Director"}, at: at(4)),
        event("note", %{text: "Waiting for CI (ci_wait_started)", signal: "ci_wait_started", signal_details: %{sha: "abc"}}, at: at(5)),
        event("phase.entered", %{to: "Done", signal: "merge settled", signal_details: %{}}, at: at(6))
      ]

      assert TicketState.signals_in(events) == [
               %{name: "merge settled", details: %{}, at: at(6)},
               %{name: "ci_wait_started", details: %{sha: "abc"}, at: at(5)},
               %{name: "stopped", details: %{by: "the Director"}, at: at(4)},
               %{name: "claim", details: %{from: "Todo", to: "In Progress"}, at: at(1)}
             ]
    end

    test "an event recorded before signals carried their details reads them from its payload" do
      events = [
        event("phase.entered", %{to: "Code Review", via: "handoff", signal: "handoff"}, at: at(1)),
        event("attempt.pushed", %{head: "abc", attempt: 2, signal: "handoff"}, at: at(2)),
        event("phase.entered", %{to: "QA", signal: "code_review"}, at: at(3))
      ]

      assert [
               %{name: "code_review", details: %{to: "QA"}},
               %{name: "handoff", details: %{head: "abc"}},
               %{name: "handoff", details: %{to: "Code Review", via: "handoff", move: true}}
             ] = TicketState.signals_in(events)
    end
  end

  describe "verdicts_in/1" do
    test "reads the machine's verdicts newest first, bound to their heads, with their details" do
      events = [
        event("verdict.recorded", %{kind: "qa", outcome: "blocked", head: "abc", details: %{model: "m", reason: "no emulator"}}, at: at(1)),
        event("verdict.recorded", %{kind: "ci_fix", outcome: "mechanical", signal: "fix verdict"}, at: at(2)),
        event("verdict.recorded", %{kind: "code_review", outcome: "approve", head: "def", reason: "fine"}, at: at(3)),
        event("verdict.recorded", %{kind: "qa", outcome: "pass"}, actor: %{kind: :agent, run_id: "run-1", run_kind: "qa"}, at: at(4)),
        event("note", %{text: "not a verdict"}, at: at(5))
      ]

      assert TicketState.verdicts_in(events) == [
               %{kind: "code_review", head_sha: "def", outcome: "approve", recorded_at: at(3), details: %{}, findings: [], qa_findings: []},
               %{
                 kind: "qa",
                 head_sha: "abc",
                 outcome: "blocked",
                 recorded_at: at(1),
                 details: %{model: "m", reason: "no emulator"},
                 findings: [],
                 qa_findings: []
               }
             ]
    end
  end

  describe "dispatches_in/1" do
    test "lists the runs since the last progress newest first, with how each ended" do
      events = [
        started("run-0", at(0)),
        verdict(at(1)),
        started("run-1", at(2), head: "a"),
        started("run-2", at(3)),
        event("run.ended", %{run_id: "run-1", exit: "ended normally", head: "b", counted: true}, at: at(4)),
        started("run-3", at(5)),
        event("run.ended", %{run_id: "run-3", exit: "usage limit", counted: false}, at: at(6)),
        event("run.ended", %{run_id: "run-9", exit: "ended normally"}, at: at(7)),
        # A verdict a signal records is that signal's: it is no progress here.
        event("verdict.recorded", %{kind: "ci_fix", outcome: "mechanical", signal: "fix verdict"}, at: at(8))
      ]

      assert TicketState.dispatches_in(events) == [
               %{kind: "implementation", run_id: "run-2", state: "In Progress", head: nil, at: at(3), outcome: nil},
               %{kind: "implementation", run_id: "run-1", state: "In Progress", head: "a", at: at(2), outcome: %{exit: "ended normally", head: "b", at: at(4)}}
             ]
    end

    test "a verdict and a lifted pause reason end the count, and the list is bounded" do
      assert TicketState.dispatches_in([started("run-1", at(1)), verdict(at(2))]) == []
      assert TicketState.dispatches_in([started("run-1", at(1)), event("pause.reason_cleared", %{reason: "question"}, at: at(2))]) == []
      assert TicketState.dispatches_in([started("run-1", at(1)), event("pause.cleared", %{cleared: []}, at: at(2))]) == []
      assert [%{run_id: "run-2"}] = TicketState.dispatches_in([started("run-1", at(1)), verdict(at(2)), started("run-2", at(3))])

      # A pause set is no progress, nor is a run's end with no exit.
      events = [started("run-1", at(1)), event("pause.set", %{reason: "question"}, at: at(2)), event("run.ended", %{run_id: "run-1"}, at: at(3))]
      assert [%{run_id: "run-1", kind: "implementation", outcome: %{exit: "", head: nil}}] = TicketState.dispatches_in(events)
      assert [%{kind: ""}] = TicketState.dispatches_in([event("run.started", %{run_id: "run-1"}, at: at(1))])

      runs = for n <- 1..60, do: started("run-#{n}", at(n))
      assert [%{run_id: "run-60"} | _rest] = dispatches = TicketState.dispatches_in(runs)
      assert length(dispatches) == 50
    end
  end

  describe "branch_head_in/2" do
    test "the last push holds until the watcher reads a commit the events up to it don't name" do
      events = [
        event("run.started", %{run_id: "run-1", head: "h0"}, at: at(1)),
        event("git.pushed", %{run_id: "run-1", branch: "b", head: "h1"}, at: at(2)),
        event("run.started", %{run_id: "run-2", head: "h1"}, at: at(3)),
        event("attempt.pushed", %{head: "h2"}, at: at(4)),
        event("run.ended", %{run_id: "run-2", exit: "ended normally"}, at: at(5))
      ]

      # The watcher has not read the last push yet: nothing, the push before it, or the head a run started on.
      for stale <- [nil, "h0", "h1", "h2"], do: assert(TicketState.branch_head_in(events, stale) == "h2")
      # A commit pushed by someone else since.
      assert TicketState.branch_head_in(events, "h3") == "h3"
      # No push of Symphony's: what the watcher read.
      assert TicketState.branch_head_in(Enum.take(events, 1), "h0") == "h0"
      assert TicketState.branch_head_in([], nil) == nil
      assert Enum.sort(TicketState.branch_head_events()) == ["attempt.pushed", "git.pushed", "run.ended", "run.started"]
    end
  end

  describe "fix_runs_in/1" do
    test "TP-1518: lists the CI Fix runs oldest first, with whether each ended and whether its end counts" do
      fix = fn run_id, minute, head ->
        event("run.started", %{run_id: run_id, run_kind: "ci_fix", state: "CI Fix", head: head}, at: at(minute))
      end

      events = [
        started("run-0", at(0)),
        fix.("run-1", 1, "a"),
        event("run.ended", %{run_id: "run-1", exit: "usage limit", counted: false}, at: at(2)),
        fix.("run-2", 3, "a"),
        event("run.ended", %{run_id: "run-2", exit: "handoff", head: "b"}, at: at(4)),
        # A run Symphony's restart cut short has no end.
        fix.("run-3", 5, "b"),
        event("run.ended", %{run_id: "run-0", exit: "ended normally"}, at: at(6))
      ]

      assert TicketState.fix_runs_in(events) == [
               %{run_id: "run-1", head: "a", at: at(1), ended: true, counted: false},
               %{run_id: "run-2", head: "a", at: at(3), ended: true, counted: true},
               %{run_id: "run-3", head: "b", at: at(5), ended: false, counted: false}
             ]

      assert TicketState.fix_runs(%{}) == []
    end
  end

  describe "the ticket's current change" do
    test "is what happened after its newest implementation or rework run ended, or everything when none did" do
      implementation = event("run.ended", %{run_id: "run-1", run_kind: "implementation", exit: "handoff"}, at: at(1))
      qa = event("run.ended", %{run_id: "run-2", run_kind: "qa", exit: "normal"}, at: at(2))
      rework = event("run.ended", %{run_id: "run-3", run_kind: "rework", exit: "handoff"}, at: at(3))
      note = event("note", %{text: "after"}, at: at(4))

      assert TicketState.events_since_coding_run_in([implementation, qa, rework, note]) == [note]
      assert TicketState.events_since_coding_run_in([implementation, qa]) == [qa]
      assert TicketState.events_since_coding_run_in([qa, note]) == [qa, note]
      assert TicketState.events_since_coding_run_in([]) == []
    end

    test "every coding run a host runs ends the change: CI Fix and Review Feedback too" do
      qa = event("run.ended", %{run_id: "run-1", run_kind: "qa", exit: "normal"}, at: at(1))
      note = event("note", %{text: "after"}, at: at(3))

      for kind <- SymphonyElixir.RunKind.coding_kinds() do
        coding = event("run.ended", %{run_id: "run-2", run_kind: Atom.to_string(kind), exit: "handoff"}, at: at(2))
        assert TicketState.events_since_coding_run_in([qa, coding, note]) == [note], "#{kind} ends the change"
      end
    end

    test "TP-1550: its QA passes without a result count on across heads, pass over a block on CI and stop at a result" do
      qa = fn outcome, head, minute, details ->
        event("verdict.recorded", %{kind: "qa", outcome: outcome, head: head, details: details}, at: at(minute))
      end

      events = [
        qa.("blocked", "a", 1, %{}),
        event("run.ended", %{run_id: "run-1", run_kind: "rework", exit: "handoff"}, at: at(2)),
        qa.("fail", "b", 3, %{}),
        qa.("blocked", "b", 4, %{}),
        qa.("blocked", "b", 5, %{component: "ci"}),
        event("verdict.recorded", %{kind: "code_review", outcome: "approve", head: "c"}, at: at(6)),
        # Main merged into the pull request: a new head, no change of its own.
        qa.("inconclusive", "c", 7, %{}),
        qa.("blocked", "c", 8, %{})
      ]

      assert [%{outcome: "blocked", head_sha: "c"}, %{outcome: "inconclusive", head_sha: "c"}, %{outcome: "blocked", head_sha: "b"}] =
               TicketState.qa_verdicts_without_result_in(events)

      assert TicketState.qa_verdicts_without_result_in(events ++ [qa.("pass", "c", 9, %{})]) == []
      implementation = event("run.ended", %{run_id: "run-2", run_kind: "implementation", exit: "handoff"}, at: at(9))
      assert TicketState.qa_verdicts_without_result_in(events ++ [implementation]) == []
    end
  end

  test "the mutators default their timestamp to now" do
    record = TicketState.new("repo-a", "issue-1")

    assert %DateTime{} = TicketState.put_phase(record, "Todo").updated_at
    assert %DateTime{} = TicketState.record_ci_state(record, "sha", "green").updated_at
  end

  describe "put_pr_watch/3" do
    test "keeps the watcher's fact record, normalised, and clears it with nil" do
      facts = Facts.new(phase: :qa, ci: :green)
      landing = %{state: " QA ", head_sha: "abc", state_since: @at, progress_at: @at, extra: 1}

      record =
        TicketState.new("repo-a", "issue-1")
        |> TicketState.put_pr_watch(
          %{
            facts: facts,
            pr_url: "https://github.com/acme/app/pull/1",
            head_sha: "abc",
            source: :webhook,
            read_at: @at,
            delivered_at: @at,
            read_ci: :red,
            base_ref: "main",
            github: {:rate_limited, @at},
            rate_limit: %{remaining: 12, limit: 5000, reset_at: @at},
            landing: landing,
            stay: :qa,
            decision: %{rule: "R1"},
            applied: [%{rule: "R24"}, :junk],
            attempts: %{red: 2},
            fix: %{ci_failure: %{commit_sha: "abc"}, pr_conflict: :junk},
            links: :junk,
            actions: [%{rule: "R1"}, :junk, %{rule: "R2"}, %{rule: "R3"}, %{rule: "R4"}, %{rule: "R5"}, %{rule: "R6"}],
            silent: %{since: @at, ticks: 2, bound: " ", reason: "quiet", extra: 1},
            protected_files: %{head_sha: "abc", paths: ["WORKFLOW.md", :junk]},
            qa_head_failure: %{commit_sha: "abc"},
            upkeep_failure: %{rule: "U1", kind: :update_branch, head_sha: "abc", error: ":forbidden", at: @at, extra: 1},
            stale_checks_noted: %{head_sha: "abc", names: ["changes"]}
          },
          @at
        )

      assert record.updated_at == @at

      assert TicketState.pr_watch(record) == %{
               facts: facts,
               pr_url: "https://github.com/acme/app/pull/1",
               head_sha: "abc",
               source: :webhook,
               read_at: @at,
               delivered_at: @at,
               read_ci: :red,
               base_ref: "main",
               github: {:rate_limited, @at},
               rate_limit: %{remaining: 12, limit: 5000, reset_at: @at},
               landing: %{
                 state: "QA",
                 head_sha: "abc",
                 state_since: @at,
                 progress_at: @at,
                 files: nil,
                 waits_for: nil,
                 waits_since: nil
               },
               stay: :qa,
               decision: %{rule: "R1"},
               applied: [%{rule: "R24"}],
               attempts: %{Attempts.new() | red: 2},
               fix: %{ci_failure: %{commit_sha: "abc"}, pr_conflict: nil},
               links: [],
               actions: [%{rule: "R1"}, %{rule: "R2"}, %{rule: "R3"}, %{rule: "R4"}, %{rule: "R5"}],
               silent: %{since: @at, ticks: 2, bound: nil, reason: "quiet"},
               protected_files: %{head_sha: "abc", paths: ["WORKFLOW.md"]},
               qa_head_failure: %{commit_sha: "abc"},
               upkeep_failure: %{rule: "U1", kind: :update_branch, head_sha: "abc", error: ":forbidden", at: @at},
               stale_checks_noted: %{head_sha: "abc", names: ["changes"]}
             }

      assert TicketState.normalize(record) == record
      assert TicketState.pr_watch(TicketState.put_pr_watch(record, nil)) == nil
    end

    test "fills the defaults of a sparse record and drops one without facts" do
      facts = Facts.new()

      sparse = TicketState.new("repo-a", "issue-1", %{pr_watch: %{facts: facts, github: :odd, landing: %{state: "QA"}}})

      assert %{
               source: :poll,
               delivered_at: nil,
               read_ci: nil,
               base_ref: nil,
               github: :ok,
               rate_limit: nil,
               landing: nil,
               stay: nil,
               decision: nil,
               applied: [],
               links: [],
               actions: [],
               silent: nil,
               protected_files: nil,
               qa_head_failure: nil,
               upkeep_failure: nil,
               stale_checks_noted: nil
             } =
               TicketState.pr_watch(sparse)

      junk_failure = TicketState.new("repo-a", "issue-1", %{pr_watch: %{facts: facts, upkeep_failure: %{rule: "U1", kind: :update_branch, error: :forbidden}}})
      assert %{upkeep_failure: nil} = TicketState.pr_watch(junk_failure)

      assert %{attempts: attempts, fix: %{ci_failure: nil, pr_conflict: nil}} = TicketState.pr_watch(sparse)
      assert attempts == Attempts.new()
      assert %{stay: nil} = TicketState.pr_watch(TicketState.new("repo-a", "issue-1", %{pr_watch: %{facts: facts, stay: :done}}))

      assert %{github: {:rate_limited, nil}, rate_limit: %{remaining: nil, reset_at: nil}} =
               TicketState.pr_watch(TicketState.new("repo-a", "issue-1", %{pr_watch: %{facts: facts, github: {:rate_limited, "soon"}, rate_limit: %{remaining: -1}}}))

      assert TicketState.pr_watch(TicketState.new("repo-a", "issue-1", %{pr_watch: %{facts: %{phase: :qa}}})) == nil
      assert TicketState.pr_watch(TicketState.new("repo-a", "issue-1", %{pr_watch: :junk})) == nil
      assert %DateTime{} = TicketState.put_pr_watch(TicketState.new("repo-a", "issue-1"), nil).updated_at
    end
  end

  describe "external references" do
    @linear_ref %{system: "linear", id: "lin-uuid-7", key: "LIN-7", url: "https://linear.app/acme/issue/LIN-7"}
    @jira_ref %{system: "jira", id: "10007", key: "JIRA-7", url: "https://jira.example/browse/JIRA-7"}

    test "a record holds none, one or several references, each with its system, id, key and URL" do
      for references <- [[], [@linear_ref], [@linear_ref, @jira_ref]] do
        record = TicketState.new("repo-a", "QA-104-id", %{issue_identifier: "QA-104", references: references})

        assert record.references == references
        assert TicketState.normalize(record) == record
      end
    end

    test "a malformed reference is dropped and missing fields read as nil" do
      record = TicketState.normalize(%{issue_id: "t-1", references: [%{system: " "}, "LIN-7", %{system: "jira", key: "J-1"}]})

      assert record.references == [%{system: "jira", id: nil, key: "J-1", url: nil}]
    end

    test "a record stored before references existed reads back with a linear reference built from its id, identifier and URL" do
      stored = %{repo_key: "repo-a", issue_id: "lin-uuid-1", issue_identifier: "TP-1722", url: "https://linear.app/t/issue/TP-1722"}
      record = TicketState.normalize(stored)

      assert record.issue_id == "lin-uuid-1"
      assert record.issue_identifier == "TP-1722"
      assert record.references == [%{system: "linear", id: "lin-uuid-1", key: "TP-1722", url: "https://linear.app/t/issue/TP-1722"}]
      assert TicketState.normalize(%{}).references == []
      assert TicketState.normalize(nil).references == []
    end

    test "a record stored with linear_updated_at reads it as source_updated_at, and no field names Linear" do
      record = TicketState.normalize(%{issue_id: "t-1", linear_updated_at: @at})

      assert record.source_updated_at == @at
      refute Map.has_key?(record, :linear_updated_at)
      both = %{issue_id: "t-1", linear_updated_at: ~U[2020-01-01 00:00:00Z], source_updated_at: @at}
      assert TicketState.normalize(both).source_updated_at == @at
      assert [] == record |> Map.keys() |> Enum.filter(&(&1 |> Atom.to_string() |> String.contains?("linear")))
    end

    test "the linear id is the linear reference's, not the ticket's own id" do
      record = TicketState.new("repo-a", "sym-1", %{issue_identifier: "QA-104", references: [@jira_ref, @linear_ref]})

      assert TicketState.linear_id(record) == "lin-uuid-7"
      assert TicketState.reference(record, "jira") == @jira_ref
      assert TicketState.references(record, "linear") == [@linear_ref]
      assert TicketState.reference(record, "github") == nil
      assert TicketState.linear_id(TicketState.new("repo-a", "sym-2", %{references: [@jira_ref]})) == nil
    end

    test "a key names a ticket by its own identifier or one of its references' keys" do
      record = TicketState.new("repo-a", "sym-1", %{issue_identifier: "QA-104", references: [@linear_ref]})

      assert TicketState.known_as?(record, "QA-104")
      assert TicketState.known_as?(record, "LIN-7")
      refute TicketState.known_as?(record, "LIN-8")
      refute TicketState.known_as?(record, nil)
    end

    test "a record stored for another ticket's Linear issue is that ticket's relation, never a ticket of its own" do
      symphony = TicketState.new("repo-a", "sym-1", %{issue_identifier: "QA-104", references: [@linear_ref]})
      by_id = TicketState.new("repo-b", "lin-uuid-7", %{issue_identifier: "STRAY-1", references: []})
      by_key = %{issue_id: "lin-other", issue_identifier: "LIN-7"}
      # A ticket filed under Linear's own id and key references itself: it is a ticket of its own.
      own = TicketState.new("repo-a", "lin-uuid-9", %{issue_identifier: "LIN-9", references: [%{system: "linear", id: "lin-uuid-9", key: "LIN-9", url: nil}]})
      relations = TicketState.external_relations([symphony, by_id, by_key, own])

      assert relations == MapSet.new(["lin-uuid-7", "LIN-7"])
      assert TicketState.external_relation?(by_id, relations)
      assert TicketState.external_relation?(by_key, relations)
      refute TicketState.external_relation?(symphony, relations)
      refute TicketState.external_relation?(%{issue_id: nil}, relations)
      assert TicketState.drop_external_relations([symphony, by_id, by_key, own]) == [symphony, own]
      assert TicketState.drop_external_relations([]) == []
    end

    test "an observation writes the linear reference, keeps other systems' and the ticket's own id" do
      record = TicketState.new("repo-a", "sym-1", %{references: [@jira_ref, %{@linear_ref | key: "OLD-1"}]})
      issue = %Issue{id: "lin-uuid-7", identifier: "LIN-7", url: "https://linear.app/acme/issue/LIN-7", state: "Todo"}
      observed = TicketState.observe(record, issue, @at, :webhook)

      assert observed.issue_id == "sym-1"
      assert observed.issue_identifier == "LIN-7"
      assert observed.references == [@jira_ref, @linear_ref]
      assert TicketState.observation(observed).references == [@jira_ref, @linear_ref]
    end
  end

  describe "observe/4" do
    @linear_at ~U[2026-10-29 09:00:00Z]
    @observed_at ~U[2026-10-29 09:05:00Z]
    @created_at ~U[2026-10-01 08:00:00Z]
    @team %{key: "ACME", name: "Acme"}
    @project %{id: "project-1", name: "Symphony", slug_id: "symphony-1a2b"}
    @observed_fields ~w(issue_identifier references phase title description team project labels priority assignee parent url created_at source_updated_at)a

    defp linear_issue(attrs \\ %{}) do
      struct!(
        %Issue{
          id: "issue-1",
          identifier: "ACME-1",
          title: "Observe every poll",
          description: "## Why\n\nThe record learns from every poll.",
          team: @team,
          project: @project,
          state: "In Progress",
          labels: ["backend", "plan"],
          priority: 1,
          assignee_id: "user-1",
          sub_issues: [%{id: "issue-2", identifier: "ACME-2", state: "Todo"}, %{id: "issue-3", identifier: "ACME-3", state: "Done"}],
          url: "https://linear.app/acme/issue/ACME-1",
          created_at: @created_at,
          updated_at: @linear_at
        },
        attrs
      )
    end

    test "a new record takes every field of the issue, with when it was observed" do
      record = TicketState.observe(TicketState.new("repo-a", "issue-1"), linear_issue(), @observed_at)

      assert Map.take(record, @observed_fields ++ [:observed_at, :updated_at, :phase_at, :phase_owner]) ==
               %{
                 issue_identifier: "ACME-1",
                 references: [%{system: "linear", id: "issue-1", key: "ACME-1", url: "https://linear.app/acme/issue/ACME-1"}],
                 phase: "In Progress",
                 phase_at: @observed_at,
                 phase_owner: :external,
                 title: "Observe every poll",
                 description: "## Why\n\nThe record learns from every poll.",
                 team: @team,
                 project: @project,
                 labels: ["backend", "plan"],
                 priority: 1,
                 assignee: "user-1",
                 parent: nil,
                 url: "https://linear.app/acme/issue/ACME-1",
                 created_at: @created_at,
                 source_updated_at: @linear_at,
                 observed_at: @observed_at,
                 updated_at: @observed_at
               }

      # The read's list of the ticket's own sub-issues is not kept: they are derived from their records.
      assert record.sub_issues == []
    end

    test "a record that already holds a phase (a move of Symphony's before the ticket was filed) keeps it and who wrote it, and the rest" do
      owned = TicketState.new("repo-a", "issue-1") |> TicketState.put_ci_fix_origin("QA", @at) |> TicketState.put_phase("Code Review", @at)

      assert %{phase: "Code Review", phase_owner: :symphony, phase_at: @at, title: "Observe every poll", ci_fix_origin: "QA"} =
               TicketState.observe(owned, linear_issue(%{state: "Todo"}), @observed_at)
    end

    test "a missing state, identifier, parent, creation time or updatedAt keep the known values, and a list an older build stored stays" do
      parent = %{identifier: "ACME-0", title: "Epic", done: 0, total: 1, children: ["started"]}

      known = %{
        issue_identifier: "ACME-1",
        parent: parent,
        created_at: @created_at,
        source_updated_at: @linear_at,
        sub_issues: [%{id: "issue-2", identifier: "ACME-2"}]
      }

      record = TicketState.new("repo-a", "issue-1", known)

      unknown = %{sub_issues: :unknown, state: nil, identifier: nil, parent: nil, created_at: nil, updated_at: nil}
      delivery = linear_issue(Map.put(unknown, :priority, 3))

      observed = TicketState.observe(record, delivery, @observed_at)
      assert {observed.issue_identifier, observed.parent, observed.created_at, observed.source_updated_at} == {"ACME-1", parent, @created_at, @linear_at}
      assert {observed.sub_issues, observed.phase, observed.priority} == {[%{id: "issue-2", identifier: "ACME-2", state: nil}], nil, 3}
    end

    test "observation/1 is the update that writes the observed fields" do
      record = TicketState.observe(TicketState.new("repo-a", "issue-1"), linear_issue(), @observed_at)

      assert TicketState.observation(record) == Map.take(record, @observed_fields ++ [:phase_at, :phase_owner, :observed_at, :observed_from, :updated_at])
    end

    test "the record keeps which read filed it; an unknown source is nil" do
      record = TicketState.observe(TicketState.new("repo-a", "issue-1"), linear_issue(), @observed_at, :webhook)
      assert record.observed_from == :webhook
      assert TicketState.observation(record).observed_from == :webhook

      assert %{observed_from: :by_id} = TicketState.observe(TicketState.new("repo-a", "issue-1"), linear_issue(), @observed_at, :by_id)
      assert %{observed_from: nil} = TicketState.observe(TicketState.new("repo-a", "issue-1"), linear_issue(), @observed_at)
    end

    test "reads an unknown source and a malformed removal time as nil" do
      record = TicketState.normalize(%{observed_from: :carrier_pigeon, removed_at: "yesterday"})
      assert {record.observed_from, record.removed_at} == {nil, nil}
      assert TicketState.normalize(%{observed_from: :watcher}).observed_from == :watcher
    end
  end

  # An event as the ticket's stream holds it, oldest first by `at` (`SymphonyElixir.TicketEvents`).
  defp event(type, payload, opts) do
    %Event{type: type, payload: payload, actor: Keyword.get(opts, :actor, %{kind: :machine}), at: Keyword.fetch!(opts, :at)}
  end

  defp started(run_id, at, opts \\ []) do
    payload = %{run_id: run_id, run_kind: "implementation", state: "In Progress"}
    payload = if opts[:head], do: Map.put(payload, :head, opts[:head]), else: payload
    event("run.started", payload, at: at)
  end

  defp verdict(at), do: event("verdict.recorded", %{kind: "code_review", outcome: "approve"}, at: at)

  defp at(minute), do: DateTime.add(@at, minute * 60, :second)
end

defmodule SymphonyElixir.TicketStateViewsTest do
  # The views read the ticket's events from the store, so these run one at a time.
  use SymphonyElixir.TestSupport

  alias SymphonyElixir.{Pauses, TicketSignals, TicketState}

  @repo_key "repo-views"
  @issue_id "issue-views"
  @ticket {:ticket, @repo_key, @issue_id}

  describe "the views over a ticket's events" do
    test "read the ticket's stored events, and nothing for a record that names no ticket" do
      :ok = put_signal(@repo_key, @issue_id, "claim", %{from: "Todo", to: "In Progress"})
      :ok = put_verdict(@repo_key, @issue_id, "qa", "abc", "fail", %{reason: "clipped"})
      :ok = put_dispatch(@repo_key, @issue_id, %{kind: :rework, run_id: "run-1", state: "Rework", head: "abc"})

      record = %{issue_id: @issue_id}
      assert [%{name: "claim", details: %{from: "Todo", to: "In Progress"}}] = TicketState.signals(record)
      assert [%{name: "claim"}] = TicketState.recent_signals(record, 1)
      assert TicketState.recent_signals(record, 0) == []
      assert [%{kind: "qa", head_sha: "abc", outcome: "fail", details: %{reason: "clipped"}}] = TicketState.verdicts(record)
      assert [%{kind: "rework", run_id: "run-1", state: "Rework", head: "abc", outcome: nil}] = TicketState.dispatches(record)

      for record <- [%{}, %{issue_id: nil}, TicketState.normalize(nil)] do
        assert TicketState.signals(record) == []
        assert TicketState.recent_signals(record) == []
        assert TicketState.verdicts(record) == []
        assert TicketState.dispatches(record) == []
      end
    end

    test "are not bounded" do
      for n <- 1..55, do: :ok = put_signal(@repo_key, @issue_id, "ci_rerun", %{sha: "sha-#{n}"})

      assert length(TicketState.signals(%{issue_id: @issue_id})) == 55
      assert [%{details: %{sha: "sha-55"}} | _rest] = TicketState.recent_signals(%{issue_id: @issue_id})
    end

    test "a ticket that lived through signals, verdicts, runs and pauses reads them from its events, and its record keeps none" do
      # As the live writers record them: the signals and verdicts through `TicketSignals`, each run
      # as the orchestrator records its dispatch and its end, the pauses through `Pauses`.
      :ok = TicketSignals.record(@repo_key, @issue_id, "ci_wait_started", %{sha: "aaa1111"})
      :ok = TicketSignals.record(@repo_key, @issue_id, "merge settled", %{})
      :ok = dispatch("run-1", "In Progress", "aaa1111")
      :ok = ended("run-1", %{exit: "failed (:boom)", head: "aaa1111"})
      :ok = TicketSignals.record(@repo_key, @issue_id, "code_review", %{signal: "merge_confirmation", reason: "ready", head: "aaa1111"})
      :ok = TicketSignals.record_verdict(@repo_key, @issue_id, "code_review", "aaa1111", "approve", %{reason: "fine"})
      :ok = dispatch("run-2", "Code Review", "aaa1111")
      :ok = ended("run-2", %{counted: false})
      :ok = dispatch("run-3", "QA", "aaa1111")
      :ok = TicketSignals.record(@repo_key, @issue_id, "fix verdict", %{outcome: "mechanical", head: "bbb2222"})
      assert_views(4, 1, 1)

      {:ok, _pause} = Pauses.set(@ticket, %{kind: :ticket, waits_on: %{identifier: "TP-1"}})
      {:ok, _pause} = Pauses.set(@ticket, %{kind: :question, waits_on: %{question_id: "q-1"}})
      :ok = ended("run-3", %{exit: "ended normally", head: "bbb2222"})
      :ok = dispatch("run-4", "QA", "bbb2222")
      assert_views(4, 1, 2)

      # A reason lifted is progress: the runs before it are no longer counted.
      {:ok, _pause} = Pauses.clear_reason(@ticket, %{kind: :question, waits_on: %{question_id: "q-1"}})
      assert_views(4, 1, 0)

      :ok = dispatch("run-5", "QA", "bbb2222")
      {:ok, _pause} = Pauses.clear(@ticket)
      assert_views(4, 1, 0)

      :ok = dispatch("run-6", "QA", "bbb2222")
      :ok = TicketSignals.record_verdict(@repo_key, @issue_id, "qa", "bbb2222", "pass")
      assert_views(4, 2, 0)

      assert [%{name: "fix verdict", details: %{outcome: "mechanical", head: "bbb2222"}}, %{name: "code_review"}, %{name: "merge settled"}, %{name: "ci_wait_started"} | _] =
               TicketState.signals(%{issue_id: @issue_id})

      assert [
               %{kind: "qa", outcome: "pass"},
               %{kind: "code_review", outcome: "approve", details: %{reason: "fine"}}
             ] = TicketState.verdicts(%{issue_id: @issue_id})
    end
  end

  describe "the readers" do
    test "no module outside the record and its writers reads the record's signals, verdicts or dispatches" do
      # A field read off a record (`record.signals`, `TicketState.normalize(record).verdicts`), a
      # `Map.fetch!/2` or `Map.get/2` of one, or a match on one.
      reads =
        ~r/(\b(record|ticket_state|state|stored|ticket)|\))\.(signals|verdicts|dispatches)\b(?!\()|Map\.(fetch!?|get)\([^)]*:(signals|verdicts|dispatches)\b|%\{[^}]*\b(signals|verdicts|dispatches): [a-z_]+[,}]/

      # The record, the store that writes it, and the ledger's backfill that converts what it kept.
      owners = ["lib/symphony_elixir/ticket_state.ex", "lib/symphony_elixir/run_store.ex", "lib/symphony_elixir/ticket_events/backfill.ex"]

      offenders =
        for path <- Path.wildcard("lib/**/*.ex"),
            path not in owners,
            {line, number} <- path |> File.read!() |> String.split("\n") |> Enum.with_index(1),
            Regex.match?(reads, line),
            do: "#{path}:#{number}: #{String.trim(line)}"

      assert offenders == []

      # The pattern finds a reader where there is one.
      assert Regex.match?(reads, "    case CiWait.since(record.signals, sha) do")
      assert Regex.match?(reads, "      record -> record |> TicketState.normalize() |> Map.fetch!(:verdicts)")
      assert Regex.match?(reads, "  defp run_heads(%{dispatches: dispatches}) do")
      refute Regex.match?(reads, "    case CiWait.since(TicketState.signals(record), sha) do")
    end

    test "no module writes the record's signals, verdicts or dispatches" do
      # A call of a writer the record and the store had, or an update of one of the fields.
      writes =
        ~r/\b(TicketState\.record_(signal|verdict|dispatch|dispatch_outcome)|record_ticket_(signal|verdict|dispatch|dispatch_outcome))\b|@max_(signals|verdicts)\b|Map\.update!?\([^)]*:(signals|verdicts|dispatches)\b/

      offenders =
        for path <- Path.wildcard("lib/**/*.ex"),
            {line, number} <- path |> File.read!() |> String.split("\n") |> Enum.with_index(1),
            Regex.match?(writes, line),
            do: "#{path}:#{number}: #{String.trim(line)}"

      assert offenders == []

      for {module, name, arity} <- [
            {TicketState, :record_signal, 4},
            {TicketState, :record_verdict, 6},
            {TicketState, :record_dispatch, 3},
            {TicketState, :record_dispatch_outcome, 4},
            {RunStore, :record_ticket_signal, 4},
            {RunStore, :record_ticket_verdict, 6},
            {RunStore, :record_ticket_dispatch, 3},
            {RunStore, :record_ticket_dispatch_outcome, 4}
          ] do
        refute function_exported?(module, name, arity), "#{inspect(module)}.#{name}/#{arity}"
      end

      # The pattern finds a writer where there is one.
      assert Regex.match?(writes, "    |> RunStore.record_ticket_dispatch(issue_id, dispatch)")
      assert Regex.match?(writes, "    |> Map.update!(:signals, &Enum.take([signal | &1], @max_signals))")
      refute Regex.match?(writes, "    TicketSignals.record_verdict(repo_key, issue_id, kind, head, outcome)")
    end
  end

  defp dispatch(run_id, state, head) do
    payload = %{run_id: run_id, run_kind: "implementation", state: state, head: head}
    TicketSignals.record_event(@repo_key, @issue_id, "run.started", payload, run_id: run_id)
  end

  defp ended(run_id, attrs) do
    payload = %{run_id: run_id, exit: Map.get(attrs, :exit, "usage limit"), head: Map.get(attrs, :head), counted: Map.get(attrs, :counted, true)}
    TicketSignals.record_event(@repo_key, @issue_id, "run.ended", payload, run_id: run_id)
  end

  # How many signals, verdicts and counted runs the ticket's views read; its record keeps no field
  # for any of them.
  defp assert_views(signals, verdicts, dispatches) do
    record = RunStore.get_ticket_state(@issue_id)
    refute Enum.any?([:signals, :verdicts, :dispatches], &Map.has_key?(record, &1))
    assert TicketState.normalize(record).legacy_history == nil

    counts = {
      length(TicketState.signals(record)),
      length(TicketState.verdicts(record)),
      length(TicketState.dispatches(record))
    }

    assert counts == {signals, verdicts, dispatches}
  end
end
