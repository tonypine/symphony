defmodule SymphonyElixir.RetiredStatesTest do
  # Logs are captured from every process, so these tests don't run alongside each other. Each keeps
  # its drain report in a record of its own: a running orchestrator's poll writes the global one.
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias SymphonyElixir.Linear.Issue
  alias SymphonyElixir.{RetiredStates, TicketState}

  # The run store the report reads the tickets' records from: every record (`:retired_states_result`)
  # and one by id, where a ticket that left the report landed (`:landed_result`).
  defmodule FakeStore do
    def list_all_ticket_states do
      send(self(), :fetched)
      Process.get(:retired_states_result, [])
    end

    def get_ticket_state(id) do
      send(self(), {:fetched_id, id})

      case Process.get(:landed_result, %{}) do
        %{} = records -> Map.get(records, id)
        error -> error
      end
    end
  end

  setup do
    record = {__MODULE__, make_ref()}
    Process.put(:drain_record, record)
    on_exit(fn -> RetiredStates.reset_for_test(record) end)
  end

  defp report(opts), do: RetiredStates.report([store: FakeStore, record: Process.get(:drain_record)] ++ opts)
  defp refresh_if_due(opts), do: RetiredStates.refresh_if_due([store: FakeStore, record: Process.get(:drain_record)] ++ opts)

  # Symphony's record of a ticket in `phase`.
  defp ticket(id, identifier, phase, labels \\ []),
    do: TicketState.new("repo-retired", id, %{issue_identifier: identifier, phase: phase, labels: labels})

  defp drain_report, do: RetiredStates.drain_report(Process.get(:drain_record))

  test "reads the retired states" do
    assert RetiredStates.states() == ["Auto Review", "In Review", "Human Review", "Plan Review"]
  end

  test "a ticket still in Plan Review is a straggler the Director moves to Todo, where the Conductor plans it" do
    Process.put(:retired_states_result, [ticket("issue-7", "TP-7", "Plan Review", ["plan"]), ticket("issue-8", "TP-8", " plan review ")])

    log = capture_log(fn -> assert [%Issue{identifier: "TP-7"}, %Issue{identifier: "TP-8"}] = report(now_ms: 5) end)

    assert log =~
             "TP-7 is still in the retired Plan Review state, waiting on nothing: no path dispatches or moves on from this state: " <>
               "move it with Move to… in the Director to Todo, where the Conductor plans it"

    assert [%{identifier: "TP-7", wait: :retired}, %{identifier: "TP-8", wait: :retired}] = drain_report().stragglers
  end

  test "names each ticket still in a retired state loudly, with the move that frees it" do
    Process.put(:retired_states_result, [ticket("issue-1", "TP-873", "Auto Review"), ticket("issue-9", "TP-9", "In Progress")])

    log = capture_log(fn -> assert [%Issue{id: "issue-1", identifier: "TP-873", state: "Auto Review"}] = report(now_ms: 5) end)

    assert_received :fetched
    assert log =~ "[error]"
    assert log =~ "TP-873 is still in the retired Auto Review state, waiting on nothing: no path dispatches or moves on from this state"
    assert log =~ "move it with Move to… in the Director to Code Review (its PR is open) or In Progress"

    assert %{stragglers: [%{identifier: "TP-873", wait: :retired}], landed: [], checked_at_ms: 5} =
             drain_report()
  end

  test "another report between a test's report and its read leaves the test's record as it was" do
    on_exit(&RetiredStates.reset_for_test/0)
    Process.put(:retired_states_result, [ticket("issue-1", "TP-873", "Auto Review")])
    capture_log(fn -> report(now_ms: 5) end)

    # What a running orchestrator's poll does: the global record, on its own clock.
    Process.put(:retired_states_result, [])
    capture_log(fn -> RetiredStates.report(store: FakeStore, now_ms: 9) end)

    assert %{stragglers: [%{identifier: "TP-873"}], landed: [], checked_at_ms: 5} = drain_report()
  end

  test "names each ticket left in In Review or Human Review loudly, with what it waits on" do
    records = [
      ticket("p", "TP-1", "Human Review", ["Plan"]),
      ticket("d", "TP-2", "Human Review"),
      ticket("n", "TP-3", "In Review", ["Needs Decision"]),
      ticket("b", "TP-4", "In Review", ["Blocked"]),
      ticket("s", "TP-5", "In Review")
    ]

    Process.put(:retired_states_result, records)
    log = capture_log(fn -> report([]) end)

    # A `plan` label names no wait of its own: the plan's review is gone.
    assert log =~ "TP-1 is still in the retired Human Review state, waiting on an open decision for a person"
    assert log =~ "TP-2 is still in the retired Human Review state, waiting on an open decision for a person"
    assert log =~ "TP-3 is still in the retired In Review state, waiting on an open decision for a person: move it with Move to… in the Director into its phase; a Needs Decision hold keeps it there"
    assert log =~ "TP-4 is still in the retired In Review state, waiting on blocked QA"
    assert log =~ "TP-5 is still in the retired In Review state, waiting on a supervisor check of its PR"
    assert log =~ "[error]"
    refute log =~ "Could not check for tickets"

    assert Enum.map(drain_report().stragglers, & &1.wait) ==
             [:open_decision, :open_decision, :open_decision, :blocked_qa, :supervisor_check]
  end

  test "a ticket that leaves the report is logged with where it landed" do
    Process.put(:retired_states_result, [ticket("p", "TP-1", "Human Review", ["plan"]), ticket("q", nil, "In Review")])
    capture_log(fn -> report([]) end)

    Process.put(:retired_states_result, [])
    Process.put(:landed_result, %{"p" => ticket("p", "TP-1", "Plan Review")})
    log = capture_log([level: :info], fn -> report([]) end)

    assert_received {:fetched_id, "p"}
    assert_received {:fetched_id, "q"}
    assert log =~ "TP-1 left the Human Review state for Plan Review; it is off the drain report"
    assert log =~ "q left the In Review state for a state that could not be read"

    assert %{stragglers: [], landed: [%{identifier: "TP-1", from: "Human Review", to: "Plan Review"}, %{id: "q", to: nil}]} =
             drain_report()
  end

  test "a landing whose state can't be read is still recorded" do
    Process.put(:retired_states_result, [ticket("p", "TP-1", "In Review")])
    capture_log(fn -> report([]) end)

    Process.put(:retired_states_result, [])
    Process.put(:landed_result, {:error, :boom})
    capture_log(fn -> report([]) end)

    assert [%{identifier: "TP-1", to: nil}] = drain_report().landed
  end

  test "refreshes only once the last report is old enough" do
    capture_log(fn -> assert refresh_if_due(now_ms: 0) == :ok end)
    assert_received :fetched

    assert refresh_if_due(now_ms: 1_000) == :ok
    refute_received :fetched

    capture_log(fn -> assert refresh_if_due(now_ms: 5 * 60 * 1000) == :ok end)
    assert_received :fetched
  end

  test "a refresh logs only the stragglers that are new since the last report" do
    known = ticket("k", "TP-10", "In Review")
    Process.put(:retired_states_result, [known])
    capture_log(fn -> report(now_ms: 0) end)

    refute capture_log(fn -> refresh_if_due(now_ms: 5 * 60 * 1000) end) =~ "TP-10"

    fresh = ticket("f", "TP-11", "Auto Review")
    Process.put(:retired_states_result, [known, fresh])
    log = capture_log(fn -> refresh_if_due(now_ms: 10 * 60 * 1000) end)

    assert log =~ "[error]"
    assert log =~ "TP-11 is still in the retired Auto Review state"
    refute log =~ "TP-10"
  end

  test "refresh_if_due reads the clock when none is given" do
    capture_log(fn -> assert refresh_if_due([]) == :ok end)
    assert is_integer(drain_report().checked_at_ms)
  end

  test "reports nothing when no ticket is left there" do
    refute capture_log(fn -> assert report([]) == [] end) =~ "is still in the retired"
  end

  test "records that can't be read are a warning, not a crash, and keep the last report" do
    Process.put(:retired_states_result, {:error, :mnesia_down})

    log = capture_log(fn -> assert report([]) == [] end)

    assert log =~ "Could not check for tickets left in a retired state (Auto Review, In Review, Human Review, Plan Review): :mnesia_down"
    assert %{stragglers: [], landed: [], checked_at_ms: checked} = drain_report()
    assert is_integer(checked)
  end

  test "a failed read waits the full interval before the next one" do
    Process.put(:retired_states_result, [ticket("issue-1", "TP-1", "In Review")])
    capture_log(fn -> report(now_ms: 0) end)
    assert_received :fetched

    Process.put(:retired_states_result, {:error, :mnesia_down})
    capture_log(fn -> refresh_if_due(now_ms: 5 * 60 * 1000) end)
    assert_received :fetched
    assert %{stragglers: [%{identifier: "TP-1"}], checked_at_ms: 300_000} = drain_report()

    assert refresh_if_due(now_ms: 5 * 60 * 1000 + 1_000) == :ok
    refute_received :fetched
  end

  test "a ticket without an identifier is named by its id" do
    Process.put(:retired_states_result, [ticket("issue-2", nil, "Auto Review")])

    assert capture_log(fn -> report([]) end) =~ "issue-2 is still in the retired Auto Review state"
  end

  test "a ticket without a state waits on a supervisor check" do
    assert {:supervisor_check, _waits_on, _move} = RetiredStates.wait(%{id: "x", state: nil, labels: nil})
  end
end
