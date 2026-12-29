defmodule SymphonyElixir.Dispatch.CandidatesTest do
  use SymphonyElixir.TestSupport

  alias SymphonyElixir.Config.SystemSchema
  alias SymphonyElixir.Dispatch.{Candidates, Queue}
  alias SymphonyElixir.Linear.Client
  alias SymphonyElixir.{TicketObservation, TicketState}

  @waiting "Waiting on sub-tickets"
  @active_states ["Todo", "In Progress", "Merging", "Rework", @waiting]
  @observed_at ~U[2026-10-29 12:00:00Z]

  setup do
    workflow!()
    :ok
  end

  # Each fixture is polled through the cache path, which also observes it into the record
  # (TP-1214). The record path must give the same candidates, in the same dispatch order, and the
  # dispatch gate must decide each rebuilt issue as it decides the polled one.
  describe "the record path matches the cache path" do
    test "on the stored-dependency gate, which reads Symphony's records on either path" do
      issues = [
        issue("blocked", "MT-1", "Todo"),
        issue("in-review", "MT-2", "Todo"),
        issue("unblocked", "MT-3", "Todo"),
        issue("unknown-blocker", "MT-4", "Todo"),
        issue("in-progress", "MT-5", "In Progress")
      ]

      {cache, record} = assert_same_candidates!(issues)

      # No stored dependency yet: every one is let through.
      assert gate(cache) == %{"MT-1" => true, "MT-2" => true, "MT-3" => true, "MT-4" => true, "MT-5" => true}

      put_record!("merging", "MT-90", "Merging")
      put_record!("reviewing", "MT-91", "In Review")
      put_record!("done", "MT-92", "Done")
      put_record!("todo", "MT-95", "Todo")
      :ok = RunStore.add_dependency("blocked", "merging", :done)
      :ok = RunStore.add_dependency("in-review", "reviewing", :done)
      :ok = RunStore.add_dependency("unblocked", "done", :done)
      :ok = RunStore.add_dependency("unknown-blocker", "ghost", :done)
      :ok = RunStore.add_dependency("in-progress", "todo", :done)

      assert gate(cache) == %{"MT-1" => false, "MT-2" => false, "MT-3" => true, "MT-4" => false, "MT-5" => false}
      assert gate(record) == gate(cache)
    end

    test "on the priority filter" do
      workflow!(tickets: %{priorities: ["urgent", "high"]})

      issues =
        for {priority, n} <- Enum.with_index([1, 2, 3, 4, 0, nil], 1) do
          issue("p#{n}", "MT-#{n}", "Todo", priority: priority)
        end

      {cache, record} = assert_same_candidates!(issues)

      assert gate(cache) == %{"MT-1" => true, "MT-2" => true, "MT-3" => false, "MT-4" => false, "MT-5" => false, "MT-6" => false}
      assert gate(record) == gate(cache)

      # A retry waiting for a slot is let through, on either path.
      waiting = %{orchestrator_state() | slot_waiting: %{"p4" => %{attempt: 1}}}
      assert gate(record, waiting) == gate(cache, waiting)
      assert gate(record, waiting)["MT-4"]
    end

    test "TP-1611: on a ticket carrying the old force label, which is let through no more" do
      workflow!(tickets: %{priorities: ["urgent"]})

      issues = [
        issue("labelled", "MT-1", "Todo", priority: 4, labels: ["expedite"]),
        issue("low", "MT-2", "Todo", priority: 4),
        issue("urgent", "MT-3", "Rework", priority: 1)
      ]

      {cache, record} = assert_same_candidates!(issues)

      assert gate(cache) == %{"MT-1" => false, "MT-2" => false, "MT-3" => true}
      assert gate(record) == gate(cache)
    end

    test "on an epic and its parts" do
      # A read of Linear names each part's parent, which its record keeps.
      part_1 = issue("part-1", "MT-11", "In Progress", priority: 2, parent: %{identifier: "MT-10"})
      part_2 = issue("part-2", "MT-12", "Todo", parent: %{identifier: "MT-10"})
      part_3 = issue("part-3", "MT-31", "Todo", parent: %{identifier: "MT-30"})

      # Two epics of the same priority.
      epic = issue("epic", "MT-10", @waiting, labels: ["plan"], sub_issues: [link(part_1), link(part_2)], created_at: ~U[2026-10-02 09:00:00Z])
      older = issue("older-epic", "MT-30", @waiting, labels: ["plan"], sub_issues: [link(part_3)], created_at: ~U[2026-10-01 09:00:00Z])

      issues = [epic, part_1, part_2, older, part_3, issue("merging", "MT-20", "Merging"), issue("standalone", "MT-21", "Todo", priority: 1)]

      {cache, record} = assert_same_candidates!(issues)

      # The second part depends on the first, stored by Symphony.
      :ok = RunStore.add_dependency("part-2", "part-1", :done)

      assert gate(record) == gate(cache)
      assert %{"MT-10" => false, "MT-30" => false, "MT-12" => false} = gate(cache)

      # Each parent waits on its sub-tickets on both paths.
      for issues <- [cache, record], parent <- ["MT-10", "MT-30"] do
        assert issues |> Enum.find(&(&1.identifier == parent)) |> Issue.waiting_on_sub_issues?(terminal_states())
      end
    end

    test "on the dispatch order of tickets that differ only by age" do
      # The poll observes them oldest first, so each joins the queue in that order: MT-99 is the
      # older, so it runs first, though its identifier sorts after MT-100's.
      issues = [
        issue("newer", "MT-100", "Todo", created_at: ~U[2026-10-02 09:00:00Z]),
        issue("older", "MT-99", "Todo", created_at: ~U[2026-10-01 09:00:00Z]),
        issue("oldest-rework", "MT-98", "Rework", created_at: ~U[2026-09-30 09:00:00Z])
      ]

      {cache, record} = assert_same_candidates!(issues)

      assert dispatch_order(cache) == ["MT-98", "MT-99", "MT-100"]
      assert dispatch_order(record) == dispatch_order(cache)
      assert Enum.map(record, & &1.created_at) == Enum.map(cache, & &1.created_at)
    end

    test "on a route whose assignee is not the tracker's, once Symphony reassigns its tickets" do
      workflow!(tracker_assignee: "tracker-worker")
      route = %{name: repo_key(), assignee: "route-worker"}
      [mt_1, mt_2, mt_3] = issues = for n <- 1..3, do: issue("t#{n}", "MT-#{n}", "Todo", assignee_id: "route-worker")

      {cache, _record} = assert_same_candidates!(issues, route)
      assert identifiers(cache) == ["MT-1", "MT-2", "MT-3"]

      # MT-2's record goes to the tracker's assignee and MT-3's is unassigned. The next poll asks Linear
      # for the route's assignee only, so neither comes back, and the record leaves both out.
      later = ~U[2026-10-29 10:00:00Z]
      reassigned = [mt_1, %{mt_2 | assignee_id: "tracker-worker", updated_at: later}, %{mt_3 | assignee_id: nil, updated_at: later}]

      for issue <- tl(reassigned) do
        :ok = RunStore.update_ticket_state(issue.id, %{assignee: issue.assignee_id, source_updated_at: later})
      end

      cache = poll!(reassigned, route)
      records = RunStore.list_ticket_states(repo_key())

      assert identifiers(cache) == ["MT-1"]
      assert %{candidates: record, excluded: %{unassigned: 2}} = from_records(records, route: route)
      assert identifiers(record) == identifiers(cache)

      # Without its route, the tracker's assignee would name the worker.
      assert %{candidates: [%Issue{identifier: "MT-2"}]} = from_records(records)
    end
  end

  describe "the records left out" do
    test "are counted under the reason that leaves each out, and never read from the store" do
      records = [
        observed(issue("candidate", "MT-1", "Todo")),
        "removed" |> issue("MT-2", "Todo") |> observed() |> Map.put(:removed_at, @observed_at),
        TicketState.new(repo_key(), "unobserved", %{issue_identifier: "MT-3", phase: "Todo", title: "Held only"}),
        observed(issue("untitled", "MT-4", "Todo", title: nil)),
        observed(issue("done", "MT-5", "Done")),
        observed(issue("backlog", "MT-6", "Backlog")),
        observed(issue("plan-review", "MT-7", "Plan Review"))
      ]

      # The records were never written: the function reads only what it is given.
      assert RunStore.list_ticket_states(repo_key()) == []

      assert %{candidates: [%Issue{identifier: "MT-1"}], excluded: excluded} = from_records(records)
      assert excluded == %{removed: 1, unobserved: 1, incomplete: 1, unassigned: 0, terminal: 1, inactive: 2}
      assert Enum.sum(Map.values(excluded)) + 1 == length(records)
    end

    test "a record never filed (no observed_at) is never a candidate, whatever else it holds" do
      record = %{observed(issue("todo", "MT-1", "Todo")) | observed_at: nil}

      assert %{candidates: [], excluded: %{unobserved: 1}} = from_records([record])
    end
  end

  describe "the worker's assignee" do
    test "with no assignee configured, any assignee or none is the worker's" do
      records = [observed(issue("a", "MT-1", "Todo", assignee_id: "someone")), observed(issue("b", "MT-2", "Todo", assignee_id: nil))]

      assert %{candidates: [_, _], excluded: %{unassigned: 0}} = from_records(records)

      blank = settings_with_assignee("  ")
      assert %{candidates: [_, _]} = Candidates.from_records(repo_key(), records, blank)
    end

    test "a configured id keeps the tickets assigned to it" do
      records = [observed(issue("mine", "MT-1", "Todo", assignee_id: "worker")), observed(issue("theirs", "MT-2", "Todo", assignee_id: "someone"))]
      settings = settings_with_assignee("worker")

      assert %{candidates: [%Issue{identifier: "MT-1", assigned_to_worker: true}], excluded: %{unassigned: 1}} =
               Candidates.from_records(repo_key(), records, settings)
    end

    test "`me` needs the caller's resolved id, and without it no record counts as assigned" do
      records = [observed(issue("mine", "MT-1", "Todo", assignee_id: "viewer")), observed(issue("none", "MT-2", "Todo", assignee_id: nil))]
      settings = settings_with_assignee("me")

      assert %{candidates: [], excluded: %{unassigned: 2}} = Candidates.from_records(repo_key(), records, settings)

      assert %{candidates: [%Issue{identifier: "MT-1"}], excluded: %{unassigned: 1}} =
               Candidates.from_records(repo_key(), records, settings, assignee_ids: ["viewer"])

      assert %{candidates: [_, _]} = Candidates.from_records(repo_key(), records, settings, assignee_ids: nil)
    end

    test "a route's assignee names the worker before the tracker's, and a route without one leaves it to the tracker's" do
      records = [observed(issue("route", "MT-1", "Todo", assignee_id: "route-worker")), observed(issue("tracker", "MT-2", "Todo", assignee_id: "tracker-worker"))]
      settings = settings_with_assignee("tracker-worker")
      from_route = &Candidates.from_records(repo_key(), records, settings, route: &1)
      route = fn assignee -> %SystemSchema.Repo{name: repo_key(), assignee: assignee} end

      assert %{candidates: [%Issue{identifier: "MT-1"}], excluded: %{unassigned: 1}} = from_route.(route.("route-worker"))
      assert %{candidates: [%Issue{identifier: "MT-2"}]} = from_route.(route.(nil))
      assert %{candidates: [%Issue{identifier: "MT-2"}]} = from_route.(%{name: repo_key()})

      # A route's `me` needs the caller's resolved id, as the tracker's does.
      assert %{candidates: [], excluded: %{unassigned: 2}} = from_route.(route.("me"))
    end

    test "`states` names the states a candidate's state must be one of, in place of the active states" do
      records = [observed(issue("todo", "MT-1", "Todo")), observed(issue("backlog", "MT-2", " backlog ")), observed(issue("done", "MT-3", "Done"))]
      settings = Config.settings!()

      assert %{candidates: [%Issue{identifier: "MT-1"}], excluded: %{inactive: 1, terminal: 1}} =
               Candidates.from_records(repo_key(), records, settings)

      assert %{candidates: [%Issue{identifier: "MT-2"}], excluded: %{inactive: 1, terminal: 1}} =
               Candidates.from_records(repo_key(), records, settings, states: ["In Progress", "Backlog"])
    end
  end

  describe "issues_in_phases/2" do
    defmodule FailingStore do
      def list_ticket_states(_repo_key), do: {:error, :store_down}
    end

    defmodule UnreadStore do
      def list_ticket_states(repo_key), do: raise("the records of #{repo_key} were read")
    end

    test "lists every repo's tickets whose records are in the phases, as the Linear read of those states would" do
      workflow!(repos: two_repos())

      for {repo_key, issue} <- [
            {"default", issue("review", "MT-1", "Code Review")},
            {"default", issue("todo", "MT-2", "Todo")},
            {"default", issue("someone-elses", "MT-3", " qa ", assignee_id: "someone")},
            {"secondary", issue("qa", "OT-1", "QA")},
            {"secondary", issue("done", "OT-2", "Done")}
          ] do
        assert {:ok, :updated} = observe_existing(repo_key, issue, source: :poll)
      end

      # A webhook said MT-4 was removed, and MT-5 was never observed: neither is listed.
      removed = "removed" |> issue("MT-4", "Code Review") |> observed() |> Map.put(:removed_at, @observed_at)
      assert :ok = RunStore.put_ticket_state(removed)
      unobserved = %{issue_identifier: "MT-5", phase: "Code Review", title: "Held"}
      assert :ok = RunStore.put_ticket_state(TicketState.new("default", "unobserved", unobserved))

      assert {:ok, issues} = Candidates.issues_in_phases(["Code Review", "QA"])
      listed = Enum.map(issues, &{&1.repo_key, &1.identifier, &1.state})
      assert listed == [{"default", "MT-1", "Code Review"}, {"default", "MT-3", "qa"}, {"secondary", "OT-1", "QA"}]

      # Assigned to one worker, each repo keeps that worker's tickets, as its Linear read does.
      workflow!(repos: two_repos(), tracker_assignee: "someone")
      assert {:ok, [%Issue{identifier: "MT-3"}]} = Candidates.issues_in_phases(["Code Review", "QA"])
    end

    test "no phases list nothing and read no record" do
      assert {:ok, []} = Candidates.issues_in_phases([], store: UnreadStore)
    end

    test "records that can't be read fail the read instead of listing no tickets" do
      assert {:error, :store_down} = Candidates.issues_in_phases(["Code Review"], store: FailingStore)
    end

    test "a ticket's sub-tickets are the records that name it as parent, in any repo" do
      workflow!(repos: two_repos())
      epic = issue("epic", "MT-1", "Code Review", team: %{key: "MT", name: "Main"})
      here = issue("here", "MT-2", "Done", team: %{key: "MT", name: "Main"}, parent: %{identifier: "MT-1"}, created_at: ~U[2026-10-01 09:00:00Z])
      there = issue("there", "OT-1", "In Progress", team: %{key: "OT", name: "Other"}, parent: %{identifier: "MT-1"}, created_at: ~U[2026-10-02 09:00:00Z])

      for {repo_key, ticket} <- [{"default", epic}, {"default", here}, {"secondary", there}] do
        assert {:ok, :updated} = observe_existing(repo_key, ticket, source: :poll)
      end

      assert {:ok, [%Issue{identifier: "MT-1", sub_issues: sub_issues}]} = Candidates.issues_in_phases(["Code Review"])
      assert sub_issues == [%{id: "here", identifier: "MT-2", state: "Done"}, %{id: "there", identifier: "OT-1", state: "In Progress"}]
    end

    test "with assignee me, the read fails until a Linear read learned the viewer, then lists the viewer's tickets" do
      on_exit(&Client.reset_viewer_cache_for_test/0)
      Client.reset_viewer_cache_for_test()
      workflow!(tracker_assignee: "me")

      for {id, assignee} <- [{"mine", "viewer"}, {"theirs", "someone"}] do
        ticket = issue(id, "MT-#{id}", "Code Review", assignee_id: assignee)
        assert {:ok, :updated} = observe_existing(repo_key(), ticket, source: :poll)
      end

      assert {:error, :linear_viewer_unknown} = Candidates.issues_in_phases(["Code Review"])

      graphql_fun = fn query, _variables ->
        if query =~ "SymphonyLinearViewer",
          do: {:ok, %{"data" => %{"viewer" => %{"id" => "viewer"}}}},
          else: {:ok, %{"data" => %{"issues" => %{"nodes" => [], "pageInfo" => %{"hasNextPage" => false, "endCursor" => nil}}}}}
      end

      assert {:ok, []} = Client.fetch_candidate_issues_for_test(graphql_fun)
      assert {:ok, [%Issue{id: "mine"}]} = Candidates.issues_in_phases(["Code Review"])

      # Symphony starts again: the store still says who the viewer is, before any Linear read.
      :persistent_term.erase({Client, :viewer_id})
      assert {:ok, [%Issue{id: "mine"}]} = Candidates.issues_in_phases(["Code Review"])
      assert :persistent_term.get({Client, :viewer_id}) == {:erlang.phash2("token"), "viewer"}

      # Another API key is another user: what the store holds does not name them.
      workflow!(tracker_assignee: "me", tracker_api_token: "another-token")
      assert Client.known_viewer_id() == nil
    end
  end

  describe "issue_from_record/1" do
    test "a ticket rebuilt from its record has the description, team and project the poll read" do
      polled =
        issue("described", "MT-9", "Todo",
          description: "## Why\n\nThe watcher reads it.\n",
          team: %{key: "MT", name: "Main Team"},
          project: %{id: "project-1", name: "Symphony", slug_id: "symphony-1a2b"}
        )

      assert {[cache], [record]} = assert_same_candidates!([polled])
      assert %Issue{identifier: "MT-9"} = record

      assert Map.take(record, [:description, :team, :project]) == Map.take(cache, [:description, :team, :project])
      assert Map.take(record, [:description, :team, :project]) == Map.take(polled, [:description, :team, :project])

      rebuilt = Candidates.issue_from_record(observed(issue("bare", "MT-11", "Todo")))
      assert {rebuilt.description, rebuilt.team, rebuilt.project} == {nil, nil, nil}
    end

    test "rebuilds what the record observed, its parent and age; the sub-issues the read listed are not kept" do
      parent = %{identifier: "MT-1", title: "Epic", done: 1, total: 2, children: ["completed", "started"]}

      polled =
        issue("rebuilt", "MT-7", "Rework",
          labels: ["backend"],
          priority: 2,
          assignee_id: "user-1",
          sub_issues: [%{id: "sub", identifier: "MT-8", state: "Backlog"}],
          parent: parent,
          created_at: ~U[2026-10-01 09:00:00Z]
        )

      assert %Issue{
               id: "rebuilt",
               identifier: "MT-7",
               title: "Ticket MT-7",
               state: "Rework",
               labels: ["backend"],
               priority: 2,
               assignee_id: "user-1",
               sub_issues: [],
               parent: ^parent,
               url: "https://example.org/issues/MT-7",
               repo_key: repo_key,
               created_at: ~U[2026-10-01 09:00:00Z],
               updated_at: ~U[2026-10-29 09:00:00Z]
             } = Candidates.issue_from_record(observed(polled))

      assert repo_key == repo_key()
      refute Map.has_key?(Candidates.issue_from_record(observed(polled)), :blocked_by)
    end

    test "a record stored with the blockers an older build observed rebuilds with none, and they hold nothing" do
      record = Map.put(observed(issue("legacy", "MT-7", "Todo")), :blockers, [%{id: "id-MT-6", identifier: "MT-6", state: "Todo"}, "MT-5"])

      rebuilt = Candidates.issue_from_record(record)

      refute Map.has_key?(rebuilt, :blocked_by)
      assert Orchestrator.should_dispatch_issue_for_test(rebuilt, orchestrator_state())
    end
  end

  describe "a parent's sub-issues" do
    test "are the tickets whose record names it as parent, each in its own record's phase, oldest first" do
      # Linear's own list on the parent is not kept: one of its entries has no record.
      unfiled = %{id: "child-x", identifier: "MT-49", state: "Todo"}
      child = issue("child-1", "MT-41", "Todo", parent: %{identifier: "MT-40"}, created_at: ~U[2026-10-02 09:00:00Z])
      parent = issue("parent", "MT-40", @waiting, labels: ["plan"], sub_issues: [link(child), unfiled])

      # The child moved to Done through Symphony after the parent was filed; a second child was filed
      # under the parent later.
      later = issue("child-2", "MT-42", "In Progress", parent: %{identifier: "MT-40"}, created_at: ~U[2026-10-03 09:00:00Z])
      records = [observed(parent), observed(later), %{observed(child) | phase: "Done"}]

      expected = [
        %{id: "child-1", identifier: "MT-41", state: "Done"},
        %{id: "child-2", identifier: "MT-42", state: "In Progress"}
      ]

      parent_issue = Candidates.issue_from_record(observed(parent))
      assert parent_issue.sub_issues == []
      assert %Issue{sub_issues: ^expected} = Candidates.with_sub_issues(parent_issue, records)
      assert [%Issue{sub_issues: ^expected} | _children] = Candidates.issues_from_records(records)

      assert %{candidates: candidates} = from_records(records)
      assert %Issue{sub_issues: ^expected} = Enum.find(candidates, &(&1.id == "parent"))

      # A caller that read several repos gives the sub-tickets it indexed from all of them.
      elsewhere = %{"MT-40" => [%{id: "far", identifier: "OT-9", state: "Todo"}]}
      assert %{candidates: candidates} = from_records(records, sub_tickets: elsewhere)
      assert %Issue{sub_issues: [%{id: "far"}]} = Enum.find(candidates, &(&1.id == "parent"))
    end

    test "a parent whose sub-tickets are all Done has no open sub-ticket, though an older build's stored list says Todo" do
      child = issue("child-1", "MT-41", "Todo", parent: %{identifier: "MT-40"})
      parent = issue("parent", "MT-40", @waiting, labels: ["plan"])
      stale = Map.put(observed(parent), :sub_issues, [%{id: "child-1", identifier: "MT-41", state: "Todo"}])

      assert %{candidates: [%Issue{id: "parent"} = waiting]} = from_records([stale, %{observed(child) | phase: "Done"}])
      assert Issue.open_sub_issues(waiting, terminal_states()) == []
      refute Issue.waiting_on_sub_issues?(waiting, terminal_states())
    end

    test "a removed and a not-found sub-ticket are counted under the parent and do not hold it at dispatch" do
      parent = issue("parent", "MT-40", @waiting, labels: ["plan"])
      removed = issue("child-1", "MT-41", "In Progress", parent: %{identifier: "MT-40"})
      # Never filed by a read: Linear no longer finds it.
      gone = issue("child-2", "MT-42", "Todo", parent: %{identifier: "MT-40"})
      done = issue("child-3", "MT-43", "Done", parent: %{identifier: "MT-40"})
      records = [observed(parent), Map.put(observed(removed), :removed_at, @observed_at), Map.merge(observed(gone), %{observed_at: nil, not_found_at: @observed_at}), observed(done)]

      assert %{candidates: [%Issue{id: "parent", sub_issues: sub_issues} = waiting]} = from_records(records)
      assert Enum.map(sub_issues, & &1.state) == ["Canceled", "Canceled", "Done"]
      assert Issue.open_sub_issues(waiting, terminal_states()) == []
      refute Issue.waiting_on_sub_issues?(waiting, terminal_states())
      assert Issue.close_out_ready?(waiting, terminal_states())
    end
  end

  defp assert_same_candidates!(issues, route \\ %{name: repo_key()}) do
    cache = poll!(issues, route)
    # The poll's sweep of the pauses sets none for these tickets: nothing waits on another yet.
    assert Orchestrator.sweep_dependencies_for_test(repo_key(), issues, terminal_states()) == 0

    records = RunStore.list_ticket_states(repo_key())
    assert length(records) == length(issues)

    assert %{candidates: record, excluded: excluded} = from_records(records, route: route)
    assert Enum.all?(Map.values(excluded), &(&1 == 0))

    assert identifiers(record) == identifiers(cache)
    assert dispatch_order(record) == dispatch_order(cache)
    assert Enum.map(record, &{&1.identifier, &1.state, &1.priority}) == Enum.map(cache, &{&1.identifier, &1.state, &1.priority})

    {cache, record}
  end

  # The cache path's poll of `route`, from a Linear that answers the route's filter as Linear does: it
  # returns only the tickets assigned to the worker the filter names.
  defp poll!(issues, route) do
    assert {:ok, filter} = Client.repo_scope_filter(route)
    assignee_ids = get_in(filter, ["assignee", "id", "in"])
    linear = fn _repo -> {:ok, Enum.filter(issues, &(is_nil(assignee_ids) or &1.assignee_id in assignee_ids))} end

    state = %Orchestrator.State{poll_interval_ms: 100}
    assert {:ok, buckets, _state} = Orchestrator.poll_candidate_issue_buckets_for_test(state, [route], linear, 0)

    buckets.dispatchable
  end

  defp from_records(records, opts \\ []), do: Candidates.from_records(repo_key(), records, Config.settings!(), opts)

  defp gate(issues, state \\ orchestrator_state()) do
    Map.new(issues, &{&1.identifier, Orchestrator.should_dispatch_issue_for_test(&1, state)})
  end

  defp identifiers(issues), do: Enum.map(issues, & &1.identifier)

  defp dispatch_order(issues), do: issues |> Queue.order(RunStore.queue_places()) |> identifiers()

  # What the poll writes into a ticket's record (`TicketObservation.observe/3`).
  defp observed(%Issue{} = issue) do
    repo_key()
    |> TicketState.new(issue.id)
    |> TicketState.observe(issue, @observed_at, :poll)
  end

  # A ticket depended on, outside the polled set: only its record, which the gate reads.
  defp put_record!(issue_id, identifier, phase) do
    :ok = RunStore.put_ticket_state(TicketState.new(repo_key(), issue_id, %{issue_identifier: identifier, phase: phase}))
  end

  defp settings_with_assignee(assignee) do
    settings = Config.settings!()
    %{settings | tracker: %{settings.tracker | assignee: assignee}}
  end

  defp repo_key, do: Config.repo_key!()

  defp two_repos do
    [
      %{key: "default", workflow: Workflow.workflow_file_path(), default: true, team: "MT"},
      %{key: "secondary", workflow: Workflow.workflow_file_path(), team: "OT"}
    ]
  end

  defp issue(id, identifier, state, attrs \\ []) do
    struct!(
      %Issue{
        id: id,
        identifier: identifier,
        title: "Ticket #{identifier}",
        state: state,
        priority: 3,
        labels: [],
        assigned_to_worker: true,
        url: "https://example.org/issues/#{identifier}",
        updated_at: ~U[2026-10-29 09:00:00Z]
      },
      attrs
    )
  end

  defp link(%Issue{} = issue), do: Map.take(issue, [:id, :identifier, :state])

  defp terminal_states, do: Config.settings!().tracker.terminal_states

  defp workflow!(overrides \\ []) do
    write_workflow_file!(
      Workflow.workflow_file_path(),
      Keyword.merge(
        # The record path builds the Linear scope filter, which needs a token; nothing is sent.
        [tracker_api_token: "token", tracker_terminal_states: ["Done", "Canceled", "Duplicate"]],
        overrides
      )
    )
  end

  defp orchestrator_state do
    %Orchestrator.State{
      repo_key: repo_key(),
      max_concurrent_agents: 10,
      running: %{},
      claimed: MapSet.new(),
      slot_waiting: %{},
      codex_totals: %{input_tokens: 0, output_tokens: 0, total_tokens: 0, seconds_running: 0},
      retry_attempts: %{}
    }
  end
end
