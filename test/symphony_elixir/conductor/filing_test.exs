defmodule SymphonyElixir.Conductor.FilingTest do
  use SymphonyElixir.TestSupport

  import ExUnit.CaptureLog

  alias SymphonyElixir.Conductor.{Facts, Filing}
  alias SymphonyElixir.Config.Schema
  alias SymphonyElixir.Dispatch.DependsOn
  alias SymphonyElixir.{FailingTests, TicketEvents, TicketPlan, TicketState}

  @settings %Schema.Conductor{enabled: true}

  # The self-heal lane's filer, `SymphonyElixir.SelfHeal.Fixer`, which files the ticket in Symphony's
  # record; what it was asked is kept, the ticket it filed too, and the create can fail.
  defmodule Fixer do
    alias SymphonyElixir.SelfHeal.Fixer, as: Real

    def create(attrs, opts) do
      Process.put(:created, {attrs, Keyword.take(opts, [:priority, :repo_key])})
      routed = [routed_teams: fn _repo -> ["MT"] end, scope_filter: fn _repo -> {:ok, %{}} end]

      with :ok <- Process.get(:create_result, :ok),
           {:ok, created} <- Real.create(attrs, routed ++ opts) do
        Process.put(:filed, created)
        {:ok, created}
      end
    end
  end

  setup do
    n = System.unique_integer([:positive])
    issue_id = "issue-filing-#{n}"
    identifier = "MOT-#{n}"
    state = %{repo_key: "default", issue_id: issue_id, issue_identifier: identifier, phase: "QA", title: "Translate Cycle"}
    :ok = RunStore.put_ticket_state(state)
    issue = %Issue{id: issue_id, identifier: identifier, title: "Translate Cycle", state: "QA", repo_key: "default"}
    %{issue: issue, issue_id: issue_id, identifier: identifier}
  end

  defp route(attrs \\ %{}) do
    Map.merge(
      %{
        to: "ticket",
        relation: "blocks",
        repo: "default",
        title: "The QA build runs the Mac app build on a repo with no Mac app",
        problem: "QA builds the Mac app for every repo, and Cycle has none, so every pass fails before any test.",
        wanted: "QA builds the Mac app only for a repo that has one.",
        acceptance: ["A Cycle QA pass starts its tests."],
        walkthrough: ["In the Director, open a Cycle ticket in QA: its pass runs its steps."],
        evidence: [],
        existing: nil,
        failing_tests: []
      },
      attrs
    )
  end

  defp file(ctx, route, settings \\ @settings, opts \\ []) do
    context = %{issue: ctx.issue, repo_key: "default", run_id: "conductor-#{System.unique_integer([:positive])}", events: Facts.events(ctx.issue_id)}
    Filing.file(route, context, settings, [fixer: Fixer, creation: [linear: :later], terminal_states: ["Done", "Canceled"]] ++ opts)
  end

  # The ticket the last filing created: its id and identifier in Symphony's record.
  defp new_ticket do
    %{id: id, identifier: identifier} = Process.get(:filed)
    {id, identifier}
  end

  defp record(issue_id), do: issue_id |> RunStore.get_ticket_state() |> TicketState.normalize()

  # A ticket Symphony holds a record of: the Conductor reads an existing ticket from it.
  defp seed(issue_id, identifier, attrs) do
    :ok = RunStore.put_ticket_state(Map.merge(%{repo_key: "default", issue_id: issue_id, issue_identifier: identifier}, attrs))
    on_exit(fn -> RunStore.delete_ticket_state(issue_id) end)
  end

  defp events(issue_id, type), do: issue_id |> Facts.events() |> Enum.filter(&(&1.type == type))

  defp pause_reasons(issue_id), do: issue_id |> RunStore.get_ticket_state() |> TicketState.pause_reasons()

  test "a blocking ticket is filed in the record through the self-heal filer, Urgent and labelled, and holds the ticket on it", ctx do
    assert {:ok, filed} = file(ctx, route())
    {id, identifier} = new_ticket()
    assert filed == %{identifier: identifier, url: nil, relation: "blocks", title: route().title, existing: false, repo: "default"}

    {attrs, opts} = Process.get(:created)
    assert Enum.sort(opts) == [priority: 1, repo_key: "default"]
    assert %{scope: "default", labels: ["tech debt"], team: :scope, title: "The QA build runs" <> _rest} = attrs
    assert attrs.description =~ "## Problem\n\nQA builds the Mac app for every repo"
    assert attrs.description =~ "The Conductor filed this ticket from #{ctx.identifier}, which waits for it to be Done and then continues."
    assert attrs.description =~ "## Wanted behaviour\n\nQA builds the Mac app only for a repo that has one."
    assert attrs.description =~ "## Acceptance criteria\n\n- A Cycle QA pass starts its tests."
    assert attrs.description =~ "## User walkthrough\n\n1. In the Director, open a Cycle ticket in QA"
    refute attrs.description =~ "## Evidence"

    # It is on the record at once, in Todo, Urgent, under this ticket, labelled, with its Linear copy
    # still to make.
    parent_identifier = ctx.identifier
    stored = record(id)
    assert %{phase: "Todo", priority: 1, labels: ["tech debt"], parent: %{identifier: ^parent_identifier}} = stored
    assert TicketState.linear_behind?(stored)

    # The hold is the pause: no Linear blocker link is written.
    assert [%{text: text}] = pause_reasons(ctx.issue_id)
    assert text == "Waiting for #{identifier} to finish: it fixes what stopped this ticket"

    assert [%{payload: %{identifier: ^identifier, kind: "split_off", by: "conductor", repo: "default", existing: false, reason: "QA builds" <> _}}] =
             events(ctx.issue_id, "ticket.filed")

    assert [%{payload: %{from: ^parent_identifier, by: "conductor", kind: "split_off"}}] = events(id, "ticket.filed_from")
  end

  test "a follow-up names the ticket it came from, for its Linear copy to link as related, and leaves the ticket unpaused", ctx do
    assert {:ok, %{relation: "follow_up"}} = file(ctx, route(%{relation: "follow_up"}))
    {id, _identifier} = new_ticket()
    from = ctx.identifier
    assert [%{payload: %{from: ^from, by: "conductor", kind: "follow_up"}}] = events(id, "ticket.filed_from")
    assert %{phase: "Todo", parent: nil} = record(id)
    assert pause_reasons(ctx.issue_id) == []
    assert elem(Process.get(:created), 0).description =~ "as a follow-up; #{ctx.identifier} goes on without it."
  end

  # MA-55 filed MA-57 for a test its own CI Fix run then fixed.
  test "a ticket for a failing test is told on both histories' facts which test it is for; an unknown name is left out", ctx do
    test_name = "#{ctx.identifier}.test.ts > adds"
    on_exit(fn -> RunStore.put_github_updates({:failing_tests, "default"}, %{}) end)
    red = %{identifier: ctx.identifier, pr_url: "https://github.com/acme/app/pull/52", head_sha: "abc1234"}
    :ok = FailingTests.failed("default", [%{name: test_name}], ctx.issue_id, red)
    :ok = FailingTests.acting("default", ctx.issue_id, :ci_fix)

    # The Conductor reads that a CI Fix run is under way on it before it files.
    assert [%{test: ^test_name, failing_on: [%{under_way: "a CI Fix run"}]}] = Facts.build(record(ctx.issue_id), "during_run", token_cap: nil, records: []).failing_tests

    log =
      capture_log(fn ->
        assert {:ok, _filed} = file(ctx, route(%{relation: "follow_up", failing_tests: [test_name, "no such test"]}))
      end)

    assert log =~ ~s(names failing tests Symphony does not know in default: ["no such test"])
    {id, identifier} = new_ticket()
    assert [%{payload: %{identifier: ^identifier, failing_tests: [^test_name]}}] = events(ctx.issue_id, "ticket.filed")

    :ok = FailingTests.fixed("default", %{name: test_name}, ctx.issue_id, %{identifier: ctx.identifier, pr_url: red.pr_url, commit: "def5678", at: DateTime.utc_now()})
    from = ctx.identifier
    assert [%{ticket: ^identifier, fixed_by: %{ticket: ^from, commit: "def5678"}}] = Facts.build(record(id), "grooming", token_cap: nil, records: []).failing_tests
  end

  test "the evidence the route names is written from the ticket's events", ctx do
    {:ok, verdict} = TicketEvents.record("default", ctx.issue_id, "verdict.recorded", %{kind: "qa", outcome: "blocked", head: "abc1234", details: %{reason: "no Mac app"}})
    {:ok, note} = TicketEvents.record("default", ctx.issue_id, "note", %{text: "The QA build failed."})

    assert {:ok, _filed} = file(ctx, route(%{evidence: [verdict.id, "unknown-id", note.id]}))
    description = elem(Process.get(:created), 0).description
    assert description =~ "## Evidence from #{ctx.identifier}\n\n- "
    assert description =~ "(event #{verdict.id})"
    assert description =~ "Note added: The QA build failed. (event #{note.id})"
    refute description =~ "unknown-id"
  end

  test "a route naming a repo Symphony does not manage, a bad relation or a missing section is refused", ctx do
    assert {:error, "the ticket route names the repo \"nowhere\", which Symphony does not manage"} = file(ctx, route(%{repo: "nowhere"}))
    assert {:error, "the ticket route names no repo"} = file(ctx, route(%{repo: nil}))
    assert {:error, "the ticket route's relation must be blocks or follow_up"} = file(ctx, route(%{relation: "duplicate"}))
    assert {:error, "the ticket route misses a title"} = file(ctx, route(%{title: nil}))
    assert {:error, "the ticket route misses its wanted behaviour"} = file(ctx, route(%{wanted: nil}))
    assert {:error, "the ticket route misses its walkthrough"} = file(ctx, route(%{walkthrough: []}))
    assert Process.get(:created) == nil
    assert events(ctx.issue_id, "ticket.filed") == []
  end

  test "another repo Symphony manages is allowed", ctx do
    path = Workflow.workflow_file_path()
    repos = [[key: "default", workflow: path, team: "MT"], [key: "symphony", workflow: path, team: "SY", prefix: "SYX"]]
    write_workflow_file!(path, repos: repos)

    assert {:ok, %{repo: "symphony"}} = file(ctx, route(%{repo: "symphony"}))
    assert %{scope: "symphony"} = elem(Process.get(:created), 0)
    {id, "SYX-" <> _number} = new_ticket()
    assert %{repo_key: "symphony", phase: "Todo"} = record(id)
  end

  test "the third filing is refused, and the switch turns the route off", ctx do
    assert {:ok, _first} = file(ctx, route(%{title: "First"}))
    assert {:ok, _second} = file(ctx, route(%{title: "Second", relation: "follow_up"}))
    assert {:error, "this ticket already filed 2, its limit (conductor.max_filed_tickets)"} = file(ctx, route(%{title: "Third"}))

    assert %{open: false, left: 0, filed: [%{relation: "blocks", title: "First"}, %{relation: "follow_up", title: "Second"}]} =
             Filing.facts(Facts.events(ctx.issue_id), @settings, repos: ["default"])

    assert {:ok, _third} = file(ctx, route(%{title: "Third"}), %{@settings | max_filed_tickets: 3})
    assert {:error, "filing tickets is switched off (conductor.file_tickets)"} = file(ctx, route(), %{@settings | file_tickets: false})
  end

  test "a ticket the Conductor filed files none of its own", ctx do
    {:ok, _event} = TicketEvents.record("default", ctx.issue_id, "ticket.filed_from", %{from: "TP-1", by: "conductor"})

    assert {:error, "this ticket was itself filed by the Conductor (from TP-1), and a ticket it filed files none of its own"} = file(ctx, route())
    assert %{open: false, closed: "this ticket was itself filed" <> _rest, left: 2} = Filing.facts(Facts.events(ctx.issue_id), @settings, repos: [])
  end

  test "an open ticket the route names, or one already filed under the same title, is linked instead of a duplicate", ctx do
    tp1553 = "#{ctx.issue_id}-1553"
    seed(tp1553, "TP-1553", %{phase: "In Progress", url: "https://linear.app/t/TP-1553"})

    assert {:ok, %{identifier: "TP-1553", existing: true, url: "https://linear.app/t/TP-1553"}} = file(ctx, route(%{existing: "TP-1553"}))
    assert Process.get(:created) == nil
    # The hold is the pause: no Linear blocker link is written.
    assert [%{payload: %{identifier: "TP-1553", existing: true}}] = events(ctx.issue_id, "ticket.filed")
    assert [%{text: "Waiting for TP-1553 to finish" <> _}] = pause_reasons(ctx.issue_id)

    # A link is not a filing: both filings are left.
    assert %{open: true, left: 2} = Filing.facts(Facts.events(ctx.issue_id), @settings, repos: [])

    # The same title again finds the ticket it already linked, still open.
    assert {:ok, %{identifier: "TP-1553", existing: true}} = file(ctx, route(%{title: "  the QA build runs the Mac app build on a repo with NO Mac app "}))
    assert Process.get(:created) == nil

    # A named ticket whose record is closed, one with no record, or this one covers nothing: a new one
    # is filed.
    :ok = RunStore.update_ticket_state(tp1553, %{phase: "Done"})

    for existing <- ["TP-1553", ctx.identifier, "TP-404"] do
      Process.delete(:created)
      settings = %{@settings | max_filed_tickets: 5}

      log =
        capture_log(fn ->
          route = route(%{existing: existing, title: "New #{existing}"})
          assert {:ok, %{existing: false}} = file(ctx, route, settings)
        end)

      assert Process.get(:created) != nil
      if existing != "TP-1553", do: assert(log =~ "Conductor cannot link #{existing}")
    end
  end

  test "a filing the record refuses is the error, and nothing is recorded", ctx do
    Process.put(:create_result, {:error, :disk_full})
    assert {:error, "the ticket could not be filed: the disk is full"} = file(ctx, route())
    assert events(ctx.issue_id, "ticket.filed") == []
  end

  test "a ticket created whose hold cannot be set is still returned, recorded and counted, and says why", ctx do
    hold = fn _repo_key, _issue, _identifier -> {:error, :store_down} end

    log =
      capture_log(fn ->
        assert {:ok, %{relation: "blocks", existing: false, unheld: "store down"} = filed} = file(ctx, route(), @settings, hold: hold)

        assert Filing.message(filed, "Cycle has no Mac app.") =~ "This ticket could not be held on it (store down), so it goes on for now."
      end)

    assert log =~ "could not hold it"
    {id, identifier} = new_ticket()
    assert [%{payload: %{identifier: ^identifier, existing: false}}] = events(ctx.issue_id, "ticket.filed")
    from = ctx.identifier
    assert [%{payload: %{from: ^from}}] = events(id, "ticket.filed_from")
    assert pause_reasons(ctx.issue_id) == []

    # The limit counts it, and the same problem again links it, open on the record, instead of
    # filing a duplicate.
    assert %{left: 1, filed: [%{identifier: ^identifier}]} = Filing.facts(Facts.events(ctx.issue_id), @settings, repos: [])
    Process.delete(:created)
    assert {:ok, %{identifier: ^identifier, existing: true}} = file(ctx, route())
    assert Process.get(:created) == nil
  end

  test "an open ticket this one already depends on under the same title is linked, not filed again", ctx do
    title = route().title
    # The dependencies Symphony stores, each read from its record: a done one, one with no record (no
    # identifier to read), one with no title, one under another title and the one that covers the
    # problem.
    dependencies = [
      {"done", "TP-1500", %{phase: "Done", title: title}},
      {"gone", nil, nil},
      {"untitled", "TP-1555", %{phase: "Todo"}},
      {"1554", "TP-1554", %{phase: "Todo", title: "Something else"}},
      {"1553", "TP-1553", %{phase: "In Progress", title: title, url: "https://linear.app/t/TP-1553"}}
    ]

    for {suffix, identifier, attrs} <- dependencies do
      on = "#{ctx.issue_id}-#{suffix}"
      if identifier, do: :ok = RunStore.put_ticket_state(TicketState.new("default", on, Map.put(attrs, :issue_identifier, identifier)))
      :ok = RunStore.add_dependency(ctx.issue_id, on, :done)
      on_exit(fn -> RunStore.delete_ticket_state(on) end)
    end

    assert {:ok, %{identifier: "TP-1553", existing: true, url: "https://linear.app/t/TP-1553"}} = file(ctx, route())
    assert Process.get(:created) == nil
    # The hold is the pause: no Linear blocker link is written.
    assert [%{text: "Waiting for TP-1553 to finish" <> _rest}] = pause_reasons(ctx.issue_id)
    assert [%{payload: %{identifier: "TP-1553", existing: true}}] = events(ctx.issue_id, "ticket.filed")

    # A follow-up names it too, and files nothing.
    assert {:ok, %{identifier: "TP-1553", existing: true}} = file(ctx, route(%{relation: "follow_up"}))
    assert Process.get(:created) == nil

    # A dependency under another title covers nothing.
    assert {:ok, %{existing: false}} = file(ctx, route(%{relation: "follow_up", title: "Another problem"}))
    Process.delete(:created)
    issue = %{ctx.issue | identifier: nil}
    settings = %{@settings | max_filed_tickets: 5}
    route = route(%{relation: "follow_up", title: "Yet another"})
    assert {:ok, %{existing: false}} = file(%{ctx | issue: issue}, route, settings)
    assert Process.get(:created) != nil
  end

  test "the update's sentence names the ticket, its relation and why" do
    filed = %{identifier: "TP-2000", relation: "blocks", title: "Fix the QA build", existing: false}

    assert Filing.message(filed, "QA builds a Mac app Cycle lacks.") ==
             "I filed `TP-2000` as blocking this ticket: Fix the QA build. QA builds a Mac app Cycle lacks. This ticket waits for it to be Done, then continues where it stopped."

    assert Filing.message(%{filed | relation: "follow_up", existing: true}, nil) ==
             "I linked `TP-2000`, which was already open, as a follow-up: Fix the QA build. This ticket goes on without it."
  end

  test "the facts list the repos a ticket may be filed in" do
    assert %{open: true, closed: nil, filed: [], left: 2, repos: repos} = Filing.facts([], @settings)
    assert "default" in repos
  end

  test "a ticket filed without a title is never taken for the same problem", ctx do
    {:ok, _event} = TicketEvents.record("default", ctx.issue_id, "ticket.filed", %{identifier: "TP-1999", kind: "follow_up", repo: "default", existing: false, by: "conductor"})
    seed("#{ctx.issue_id}-1999", "TP-1999", %{phase: "Todo"})

    assert {:ok, %{identifier: identifier, existing: false}} = file(ctx, route(%{relation: "follow_up"}))
    assert identifier != "TP-1999"
  end

  test "with no options, the filing reads Symphony's own config and tracker", ctx do
    context = %{issue: ctx.issue, repo_key: "default", run_id: "conductor-defaults", events: Facts.events(ctx.issue_id)}
    assert {:error, _why} = Filing.file(route(%{repo: "no-such-repo"}), context, @settings)
  end

  describe "on a groomed ticket" do
    setup ctx do
      checks = [%{id: "c1", kind: "outcome", statement: "Cycle is translated.", proof: "test"}]
      plan = %{reason: "Grooming", by: "grooming", shape: "single", layers: ["engine"], summary: "s", text: "t"}
      {:ok, _event} = TicketPlan.write("default", ctx.issue_id, Map.merge(plan, %{checks: checks, size: %{tokens: 1, runs: 1}}))
      :ok
    end

    test "a ticket to do first is filed as a sub-ticket, with its ask, on the records at once, and holds the ticket", ctx do
      assert {:ok, filed} = file(ctx, route(%{relation: "before"}))
      {id, identifier} = new_ticket()
      assert %{identifier: ^identifier, relation: "before", existing: false} = filed

      {attrs, _opts} = Process.get(:created)
      assert attrs.parent_id == ctx.issue_id
      assert attrs.description =~ "The Conductor filed this sub-ticket of #{ctx.identifier}, which waits for it to be Done and then continues."
      # It is on the record in Todo under this ticket, waiting on nothing; the hold is the pause.
      from = ctx.identifier
      assert %{phase: "Todo", parent: %{identifier: ^from}, depends_on: []} = record(id)
      assert [%{kind: :ticket, waits_on: %{identifier: ^identifier}}] = pause_reasons(ctx.issue_id)

      assert [%{source: "parent", from: ^from, text: "## Problem" <> _rest}] = TicketPlan.ask(id)
      # The parent lists it on its record; nothing read either back.
      records = RunStore.list_all_ticket_states()
      assert [%{id: ^id, identifier: ^identifier}] = SymphonyElixir.TicketState.sub_tickets(records, from)
      assert [%{payload: %{kind: "split_off", identifier: ^identifier}}] = events(ctx.issue_id, "ticket.filed")
      assert [%{payload: %{from: ^from}}] = events(id, "ticket.filed_from")

      assert Filing.message(filed, nil) ==
               "I filed `#{identifier}` as a sub-ticket to do first: #{route().title}. This ticket waits for it to be Done, then continues where it stopped."

      assert Filing.message(Map.put(filed, :unheld, "boom"), nil) =~ "This ticket could not be held on it (boom), so it goes on for now."

      facts = Filing.facts(Facts.events(ctx.issue_id), @settings, repos: ["default"])
      assert facts.relations == ["before", "after"]
      assert [%{identifier: ^identifier, relation: "before"}] = facts.filed
    end

    test "a sub-ticket filed to do after its ticket depends on it", ctx do
      assert {:ok, %{relation: "after"} = filed} = file(ctx, route(%{relation: "after"}))

      {attrs, _opts} = Process.get(:created)
      assert attrs.parent_id == ctx.issue_id
      assert attrs.description =~ "to do after it: it starts once #{ctx.identifier}'s pull request has merged."
      # Created in Todo with its dependency on this ticket stored with it; no Linear blocker link is
      # written.
      {id, identifier} = new_ticket()
      parent_id = ctx.issue_id
      from = ctx.identifier
      assert %{phase: "Todo", depends_on: [%{issue_id: ^parent_id, identifier: ^from, kind: :done}]} = record(id)
      assert [%{source: "parent", from: ^from}] = TicketPlan.ask(id)

      # It waits on this ticket until this ticket is done.
      unmet = fn ->
        dependencies = RunStore.dependencies(id)
        records = for {entry, %{} = record} <- dependencies, into: %{}, do: {entry.issue_id, record}
        DependsOn.unmet(Enum.map(dependencies, &elem(&1, 0)), records, %{sha: nil, repo: nil}, %{blockers: %{}, included: %{}})
      end

      assert [%{issue_id: ^parent_id}] = unmet.()
      :ok = RunStore.update_ticket_state(ctx.issue_id, %{phase: "Done"})
      assert unmet.() == []
      assert events(ctx.issue_id, "note") == []
      assert pause_reasons(ctx.issue_id) == []
      assert [%{payload: %{kind: "follow_up"}}] = events(ctx.issue_id, "ticket.filed")

      assert Filing.message(filed, "It builds on this change.") ==
               "I filed `#{identifier}` as a sub-ticket to do after: #{route().title}. It builds on this change. " <>
                 "This ticket goes on, and the sub-ticket starts once this ticket's pull request has merged."
    end

    test "SY-20: on a ticket whose plan is a split, a sub-ticket to do after it is refused: each would wait for the other", ctx do
      split =
        Map.merge(Map.drop(TicketPlan.current(Facts.events(ctx.issue_id)), [:at, :event_id, :version]), %{
          shape: "split",
          sub_tickets: [%{key: "s1", title: "One", ask: "One.", after: []}],
          reason: "Split."
        })

      {:ok, _event} = TicketPlan.write("default", ctx.issue_id, split)

      assert {:error, "this ticket's work is its sub-tickets, so none of them can wait for it to be done: the relation must be before"} =
               file(ctx, route(%{relation: "after"}))

      refute Process.get(:created)
      assert Filing.facts(Facts.events(ctx.issue_id), @settings, repos: ["default"]).relations == ["before"]
    end

    test "blocks and follow_up read as before and after, and any other relation is refused", ctx do
      assert {:error, "the ticket route's relation must be before or after"} = file(ctx, route(%{relation: "sideways"}))
      capture_log(fn -> assert {:ok, %{relation: "after"}} = file(ctx, route(%{relation: "follow_up"})) end)
      assert {:ok, %{relation: "before"}} = file(ctx, route(%{relation: "blocks", title: "Another problem"}))
    end

    test "a sub-ticket whose hold can't be set is logged, and stays filed with its ask", ctx do
      hold = fn _repo_key, _issue, _identifier -> {:error, :store_down} end
      first = route(%{relation: "before", title: "Held badly"})
      log = capture_log(fn -> assert {:ok, %{unheld: "store down"}} = file(ctx, first, @settings, hold: hold) end)
      assert log =~ "could not hold"
      {id, _identifier} = new_ticket()
      assert %{phase: "Todo"} = record(id)
      assert [%{source: "parent"}] = TicketPlan.ask(id)
    end

    test "a sub-ticket the ticket may not get is refused and said on it, and a link to an open ticket is not", ctx do
      for n <- 1..20 do
        {:ok, _filed} = TicketEvents.record("default", ctx.issue_id, "ticket.filed", %{identifier: "TP-#{3000 + n}", kind: "split_off", title: "Part #{n}"})
      end

      assert {:error, "this ticket already got 20 sub-tickets, the most one ticket may get"} = file(ctx, route(%{relation: "after"}))
      refute Process.get(:created)
      assert [%{payload: %{status: true, text: text}}] = events(ctx.issue_id, "note")
      assert text == "Symphony did not create the sub-ticket #{inspect(route().title)}: this ticket already got 20 sub-tickets, the most one ticket may get."

      seed("#{ctx.issue_id}-77", "FIL-77", %{phase: "Todo", url: "https://linear.app/t/FIL-77"})
      assert {:ok, %{identifier: "FIL-77", existing: true}} = file(ctx, route(%{relation: "before", existing: "FIL-77"}))
    end

    test "an open ticket that already covers the problem is linked as it is, not made a sub-ticket", ctx do
      seed("#{ctx.issue_id}-77", "FIL-77", %{phase: "Todo", url: "https://linear.app/t/FIL-77"})

      assert {:ok, %{identifier: "FIL-77", existing: true, relation: "before"}} = file(ctx, route(%{relation: "before", existing: "FIL-77"}))
      refute Process.get(:created)
    end
  end

  test "a ticket with no plan takes neither before nor after; a blocking ticket is its sub-ticket, a follow-up is not (TP-1624)", ctx do
    assert {:error, "the ticket route's relation must be blocks or follow_up"} = file(ctx, route(%{relation: "before"}))
    assert Filing.facts(Facts.events(ctx.issue_id), @settings, repos: ["default"]).relations == ["blocks", "follow_up"]

    # A ticket that blocks the current one in the middle of its work is filed under it, put on
    # Symphony's records as its sub-ticket, so it runs through the current ticket's slot.
    assert {:ok, %{relation: "blocks"}} = file(ctx, route())
    {attrs, _opts} = Process.get(:created)
    assert attrs.parent_id == ctx.issue_id
    {id, identifier} = new_ticket()
    parent_identifier = ctx.identifier
    assert %{phase: "Todo", parent: %{identifier: ^parent_identifier}} = record(id)
    assert [%{source: "parent"}] = TicketPlan.ask(id)
    assert [%{kind: :ticket, waits_on: %{identifier: ^identifier}}] = pause_reasons(ctx.issue_id)

    # A follow-up holds nothing and is filed on its own, with no ask from a parent.
    assert {:ok, %{relation: "follow_up"}} = file(ctx, route(%{relation: "follow_up", title: "A follow-up"}))
    {attrs, _opts} = Process.get(:created)
    assert attrs.parent_id == nil
    {follow_id, _identifier} = new_ticket()
    assert %{parent: nil} = record(follow_id)
    assert TicketPlan.ask(follow_id) == []
  end
end
