defmodule SymphonyElixir.Tracker.LinearReferenceTest do
  use SymphonyElixir.TestSupport

  alias SymphonyElixir.{RunStore, SubIssueWait, TicketState, Tracker, TransitionGuard}

  @linear_ref %{system: "linear", id: "lin-uuid-7", key: "LIN-7", url: "https://linear.app/acme/issue/LIN-7"}

  setup do
    Application.put_env(:symphony_elixir, :memory_tracker_recipient, self())
    Application.put_env(:symphony_elixir, :memory_tracker_issues, [%Issue{id: "lin-uuid-7", identifier: "LIN-7", state: "Todo"}])
    on_exit(fn -> Application.delete_env(:symphony_elixir, :memory_tracker_issues) end)

    # A ticket whose own id and identifier differ from its Linear issue's, as a Symphony-issued id will.
    :ok = RunStore.put_ticket_state(TicketState.new("default", "sym-104", %{issue_identifier: "QA-104", references: [@linear_ref]}))
    # A ticket with no Linear issue.
    :ok = RunStore.put_ticket_state(TicketState.new("default", "sym-local", %{issue_identifier: "QA-300", references: []}))
    :ok
  end

  test "every call to Linear about a ticket addresses the issue by its linear reference's id" do
    assert :ok = Tracker.create_comment("sym-104", "hello")
    assert_received {:memory_tracker_comment, "lin-uuid-7", "hello"}

    assert {:ok, _id} = Tracker.create_comment_with_id("sym-104", "with id")
    assert_received {:memory_tracker_comment, "lin-uuid-7", "with id"}

    assert :ok = Tracker.create_reply("sym-104", "comment-1", "reply")
    assert_received {:memory_tracker_reply, "lin-uuid-7", "comment-1", "reply"}

    assert :ok = Tracker.update_issue_state("sym-104", "In Progress")
    assert_received {:memory_tracker_state_update, "lin-uuid-7", "In Progress"}

    assert :ok = Tracker.update_issue_description("sym-104", "text")
    assert_received {:memory_tracker_description_update, "lin-uuid-7", "text"}

    assert :ok = Tracker.update_issue_priority("sym-104", 2)
    assert_received {:memory_tracker_priority_updated, "lin-uuid-7", 2}

    assert :ok = Tracker.add_issue_label("sym-104", "backend")
    assert_received {:memory_tracker_label_added, "lin-uuid-7", "backend"}

    assert :ok = Tracker.remove_issue_label("sym-104", "backend")
    assert_received {:memory_tracker_label_removed, "lin-uuid-7", "backend"}

    assert :ok = Tracker.set_machine_label("sym-104", "Blocked")
    assert_received {:memory_tracker_label_added, "lin-uuid-7", "Blocked"}

    assert :ok = Tracker.clear_machine_label("sym-104", "Blocked")
    assert_received {:memory_tracker_label_removed, "lin-uuid-7", "Blocked"}

    assert :ok = Tracker.add_related("sym-104", "lin-other")
    assert_received {:memory_tracker_related_added, "lin-uuid-7", "lin-other"}

    # A link names a ticket by its id, its own identifier or an external key: each reaches Linear as
    # the linear reference's id.
    assert :ok = Tracker.add_related("QA-104", "lin-other")
    assert_received {:memory_tracker_related_added, "lin-uuid-7", "lin-other"}

    assert :ok = Tracker.add_related("LIN-7", "sym-104")
    assert_received {:memory_tracker_related_added, "lin-uuid-7", "lin-uuid-7"}

    assert :ok = Tracker.create_comment("QA-104", "by identifier")
    assert_received {:memory_tracker_comment, "lin-uuid-7", "by identifier"}

    assert {:ok, [%Issue{id: "lin-uuid-7"}]} = Tracker.fetch_issue_states_by_ids(["sym-104"])
    assert_received {:memory_tracker_fetch_issue_states_by_ids, ["lin-uuid-7"]}
  end

  test "an id no record holds is Linear's own and passes as it is" do
    assert :ok = Tracker.create_comment("lin-unfiled", "hello")
    assert_received {:memory_tracker_comment, "lin-unfiled", "hello"}
  end

  test "for a ticket with no linear reference, a write makes no Linear call and does not fail" do
    assert :ok = Tracker.create_comment("sym-local", "hello")
    assert {:ok, nil} = Tracker.create_comment_with_id("sym-local", "with id")
    assert :ok = Tracker.create_reply("sym-local", "comment-1", "reply")
    assert :ok = Tracker.update_issue_state("sym-local", "In Progress")
    assert :ok = Tracker.update_issue_description("sym-local", "text")
    assert :ok = Tracker.update_issue_priority("sym-local", 2)
    assert :ok = Tracker.add_issue_label("sym-local", "backend")
    assert :ok = Tracker.remove_issue_label("sym-local", "backend")
    assert :ok = Tracker.set_machine_label("sym-local", "Blocked")
    assert :ok = Tracker.clear_machine_label("sym-local", "Blocked")
    assert :ok = Tracker.add_related("sym-local", "sym-104")
    assert :ok = Tracker.add_related("sym-104", "sym-local")
    assert :ok = Tracker.add_related("QA-300", "QA-104")
    assert :ok = Tracker.add_related("LIN-7", "QA-300")
    assert {:ok, []} = Tracker.fetch_issue_states_by_ids(["sym-local"])

    refute_received {:memory_tracker_comment, _id, _body}
    refute_received {:memory_tracker_reply, _id, _parent, _body}
    refute_received {:memory_tracker_state_update, _id, _state}
    refute_received {:memory_tracker_description_update, _id, _text}
    refute_received {:memory_tracker_priority_updated, _id, _priority}
    refute_received {:memory_tracker_label_added, _id, _label}
    refute_received {:memory_tracker_label_removed, _id, _label}
    refute_received {:memory_tracker_related_added, _related, _id}
    refute_received {:memory_tracker_fetch_issue_states_by_ids, _ids}
  end

  # The orchestrator hands these lanes the boundary itself, never the raw adapter, so their writes
  # resolve the ticket's linear reference too.
  describe "a parent closing to Done once its sub-tickets finish" do
    test "moves and comments on the Linear issue of the parent's linear reference" do
      sub_issues = [%{id: "c", identifier: "QA-105", state: "Done"}]
      parent = %Issue{id: "sym-104", identifier: "QA-104", repo_key: "default", state: "Waiting on sub-tickets", sub_issues: sub_issues}

      capture_log([level: :info], fn -> assert :ok = SubIssueWait.close(parent, Tracker) end)

      assert_received {:memory_tracker_state_update, "lin-uuid-7", "Done"}
      assert_received {:memory_tracker_comment, "lin-uuid-7", "Every sub-ticket is finished" <> _rest}
      refute_received {:memory_tracker_state_update, "sym-104", _state}
      refute_received {:memory_tracker_comment, "sym-104", _body}
      assert %{phase: "Done"} = RunStore.get_ticket_state("sym-104")
    end

    test "with no linear reference, moves the record to Done and calls no Linear" do
      parent = %Issue{id: "sym-local", identifier: "QA-300", repo_key: "default", state: "Waiting on sub-tickets", sub_issues: []}

      capture_log([level: :info], fn -> assert :ok = SubIssueWait.close(parent, Tracker) end)

      refute_received {:memory_tracker_state_update, _id, _state}
      refute_received {:memory_tracker_comment, _id, _body}
      assert %{phase: "Done"} = RunStore.get_ticket_state("sym-local")
    end
  end

  describe "a sub-ticket a split promotes, or the Director cancels" do
    test "moves the Linear issue of the sub-ticket's linear reference" do
      assert :ok = TransitionGuard.perform("sym-104", :sub_ticket_promote, %{repo_key: "default"}, tracker: Tracker)
      assert_received {:memory_tracker_state_update, "lin-uuid-7", "Todo"}

      assert :ok = TransitionGuard.perform("sym-104", :director_move, %{repo_key: "default", target: "Canceled"}, tracker: Tracker)
      assert_received {:memory_tracker_state_update, "lin-uuid-7", "Canceled"}

      refute_received {:memory_tracker_state_update, "sym-104", _state}
    end

    test "with no linear reference, moves the record and calls no Linear" do
      assert :ok = TransitionGuard.perform("sym-local", :sub_ticket_promote, %{repo_key: "default"}, tracker: Tracker)
      assert %{phase: "Todo"} = RunStore.get_ticket_state("sym-local")

      assert :ok = TransitionGuard.perform("sym-local", :director_move, %{repo_key: "default", target: "Canceled"}, tracker: Tracker)
      assert %{phase: "Canceled"} = RunStore.get_ticket_state("sym-local")

      refute_received {:memory_tracker_state_update, _id, _state}
    end
  end

  test "no ids, or an id that is not a string, go to the tracker as they are" do
    assert {:ok, []} = Tracker.fetch_issue_states_by_ids([])
    assert_received {:memory_tracker_fetch_issue_states_by_ids, []}

    assert {:ok, []} = Tracker.fetch_issue_states_by_ids([nil])
    assert_received {:memory_tracker_fetch_issue_states_by_ids, [nil]}

    assert :ok = Tracker.update_issue_state(nil, "Todo")
    assert_received {:memory_tracker_state_update, nil, "Todo"}
  end
end
