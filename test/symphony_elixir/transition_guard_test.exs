defmodule SymphonyElixir.TransitionGuardTest do
  use SymphonyElixir.TestSupport

  alias SymphonyElixir.Config.Schema
  alias SymphonyElixir.Dispatch.DependsOn
  alias SymphonyElixir.{Pauses, Questions, TicketChecks, TicketState, TransitionGuard}
  alias SymphonyElixir.Pauses.Dependencies
  alias SymphonyElixir.RemoteRuns.SavedWork

  defmodule FakeTracker do
    def update_issue_state(issue_id, state) do
      send(self(), {:moved, issue_id, state})
      Process.get(:transition_guard_tracker_result, :ok)
    end
  end

  # Reads the ticket's record when Linear is asked, so a test sees what the record held by then.
  defmodule RecordReadingTracker do
    def update_issue_state(issue_id, state) do
      send(self(), {:moved, issue_id, state, RunStore.get_ticket_state(issue_id)})
      Process.get(:transition_guard_tracker_result, :ok)
    end
  end

  # Asked for the move, fires every other trigger of the removal before it answers, and says what they left.
  defmodule TriggeringTracker do
    def update_issue_state(_issue_id, _state) do
      ticket = Process.get(:transition_guard_ticket)
      :ok = fire_removal_triggers(ticket)
      send(self(), {:in_the_window, sandbox_and_saved_work(ticket), RunStore.get_ticket_state(ticket.issue_id)})
      Process.get(:transition_guard_tracker_result, :ok)
    end
  end

  defp settings!(attrs) do
    assert {:ok, settings} = Schema.parse(attrs)
    settings
  end

  defp memory_settings(extra \\ %{}) do
    settings!(%{"tracker" => Map.merge(%{"kind" => "memory"}, extra)})
  end

  defp state(name, id \\ "state-id"), do: %{"id" => id, "name" => name}

  defp designed_settings(extra \\ %{}) do
    settings!(Map.merge(%{"tracker" => %{"kind" => "memory"}}, extra))
  end

  describe "edges/0 and signals/0" do
    test "every row names a signal, origins and a target, and signals are unique" do
      edges = TransitionGuard.edges()

      assert Enum.any?(edges)
      signals = Enum.map(edges, & &1.signal)

      assert signals == Enum.uniq(signals)
      assert TransitionGuard.signals() == signals

      for edge <- edges do
        assert is_atom(edge.signal)
        assert edge.from == :any or (is_list(edge.from) and edge.from != [])
        assert is_binary(edge.to) or edge.to in [:requested, :waiting_on_sub_issues, :code_review_state, :qa_state, :epic_review_state, :ci_fix_state]
      end
    end

    test "every literal target is reachable through target/2" do
      for %{signal: signal, to: to} <- TransitionGuard.edges(), is_binary(to) do
        assert TransitionGuard.target(signal, %{}) == to
      end
    end
  end

  describe "the edge table" do
    test "is the one machine's table, in order" do
      assert TransitionGuard.edges() == [
               %{signal: :claim, from: ["Todo"], to: "In Progress"},
               %{signal: :parent_park, from: ["In Progress"], to: :waiting_on_sub_issues},
               %{signal: :groomed_split, from: ["Todo", "In Progress"], to: :waiting_on_sub_issues},
               %{signal: :final_check_pass, from: ["Waiting on sub-tickets"], to: "Done"},
               %{signal: :ci_fix_dispatch, from: :any, to: "In Progress"},
               %{signal: :landing_done, from: ["Merging"], to: "Done"},
               %{signal: :review_rework, from: :any, to: "In Progress"},
               %{signal: :merge_ready, from: ["Rework", "In Progress"], to: "Merging"},
               %{signal: :director_move, from: :any, to: :requested},
               %{signal: :sub_issues_done, from: ["Waiting on sub-tickets"], to: "Done"},
               %{
                 signal: :wait_on_merge,
                 from: ["In Progress", "Code Review", "QA", "Rework", "CI Fix", "Merging"],
                 to: :waiting_on_sub_issues
               },
               %{signal: :sub_ticket_promote, from: ["Backlog"], to: "Todo"},
               %{signal: :restart, from: :any, to: "In Progress"},
               %{signal: :handoff, from: ["In Progress", "Rework"], to: :code_review_state},
               %{signal: :rework_answered, from: ["Rework"], to: :qa_state},
               %{signal: :code_review_approve, from: ["Code Review"], to: :qa_state},
               %{signal: :code_review_approve_skip, from: ["Code Review"], to: "Merging", confirm: true},
               %{signal: :code_review_rework, from: ["Code Review"], to: "Rework"},
               %{signal: :qa_pass, from: ["QA"], to: "Merging", confirm: true},
               %{signal: :qa_skip, from: ["QA"], to: "Merging", confirm: true},
               %{signal: :qa_fail, from: ["QA"], to: "Rework"},
               %{signal: :qa_blocked_rework, from: ["QA"], to: "Rework"},
               %{signal: :ci_fix_enter_code_review, from: ["Code Review"], to: :ci_fix_state},
               %{signal: :ci_fix_enter_qa, from: ["QA"], to: :ci_fix_state},
               %{signal: :ci_fix_enter_merging, from: ["Merging"], to: :ci_fix_state},
               %{signal: :ci_fix_enter_rework, from: ["Rework"], to: :ci_fix_state},
               %{signal: :ci_fix_mechanical, from: ["CI Fix"], to: :requested},
               %{signal: :person_push, from: ["Merging"], to: :code_review_state},
               %{signal: :conflict_rework, from: ["Code Review", "QA", "CI Fix", "Merging"], to: "Rework"},
               %{signal: :merge_held, from: ["Code Review", "QA", "CI Fix", "Merging"], to: "Rework"},
               %{signal: :pr_closed, from: ["Code Review", "QA", "CI Fix", "Merging"], to: "Rework"},
               %{signal: :pr_merged, from: ["In Progress", "Code Review", "QA", "Rework", "CI Fix"], to: "Done"},
               %{signal: :epic_review_enter, from: ["Waiting on sub-tickets"], to: :epic_review_state},
               %{signal: :epic_review_pass, from: ["Epic Review"], to: "Done"},
               %{signal: :epic_review_gaps, from: ["Epic Review"], to: :waiting_on_sub_issues}
             ]
    end

    test "has no row into a retired state: escalations, decisions and dependency approvals are holds, not moves" do
      retired = [
        :ci_escalate,
        :dependency_review,
        :dependency_hold,
        :human_action_request,
        :human_action_release,
        :post_pr_handoff,
        :review_agent_blocked
      ]

      for signal <- retired do
        refute signal in TransitionGuard.signals(), inspect(signal)
      end

      for %{to: to} <- TransitionGuard.edges(), is_binary(to) do
        refute TransitionGuard.retired_state?(to), to
      end
    end

    test "no signal approves or revises a plan, and none leaves Plan Review" do
      for signal <- [:plan_revise, :plan_approve, :breakdown_cancel, :breakdown_promote] do
        refute signal in TransitionGuard.signals(), inspect(signal)
      end

      for %{from: from} <- TransitionGuard.edges(), is_list(from) do
        refute "Plan Review" in from
      end
    end
  end

  describe "the flow's edges" do
    test "the handoff moves In Progress or Rework to the configured Code Review state" do
      designed = designed_settings()

      assert TransitionGuard.legal?(:handoff, "In Progress", nil)
      assert TransitionGuard.legal?(:handoff, "Rework", nil)
      refute TransitionGuard.legal?(:handoff, "Todo", nil)

      assert TransitionGuard.target(:handoff, %{settings: designed}) == "Code Review"
    end

    test "a rework that answered every finding moves Rework to the configured QA state only" do
      assert TransitionGuard.legal?(:rework_answered, "Rework", nil)
      refute TransitionGuard.legal?(:rework_answered, "In Progress", nil)
      refute TransitionGuard.legal?(:rework_answered, "Code Review", nil)

      assert TransitionGuard.target(:rework_answered, %{settings: designed_settings()}) == "QA"

      refute TransitionGuard.confirmation_required?(:rework_answered, %{
               settings: designed_settings(%{"manual_review" => "on"})
             })
    end

    test "the handoff target is the repo's configured Code Review state" do
      settings =
        settings!(%{
          "tracker" => %{"kind" => "memory", "code_review_state" => "Peer Review"}
        })

      assert TransitionGuard.target(:handoff, %{settings: settings}) == "Peer Review"
    end

    test "the reviewer's verdicts are designed edges out of Code Review" do
      designed = designed_settings()

      assert TransitionGuard.legal?(:code_review_approve, "Code Review", nil)
      assert TransitionGuard.legal?(:code_review_approve_skip, "Code Review", nil)
      assert TransitionGuard.legal?(:code_review_rework, "Code Review", nil)
      # An escalation is a Needs Decision hold, never a move: no edge fires it.
      refute TransitionGuard.legal?(:code_review_escalate, "Code Review", nil)
      refute TransitionGuard.legal?(:ci_escalate, "Code Review", nil)
      refute TransitionGuard.legal?(:code_review_approve, "In Progress", nil)

      assert TransitionGuard.target(:code_review_approve, %{settings: designed}) == "QA"
      assert TransitionGuard.target(:code_review_approve_skip, %{settings: designed}) == "Merging"
      assert TransitionGuard.target(:code_review_rework, %{settings: designed}) == "Rework"
    end

    test "an approve enters the repo's configured QA state, or Merging when QA is skipped" do
      settings =
        settings!(%{
          "tracker" => %{"kind" => "memory", "qa_state" => "Verification"}
        })

      assert TransitionGuard.target(:code_review_approve, %{settings: settings}) == "Verification"
      assert TransitionGuard.target(:code_review_approve_skip, %{settings: settings}) == "Merging"
    end

    test "the QA run's verdicts are designed edges out of QA" do
      designed = designed_settings()

      assert TransitionGuard.legal?(:qa_pass, "QA", nil)
      assert TransitionGuard.legal?(:qa_skip, "QA", nil)
      assert TransitionGuard.legal?(:qa_fail, "QA", nil)
      refute TransitionGuard.legal?(:qa_pass, "Merging", nil)
      refute TransitionGuard.legal?(:qa_fail, "Code Review", nil)

      assert TransitionGuard.target(:qa_pass, %{settings: designed}) == "Merging"
      assert TransitionGuard.target(:qa_skip, %{settings: designed}) == "Merging"
      assert TransitionGuard.target(:qa_fail, %{settings: designed}) == "Rework"
    end

    test "the CI Fix lane enters from each phase whose head can go red or conflict" do
      designed = designed_settings()

      assert TransitionGuard.legal?(:ci_fix_enter_code_review, "Code Review", nil)
      assert TransitionGuard.legal?(:ci_fix_enter_qa, "QA", nil)
      assert TransitionGuard.legal?(:ci_fix_enter_merging, "Merging", nil)
      assert TransitionGuard.legal?(:ci_fix_enter_rework, "Rework", nil)

      # Each entry names its own origin, so one phase's red head cannot enter the lane as another's.
      refute TransitionGuard.legal?(:ci_fix_enter_code_review, "QA", nil)
      refute TransitionGuard.legal?(:ci_fix_enter_qa, "Merging", nil)
      refute TransitionGuard.legal?(:ci_fix_enter_rework, "In Progress", nil)

      for signal <- [:ci_fix_enter_code_review, :ci_fix_enter_qa, :ci_fix_enter_merging, :ci_fix_enter_rework] do
        assert TransitionGuard.target(signal, %{settings: designed}) == "CI Fix"
      end
    end

    test "the CI Fix entry target is the repo's configured CI Fix state" do
      settings =
        settings!(%{
          "tracker" => %{"kind" => "memory", "ci_fix_state" => "Repair"}
        })

      assert TransitionGuard.target(:ci_fix_enter_qa, %{settings: settings}) == "Repair"
    end

    test "the mechanical return leaves CI Fix for the origin the caller read back from the ticket" do
      designed = designed_settings()

      assert TransitionGuard.legal?(:ci_fix_mechanical, "CI Fix", nil)
      refute TransitionGuard.legal?(:ci_fix_mechanical, "Merging", nil)

      for origin <- ["Code Review", "QA", "Merging", "Rework"] do
        assert TransitionGuard.target(:ci_fix_mechanical, %{target: origin, settings: designed}) == origin
      end
    end

    test "the PR watcher's moves: a person's push in Merging goes back to Code Review (D4), a conflict that came back goes to Rework (D16)" do
      assert TransitionGuard.legal?(:person_push, "Merging", nil)
      refute TransitionGuard.legal?(:person_push, "QA", nil)
      assert TransitionGuard.target(:person_push, %{settings: designed_settings()}) == "Code Review"

      assert TransitionGuard.target(:person_push, %{
               settings: settings!(%{"tracker" => %{"kind" => "memory", "code_review_state" => "Peer Review"}})
             }) == "Peer Review"

      for from <- ["Code Review", "QA", "CI Fix", "Merging"], do: assert(TransitionGuard.legal?(:conflict_rework, from, nil))
      refute TransitionGuard.legal?(:conflict_rework, "Rework", nil)
      assert TransitionGuard.target(:conflict_rework, %{settings: designed_settings()}) == "Rework"
    end

    test "the PR watcher's lifecycle moves: a closed PR goes to Rework (D5), a PR merged outside Merging closes the ticket" do
      for from <- ["Code Review", "QA", "CI Fix", "Merging"], do: assert(TransitionGuard.legal?(:pr_closed, from, "Rework"))
      refute TransitionGuard.legal?(:pr_closed, "Rework", nil)
      refute TransitionGuard.legal?(:pr_closed, "In Progress", nil)

      for from <- ["In Progress", "Code Review", "QA", "Rework", "CI Fix"], do: assert(TransitionGuard.legal?(:pr_merged, from, "Done"))
      refute TransitionGuard.legal?(:pr_merged, "Merging", nil)

      for from <- ["In Progress", "Code Review", "QA", "Rework", "CI Fix", "Merging"], do: assert(TransitionGuard.legal?(:wait_on_merge, from, nil))
      assert TransitionGuard.target(:wait_on_merge, %{settings: designed_settings()}) == "Waiting on sub-tickets"
      assert TransitionGuard.target(:epic_review_enter, %{settings: designed_settings()}) == "Epic Review"
    end
  end

  describe "confirmation_required?/2" do
    test "is true only for the verdicts into Merging, and only with manual review on" do
      on = designed_settings(%{"manual_review" => "on"})
      off = designed_settings(%{"manual_review" => "off"})

      for signal <- [:code_review_approve_skip, :qa_pass, :qa_skip] do
        assert TransitionGuard.confirmation_required?(signal, %{settings: on})
        refute TransitionGuard.confirmation_required?(signal, %{settings: off})
      end
    end

    test "a verdict that does not land in Merging never waits: rework, escalation, approve-to-QA" do
      on = designed_settings(%{"manual_review" => "on"})

      signals = [
        :code_review_approve,
        :code_review_rework,
        :code_review_escalate,
        :qa_fail,
        :qa_blocked_rework,
        :handoff,
        :ci_fix_mechanical
      ]

      for signal <- signals do
        refute TransitionGuard.confirmation_required?(signal, %{settings: on})
      end
    end

    test "an unknown signal and no settings are false" do
      refute TransitionGuard.confirmation_required?(:not_a_signal, %{
               settings: designed_settings(%{"manual_review" => "on"})
             })

      refute TransitionGuard.confirmation_required?(:qa_pass, %{})
      refute TransitionGuard.confirmation_required?(:qa_pass, %{repo_key: "web"})
    end

    test "an unset or unknown setting is off" do
      for settings <- [designed_settings(), designed_settings(%{"manual_review" => nil})] do
        refute TransitionGuard.confirmation_required?(:qa_pass, %{settings: settings})
      end

      # The runtime schema refuses an unknown value, so the guard only ever sees the two.
      assert {:error, _reason} = Schema.parse(%{"manual_review" => "maybe"})
    end
  end

  describe "legal?/3" do
    test "is false for an unknown signal" do
      refute TransitionGuard.legal?(:not_a_signal, "Todo")
      refute TransitionGuard.legal?(:not_a_signal, "Todo", "Done")
    end

    test "matches an origin case-insensitively and ignoring surrounding space" do
      assert TransitionGuard.legal?(:claim, "Todo")
      assert TransitionGuard.legal?(:claim, " todo ")
      assert TransitionGuard.legal?(:claim, "TODO")
      refute TransitionGuard.legal?(:claim, "In Progress")
    end

    test "an :any origin accepts any state and a missing one" do
      assert TransitionGuard.legal?(:ci_fix_dispatch, "Rework")
      assert TransitionGuard.legal?(:ci_fix_dispatch, nil)
      assert TransitionGuard.legal?(:ci_fix_dispatch, 5)
    end

    test "a missing origin is not legal for an edge with named origins" do
      refute TransitionGuard.legal?(:claim, nil)
    end

    test "checks the literal target only when one is given" do
      assert TransitionGuard.legal?(:claim, "Todo", "In Progress")
      refute TransitionGuard.legal?(:claim, "Todo", "Done")
      # A non-literal `to` (a requested or config-derived target) accepts any given target.
      assert TransitionGuard.legal?(:director_move, "Todo", "Whatever")
      assert TransitionGuard.legal?(:director_move, "Todo", nil)
    end

    test "a non-binary target name does not match a literal" do
      refute TransitionGuard.legal?(:claim, "Todo", 5)
    end
  end

  describe "target/2" do
    test "returns a literal target" do
      assert TransitionGuard.target(:claim, %{}) == "In Progress"
      assert TransitionGuard.target(:merge_ready, %{}) == "Merging"
      assert TransitionGuard.target(:sub_issues_done, %{}) == "Done"
    end

    test "reads a requested target from ctx" do
      assert TransitionGuard.target(:director_move, %{target: "Todo"}) == "Todo"
      assert TransitionGuard.target(:ci_fix_mechanical, %{target: "QA"}) == "QA"
    end

    test "resolves the waiting state from settings, and nil when it is turned off" do
      assert TransitionGuard.target(:parent_park, %{settings: memory_settings()}) == "Waiting on sub-tickets"

      assert TransitionGuard.target(:wait_on_merge, %{
               settings: memory_settings(%{"waiting_on_sub_issues_state" => nil})
             }) ==
               nil
    end

    test "raises for an unknown signal" do
      assert_raise ArgumentError, ~r/unknown transition signal: :not_a_signal/, fn ->
        TransitionGuard.target(:not_a_signal, %{})
      end
    end
  end

  describe "perform/4" do
    test "moves through the given tracker with the resolved target" do
      assert :ok =
               TransitionGuard.perform(
                 "issue-1",
                 :director_move,
                 %{
                   target: "Todo",
                   repo_key: "repo-guard"
                 },
                 tracker: FakeTracker
               )

      assert_received {:moved, "issue-1", "Todo"}
    end

    test "refuses a move of a ticket with no repo key and no record, and writes nothing to Linear" do
      RunStore.delete_ticket_state("issue-9")
      ctx = %{target: "Backlog", issue_identifier: "TP-1"}

      log =
        capture_log(fn ->
          assert {:error, :no_repo_key} = TransitionGuard.perform("issue-9", :director_move, ctx, tracker: FakeTracker)
        end)

      refute_received {:moved, "issue-9", _state}
      assert RunStore.get_ticket_state("issue-9") == nil
      assert log =~ "Refused a move of a ticket with no record issue_id=issue-9 issue_identifier=TP-1 signal=director_move to=Backlog"
    end

    test "takes the repo from the ticket's record when the caller names none" do
      RunStore.delete_ticket_state("issue-14")

      :ok =
        RunStore.put_ticket_state(
          TicketState.new("repo-guard", "issue-14", %{
            phase: "Todo",
            issue_identifier: "MT-14"
          })
        )

      assert :ok =
               TransitionGuard.perform("issue-14", :claim, %{}, tracker: RecordReadingTracker, on_moved: &__MODULE__.no_read/2)

      assert_received {:moved, "issue-14", "In Progress", %{phase: "In Progress", repo_key: "repo-guard"}}
    end

    test "asks the PR poller to poll once the issue moved into Merging" do
      test_pid = self()
      opts = [tracker: FakeTracker, on_merging: fn -> send(test_pid, :polled) end]

      assert :ok =
               TransitionGuard.perform(
                 "issue-4",
                 :director_move,
                 %{
                   target: "Merging",
                   repo_key: "repo-guard"
                 },
                 opts
               )

      assert_received {:moved, "issue-4", "Merging"}
      assert_received :polled

      assert :ok = TransitionGuard.perform("issue-5", :director_move, %{target: "Todo", repo_key: "repo-guard"}, opts)
      refute_received :polled

      # A move Linear can't take now is made all the same.
      Process.put(:transition_guard_tracker_result, {:error, :rate_limited})

      assert :ok =
               TransitionGuard.perform(
                 "issue-6",
                 :director_move,
                 %{
                   target: "Merging",
                   repo_key: "repo-guard"
                 },
                 opts
               )

      assert_received :polled

      Process.put(:transition_guard_tracker_result, {:error, :state_not_found})
      assert {:error, :state_not_found} = TransitionGuard.perform("issue-6", :director_move, %{target: "Merging", repo_key: "repo-guard"}, opts)
      refute_received :polled
    end

    test "asks the PR watcher to read the ticket's PR once it moved anywhere else" do
      test_pid = self()

      opts = [
        tracker: FakeTracker,
        on_moved: fn repo_key, issue_id -> send(test_pid, {:read, repo_key, issue_id}) end,
        on_merging: fn -> :ok end
      ]

      assert :ok = TransitionGuard.perform("issue-11", :director_move, %{target: "QA", repo_key: "repo-guard"}, opts)
      assert_received {:read, "repo-guard", "issue-11"}

      assert :ok =
               TransitionGuard.perform(
                 "issue-12",
                 :director_move,
                 %{
                   target: "Merging",
                   repo_key: "repo-guard"
                 },
                 opts
               )

      refute_received {:read, _repo_key, "issue-12"}

      # A move Linear can't take now is made all the same.
      Process.put(:transition_guard_tracker_result, {:error, :rate_limited})

      assert :ok =
               TransitionGuard.perform(
                 "issue-13",
                 :director_move,
                 %{
                   target: "QA",
                   repo_key: "repo-guard"
                 },
                 opts
               )

      assert_received {:read, "repo-guard", "issue-13"}

      Process.put(:transition_guard_tracker_result, {:error, :state_not_found})
      assert {:error, :state_not_found} = TransitionGuard.perform("issue-13", :director_move, %{target: "QA", repo_key: "repo-guard"}, opts)
      refute_received {:read, _repo_key, "issue-13"}
    end

    test "polls the running PR poller by default after a move into Merging" do
      assert :ok =
               TransitionGuard.perform(
                 "issue-7",
                 :director_move,
                 %{
                   target: "Merging",
                   repo_key: "repo-guard"
                 },
                 tracker: FakeTracker
               )

      assert_received {:moved, "issue-7", "Merging"}
    end

    test "refuses a move into a retired state without touching the tracker" do
      assert {:error, {:retired_state, "Auto Review"}} =
               TransitionGuard.perform(
                 "issue-4",
                 :director_move,
                 %{
                   target: "Auto Review",
                   repo_key: "repo-guard"
                 },
                 tracker: FakeTracker
               )

      refute_received {:moved, "issue-4", _state}

      for retired <- ["In Review", "Human Review", "Plan Review"] do
        assert {:error, {:retired_state, ^retired}} =
                 TransitionGuard.perform(
                   "issue-4",
                   :director_move,
                   %{
                     target: retired,
                     repo_key: "repo-guard"
                   },
                   tracker: FakeTracker
                 )
      end

      refute_received {:moved, "issue-4", _state}
      assert TransitionGuard.retired_states() == ["Auto Review", "In Review", "Human Review", "Plan Review"]
      assert TransitionGuard.retired_state?(" auto review ")
      assert TransitionGuard.retired_state?("human review")
      refute TransitionGuard.retired_state?(nil)
    end

    test "refuses a move whose target resolves to no state name without touching the tracker" do
      for target <- [nil, "", "  "] do
        assert {:error, {:unresolved_target, :director_move}} =
                 TransitionGuard.perform(
                   "issue-8",
                   :director_move,
                   %{
                     target: target,
                     repo_key: "repo-guard"
                   },
                   tracker: FakeTracker
                 )
      end

      refute_received {:moved, "issue-8", _state}
    end

    test "writes the target as the record's phase before Linear is asked, and leaves what a read of Linear wrote" do
      seen = ~U[2026-10-29 10:00:00Z]
      RunStore.delete_ticket_state("issue-9")

      :ok =
        RunStore.put_ticket_state(
          TicketState.new("repo-guard", "issue-9", %{
            phase: "Todo",
            issue_identifier: "MT-9",
            source_updated_at: seen
          })
        )

      assert :ok = TransitionGuard.perform("issue-9", :claim, %{repo_key: "repo-guard"}, tracker: RecordReadingTracker)

      assert_received {:moved, "issue-9", "In Progress", %{phase: "In Progress"}}

      assert %{
               phase: "In Progress",
               issue_identifier: "MT-9",
               source_updated_at: ^seen
             } = RunStore.get_ticket_state("issue-9")
    end

    test "a move Linear refuses is made on the record, and logs the identifier and the target" do
      RunStore.delete_ticket_state("issue-10")

      :ok =
        RunStore.put_ticket_state(
          TicketState.new("repo-guard", "issue-10", %{
            phase: "Code Review",
            issue_identifier: "MT-10"
          })
        )

      Process.put(:transition_guard_tracker_result, {:error, :unauthorized})

      {ctx, opts} = {%{target: "Rework", repo_key: "repo-guard"}, [tracker: RecordReadingTracker]}

      log =
        capture_log(fn ->
          assert :ok = TransitionGuard.perform("issue-10", :director_move, ctx, opts)
        end)

      assert_received {:moved, "issue-10", "Rework", %{phase: "Rework"}}
      assert %{phase: "Rework"} = RunStore.get_ticket_state("issue-10")
      assert log =~ "Linear refused the move; the record keeps it issue_id=issue-10 issue_identifier=MT-10 to=Rework reason=:unauthorized"
      # The reconciler projects it again (`TicketObservation.reconcile_all/3`).
      assert [%{type: :phase, error: ":unauthorized"}] = RunStore.get_ticket_state("issue-10").pending_projection

      # The caller's identifier is the one logged.
      RunStore.delete_ticket_state("issue-11")

      log =
        capture_log(fn ->
          ctx = %{target: "Rework", issue_identifier: "MT-11", repo_key: "repo-guard"}
          assert :ok = TransitionGuard.perform("issue-11", :director_move, ctx, tracker: FakeTracker)
        end)

      assert log =~ "issue_id=issue-11 issue_identifier=MT-11 to=Rework"
    end

    test "a target the team doesn't have puts the record back where it was and logs no refused move" do
      RunStore.delete_ticket_state("issue-12")

      :ok =
        RunStore.put_ticket_state(
          TicketState.new("repo-guard", "issue-12", %{
            phase: "Backlog",
            issue_identifier: "MT-12"
          })
        )

      Process.put(:transition_guard_tracker_result, {:error, :state_not_found})
      {ctx, opts} = {%{target: "Canceled", repo_key: "repo-guard"}, [tracker: RecordReadingTracker]}

      log =
        capture_log(fn ->
          assert {:error, :state_not_found} = TransitionGuard.perform("issue-12", :director_move, ctx, opts)
        end)

      # The record is written before Linear is asked, and put back once Linear names no such state.
      assert_received {:moved, "issue-12", "Canceled", %{phase: "Canceled"}}
      assert %{phase: "Backlog", issue_identifier: "MT-12"} = RunStore.get_ticket_state("issue-12")
      refute log =~ "Linear refused the move"

      # A ticket the record held no phase for goes back to none.
      RunStore.delete_ticket_state("issue-13")
      assert {:error, :state_not_found} = TransitionGuard.perform("issue-13", :director_move, ctx, opts)
      assert_received {:moved, "issue-13", "Canceled", %{phase: "Canceled"}}
      assert %{phase: nil} = RunStore.get_ticket_state("issue-13")
    end

    test "defaults to the configured tracker" do
      write_workflow_file!(Workflow.workflow_file_path())
      Application.put_env(:symphony_elixir, :memory_tracker_recipient, self())

      on_exit(fn -> Application.delete_env(:symphony_elixir, :memory_tracker_recipient) end)

      assert :ok = TransitionGuard.perform("issue-3", :claim, %{repo_key: "repo-guard"})
      assert_received {:memory_tracker_state_update, "issue-3", "In Progress"}
    end
  end

  @doc false
  def no_read(_repo_key, _issue_id), do: :ok

  describe "the merge guard (TP-1589)" do
    @guarded_plan %{
      reason: "Grooming",
      by: "grooming",
      shape: "single",
      layers: ["logic"],
      summary: "The merge waits on the plan.",
      text: "Guard the merge.",
      checks: [
        %{id: "c1", kind: "outcome", statement: "The merge waits on open checks.", proof: "test"}
      ],
      size: %{tokens: 1_000, runs: 1}
    }

    @quiet &__MODULE__.no_read/2

    setup do
      :ok = RunStore.clear()
      {:ok, _plan} = SymphonyElixir.TicketPlan.write("repo-guard", "guarded-1", @guarded_plan)
      %{ctx: %{repo_key: "repo-guard", settings: memory_settings(), issue_identifier: "TP-1"}}
    end

    test "no move enters Merging while a check of the plan is open: from Code Review, QA, a skipped QA, CI Fix's return or a person", %{
      ctx: ctx
    } do
      moves = [
        {:code_review_approve_skip, %{}},
        {:qa_pass, %{}},
        {:qa_skip, %{}},
        {:ci_fix_mechanical, %{target: "Merging"}},
        {:merge_ready, %{}},
        {:director_move, %{target: "Merging"}}
      ]

      log =
        capture_log(fn ->
          for {signal, extra} <- moves do
            assert {:error, {:open_checks, ["c1"]}} = TransitionGuard.perform("guarded-1", signal, Map.merge(ctx, extra), tracker: FakeTracker), inspect(signal)
          end
        end)

      refute_received {:moved, _issue_id, _state}
      assert log =~ "Refused a move whose plan has open checks issue_id=guarded-1 issue_identifier=TP-1 signal=qa_pass to=Merging checks=c1"
      assert %{phase: nil} = RunStore.get_ticket_state("guarded-1")

      # Proved, it moves.
      {:ok, _proof} =
        TicketChecks.prove("repo-guard", "guarded-1", %{
          check_id: "c1",
          by: "test",
          test: "guard_test.exs"
        })

      assert :ok = TransitionGuard.perform("guarded-1", :qa_pass, ctx, tracker: FakeTracker, on_merging: fn -> :ok end)
      assert_received {:moved, "guarded-1", "Merging"}
    end

    test "no merge or person's move closes the ticket in Done while a check is open; a ticket that closes on its sub-tickets does", %{
      ctx: ctx
    } do
      capture_log(fn ->
        for {signal, extra} <- [landing_done: %{}, pr_merged: %{}, director_move: %{target: "Done"}] do
          assert {:error, {:open_checks, ["c1"]}} = TransitionGuard.perform("guarded-1", signal, Map.merge(ctx, extra), tracker: FakeTracker), inspect(signal)
        end
      end)

      refute_received {:moved, _issue_id, _state}

      for signal <- [:final_check_pass, :sub_issues_done, :epic_review_pass] do
        assert :ok = TransitionGuard.perform("guarded-1", signal, ctx, tracker: FakeTracker, on_moved: @quiet)
        assert_received {:moved, "guarded-1", "Done"}
      end

      # Any other move, and a ticket with no plan, are not held.
      assert :ok = TransitionGuard.perform("guarded-1", :merge_held, ctx, tracker: FakeTracker, on_moved: @quiet)
      assert_received {:moved, "guarded-1", "Rework"}
      assert :ok = TransitionGuard.perform("unplanned-1", :landing_done, ctx, tracker: FakeTracker, on_moved: @quiet)
      assert_received {:moved, "unplanned-1", "Done"}

      # The person waives the check: the ticket closes.
      {:ok, _waiver} = TicketChecks.waive("repo-guard", "guarded-1", "c1", "Merged by hand.", by: :person)
      assert :ok = TransitionGuard.perform("guarded-1", :director_move, Map.put(ctx, :target, "Done"), tracker: FakeTracker, on_moved: @quiet)
      assert_received {:moved, "guarded-1", "Done"}
    end
  end

  describe "a move into a terminal state" do
    setup do
      :ok = RunStore.put_ticket_state(TicketState.new("default", "ending-1", %{phase: "Waiting on sub-tickets", issue_identifier: "TP-90"}))
      %{ticket: sandbox_and_saved_work!("default", "ending-1"), opts: [tracker: RecordReadingTracker, on_moved: &__MODULE__.no_read/2]}
    end

    test "takes the ticket's sandboxes and its saved work once the tracker made it, never before", %{ticket: ticket, opts: opts} do
      assert :ok = TransitionGuard.perform("ending-1", :final_check_pass, %{repo_key: "default"}, opts)

      # The record held the target when the tracker was asked, and nothing was gone by then.
      assert_received {:moved, "ending-1", "Done", %{phase: "Done"}}
      assert sandbox_and_saved_work(ticket) == :removed
    end

    test "that the team does not have is put back, and takes nothing", %{ticket: ticket, opts: opts} do
      Process.put(:transition_guard_tracker_result, {:error, :state_not_found})

      assert {:error, :state_not_found} = TransitionGuard.perform("ending-1", :director_move, %{repo_key: "default", target: "Canceled"}, opts)

      assert %{phase: "Waiting on sub-tickets"} = RunStore.get_ticket_state("ending-1")
      assert sandbox_and_saved_work(ticket) == :kept
    end

    test "that Linear refuses stands on the record: the ticket ended, and they go", %{ticket: ticket, opts: opts} do
      Process.put(:transition_guard_tracker_result, {:error, :unauthorized})

      ctx = %{repo_key: "default", target: "Done"}
      capture_log(fn -> assert :ok = TransitionGuard.perform("ending-1", :director_move, ctx, opts) end)

      assert %{phase: "Done"} = RunStore.get_ticket_state("ending-1")
      assert sandbox_and_saved_work(ticket) == :removed
    end

    test "is no end of the ticket for a host's report, a run's end or Symphony's start until the tracker answered; then they go, once", %{ticket: ticket} do
      Process.put(:transition_guard_ticket, ticket)
      opts = [tracker: TriggeringTracker, on_moved: &__MODULE__.no_read/2]

      assert :ok = TransitionGuard.perform("ending-1", :final_check_pass, %{repo_key: "default"}, opts)

      # In the window the record held Done, not settled: nothing was removed, nothing forgotten.
      assert_received {:in_the_window, :kept, %{phase: "Done", phase_unsettled: %{before: "Waiting on sub-tickets"}}}
      assert %{phase: "Done", phase_unsettled: nil} = RunStore.get_ticket_state("ending-1")
      assert sandbox_and_saved_work(ticket) == :removed

      # Every trigger after it finds the removal made: nothing is sent or recorded twice.
      :ok = fire_removal_triggers(ticket)
      assert sandbox_and_saved_work(ticket) == :removed
    end

    test "that is refused in that window removed nothing and forgot nothing: the ticket stays open", %{ticket: ticket} do
      Process.put(:transition_guard_ticket, ticket)
      Process.put(:transition_guard_tracker_result, {:error, :state_not_found})
      opts = [tracker: TriggeringTracker, on_moved: &__MODULE__.no_read/2]

      assert {:error, :state_not_found} = TransitionGuard.perform("ending-1", :director_move, %{repo_key: "default", target: "Canceled"}, opts)

      assert_received {:in_the_window, :kept, %{phase: "Canceled", phase_unsettled: %{before: "Waiting on sub-tickets"}}}
      assert %{phase: "Waiting on sub-tickets", phase_unsettled: nil} = RunStore.get_ticket_state("ending-1")
      :ok = fire_removal_triggers(ticket)
      assert sandbox_and_saved_work(ticket) == :kept
    end

    test "whose removal raises is made all the same: the failure is logged with its cause", %{opts: opts} do
      # The command stream is down: the removal's first command exits.
      perform = fn -> TransitionGuard.perform("ending-1", :final_check_pass, %{repo_key: "default"}, opts) end
      move = fn -> command_stream_down(perform) end

      log = capture_log(fn -> assert move.() == :ok end)

      assert log =~ "The sandboxes of ended ticket ending-1 were left as they are: the removal failed:"
      assert log =~ "SymphonyElixir.Infrastructure.CommandStream"
      assert %{phase: "Done", phase_unsettled: nil} = RunStore.get_ticket_state("ending-1")
      assert SavedWork.latest("default", "ending-1") != nil
    end

    test "a move into any other state takes nothing", %{ticket: ticket, opts: opts} do
      assert :ok = TransitionGuard.perform("ending-1", :director_move, %{repo_key: "default", target: "Rework"}, opts)
      assert sandbox_and_saved_work(ticket) == :kept
    end
  end

  describe "a move Symphony's stop cut before the tracker answered" do
    setup do
      :ok = RunStore.put_ticket_state(TicketState.new("default", "cut-1", %{phase: "In Progress", issue_identifier: "TP-91"}))
      ticket = sandbox_and_saved_work!("default", "cut-1")
      # The mover wrote its target ahead and never came back.
      :ok = SymphonyElixir.TicketSignals.record_phase_ahead("default", "cut-1", "Done")
      %{ticket: ticket, opts: [tracker: FakeTracker, on_moved: &__MODULE__.no_read/2]}
    end

    test "leaves the ticket open to every trigger of the removal; the start asks the tracker again, and its answer ends it", %{ticket: ticket, opts: opts} do
      :ok = fire_removal_triggers(ticket)
      assert sandbox_and_saved_work(ticket) == :kept

      assert capture_log([level: :info], fn -> assert TransitionGuard.settle_moves_in_flight(["default"], opts) == :ok end) =~
               "Settling a move Symphony's stop cut issue_id=cut-1 issue_identifier=TP-91 to=Done from=In Progress"

      assert_received {:moved, "cut-1", "Done"}
      assert %{phase: "Done", phase_unsettled: nil} = RunStore.get_ticket_state("cut-1")
      assert sandbox_and_saved_work(ticket) == :removed

      # Settled, it is asked nothing at the next start.
      assert TransitionGuard.settle_moves_in_flight(["default"], opts) == :ok
      refute_received {:moved, "cut-1", _state}
    end

    test "is put back when the team has no such state, and the ticket keeps everything", %{ticket: ticket, opts: opts} do
      Process.put(:transition_guard_tracker_result, {:error, :state_not_found})

      assert TransitionGuard.settle_moves_in_flight(["default"], opts) == :ok

      assert %{phase: "In Progress", phase_unsettled: nil} = RunStore.get_ticket_state("cut-1")
      :ok = fire_removal_triggers(ticket)
      assert sandbox_and_saved_work(ticket) == :kept
    end

    test "stands when Linear refuses it, marked for the reconciler: the ticket ended", %{ticket: ticket, opts: opts} do
      Process.put(:transition_guard_tracker_result, {:error, :timeout})

      capture_log(fn -> assert TransitionGuard.settle_moves_in_flight(["default"], opts) == :ok end)

      record = TicketState.normalize(RunStore.get_ticket_state("cut-1"))
      assert %{phase: "Done", phase_unsettled: nil, pending_projection: [%{type: :phase}]} = record
      assert sandbox_and_saved_work(ticket) == :removed
    end

    test "is settled in a task at Symphony's start, for every configured repository; unread records settle nothing", %{ticket: ticket} do
      settle = fn -> TransitionGuard.settle_moves_in_flight(["default"], []) end
      unread = fn -> run_store_table_unreadable(:symphony_run_store_ticket_index, settle) end
      log = capture_log(fn -> assert unread.() == :ok end)
      assert log =~ "The moves in flight of default were not settled: its records could not be read"
      assert sandbox_and_saved_work(ticket) == :kept

      before = Task.Supervisor.children(SymphonyElixir.TaskSupervisor)
      assert TransitionGuard.start_settle_moves_in_flight() == :ok

      for pid <- Task.Supervisor.children(SymphonyElixir.TaskSupervisor) -- before do
        ref = Process.monitor(pid)
        assert_receive {:DOWN, ^ref, :process, ^pid, _reason}, 30_000
      end

      assert %{phase: "Done", phase_unsettled: nil} = RunStore.get_ticket_state("cut-1")
      assert sandbox_and_saved_work(ticket) == :removed
    end
  end

  describe "resolve_request/2" do
    test "passes an ordinary state through unchanged" do
      state = state("In Progress")

      assert {:ok, ^state} =
               TransitionGuard.resolve_request(state, %{settings: memory_settings()})
    end

    test "refuses an agent's move to Merging" do
      state = state("Merging")

      assert {:error, {:merging_requires_human_approval, "Merging"}} =
               TransitionGuard.resolve_request(state, %{settings: memory_settings()})
    end

    test "refuses an agent's move to a retired state, a plan parent's included" do
      assert {:error, {:retired_state, "Auto Review"}} =
               TransitionGuard.resolve_request(state("Auto Review"), %{settings: memory_settings()})

      assert {:error, {:retired_state, "auto review"}} =
               TransitionGuard.resolve_request(state("auto review"), %{settings: designed_settings()})

      for {name, from} <- [{"In Review", "In Progress"}, {"in review", "Rework"}, {"Human Review", "In Progress"}] do
        assert {:error, {:retired_state, ^name}} =
                 TransitionGuard.resolve_request(state(name), %{settings: designed_settings(), from_state: from})
      end

      assert {:error, {:retired_state, "In Review"}} =
               TransitionGuard.resolve_request(state("In Review"), %{settings: designed_settings()})
    end

    test "refuses a hand move into Plan Review as a retired state, whoever asks" do
      for name <- ["Plan Review", "plan review"] do
        assert {:error, {:retired_state, ^name}} =
                 TransitionGuard.resolve_request(state(name), %{settings: designed_settings()})
      end
    end

    test "refuses an agent's move to the waiting state" do
      assert {:error, {:waiting_on_sub_issues_requires_machine_move, "Waiting on sub-tickets"}} =
               TransitionGuard.resolve_request(state("Waiting on sub-tickets"), %{settings: memory_settings()})
    end

    test "refuses an agent's hand move into Code Review" do
      assert {:error, {:code_review_requires_handoff_signal, "Code Review"}} =
               TransitionGuard.resolve_request(state("Code Review"), %{settings: designed_settings()})
    end

    test "refuses an agent's move to In Progress from a phase past implementation" do
      # Every one of these phases has the work on a pull request, so
      # entering In Progress can only mean a Restart, which is a person's move.
      for from <- ["Rework", "Code Review", "QA", "Merging"] do
        assert {:error, {:restart_requires_human_approval, "In Progress"}} =
                 TransitionGuard.resolve_request(state("In Progress"), %{
                   settings: designed_settings(),
                   from_state: from
                 })
      end

      # A casing difference still matches, and the claim from Todo and a phase with no pull
      # request yet are untouched.
      assert {:error, {:restart_requires_human_approval, "in progress"}} =
               TransitionGuard.resolve_request(state("in progress"), %{
                 settings: designed_settings(),
                 from_state: "rework"
               })

      assert {:ok, %{"name" => "In Progress"}} =
               TransitionGuard.resolve_request(state("In Progress"), %{
                 settings: designed_settings(),
                 from_state: "Todo"
               })

      assert {:ok, %{"name" => "In Progress"}} =
               TransitionGuard.resolve_request(state("In Progress"), %{settings: designed_settings(), from_state: nil})
    end

    test "the restart signal moves a ticket from any state to In Progress" do
      assert :restart in TransitionGuard.signals()
      assert TransitionGuard.target(:restart, %{settings: designed_settings()}) == "In Progress"

      assert TransitionGuard.legal?(:restart, "Merging", "In Progress")
      refute TransitionGuard.legal?(:restart, "Merging", "Rework")
    end

    test "refuses an agent's hand move into Epic Review" do
      assert {:error, {:epic_review_requires_machine_move, "Epic Review"}} =
               TransitionGuard.resolve_request(state("Epic Review"), %{settings: designed_settings()})
    end

    test "refuses an agent's hand move into QA" do
      assert {:error, {:qa_requires_verdict, "QA"}} =
               TransitionGuard.resolve_request(state("QA"), %{settings: designed_settings()})

      # The refusal names the state's configured name, and matches it loosely.
      assert {:error, {:qa_requires_verdict, "Verification"}} =
               TransitionGuard.resolve_request(state("Verification"), %{
                 settings: settings!(%{"tracker" => %{"kind" => "memory", "qa_state" => "Verification"}})
               })
    end

    test "allows the waiting state when it is turned off in config" do
      state = state("Waiting on sub-tickets")
      settings = memory_settings(%{"waiting_on_sub_issues_state" => nil})

      assert {:ok, ^state} = TransitionGuard.resolve_request(state, %{settings: settings})
    end
  end

  describe "resolve_request/2 and the Blocked hold" do
    test "turns an agent's Backlog request while working into a Blocked hold" do
      state = state("Backlog")

      assert {:hold, :blocked, attrs} =
               TransitionGuard.resolve_request(state, %{settings: designed_settings(), from_state: "In Progress"})

      assert attrs.reason =~ "reported a block"
      assert attrs.clearing_condition == "when a person unblocks it"
      assert attrs.waits_on == %{type: "access", keys: []}
    end

    test "a run that marked its issue blocked by open tickets gets a dependency hold on them" do
      for from <- ["In Progress", "Rework"] do
        assert {:hold, :blocked, attrs} =
                 TransitionGuard.resolve_request(state("Backlog"), %{
                   settings: designed_settings(),
                   from_state: from,
                   open_blockers: ["TP-997", "TP-998"]
                 })

        assert attrs.reason == "the run reported a block: waiting on TP-997, TP-998"
        assert attrs.clearing_condition == "when every blocker is terminal"
        assert attrs.waits_on == %{type: "dependency", keys: ["TP-997", "TP-998"]}
      end
    end

    test "a block report with no open blocker keeps the access hold" do
      assert {:hold, :blocked, %{waits_on: %{type: "access", keys: []}}} =
               TransitionGuard.resolve_request(state("Backlog"), %{
                 settings: designed_settings(),
                 from_state: "In Progress",
                 open_blockers: []
               })
    end

    test "the hold fires from Rework too, matching the phase loosely" do
      for from <- ["Rework", " in progress ", "REWORK"] do
        assert {:hold, :blocked, _attrs} =
                 TransitionGuard.resolve_request(state("Backlog"), %{settings: designed_settings(), from_state: from})
      end
    end

    test "a Backlog request outside a running phase is an ordinary move" do
      state = state("Backlog")

      for from <- ["Todo", "Backlog", nil, 5] do
        assert {:ok, ^state} =
                 TransitionGuard.resolve_request(state, %{settings: designed_settings(), from_state: from})
      end
    end

    test "only a Backlog request is a hold: another state from a running phase is an ordinary move" do
      state = state("Rework")

      assert {:ok, ^state} =
               TransitionGuard.resolve_request(state, %{settings: designed_settings(), from_state: "In Progress"})
    end
  end

  describe "the block report's pause (TP-1234)" do
    @ticket {:ticket, "repo-guard", "issue-12"}

    setup do
      :ok = RunStore.clear()
    end

    # The tracker the sweep reads a met dependency from, to see whether it fixed Symphony itself.
    defmodule NoTracker do
      @moduledoc false
      def fetch_issue_by_identifier(_identifier), do: {:error, :not_found}
    end

    defp put_record(issue_id, identifier, phase) do
      :ok =
        RunStore.put_ticket_state(
          SymphonyElixir.TicketState.new("repo-guard", issue_id, %{
            issue_identifier: identifier,
            phase: phase
          })
        )
    end

    defp sweep_block_report do
      issue = %SymphonyElixir.Linear.Issue{id: "issue-12", identifier: "MT-12", state: "In Progress", labels: []}

      Dependencies.sweep([issue], ["Done", "Canceled"],
        repo_key: "repo-guard",
        tracker: NoTracker,
        build: %{
          sha: nil,
          repo: nil
        }
      )
    end

    defp report(open_blockers, ctx \\ %{}) do
      TransitionGuard.resolve_request(
        state("Backlog"),
        Map.merge(
          %{
            settings: designed_settings(),
            from_state: "In Progress",
            open_blockers: open_blockers,
            ticket: @ticket,
            issue_identifier: "MT-12"
          },
          ctx
        )
      )
    end

    test "a report naming blockers pauses the ticket on each, set by the run, beside the dependency hold as before" do
      assert {:hold, :blocked, attrs} = report(["TP-997", "TP-998", "blocker-uuid"])

      assert attrs == %{
               reason: "the run reported a block: waiting on TP-997, TP-998, blocker-uuid",
               clearing_condition: "when every blocker is terminal",
               waits_on: %{type: "dependency", keys: ["TP-997", "TP-998", "blocker-uuid"]}
             }

      assert {:ok, %{reasons: reasons}} = Pauses.get(@ticket)
      assert Enum.map(reasons, & &1.text) == ["Waiting for TP-997 to finish", "Waiting for TP-998 to finish"]
      assert Enum.uniq(Enum.map(reasons, & &1.set_by)) == [%{kind: :run, name: "The run"}]
      assert Questions.open(@ticket) == []
    end

    test "a report waits on the ticket's unmet stored dependencies, never a Linear blocker link, and its pause lifts once they are met" do
      put_record("issue-12", "MT-12", "In Progress")
      put_record("dep-997", "TP-997", "In Progress")
      put_record("dep-998", "TP-998", "Done")
      :ok = RunStore.add_dependency("issue-12", "dep-997", :done)
      :ok = RunStore.add_dependency("issue-12", "dep-998", :done)

      # What the run's caller fills the report with: the open stored dependencies alone. A blocker link
      # on the Linear issue (say to TP-999) is never read, so it is never named.
      open = DependsOn.open_identifiers("issue-12")
      assert open == ["TP-997"]

      assert {:hold, :blocked, %{waits_on: %{type: "dependency", keys: ["TP-997"]}}} = report(open)
      assert Pauses.why(@ticket) == ["Waiting for TP-997 to finish"]

      # The poll's sweep keeps the pause while the dependency is unmet, and lifts it once it is met.
      assert {0, _cache} = sweep_block_report()
      assert Pauses.why(@ticket) == ["Waiting for TP-997 to finish"]

      put_record("dep-997", "TP-997", "Done")
      assert {1, _cache} = sweep_block_report()
      assert Pauses.get(@ticket) == {:ok, nil}
    end

    test "a report naming no blocker asks one question, which the access hold names" do
      assert {:hold, :blocked, %{waits_on: %{type: "access", keys: [], question_id: question_id}} = attrs} = report([])
      assert attrs.reason == "the run reported a block"

      assert [
               %{
                 id: ^question_id,
                 title: "The run on MT-12 cannot continue on its own",
                 asked_by: %{kind: :run}
               } = question
             ] = Questions.open(@ticket)

      assert Enum.map(question.options, &{&1.label, &1.recommended?}) == [{"Unblock and run again", true}, {"Keep it paused", false}]
      assert Pauses.why(@ticket) == ["Waiting for your answer: The run on MT-12 cannot continue on its own"]

      # A second report while the first is open asks nothing more.
      assert {:hold, :blocked, %{waits_on: %{question_id: ^question_id}}} = report([])
      assert length(Questions.open(@ticket)) == 1
    end

    test "a question that can't be asked pauses the ticket on a reason the Director releases; a pause the store refuses is the error" do
      log =
        capture_log(fn ->
          # A name too long for the question's title: the question is refused, the pause is not.
          unaskable = %{issue_identifier: String.duplicate("MT-12 ", 40)}
          assert {:hold, :blocked, %{waits_on: %{type: "access", keys: []} = waits_on}} = report([], unaskable)
          refute Map.has_key?(waits_on, :question_id)
        end)

      assert log =~ "Failed to ask the block report's question"

      assert {:ok,
              %{
                reasons: [%{kind: :environment, text: "The run reported a block", releasable: true, set_by: %{kind: :run}}]
              }} = Pauses.get(@ticket)

      capture_log(fn ->
        assert {:error, {:invalid_subject, _subject}} =
                 report([], %{
                   ticket: {:ticket, nil, "issue-12"},
                   issue_identifier: nil
                 })

        assert {:error, {:invalid_subject, _subject}} = report(["TP-997"], %{ticket: {:ticket, nil, "issue-12"}})
      end)
    end

    test "without a ticket the guard writes nothing" do
      assert {:hold, :blocked, %{waits_on: waits_on}} =
               TransitionGuard.resolve_request(state("Backlog"), %{
                 settings: designed_settings(),
                 from_state: "In Progress",
                 open_blockers: ["TP-997"]
               })

      assert waits_on == %{type: "dependency", keys: ["TP-997"]}
      assert Questions.open(@ticket) == []
      assert Pauses.get(@ticket) == {:ok, nil}
    end

    test "the question names the ticket, or this ticket, and passes the writing standard" do
      assert {:ok, _question} = Questions.ask(@ticket, TransitionGuard.block_report_question("this ticket"))
      assert TransitionGuard.unblock_option() == "Unblock and run again"
    end
  end
end
