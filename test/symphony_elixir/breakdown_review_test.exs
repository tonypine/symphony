defmodule SymphonyElixir.BreakdownReviewTest do
  use SymphonyElixir.TestSupport

  import ExUnit.CaptureLog

  alias SymphonyElixir.{BreakdownReview, RunStore, SubIssueWait, TicketState}
  alias SymphonyElixir.TicketEvents.Event

  @waiting "Waiting on sub-tickets"
  @started ~U[2026-10-02 08:00:00Z]
  @planned ~U[2026-10-02 09:00:00Z]
  @reviewed ~U[2026-10-02 09:30:00Z]
  @approved ~U[2026-10-02 10:00:00Z]
  @later ~U[2026-10-02 11:00:00Z]

  defmodule CancelTracker do
    def update_issue_state(issue_id, state) do
      send(self(), {:cancel_attempt, issue_id, state})
      Map.get(Process.get(:cancel_results, %{}), state, :ok)
    end
  end

  defmodule UnreadableRunStore do
    defdelegate list_ticket_events(issue_id, opts), to: SymphonyElixir.RunStore
    defdelegate get_ticket_state(issue_id), to: SymphonyElixir.RunStore
    def get_own_state_move(_issue_id), do: {:error, :node_not_running}
  end

  # A store whose ticket events can't be read.
  defmodule UnreadableHistoryStore do
    def list_ticket_events(_issue_id, _opts), do: {:error, :timeout}
  end

  setup do
    write_workflow_file!(Workflow.workflow_file_path())
    SubIssueWait.reset_for_test(@waiting)
    Application.put_env(:symphony_elixir, :memory_tracker_recipient, self())

    # The sub-tickets are filed: each has its record, which the guard moves.
    for id <- ["c1", "c2", "c3", "c4"],
        do: :ok = RunStore.put_ticket_state(TicketState.new(Config.repo_key!(), id, %{issue_identifier: "MT-#{id}", phase: "Backlog"}))

    :ok
  end

  describe "action/2" do
    test "promotes in the waiting state, replaces in Rework, and needs Backlog sub-issues" do
      settings = Config.settings!()
      parent = parent(@waiting, [sub("c1", "Backlog"), sub("c2", "Todo")])

      assert BreakdownReview.action(parent, settings) == :promote
      assert BreakdownReview.action(%{parent | state: "Rework"}, settings) == :replace
      assert BreakdownReview.action(%{parent | sub_issues: [sub("c2", "Todo")]}, settings) == nil
      assert BreakdownReview.action(%{parent | state: "Plan Review"}, settings) == nil
      assert BreakdownReview.action(%{parent | labels: ["feature"]}, settings) == nil
      assert BreakdownReview.action(%{parent | sub_issues: nil}, settings) == nil
      assert BreakdownReview.action(nil, settings) == nil

      assert BreakdownReview.backlog_sub_issue_ids(%{parent | sub_issues: [%{id: nil, state: "Backlog"}, sub("c1", " backlog ")]}) ==
               ["c1"]
    end
  end

  describe "sub_issues_to_move/3" do
    test "an approval promotes the sub-issues in Backlog since before it" do
      history =
        history([approval()], [
          history_sub("c1", "Backlog"),
          history_sub("c2", "Backlog", state_changed_at: @planned),
          # Moved back to Backlog after the approval, as a final verification run with gaps does.
          history_sub("c3", "Backlog", state_changed_at: @later),
          # Created after the approval.
          history_sub("c4", "Backlog", created_at: @later),
          history_sub("c5", "Todo"),
          history_sub("c6", "Backlog", created_at: nil),
          history_sub(nil, "Backlog")
        ])

      assert ids(BreakdownReview.sub_issues_to_move(:promote, history, Config.settings!())) == ["c1", "c2"]
    end

    test "only a Plan Review to waiting-state move is an approval, and only as the latest state change" do
      settings = Config.settings!()
      subs = [history_sub("c1", "Backlog", created_at: ~U[2026-10-01 00:00:00Z])]

      # Symphony parking an In Progress parent approves nothing.
      parked = history([change("In Progress", @waiting, @approved)], subs)
      assert BreakdownReview.sub_issues_to_move(:promote, parked, settings) == []
      assert BreakdownReview.sub_issues_to_move(:promote, history([], subs), settings) == []

      # The latest change wins, whatever order Linear returns them in.
      reviewed_again = [change("Plan Review", @waiting, @planned), change(@waiting, "Plan Review", @approved), approval(@later)]
      approved = history(Enum.reverse(reviewed_again), subs)
      assert ids(BreakdownReview.sub_issues_to_move(:promote, approved, settings)) == ["c1"]
      assert BreakdownReview.sub_issues_to_move(:promote, history(Enum.take(reviewed_again, 2), subs), settings) == []

      no_waiting_state = %{settings | tracker: %{settings.tracker | waiting_on_sub_issues_state: nil}}
      assert BreakdownReview.sub_issues_to_move(:promote, history([approval()], subs), no_waiting_state) == []
    end

    test "a move Symphony made itself is never an approval or a rejection" do
      settings = Config.settings!()
      subs = [history_sub("c1", "Backlog")]
      approved = history([approval()], subs)

      # Symphony parking a parent that was already in Plan Review leaves the same history entry a
      # person's approval does.
      assert BreakdownReview.sub_issues_to_move(:promote, approved, settings, @approved) == []
      assert BreakdownReview.sub_issues_to_move(:promote, approved, settings, DateTime.add(@approved, -60)) == []
      assert BreakdownReview.sub_issues_to_move(:promote, approved, settings, DateTime.add(@approved, 60)) == []

      # A person's approval at another time still promotes.
      assert ids(BreakdownReview.sub_issues_to_move(:promote, approved, settings, DateTime.add(@approved, -61))) == ["c1"]
      assert ids(BreakdownReview.sub_issues_to_move(:promote, approved, settings, nil)) == ["c1"]
      assert ids(BreakdownReview.sub_issues_to_move(:promote, approved, settings)) == ["c1"]

      # A rejection at Symphony's own recorded move is Symphony's own revise of the plan, not
      # a person's: it cancels nothing. A person's rejection at another time still cancels the plan.
      rejected = history(rejection(), subs)
      assert BreakdownReview.sub_issues_to_move(:replace, rejected, settings, @approved) == []
      assert BreakdownReview.sub_issues_to_move(:replace, rejected, settings, DateTime.add(@approved, 60)) == []
      assert ids(BreakdownReview.sub_issues_to_move(:replace, rejected, settings, DateTime.add(@approved, -61))) == ["c1"]
      assert ids(BreakdownReview.sub_issues_to_move(:replace, rejected, settings, nil)) == ["c1"]
    end

    test "approves and rejects only from the plan review state" do
      settings = Config.settings!()
      subs = [history_sub("c1", "Backlog")]

      # A move out of a retired review state approves and rejects nothing.
      retired_approval = history([change("In Review", @waiting, @approved)], subs)
      assert BreakdownReview.sub_issues_to_move(:promote, retired_approval, settings) == []

      retired_rejection = [change("In Progress", "Human Review", @reviewed), change("Human Review", "Rework", @approved)]
      assert BreakdownReview.sub_issues_to_move(:replace, history(retired_rejection, subs), settings) == []

      # With the state turned off nothing approves or rejects a plan.
      off = %{settings | tracker: %{settings.tracker | plan_review_state: nil}}
      assert BreakdownReview.sub_issues_to_move(:promote, history([approval()], subs), off) == []
      assert BreakdownReview.sub_issues_to_move(:replace, history(rejection(), subs), off) == []
    end

    test "a rejection replaces the rejected plan's sub-issues in Backlog since before the move to Rework" do
      settings = Config.settings!()

      history =
        history(Enum.reverse(rejection()), [
          history_sub("c1", "Backlog"),
          # Created by the re-plan.
          history_sub("c2", "Backlog", created_at: @later),
          history_sub("c3", "In Progress"),
          # Added by a person before the breakdown run, and while the plan sat in review.
          history_sub("c4", "Backlog", created_at: ~U[2026-10-01 00:00:00Z]),
          history_sub("c5", "Backlog", created_at: ~U[2026-10-02 09:45:00Z]),
          history_sub("c6", "Backlog", created_at: @started)
        ])

      assert ids(BreakdownReview.sub_issues_to_move(:replace, history, settings)) == ["c1", "c6"]
      approved = %{history | state_changes: [approval()]}
      assert BreakdownReview.sub_issues_to_move(:replace, approved, settings) == []

      # With no move to Plan Review before the rejection there is no plan to cancel.
      unreviewed = %{history | state_changes: [change("Todo", "In Progress", @started), change("In Progress", "Rework", @approved)]}
      assert BreakdownReview.sub_issues_to_move(:replace, unreviewed, settings) == []

      # With no state change before the move to Plan Review, every earlier sub-issue is the plan's.
      reviewed_only = %{history | state_changes: Enum.drop(rejection(), 1)}
      assert ids(BreakdownReview.sub_issues_to_move(:replace, reviewed_only, settings)) == ["c1", "c4", "c6"]
    end
  end

  describe "history/2" do
    test "reads the parent's moves and its sub-issues' filing from the record" do
      put_history("parent", [change("In Progress", "Plan Review", @reviewed), change("Plan Review", "Plan Review", @reviewed), approval()], [
        history_sub("c1", "Backlog", state_changed_at: @planned),
        history_sub("c2", "Backlog", created_at: nil)
      ])

      parent = parent(@waiting, [sub("c1", "Backlog"), sub("c2", "Backlog"), %{id: nil, identifier: nil, state: "Backlog"}])

      assert {:ok, %{state_changes: changes, sub_issues: [c1, c2, unknown]}} = BreakdownReview.history(parent, RunStore)
      assert changes == [change("In Progress", "Plan Review", @reviewed), approval()]
      assert %{id: "c1", created_at: @planned, state_changed_at: @planned} = c1
      # A sub-issue no run of Symphony's filed, or one without a record, has neither time.
      assert %{id: "c2", created_at: nil, state_changed_at: nil} = c2
      assert %{id: nil, created_at: nil, state_changed_at: nil} = unknown

      assert {:ok, %{sub_issues: []}} = BreakdownReview.history(%{parent | sub_issues: :unknown}, RunStore)
      assert {:error, :timeout} = BreakdownReview.history(parent, UnreadableHistoryStore)
    end
  end

  describe "move/3" do
    test "promotes to Todo and cancels in whichever canceled state the team has" do
      assert {:ok, "Todo"} = BreakdownReview.move(:promote, "c1", Tracker.Memory)
      assert_received {:memory_tracker_state_update, "c1", "Todo"}

      assert {:ok, "Canceled"} = BreakdownReview.move(:replace, "c1", CancelTracker)
      assert_received {:cancel_attempt, "c1", "Canceled"}
      refute_received {:cancel_attempt, "c1", "Cancelled"}

      Process.put(:cancel_results, %{"Canceled" => {:error, :state_not_found}})
      assert {:ok, "Cancelled"} = BreakdownReview.move(:replace, "c1", CancelTracker)
      assert_received {:cancel_attempt, "c1", "Cancelled"}

      Application.put_env(:symphony_elixir, :memory_tracker_update_issue_state_result, {:error, :boom})
      capture_log(fn -> assert {:error, :boom} = BreakdownReview.move(:promote, "c1", Tracker.Memory) end)
      Application.delete_env(:symphony_elixir, :memory_tracker_update_issue_state_result)

      Process.put(:cancel_results, %{"Canceled" => {:error, :state_not_found}, "Cancelled" => {:error, :state_not_found}})
      assert {:error, :state_not_found} = BreakdownReview.move(:replace, "c1", CancelTracker)
      assert_received {:cancel_attempt, "c1", "Cancelled"}

      Process.put(:cancel_results, %{"Canceled" => {:error, :boom}})
      assert {:error, :boom} = BreakdownReview.move(:replace, "c1", CancelTracker)
      refute_received {:cancel_attempt, "c1", "Cancelled"}

      assert BreakdownReview.target(:promote) == "Todo"
      assert BreakdownReview.target(:replace) == "Canceled"

      assert BreakdownReview.comment(:promote, ["TP-1", "TP-2"]) == "Promoted to Todo: TP-1, TP-2"
      assert BreakdownReview.comment(:replace, ["TP-3"]) == "Cancelled for re-plan: TP-3 (restore from Canceled if needed)"
    end
  end

  describe "orchestrator" do
    test "approving the plan moves every Backlog sub-ticket to Todo in one poll and leaves the others alone" do
      parent =
        parent(@waiting, [sub("c1", "Backlog"), sub("c2", "Backlog"), sub("c3", "Todo"), sub("c4", "In Progress"), sub("c5", "Done")])

      put_history("parent", [approval()], [
        history_sub("c1", "Backlog"),
        history_sub("c2", "Backlog"),
        history_sub("c3", "Todo", state_changed_at: @later),
        history_sub("c4", "In Progress", state_changed_at: @later),
        history_sub("c5", "Done", state_changed_at: @later)
      ])

      log = capture_log([level: :info], fn -> send(self(), {:reviewed, review([parent], orchestrator_state())}) end)
      assert_received {:reviewed, state}

      assert_received {:memory_tracker_state_update, "c1", "Todo"}
      assert_received {:memory_tracker_state_update, "c2", "Todo"}
      refute_received {:memory_tracker_state_update, _id, _state}
      assert log =~ "Moved 2 sub-issue(s) of breakdown parent to Todo (MT-c1, MT-c2)"
      assert_received {:memory_tracker_comment, "parent", "Promoted to Todo: MT-c1, MT-c2"}
      refute_received {:memory_tracker_comment, _id, _body}
      assert state.breakdown_reviews == %{"parent" => ["c1", "c2"]}

      # Re-polling the same candidate promotes nothing again.
      assert review([parent], state) == state

      # Once the parent needs nothing it is forgotten.
      promoted = %{parent | sub_issues: [sub("c1", "Todo"), sub("c2", "Todo")]}
      assert review([promoted], state).breakdown_reviews == %{}
    end

    test "a sub-ticket moved back to Backlog after the approval stays there" do
      parent = parent(@waiting, [sub("c1", "Backlog"), sub("c2", "Done")])
      put_history("parent", [approval()], [history_sub("c1", "Backlog", state_changed_at: @later), history_sub("c2", "Done")])

      state = review([parent], orchestrator_state())

      refute_received {:memory_tracker_state_update, _id, _state}
      refute_received {:memory_tracker_comment, _id, _body}
      assert state.breakdown_reviews == %{"parent" => ["c1"]}

      # After a restart it is read again, and still left alone.
      assert review([parent], orchestrator_state()).breakdown_reviews == state.breakdown_reviews
      refute_received {:memory_tracker_state_update, _id, _state}
    end

    test "a parent parked from In Progress, running, or in another state is not promoted" do
      parked = parent(@waiting, [sub("c1", "Backlog")])
      put_history("parent", [change("In Progress", @waiting, @approved)], [history_sub("c1", "Backlog")])

      state = review([parked, %{parked | id: "in-review", state: "Plan Review"}], orchestrator_state())
      refute_received {:memory_tracker_state_update, _id, _state}
      assert state.breakdown_reviews == %{"parent" => ["c1"]}

      running = %{orchestrator_state() | running: %{"parent" => %{}}}
      assert review([parked], running).breakdown_reviews == %{}
      claimed = %{orchestrator_state() | claimed: MapSet.new(["parent"]), breakdown_reviews: %{"parent" => []}}
      assert review([parked], claimed).breakdown_reviews == %{"parent" => []}
    end

    test "Symphony's own move to the waiting state promotes nothing; a person's later approval does" do
      parent = parent(@waiting, [sub("c1", "Backlog"), sub("c2", "Backlog")])
      subs = [history_sub("c1", "Backlog"), history_sub("c2", "Backlog")]

      # Linear records Symphony's park of a Plan Review parent as Plan Review to the waiting state.
      :ok = RunStore.put_own_state_move("parent", DateTime.add(@approved, 2))
      put_history("parent", [approval()], subs)

      state = review([parent], orchestrator_state())
      refute_received {:memory_tracker_state_update, _id, _state}
      refute_received {:memory_tracker_comment, _id, _body}
      assert state.breakdown_reviews == %{"parent" => ["c1", "c2"]}

      # After a restart it is read again, and still promotes nothing.
      assert review([parent], orchestrator_state()).breakdown_reviews == %{"parent" => ["c1", "c2"]}
      refute_received {:memory_tracker_state_update, _id, _state}

      # The human sends it back to Plan Review and approves it.
      put_history("parent", [change(@waiting, "Plan Review", @later), approval(DateTime.add(@later, 300))], [])
      review([parent], orchestrator_state())
      assert_received {:memory_tracker_state_update, "c1", "Todo"}
      assert_received {:memory_tracker_state_update, "c2", "Todo"}
    end

    test "nothing is promoted while Symphony's own moves cannot be read" do
      parent = parent(@waiting, [sub("c1", "Backlog")])
      put_history("parent", [approval()], [history_sub("c1", "Backlog")])

      log =
        capture_log(fn ->
          state = review([parent], orchestrator_state(), run_store: UnreadableRunStore)
          assert state.breakdown_reviews == %{}
        end)

      assert log =~ "Failed to read Symphony's own moves of breakdown parent"
      refute_received {:memory_tracker_state_update, _id, _state}
    end

    test "a failed read or move is retried on the next poll" do
      parent = parent(@waiting, [sub("c1", "Backlog")])

      log =
        capture_log(fn ->
          assert review([parent], orchestrator_state(), run_store: UnreadableHistoryStore).breakdown_reviews == %{}
        end)

      assert log =~ "Failed to read breakdown parent history"
      assert log =~ ":timeout"

      put_history("parent", [approval()], [history_sub("c1", "Backlog")])
      %{phase_at: filed_at} = RunStore.get_ticket_state("c1")
      Application.put_env(:symphony_elixir, :memory_tracker_update_issue_state_result, {:error, :boom})

      log = capture_log(fn -> assert review([parent], orchestrator_state()).breakdown_reviews == %{} end)
      assert log =~ "Failed to move sub-issue MT-c1 of breakdown parent to Todo"
      refute log =~ "Moved"
      refute_received {:memory_tracker_comment, _id, _body}

      # The refused move left the record in Todo, for the reconciler to project; here the sub-ticket
      # is back in Backlog, so the next poll moves it again. A failed comment is logged; the
      # sub-issues moved, so the review is done.
      assert %{phase: "Todo"} = RunStore.get_ticket_state("c1")
      :ok = RunStore.update_ticket_state("c1", %{phase: "Backlog", phase_at: filed_at})
      Application.delete_env(:symphony_elixir, :memory_tracker_update_issue_state_result)
      Application.put_env(:symphony_elixir, :memory_tracker_create_comment_result, {:error, :boom})
      log = capture_log(fn -> assert review([parent], orchestrator_state()).breakdown_reviews == %{"parent" => ["c1"]} end)
      assert log =~ "Failed to comment on breakdown parent"
      assert log =~ ":boom"
      Application.delete_env(:symphony_elixir, :memory_tracker_create_comment_result)
    end

    test "after promotion only the sub-ticket no stored dependency holds dispatches first" do
      state = orchestrator_state()
      repo_key = Config.repo_key!()
      for {id, identifier} <- [{"c1", "MT-71"}, {"c2", "MT-72"}, {"c3", "MT-73"}], do: :ok = RunStore.put_ticket_state(TicketState.new(repo_key, id, %{phase: "Todo", issue_identifier: identifier}))
      :ok = RunStore.add_dependency("c2", "c1", :done)
      :ok = RunStore.add_dependency("c3", "c1", :done)
      :ok = RunStore.add_dependency("c3", "c2", :done)
      first = %Issue{id: "c1", identifier: "MT-71", title: "First", state: "Todo"}
      second = %Issue{id: "c2", identifier: "MT-72", title: "Second", state: "Todo"}
      verification = %Issue{id: "c3", identifier: "MT-73", title: "Final verification: X", state: "Todo"}

      assert Orchestrator.should_dispatch_issue_for_test(first, state)
      refute Orchestrator.should_dispatch_issue_for_test(second, state)
      refute Orchestrator.should_dispatch_issue_for_test(verification, state)

      :ok = RunStore.update_ticket_state("c1", %{phase: "Done"})
      :ok = RunStore.update_ticket_state("c2", %{phase: "In Progress"})
      assert Orchestrator.should_dispatch_issue_for_test(second, state)
      refute Orchestrator.should_dispatch_issue_for_test(verification, state)
    end

    test "rejecting the plan cancels its Backlog sub-tickets before the re-plan dispatches, without touching new ones" do
      write_workflow_file!(Workflow.workflow_file_path(), tracker_active_states: ["Todo", "In Progress", "Rework"])

      parent = parent("Rework", [sub("c1", "Backlog"), sub("c2", "Todo"), sub("c3", "Backlog"), sub("c4", "Backlog"), sub("c5", "Backlog")])

      put_history("parent", rejection(), [
        history_sub("c1", "Backlog"),
        history_sub("c2", "Todo"),
        history_sub("c3", "Backlog", created_at: @later),
        # A person parked these under the parent before the breakdown run and during the review.
        history_sub("c4", "Backlog", created_at: ~U[2026-10-01 00:00:00Z]),
        history_sub("c5", "Backlog", created_at: ~U[2026-10-02 09:45:00Z])
      ])

      # Open sub-issues hold a breakdown parent, but not one in Rework; it waits only for the cancel.
      state = orchestrator_state()
      refute Orchestrator.should_dispatch_issue_for_test(parent, state)

      log = capture_log([level: :info], fn -> send(self(), {:reviewed, review([parent], state)}) end)
      assert_received {:reviewed, state}

      assert_received {:memory_tracker_state_update, "c1", "Canceled"}
      refute_received {:memory_tracker_state_update, _id, _state}
      assert log =~ "Moved 1 sub-issue(s) of breakdown parent to Canceled (MT-c1)"
      assert_received {:memory_tracker_comment, "parent", "Cancelled for re-plan: MT-c1 (restore from Canceled if needed)"}
      refute_received {:memory_tracker_comment, _id, _body}
      assert Orchestrator.should_dispatch_issue_for_test(parent, state)

      # The re-plan's own sub-tickets do not hold it either.
      replanned = %{parent | sub_issues: [sub("c1", "Canceled"), sub("c2", "Todo"), sub("c3", "Backlog")]}
      no_backlog = %{replanned | sub_issues: [sub("c1", "Canceled"), sub("c2", "Todo")]}
      assert Orchestrator.should_dispatch_issue_for_test(no_backlog, orchestrator_state())

      capture_log(fn ->
        assert review([replanned], orchestrator_state(), run_store: UnreadableHistoryStore).breakdown_reviews == %{}
      end)

      refute Orchestrator.should_dispatch_issue_for_test(replanned, orchestrator_state())
    end

    test "records a plan verdict signal for each promoted sub-ticket" do
      repo_key = "default"
      RunStore.delete_ticket_state("c1")
      parent = %{parent(@waiting, [sub("c1", "Backlog")]) | repo_key: repo_key}
      put_history("parent", [approval()], [history_sub("c1", "Backlog")])

      review([parent], orchestrator_state())

      assert [%{name: "plan verdict", details: %{outcome: "approve", sub_issue: "MT-c1", to: "Todo"}}] =
               ticket_signals("c1")
    end

    test "records a deprioritized signal for each replaced sub-ticket" do
      repo_key = "default"
      RunStore.delete_ticket_state("c1")
      parent = %{parent("Rework", [sub("c1", "Backlog")]) | repo_key: repo_key}
      put_history("parent", rejection(), [history_sub("c1", "Backlog")])

      review([parent], orchestrator_state())

      assert [%{name: "deprioritized", details: %{outcome: "changes", sub_issue: "MT-c1", to: "Canceled"}}] =
               ticket_signals("c1")
    end

    test "a team that spells it Cancelled leaves the replaced sub-ticket's record in Cancelled" do
      repo_key = "default"
      RunStore.delete_ticket_state("c1")
      :ok = RunStore.put_ticket_state(TicketState.new(repo_key, "c1", %{phase: "Backlog", issue_identifier: "MT-c1"}))
      parent = %{parent("Rework", [sub("c1", "Backlog")]) | repo_key: repo_key}
      put_history("parent", rejection(), [history_sub("c1", "Backlog")])
      results = [{:error, :state_not_found}, :ok]
      Application.put_env(:symphony_elixir, :memory_tracker_update_issue_state_result, results)

      log = capture_log(fn -> review([parent], orchestrator_state()) end)

      assert_received {:memory_tracker_state_update, "c1", "Cancelled"}
      record = RunStore.get_ticket_state("c1")
      assert record.phase == "Cancelled"
      assert [%{name: "deprioritized", details: %{to: "Cancelled"}}] = ticket_signals("c1")
      refute log =~ "Linear refused the move"
    end

    test "a poll cycle promotes an approved parent's sub-tickets" do
      Application.put_env(:symphony_elixir, :memory_tracker_issues, [
        %{parent(@waiting, [sub("c1", "Backlog"), sub("c2", "Done")]) | id: "parent-poll", team: %{key: "Test"}}
      ])

      put_history("parent-poll", [approval()], [history_sub("c1", "Backlog"), history_sub("c2", "Done")])

      # Each sub-ticket's own record names the parent and holds its state; the poll returns the parent alone.
      for {id, phase} <- [{"c1", "Backlog"}, {"c2", "Done"}] do
        filed = %{issue_identifier: "MT-#{id}", phase: phase, parent: %{identifier: "MT-1"}, observed_at: DateTime.utc_now()}
        :ok = RunStore.put_ticket_state(TicketState.new("default", id, filed))
      end

      orchestrator_name = Module.concat(__MODULE__, :ReviewOrchestrator)
      {:ok, pid} = Orchestrator.start_link(name: orchestrator_name)

      on_exit(fn ->
        if Process.alive?(pid), do: GenServer.stop(pid)
      end)

      send(pid, :run_poll_cycle)

      assert_receive {:memory_tracker_state_update, "c1", "Todo"}, 2_000
      refute_receive {:memory_tracker_state_update, "c2", _state}, 100
    end
  end

  defp review(issues, state, opts \\ []), do: Orchestrator.review_breakdown_parents_for_test(issues, state, opts)

  defp parent(state, sub_issues) do
    %Issue{id: "parent", identifier: "MT-1", title: "Groom into sub-tickets", state: state, labels: ["breakdown"], sub_issues: sub_issues}
  end

  defp sub(id, state), do: %{id: id, identifier: "MT-#{id}", state: state}

  defp history(changes, sub_issues), do: %{state_changes: changes, sub_issues: sub_issues}

  defp history_sub(id, state, opts \\ []) do
    %{
      id: id,
      identifier: "MT-#{id}",
      state: state,
      created_at: Keyword.get(opts, :created_at, @planned),
      state_changed_at: Keyword.get(opts, :state_changed_at)
    }
  end

  defp rejection do
    [change("Todo", "In Progress", @started), change("In Progress", "Plan Review", @reviewed), change("Plan Review", "Rework", @approved)]
  end

  defp approval(at \\ @approved), do: change("Plan Review", @waiting, at)

  defp change(from, to, at), do: %{at: at, from: from, to: to}

  # The parent's history as Symphony's record holds it: its moves as `phase.entered` events, each
  # sub-issue's filing as the parent's `ticket.filed` event, and a sub-issue's latest state change
  # as its own record's `phase_at`.
  defp put_history(issue_id, changes, sub_issues) do
    repo_key = Config.repo_key!()

    moves =
      for change <- changes,
          do: event(repo_key, issue_id, "phase.entered", %{from: change.from, to: change.to}, change.at)

    filed =
      for %{created_at: %DateTime{} = at} = sub <- sub_issues do
        payload = %{identifier: sub.identifier, kind: "split_off", title: "Sub"}
        event(repo_key, issue_id, "ticket.filed", payload, at)
      end

    events = Enum.sort_by(moves ++ filed, & &1.at, DateTime)
    if events != [], do: {:ok, _events} = RunStore.append_ticket_events(events)

    for %{id: id, state_changed_at: %DateTime{} = at} <- sub_issues,
        do: :ok = RunStore.put_ticket_state(TicketState.new(repo_key, id, %{phase: "Backlog", phase_at: at}))

    :ok
  end

  defp event(repo_key, issue_id, type, payload, at), do: %Event{repo_key: repo_key, issue_id: issue_id, type: type, payload: payload, at: at}

  defp ids(sub_issues), do: Enum.map(sub_issues, & &1.id)

  defp orchestrator_state do
    %Orchestrator.State{
      max_concurrent_agents: 3,
      running: %{},
      claimed: MapSet.new(),
      codex_totals: %{input_tokens: 0, output_tokens: 0, total_tokens: 0, seconds_running: 0},
      retry_attempts: %{}
    }
  end
end
