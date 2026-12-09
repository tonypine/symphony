defmodule SymphonyElixir.StateMachineTest do
  use SymphonyElixir.TestSupport

  alias SymphonyElixir.StateMachine

  describe "flow_active_states/0" do
    test "is the flow's own states besides its phases, the same for every install" do
      assert StateMachine.flow_active_states() == ["Todo", "In Progress", "Rework", "Merging"]
    end
  end

  describe "active_states/1" do
    test "adds the waiting state and the dispatchable phase states to the flow's, deduplicated, but never Plan Review" do
      settings = %{
        tracker: %{waiting_on_sub_issues_state: " merging "},
        code_review_state: "Code Review",
        qa_state: "QA",
        plan_review_state: "Plan Review",
        epic_review_state: "Epic Review",
        ci_fix_state: "CI Fix"
      }

      assert StateMachine.active_states(settings) ==
               ["Todo", "In Progress", "Rework", "Merging", "Code Review", "QA", "Epic Review", "CI Fix"]
    end

    test "never dispatches from a retired state, Plan Review included, even when a phase names it" do
      tracker = %{waiting_on_sub_issues_state: "Human Review", qa_state: " plan review "}

      assert StateMachine.active_states(%{tracker: tracker}) == ["Todo", "In Progress", "Rework", "Merging"]
      assert StateMachine.tracker_active_states(tracker) == ["Todo", "In Progress", "Rework", "Merging"]
    end

    test "reads a string-keyed waiting state" do
      assert StateMachine.active_states(%{"tracker" => %{"waiting_on_sub_issues_state" => "Parked"}}) ==
               ["Todo", "In Progress", "Rework", "Merging", "Parked"]
    end

    test "a settings without a tracker has the flow's states and its phase states" do
      assert StateMachine.active_states(%{qa_state: "QA"}) == ["Todo", "In Progress", "Rework", "Merging", "QA"]
    end

    test "settings that are not a map yield the flow's states only" do
      assert StateMachine.active_states(nil) == ["Todo", "In Progress", "Rework", "Merging"]
      assert StateMachine.phase_states(nil) == []
    end

    test "the runtime settings dispatch from the flow's states, the waiting state and the default phase states" do
      assert StateMachine.active_states(Config.settings!()) ==
               ["Todo", "In Progress", "Rework", "Merging", "Waiting on sub-tickets", "Code Review", "QA", "Epic Review", "CI Fix"]
    end
  end

  describe "phase_states/1" do
    test "reads the dispatchable phase states, dropping blank and missing ones" do
      settings = %{
        code_review_state: "Code Review",
        qa_state: "QA",
        plan_review_state: "Plan Review",
        epic_review_state: "  ",
        ci_fix_state: "CI Fix"
      }

      assert StateMachine.phase_states(settings) == ["Code Review", "QA", "CI Fix"]
    end
  end

  describe "phases/1" do
    test "lists the runtime settings' phases once each, in board order, with whether entering one dispatches a run" do
      assert StateMachine.phases(Config.settings!()) == [
               %{name: "Backlog", dispatches: false},
               %{name: "Todo", dispatches: true},
               %{name: "In Progress", dispatches: true},
               %{name: "Code Review", dispatches: true},
               %{name: "QA", dispatches: true},
               %{name: "Merging", dispatches: true},
               %{name: "Rework", dispatches: true},
               %{name: "Epic Review", dispatches: true},
               %{name: "Waiting on sub-tickets", dispatches: false},
               %{name: "CI Fix", dispatches: true},
               %{name: "Done", dispatches: false},
               %{name: "Canceled", dispatches: false},
               %{name: "Cancelled", dispatches: false},
               %{name: "Closed", dispatches: false},
               %{name: "Duplicate", dispatches: false}
             ]
    end

    test "names a renamed phase state as configured, places unknown states, and leaves out one turned off" do
      settings = %{
        tracker: %{
          terminal_states: ["Won't Do", "Done", "Archived"],
          waiting_on_sub_issues_state: nil
        },
        code_review_state: "Peer Review",
        qa_state: nil,
        epic_review_state: "Epic Review",
        ci_fix_state: "Red Checks"
      }

      assert StateMachine.phases(settings) == [
               %{name: "Backlog", dispatches: false},
               %{name: "Todo", dispatches: true},
               %{name: "In Progress", dispatches: true},
               %{name: "Peer Review", dispatches: true},
               %{name: "Merging", dispatches: true},
               %{name: "Rework", dispatches: true},
               %{name: "Epic Review", dispatches: true},
               %{name: "Red Checks", dispatches: true},
               %{name: "Done", dispatches: false},
               %{name: "Won't Do", dispatches: false},
               %{name: "Archived", dispatches: false}
             ]
    end
  end
end
