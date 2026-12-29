defmodule SymphonyElixir.DirectorMovesTest do
  use SymphonyElixir.TestSupport

  alias SymphonyElixir.{AuditLog, CiWait, Conductor}
  alias SymphonyElixir.CodeReview.ChangeRequests
  alias SymphonyElixir.Conductor.{Answer, PlanTrace}
  alias SymphonyElixir.Config.Schema
  alias SymphonyElixir.{DecisionMove, DirectorMoves, DispatchLoop, IdlePark}
  alias SymphonyElixir.Dispatch.Slots
  alias SymphonyElixir.Inbox.{FromRecord, Item}
  alias SymphonyElixir.Linear.Client
  alias SymphonyElixir.{Pauses, Questions, RunStore, SelfHeal, Situation, SubIssueWait}
  alias SymphonyElixir.PhaseSteps.EndToEndTests
  alias SymphonyElixir.PrWatch.Competitors
  alias SymphonyElixir.Routing.Resolver
  alias SymphonyElixir.{StateMachine, TicketSignals, TicketState, TokenBudget}
  alias SymphonyElixir.TicketEvents.Journal

  @waiting "Waiting on sub-tickets"
  @conductor_question "How should MOT-40 get past a QA check that cannot set up a failing state request?"

  defmodule MissingStateTracker do
    def workflow_state_exists?(_state, _teams), do: {:ok, false}
  end

  defmodule FakeGitHub do
    def fetch_activity(pr_url, _opts) do
      send(self(), {:fetch_activity, pr_url})
      Application.fetch_env!(:symphony_elixir, :director_moves_test_activity)
    end

    def close(pr_url, opts) do
      send(self(), {:close_pr, pr_url})
      send(self(), {:close_pr_comment, pr_url, opts[:comment]})
      Application.get_env(:symphony_elixir, :director_moves_test_close, :ok)
    end
  end

  defmodule FakeWorkspace do
    def remove_issue_workspaces_checked(issue) do
      send(self(), {:remove_workspaces, issue.identifier})
      Application.get_env(:symphony_elixir, :director_moves_test_workspace, :ok)
    end
  end

  # A run store whose records can't be read.
  defmodule UnreadableStore do
    def get_ticket_state(_issue_id), do: {:error, :mnesia_down}
  end

  # A run store that finds a ticket only by its identifier, in a record that names no repository.
  defmodule KeylessStore do
    def get_ticket_state(_issue_id), do: nil
    def list_all_ticket_states, do: Enum.map(RunStore.list_all_ticket_states(), &Map.put(&1, :repo_key, nil))
  end

  # The orchestrator a cancel stops the run through: a stop answers as `Orchestrator.stop_running/3`
  # does, with the pause an operator's stop writes, and every message reaches the test.
  defmodule FakeOrchestrator do
    use GenServer

    def start_link(test_pid), do: GenServer.start_link(__MODULE__, test_pid)

    @impl true
    def init(test_pid), do: {:ok, test_pid}

    @impl true
    def handle_call({:stop_running, issue_id, by: :move}, _from, test_pid) do
      send(test_pid, {:stop_running, issue_id, by: :move})
      {:reply, {:ok, %{stopped: true, issue_id: issue_id}}, test_pid}
    end

    def handle_call({:stop_running, issue_id, _opts}, _from, test_pid) do
      :ok = Pauses.stop({:ticket, "repo-cancel", issue_id}, DateTime.utc_now())
      send(test_pid, {:stop_running, issue_id})
      {:reply, {:ok, %{stopped: true, issue_id: issue_id}}, test_pid}
    end

    @impl true
    def handle_cast(message, test_pid) do
      send(test_pid, message)
      {:noreply, test_pid}
    end
  end

  # The orchestrator whose running entry for the ticket is `running`, the task a Conductor turn runs
  # in: a stop pauses the ticket as an operator stop and kills that task, as `terminate_task/1` does.
  defmodule KillingOrchestrator do
    use GenServer

    def start_link({test_pid, running}), do: GenServer.start_link(__MODULE__, {test_pid, running})

    @impl true
    def init(state), do: {:ok, state}

    @impl true
    def handle_call({:stop_running, issue_id, _opts}, _from, {test_pid, running} = state) do
      :ok = Pauses.stop({:ticket, "repo-director", issue_id}, DateTime.utc_now())
      Process.exit(running, :kill)
      send(test_pid, {:stop_running, issue_id})
      {:reply, {:ok, %{stopped: true, issue_id: issue_id}}, state}
    end

    @impl true
    def handle_cast(message, {test_pid, _running} = state) do
      send(test_pid, message)
      {:noreply, state}
    end
  end

  setup do
    write_workflow_file!(Workflow.workflow_file_path())
    SubIssueWait.reset_for_test(@waiting)
    Application.put_env(:symphony_elixir, :memory_tracker_recipient, self())

    audit_dir = Path.join(System.tmp_dir!(), "director-moves-audit-#{System.unique_integer([:positive])}")
    previous_audit_dir = Application.get_env(:symphony_elixir, :audit_log_dir)
    Application.put_env(:symphony_elixir, :audit_log_dir, audit_dir)

    server = :"director_moves_#{System.unique_integer([:positive])}"
    start_supervised!({DirectorMoves, name: server})
    clock = :counters.new(1, [])

    on_exit(fn ->
      Application.delete_env(:symphony_elixir, :director_moves_test_activity)
      Application.delete_env(:symphony_elixir, :director_moves_test_close)
      Application.delete_env(:symphony_elixir, :director_moves_test_workspace)
      SubIssueWait.reset_for_test(@waiting)
      restore_app_env(:audit_log_dir, previous_audit_dir)
      File.rm_rf(audit_dir)
    end)

    test_pid = self()

    remove_workspace = fn workspace, worker_host, reason ->
      send(test_pid, {:remove_workspace, workspace, worker_host, reason})
      :ok
    end

    %{opts: [server: server, clock: fn -> :counters.get(clock, 1) end, github: FakeGitHub, remove_workspace: remove_workspace], clock: clock}
  end

  describe "restart" do
    @restart_pr_url "https://github.com/example/repo/pull/40"

    defp restart_opts(opts) do
      Keyword.merge(opts, github: FakeGitHub, workspace: FakeWorkspace)
    end

    # A ticket routed to its repo, whose PR Symphony's record holds open.
    defp restart_issue(fields \\ []) do
      :ok = SymphonyElixir.TicketPullRequest.record_created("repo-restart", "pr", @restart_pr_url, "auto/MOT-40")
      struct(%{pr("Rework") | repo_key: "repo-restart"}, fields)
    end

    test "closes the pull request, removes the workspace and moves the ticket to In Progress", %{opts: opts} do
      github_activity(state: "OPEN")
      put_issues([restart_issue()])

      assert {:ok, result} = DirectorMoves.move(:restart, "MOT-40", %{reason: "  The approach is wrong  "}, restart_opts(opts))

      assert result == %{
               move: "restart",
               issue_id: "pr",
               issue_identifier: "MOT-40",
               from_state: "Rework",
               to_state: "In Progress",
               moved: true,
               commented: true,
               undo_window_ms: nil
             }

      assert_received {:fetch_activity, @restart_pr_url}
      assert_received {:close_pr, @restart_pr_url}
      assert_received {:remove_workspaces, "MOT-40"}

      assert_received {:memory_tracker_comment, "pr", comment}
      assert comment =~ "Restarted by the Director: MOT-40 starts again from main"
      assert comment =~ "The approach is wrong"

      assert_received {:memory_tracker_state_update, "pr", "In Progress"}

      assert [%{"move" => "restart", "from_state" => "Rework", "to_state" => "In Progress"}] = audit_records()
    end

    test "says so when the team has no In Progress state", %{opts: opts} do
      github_activity(state: "OPEN")
      put_issues([restart_issue()])
      Application.put_env(:symphony_elixir, :memory_tracker_update_issue_state_result, {:error, :state_not_found})

      assert {:error, {:linear, :state_not_found}} = DirectorMoves.move(:restart, "MOT-40", %{reason: "No"}, restart_opts(opts))
    end

    test "records the restart in the ticket's signals ledger", %{opts: opts} do
      github_activity(state: "OPEN")
      RunStore.delete_ticket_state("pr")
      put_issues([restart_issue()])

      assert {:ok, _result} = DirectorMoves.move(:restart, "MOT-40", %{reason: "No"}, restart_opts(opts))

      assert [%{name: "restart", details: %{move: "restart", from: "Rework", to: "In Progress"}}] =
               ticket_signals("pr")

      assert ticket_events("repo-restart", "pr", "person.action") == [
               {"person.action", %{action: "restart", from: "Rework", to: "In Progress", run_stopped: false}}
             ]

      assert [%{"run_stopped" => false}] = audit_records()
    end

    test "leaves nothing of what Code Review asked the closed pull request for", %{opts: opts} do
      github_activity(state: "OPEN")
      RunStore.delete_ticket_state("pr")
      put_issues([restart_issue()])
      for n <- 1..4, do: SymphonyElixir.TicketSignals.record_verdict("repo-restart", "pr", "code_review", "head-#{n}", "request_changes", %{}, facts: %{comments: ["Rename it."]})
      {:ok, before} = ChangeRequests.events("pr")
      assert length(ChangeRequests.open(before)) == 4 and ChangeRequests.unsettled_count(before) == 4

      assert {:ok, _result} = DirectorMoves.move(:restart, "MOT-40", %{reason: "No"}, restart_opts(opts))

      {:ok, restarted} = ChangeRequests.events("pr")
      assert ChangeRequests.open(restarted) == [] and ChangeRequests.unsettled_count(restarted) == 0
    end

    test "answers a dispatch loop's question, so the ticket starts again with its count at zero", %{opts: opts} do
      github_activity(state: "OPEN")
      put_issues([restart_issue()])
      :ok = put_dispatch("repo-restart", "pr", %{kind: :rework, run_id: "run-1", state: "Rework"})
      {:ok, question} = Questions.ask({:ticket, "repo-restart", "pr"}, DispatchLoop.question_attrs(%{count: 4, window_ms: 600_000}, "MOT-40"))

      assert {:ok, %{to_state: "In Progress"}} = DirectorMoves.move(:restart, "MOT-40", %{reason: "No"}, restart_opts(opts))

      assert %{state: :answered, answer: %{text: "Start it over from main"}} = Questions.find({:ticket, "repo-restart", "pr"}, question.id)
      refute Pauses.paused?({:ticket, "repo-restart", "pr"})
      assert ticket_dispatches("pr") == []
      assert ticket_dispatches("pr") == []
    end

    test "lifts an operator's stop, so the ticket the Director stopped runs again from main", %{opts: opts} do
      put_issues([%{pr("Todo") | repo_key: "repo-restart"}])
      stop("repo-restart")

      assert {:ok, %{to_state: "In Progress"}} = DirectorMoves.move(:restart, "MOT-40", %{reason: "Start over"}, restart_opts(opts))
      refute Pauses.stopped?({:ticket, "repo-restart", "pr"})

      assert [{"pause.cleared", %{by: %{kind: :person, name: "Director"}}}] = ticket_events("repo-restart", "pr", "pause.cleared")
    end

    test "lifts a stop and a loop's pause set when its question could not be asked", %{opts: opts} do
      put_issues([%{pr("In Progress") | repo_key: "repo-restart"}])
      loop = %{kind: :environment, waits_on: %{condition: "dispatch_loop"}, text: "dispatch_loop: 4 runs", releasable: true}
      {:ok, _pause} = Pauses.set({:ticket, "repo-restart", "pr"}, loop)
      stop("repo-restart")

      assert {:ok, %{to_state: "In Progress"}} = DirectorMoves.move(:restart, "MOT-40", %{reason: "Start over"}, restart_opts(opts))
      refute Pauses.paused?({:ticket, "repo-restart", "pr"})
    end

    test "leaves every other reason of the pause", %{opts: opts} do
      put_issues([%{pr("In Progress") | repo_key: "repo-restart"}])
      {:ok, _pause} = CiWait.pause("repo-restart", "pr", "26758a2471558f89fc0411dcf1f81aa82c0e1dc4")

      assert {:ok, _result} = DirectorMoves.move(:restart, "MOT-40", %{reason: "No"}, restart_opts(opts))
      assert Pauses.why({:ticket, "repo-restart", "pr"}) == ["Waiting for CI on 26758a247155 to finish"]
    end

    test "a ticket with no pull request restarts just the same", %{opts: opts} do
      put_issues([pr("In Progress")])

      assert {:ok, %{to_state: "In Progress"}} = DirectorMoves.move(:restart, "MOT-40", %{reason: "No"}, restart_opts(opts))
      assert_received {:remove_workspaces, "MOT-40"}
      assert_received {:memory_tracker_state_update, "pr", "In Progress"}
    end

    test "a ticket with a live run has that run ended first, then is reset and moved", %{opts: opts} do
      github_activity(state: "OPEN")
      put_issues([restart_issue(state: "In Progress")])
      orchestrator = start_supervised!({FakeOrchestrator, self()})

      assert {:ok, %{to_state: "In Progress", moved: true}} =
               DirectorMoves.move(:restart, "MOT-40", %{reason: "Read the new description"}, restart_opts(Keyword.put(opts, :orchestrator, orchestrator)))

      assert_received {:stop_running, "pr"}
      assert_received {:close_pr, @restart_pr_url}
      assert_received {:remove_workspaces, "MOT-40"}
      assert_received {:memory_tracker_state_update, "pr", "In Progress"}

      assert ticket_events("repo-restart", "pr", "person.action") == [
               {"person.action", %{action: "restart", from: "In Progress", to: "In Progress", run_stopped: true}}
             ]

      assert [%{"move" => "restart", "run_stopped" => true}] = audit_records()
    end

    test "a reset that fails after the run was ended says the ticket stays stopped", %{opts: opts} do
      github_activity(state: "OPEN")
      Application.put_env(:symphony_elixir, :director_moves_test_close, {:error, :forbidden})
      put_issues([restart_issue(state: "In Progress")])
      orchestrator = start_supervised!({FakeOrchestrator, self()})

      assert {:error, {:restart, message}} =
               DirectorMoves.move(:restart, "MOT-40", %{reason: "No"}, restart_opts(Keyword.put(opts, :orchestrator, orchestrator)))

      assert message ==
               "MOT-40 was not restarted: GitHub refused to close the pull request. Symphony's GitHub token lacks the permission.; " <>
                 "its run was ended, so it stays stopped until you restart or unblock it"

      assert_received {:stop_running, "pr"}
      refute_received {:remove_workspaces, _identifier}
      refute_received {:memory_tracker_state_update, _id, _state}
    end

    test "a restart can't be undone: it closed the pull request and removed the workspace", %{opts: opts} do
      github_activity(state: "OPEN")
      put_issues([restart_issue()])

      assert {:ok, %{to_state: "In Progress", undo_window_ms: nil}} = DirectorMoves.move(:restart, "MOT-40", %{reason: "No"}, restart_opts(opts))

      put_issues([%{restart_issue() | state: "In Progress"}])

      assert {:error, {:conflict, message}} = DirectorMoves.undo("MOT-40", restart_opts(opts))

      assert message ==
               "MOT-40 was restarted; the pull request is closed and the workspace is gone, so it can't be undone"

      refute_received {:memory_tracker_state_update, "pr", "Rework"}
    end

    test "a terminal ticket is refused", %{opts: opts} do
      put_issues([%{restart_issue() | state: "Done"}])

      assert {:error, {:conflict, message}} = DirectorMoves.move(:restart, "MOT-40", %{reason: "No"}, restart_opts(opts))
      assert message == "The ticket is done."
      refute_received {:remove_workspaces, _identifier}
    end

    test "needs a reason", %{opts: opts} do
      put_issues([restart_issue()])

      assert {:error, {:invalid, "reason is required"}} = DirectorMoves.move(:restart, "MOT-40", %{reason: "  "}, restart_opts(opts))
      assert {:error, {:invalid, "reason is required"}} = DirectorMoves.move(:restart, "MOT-40", %{}, restart_opts(opts))
      refute_received {:memory_tracker_state_update, _id, _state}
    end

    test "a reset GitHub refuses stops the move, so nothing is half-done", %{opts: opts} do
      github_activity(state: "OPEN")
      Application.put_env(:symphony_elixir, :director_moves_test_close, {:error, :forbidden})
      put_issues([restart_issue()])

      assert {:error, {:restart, message}} = DirectorMoves.move(:restart, "MOT-40", %{reason: "No"}, restart_opts(opts))

      assert message == "MOT-40 was not restarted: GitHub refused to close the pull request. Symphony's GitHub token lacks the permission."
      refute_received {:memory_tracker_state_update, _id, _state}
      refute_received {:memory_tracker_comment, _id, _body}
      refute_received {:remove_workspaces, _identifier}
      assert audit_records() == []
    end

    test "a workspace that cannot be removed stops the move", %{opts: opts} do
      github_activity(state: "OPEN")
      Application.put_env(:symphony_elixir, :director_moves_test_workspace, {:error, :busy})
      put_issues([restart_issue()])

      assert {:error, {:restart, message}} = DirectorMoves.move(:restart, "MOT-40", %{reason: "No"}, restart_opts(opts))

      assert message == "MOT-40 was not restarted: Symphony could not remove the workspace of MOT-40. Another Symphony task held its lock."
      refute_received {:memory_tracker_state_update, _id, _state}
    end

    test "a move Linear can't take now after the reset is made", %{opts: opts} do
      github_activity(state: "OPEN")
      Application.put_env(:symphony_elixir, :memory_tracker_update_issue_state_result, {:error, :state_failed})
      put_issues([restart_issue()])

      capture_log(fn -> assert {:ok, %{to_state: "In Progress"}} = DirectorMoves.move(:restart, "MOT-40", %{reason: "No"}, restart_opts(opts)) end)
      assert %{phase: "In Progress", pending_projection: [%{type: :phase}]} = RunStore.get_ticket_state("pr")
      assert_received {:memory_tracker_comment, "pr", _body}
      assert_received {:close_pr, @restart_pr_url}
    end

    test "Restart withdraws the question its run asked: the pause clears, the request is answered, and the Inbox row goes", %{opts: opts} do
      github_activity(state: "OPEN")
      put_issues([restart_issue()])
      ticket = {:ticket, "repo-restart", "pr"}
      {:ok, question} = Questions.ask(ticket, layout_request(), asked_by: %{kind: :run, name: "The run"})

      project_comment("repo-restart", "pr", question.id, "comment-7")
      inbox = [settings_fun: fn _repo_key -> %SymphonyElixir.Config.Schema{} end, github_repos: %{}]
      assert [%{review: %{comment_id: "comment-7"}}] = Enum.filter(SymphonyElixir.Inbox.items(%{}, inbox), &(&1.repo_key == "repo-restart"))

      opts = restart_opts(opts)
      assert {:ok, %{to_state: "In Progress"}} = DirectorMoves.move(:restart, "MOT-40", %{reason: "Start over"}, opts)

      assert %{state: :withdrawn, withdrawn: %{reason: "The run that asked was restarted."}} = Questions.find(ticket, question.id)
      assert {:ok, nil} = Pauses.get(ticket)
      assert_received {:memory_tracker_reply, "pr", "comment-7", "## Action withdrawn\n\nThe run that asked was restarted."}
      assert Enum.filter(SymphonyElixir.Inbox.items(%{}, inbox), &(&1.repo_key == "repo-restart")) == []
    end

    test "the restart comment says what the reset did" do
      assert DirectorMoves.restart_comment("MOT-40", "The approach is wrong") ==
               "Restarted by the Director: MOT-40 starts again from main — its pull requests are closed and its workspace is gone.\n\nThe approach is wrong"
    end
  end

  describe "a move Linear takes only half of" do
    test "a backlog comment whose move Linear can't take now is made, marked for the reconciler to project", %{opts: opts} do
      put_issues([%{pr("In Progress") | repo_key: "repo-director"}])
      Application.put_env(:symphony_elixir, :memory_tracker_update_issue_state_result, [{:error, :state_failed}])

      capture_log(fn -> assert {:ok, %{to_state: "Backlog"}} = DirectorMoves.move(:backlog, "MOT-40", %{note: "No"}, opts) end)

      assert_received {:memory_tracker_comment, "pr", "Moved to Backlog by the Director:\n\nNo"}

      assert [%{"move" => "backlog", "from_state" => "In Progress", "to_state" => "Backlog", "comment" => "Moved to Backlog by the Director:\n\nNo"}] =
               audit_records()

      # The record holds the move: it is not sent again.
      assert %{phase: "Backlog", pending_projection: [_projection]} = RunStore.get_ticket_state("pr")
      assert {:error, {:conflict, _message}} = DirectorMoves.move(:backlog, "MOT-40", %{}, opts)
    end
  end

  describe "a ticket without a slot (TP-1606)" do
    test "a person's move and cancel still apply: the pull request upkeep's slot gate is not theirs", %{opts: opts} do
      put_issues([pr("In Progress")])
      # Symphony's own state says the ticket holds no slot.
      refute Slots.held?(RunStore.get_ticket_state("pr"))
      assert {:ok, %{to_state: "Backlog"}} = DirectorMoves.move(:backlog, "MOT-40", %{}, opts)
      assert_received {:memory_tracker_state_update, "pr", "Backlog"}

      put_issues([%{pr("Code Review") | id: "other", identifier: "MOT-41", repo_key: "repo-cancel"}])
      refute Slots.held?(RunStore.get_ticket_state("other"))
      assert {:ok, %{to_state: "Canceled"}} = DirectorMoves.move(:cancel, "MOT-41", %{}, opts)
      assert_received {:memory_tracker_state_update, "other", "Canceled"}
    end
  end

  describe "a cancel lifts the waits on the cancelled ticket in the same call" do
    test "the self-heal fix ticket's cancel: its dependent no longer reads blocked, with no poll", %{opts: opts} do
      put_issues([%{pr("In Progress") | id: "fix", identifier: "MOT-26", repo_key: "repo-cancel"}])
      dependent = {:ticket, "repo-cancel", "held"}
      :ok = RunStore.put_ticket_state(%{repo_key: "repo-cancel", issue_id: "held", issue_identifier: "MOT-17", phase: "Code Review"})
      {:ok, _pause} = Pauses.set(dependent, Pauses.ticket_reason(:fix_ticket, "MOT-26"), set_by: Pauses.Dependencies.setter(:fix_ticket))
      live = %{running: %{}, retrying: %{}, slot_waiting: %{}, skipped: %{}, limit: 4, symphony_pause: nil}
      live = Map.merge(live, %{max_tries: 3, terminal_states: ["Done", "Canceled"]})
      assert %{kind: "blocked_by_ticket"} = Situation.read(RunStore.get_ticket_state("held"), live)

      assert {:ok, %{to_state: "Canceled"}} = DirectorMoves.move(:cancel, "MOT-26", %{}, opts)

      refute Pauses.paused?(dependent)
      assert [_cleared] = ticket_events("repo-cancel", "held", "pause.cleared")
      refute Situation.read(RunStore.get_ticket_state("held"), live).kind == "blocked_by_ticket"
    end
  end

  describe "backlog" do
    test "posts the note when there is one, then moves an open ticket to Backlog", %{opts: opts} do
      put_issues([pr("In Progress")])

      assert {:ok, %{to_state: "Backlog", commented: true}} = DirectorMoves.move(:backlog, "MOT-40", %{note: "Wait for the API"}, opts)
      assert_received {:memory_tracker_comment, "pr", "Moved to Backlog by the Director:\n\nWait for the API"}
      assert_received {:memory_tracker_state_update, "pr", "Backlog"}

      put_issues([pr("In Progress")])
      assert {:ok, %{commented: false}} = DirectorMoves.move(:backlog, "MOT-40", %{note: nil}, opts)
      refute_received {:memory_tracker_comment, _id, _body}

      # A ticket Linear gave no state is open too.
      put_issues([pr(nil)])
      assert {:ok, %{to_state: "Backlog"}} = DirectorMoves.move(:backlog, "MOT-40", %{}, opts)
    end

    test "a move to Backlog withdraws the questions its run asked and leaves one about the ticket itself", %{opts: opts} do
      put_issues([%{pr("In Progress") | repo_key: "repo-backlog"}])
      ticket = {:ticket, "repo-backlog", "pr"}
      {:ok, asked} = Questions.ask(ticket, layout_request(), asked_by: %{kind: :run, name: "The run"})
      {:ok, confirmation} = Questions.ask(ticket, %{layout_request() | title: "Merge the pull request", question: "Merge it now?"}, confirm: "Merging")

      assert {:ok, %{to_state: "Backlog"}} = DirectorMoves.move(:backlog, "MOT-40", %{}, opts)

      assert %{state: :withdrawn, withdrawn: %{reason: "The ticket was moved to Backlog, which stopped the run that asked."}} = Questions.find(ticket, asked.id)
      assert %{state: :open} = Questions.find(ticket, confirmation.id)
    end

    test "refuses a ticket already in Backlog or closed", %{opts: opts} do
      put_issues([pr("Backlog"), %{pr("Done") | id: "done", identifier: "MOT-41"}])

      assert {:error, {:conflict, "MOT-40 is already in Backlog"}} = DirectorMoves.move(:backlog, "MOT-40", %{}, opts)
      assert {:error, {:conflict, "The ticket is done."}} = DirectorMoves.move(:backlog, "MOT-41", %{}, opts)
    end
  end

  describe "cancel" do
    @cancel_pr_url "https://github.com/example/repo/pull/41"

    defp cancel_issue(state) do
      %{pr(state) | repo_key: "repo-cancel"}
    end

    test "cancels a Backlog ticket Symphony owns: the record first, then Linear, with one ticket.cancelled event", %{opts: opts} do
      RunStore.delete_ticket_state("pr")
      :ok = TicketSignals.record_phase("repo-cancel", "pr", "Backlog")
      put_issues([cancel_issue("Backlog")])

      assert {:ok, result} = DirectorMoves.move(:cancel, "MOT-40", %{note: "  superseded by the secrets redesign  "}, opts)

      assert result == %{
               move: "cancel",
               issue_id: "pr",
               issue_identifier: "MOT-40",
               from_state: "Backlog",
               to_state: "Canceled",
               moved: true,
               commented: false,
               undo_window_ms: 10_000
             }

      assert_received {:memory_tracker_state_update, "pr", "Canceled"}
      refute_received {:memory_tracker_comment, _id, _body}
      assert %{phase: "Canceled", phase_owner: :symphony} = RunStore.get_ticket_state("pr")
      # The ticket ended, so its workspace goes even though no run was working in it.
      assert_received {:remove_workspace, %{identifier: "MOT-40", state: "Canceled"}, nil, :terminal}

      assert [%{actor: %{kind: :person, name: "the Director"}, payload: payload}] =
               RunStore.list_ticket_events("pr", types: ["ticket.cancelled"])

      assert payload == %{from: "Backlog", to: "Canceled", note: "superseded by the secrets redesign", run_stopped: false, pull_requests_closed: []}
      assert RunStore.list_ticket_events("pr", types: ["person.action"]) == []
      assert [%{"move" => "cancel", "from_state" => "Backlog", "to_state" => "Canceled"}] = audit_records()
    end

    test "cancels a running ticket: the run stops, its pull request closes with the note, nothing waits on it", %{opts: opts} do
      RunStore.delete_ticket_state("pr")
      :ok = SymphonyElixir.TicketPullRequest.record_created("repo-cancel", "pr", @cancel_pr_url, "auto/MOT-40")
      Application.put_env(:symphony_elixir, :director_moves_test_activity, {:ok, %{pr_url: @cancel_pr_url, state: "OPEN"}})
      put_issues([cancel_issue("In Progress")])

      ticket = {:ticket, "repo-cancel", "pr"}
      {:ok, asked} = Questions.ask(ticket, %{layout_request() | title: "Merge the pull request", question: "Merge it now?"}, confirm: "Merging")
      {:ok, _pause} = CiWait.pause("repo-cancel", "pr", "26758a2471558f89fc0411dcf1f81aa82c0e1dc4")

      orchestrator = start_supervised!({FakeOrchestrator, self()})

      assert {:ok, %{to_state: "Canceled"}} = DirectorMoves.move(:cancel, "MOT-40", %{note: "Not needed"}, Keyword.put(opts, :orchestrator, orchestrator))

      assert_received {:stop_running, "pr"}
      assert_received {:close_pr_comment, @cancel_pr_url, "Closed: the Director cancelled MOT-40.\n\nNot needed"}
      assert_received {:remove_workspace, %{id: "pr", identifier: "MOT-40", repo_key: "repo-cancel", state: "Canceled"}, nil, :terminal}
      assert_received {:memory_tracker_state_update, "pr", "Canceled"}
      assert_receive {:request_refresh, "repo-cancel", :now}

      assert %{state: :withdrawn, withdrawn: %{reason: "The ticket was cancelled."}} = Questions.find(ticket, asked.id)
      assert {:ok, nil} = Pauses.get(ticket)

      assert [%{payload: %{run_stopped: true, pull_requests_closed: [@cancel_pr_url], note: "Not needed"}}] =
               RunStore.list_ticket_events("pr", types: ["ticket.cancelled"])
    end

    test "a pull request already closed is left, and one GitHub won't read or close is logged", %{opts: opts} do
      :ok = SymphonyElixir.TicketPullRequest.record_created("repo-cancel", "pr", @cancel_pr_url, "auto/MOT-40")
      put_issues([cancel_issue("Code Review")])

      Application.put_env(:symphony_elixir, :director_moves_test_activity, {:ok, %{state: "CLOSED"}})
      assert {:ok, %{to_state: "Canceled"}} = DirectorMoves.move(:cancel, "MOT-40", %{}, opts)
      refute_received {:close_pr, _url}

      put_issues([cancel_issue("Code Review")])
      Application.put_env(:symphony_elixir, :director_moves_test_activity, {:ok, %{state: "open"}})
      Application.put_env(:symphony_elixir, :director_moves_test_close, {:error, :forbidden})

      log = capture_log(fn -> assert {:ok, %{to_state: "Canceled"}} = DirectorMoves.move(:cancel, "MOT-40", %{}, opts) end)
      assert_received {:close_pr_comment, @cancel_pr_url, "Closed: the Director cancelled MOT-40."}
      assert log =~ "Cancelled MOT-40 but couldn't close #{@cancel_pr_url}: :forbidden"

      assert [%{payload: %{pull_requests_closed: []}}, %{payload: %{pull_requests_closed: []}}] =
               RunStore.list_ticket_events("pr", types: ["ticket.cancelled"])
    end

    test "a pull request GitHub gives no state is not taken for an open one", %{opts: opts} do
      :ok = SymphonyElixir.TicketPullRequest.record_created("repo-cancel", "pr", @cancel_pr_url, "auto/MOT-40")
      put_issues([cancel_issue("Code Review")])
      Application.put_env(:symphony_elixir, :director_moves_test_activity, {:ok, %{pr_url: @cancel_pr_url}})

      assert {:ok, %{to_state: "Canceled"}} = DirectorMoves.move(:cancel, "MOT-40", %{}, opts)
      assert_received {:fetch_activity, @cancel_pr_url}
      refute_received {:close_pr, _url}
    end

    test "TP-1633: refuses a ticket open tickets depend on, naming them, and cancels it once those dependencies are removed", %{opts: opts} do
      RunStore.delete_ticket_state("pr")
      :ok = TicketSignals.record_phase("repo-cancel", "pr", "Todo")
      put_issues([cancel_issue("Todo")])

      for {id, identifier} <- [{"dep-2", "MOT-42"}, {"dep-1", "MOT-41"}] do
        :ok = RunStore.put_ticket_state(%{repo_key: "repo-cancel", issue_id: id, issue_identifier: identifier, phase: "Todo"})
        :ok = RunStore.add_dependency(id, "pr", :done)
      end

      assert {:error, {:conflict, reason}} = DirectorMoves.move(:cancel, "MOT-40", %{}, opts)
      assert reason == "MOT-40 can't be cancelled: MOT-41 and MOT-42 depend on it. Remove those dependencies first."
      refute_received {:memory_tracker_state_update, "pr", _state}
      assert %{phase: "Todo"} = RunStore.get_ticket_state("pr")
      assert audit_records() == []

      :ok = RunStore.remove_dependency("dep-1", "pr")
      assert {:error, {:conflict, "MOT-40 can't be cancelled: MOT-42 depends on it. Remove that dependency first."}} = DirectorMoves.move(:cancel, "MOT-40", %{}, opts)

      :ok = RunStore.remove_dependency("dep-2", "pr")
      assert {:ok, %{to_state: "Canceled"}} = DirectorMoves.move(:cancel, "MOT-40", %{}, opts)
      assert_received {:memory_tracker_state_update, "pr", "Canceled"}
    end

    test "refuses a closed ticket, and a team with no canceled state leaves the record where it was", %{opts: opts} do
      put_issues([cancel_issue("Done"), %{cancel_issue("Canceled") | id: "gone", identifier: "MOT-41"}])
      assert {:error, {:conflict, "The ticket is done."}} = DirectorMoves.move(:cancel, "MOT-40", %{}, opts)
      assert {:error, {:conflict, "The ticket is cancelled."}} = DirectorMoves.move(:cancel, "MOT-41", %{}, opts)

      RunStore.delete_ticket_state("pr")
      :ok = TicketSignals.record_phase("repo-cancel", "pr", "QA")
      put_issues([cancel_issue("QA")])
      not_found = [{:error, :state_not_found}, {:error, :state_not_found}]
      Application.put_env(:symphony_elixir, :memory_tracker_update_issue_state_result, not_found)

      assert {:error, {:conflict, "MOT-40's team has no Canceled state, so it can't be cancelled"}} = DirectorMoves.move(:cancel, "MOT-40", %{}, opts)
      assert %{phase: "QA"} = RunStore.get_ticket_state("pr")
      assert audit_records() == []
    end

    test "a cancel the team has no state for takes nothing of the ticket's; a cancel made takes its sandbox and its saved work", %{opts: opts} do
      RunStore.delete_ticket_state("pr")
      :ok = TicketSignals.record_phase("default", "pr", "QA")
      put_issues([%{pr("QA") | repo_key: "default"}])
      held = sandbox_and_saved_work!("default", "pr")
      not_found = [{:error, :state_not_found}, {:error, :state_not_found}]
      Application.put_env(:symphony_elixir, :memory_tracker_update_issue_state_result, not_found)

      assert {:error, {:conflict, "MOT-40's team has no Canceled state, so it can't be cancelled"}} = DirectorMoves.move(:cancel, "MOT-40", %{}, opts)
      assert %{phase: "QA"} = RunStore.get_ticket_state("pr")
      assert sandbox_and_saved_work(held) == :kept

      assert {:ok, %{to_state: "Canceled"}} = DirectorMoves.move(:cancel, "MOT-40", %{}, opts)
      assert sandbox_and_saved_work(held) == :removed
    end

    test "a move Linear refuses stands on the record, and the rest of the cancel goes on", %{opts: opts} do
      put_issues([cancel_issue("Merging")])
      Application.put_env(:symphony_elixir, :memory_tracker_update_issue_state_result, [{:error, :linear_down}])

      log = capture_log(fn -> assert {:ok, %{to_state: "Canceled"}} = DirectorMoves.move(:cancel, "MOT-40", %{}, opts) end)

      assert log =~ "Linear refused the move; the record keeps it issue_id=pr issue_identifier=MOT-40 to=Canceled reason=:linear_down"
      assert %{phase: "Canceled"} = RunStore.get_ticket_state("pr")
      assert [_event] = RunStore.list_ticket_events("pr", types: ["ticket.cancelled"])
    end

    test "undo within the window puts the record and Linear back to the phase before", %{opts: opts, clock: clock} do
      RunStore.delete_ticket_state("pr")
      :ok = TicketSignals.record_phase("repo-cancel", "pr", "Backlog")
      put_issues([cancel_issue("Backlog")])
      assert {:ok, %{to_state: "Canceled"}} = DirectorMoves.move(:cancel, "MOT-40", %{note: "Oops"}, opts)
      assert_received {:memory_tracker_state_update, "pr", "Canceled"}

      put_issues([cancel_issue("Canceled")])
      :counters.add(clock, 1, 5_000)

      assert {:ok, %{move: "undo", undone: "cancel", from_state: "Canceled", to_state: "Backlog"}} = DirectorMoves.undo("MOT-40", opts)
      assert_received {:memory_tracker_state_update, "pr", "Backlog"}
      assert %{phase: "Backlog", phase_owner: :symphony} = RunStore.get_ticket_state("pr")
    end
  end

  describe "unblock" do
    @block_report %{kind: :environment, waits_on: %{condition: "block_report"}, text: "The run reported a block", releasable: true}

    test "releases a reason the Director may release in place and posts its comment", %{opts: opts} do
      put_issues([%{pr("In Progress") | repo_key: "repo-director"}])
      {:ok, _pause} = Pauses.set({:ticket, "repo-director", "pr"}, @block_report)

      assert {:ok, result} = DirectorMoves.move(:unblock, "MOT-40", %{}, opts)

      assert result == %{
               move: "unblock",
               issue_id: "pr",
               issue_identifier: "MOT-40",
               from_state: "In Progress",
               to_state: "In Progress",
               moved: false,
               commented: true,
               undo_window_ms: nil
             }

      refute Pauses.paused?({:ticket, "repo-director", "pr"})
      refute_received {:memory_tracker_state_update, _id, _state}
      assert_received {:memory_tracker_comment, "pr", "Unblocked by the Director: MOT-40 continues in place."}
      assert [%{name: "unblocked", details: %{by: "the Director"}}] = ticket_signals("pr")
      assert [%{"move" => "unblock", "from_state" => "In Progress", "to_state" => "In Progress"}] = audit_records()

      # The pause's release, then the Director's unblock as a person action; the `unblocked` signal
      # is a note naming it.
      {notes, events} = Enum.split_with(ticket_events("repo-director", "pr"), &match?({"note", _payload}, &1))
      assert [{"note", %{signal: "unblocked"}}] = notes

      assert [
               {"pause.set", %{reason: "environment"}},
               {"pause.cleared", %{by: %{kind: :person, name: "Director"}}},
               {"person.action", %{action: "unblock", from: "In Progress", to: "In Progress"}}
             ] = events

      assert [%{actor: %{kind: :person, name: "the Director"}}] = RunStore.list_ticket_events("pr", types: ["person.action"])
    end

    test "QA that cannot reach its machine pauses the ticket on it; Unblock clears its reasons, and the ticket resumes (TP-1250)", %{opts: opts} do
      issue = %{pr("QA") | repo_key: "repo-director"}
      put_issues([issue])
      ticket = {:ticket, "repo-director", "pr"}
      outcome = %{verdict: :blocked, cause: {:remote_worker_unsupported, "qa-vm"}, reason: "the QA host did not answer", needs_person: true}

      assert :held = SelfHeal.heal(issue, outcome: outcome, attempts: 2, repo_key: "repo-director")
      {:ok, _pause} = CiWait.pause("repo-director", "pr", "26758a2471558f89fc0411dcf1f81aa82c0e1dc4")
      {:ok, _pause} = Pauses.set(ticket, Pauses.ticket_reason(:dependency, "MOT-9"))

      assert Pauses.why(ticket) == ["The QA machine is not reachable", "Waiting for CI on 26758a247155 to finish", "Waiting for MOT-9 to finish"]

      assert {:ok, %{move: "unblock", moved: false}} = DirectorMoves.move(:unblock, "MOT-40", %{}, opts)

      assert Pauses.why(ticket) == ["Waiting for MOT-9 to finish"]
      assert [%{payload: %{by: %{kind: :person, name: "Director"}}} | _] = RunStore.list_ticket_events("pr", types: ["pause.reason_cleared"])
    end

    test "releases a wait on competing PRs after the PR watcher releases them (TP-989)", %{opts: opts} do
      put_issues([%{pr("Merging") | repo_key: "repo-director"}])
      landing = fn -> for reason <- Competitors.landing_reasons([%{issue_identifier: "MOT-1", files: ["SPEC.md"]}]), do: Pauses.set({:ticket, "repo-director", "pr"}, reason) end
      landing.()
      test_pid = self()
      release = fn repo_key, issue_id, _opts -> send(test_pid, {:release, repo_key, issue_id}) && Process.get(:release_result, :ok) end

      assert {:ok, %{move: "unblock", moved: false}} = DirectorMoves.move(:unblock, "MOT-40", %{}, Keyword.put(opts, :release_competitors, release))
      assert_received {:release, "repo-director", "pr"}
      refute Pauses.paused?({:ticket, "repo-director", "pr"})

      # A release that fails is reported; the reasons still go.
      landing.()
      Process.put(:release_result, {:error, :store_down})

      log = capture_log(fn -> assert {:ok, %{move: "unblock"}} = DirectorMoves.move(:unblock, "MOT-40", %{}, Keyword.put(opts, :release_competitors, release)) end)
      assert log =~ "couldn't release its competing pull requests"
      refute Pauses.paused?({:ticket, "repo-director", "pr"})
    end

    test "lifts an operator's stop, and the ticket continues in place", %{opts: opts} do
      put_issues([%{pr("Todo") | repo_key: "repo-director"}])
      stop("repo-director")

      assert {:ok, %{move: "unblock", moved: false, commented: true}} = DirectorMoves.move(:unblock, "MOT-40", %{}, opts)

      refute Pauses.stopped?({:ticket, "repo-director", "pr"})
      assert_received {:memory_tracker_comment, "pr", "Unblocked by the Director: MOT-40 continues in place."}
      assert [{"pause.cleared", %{by: %{kind: :person, name: "Director"}}}] = ticket_events("repo-director", "pr", "pause.cleared")
    end

    test "lifts a self-heal fix ticket's hold: the ticket page's Unblock is the Director's way past it", %{opts: opts} do
      put_issues([%{pr("Code Review") | repo_key: "repo-director"}])
      {:ok, _pause} = Pauses.set({:ticket, "repo-director", "pr"}, Pauses.ticket_reason(:fix_ticket, "MOT-26"), set_by: Pauses.Dependencies.setter(:fix_ticket))

      assert {:ok, %{move: "unblock", moved: false}} = DirectorMoves.move(:unblock, "MOT-40", %{}, opts)

      refute Pauses.paused?({:ticket, "repo-director", "pr"})
      assert [{"pause.cleared", %{by: %{kind: :person, name: "Director"}}}] = ticket_events("repo-director", "pr", "pause.cleared")
    end

    test "lifts a stop beside a dependency, which stays: it lifts on its own", %{opts: opts} do
      put_issues([%{pr("Todo") | repo_key: "repo-director"}])
      {:ok, _pause} = Pauses.set({:ticket, "repo-director", "pr"}, Pauses.ticket_reason(:dependency, "MOT-1"))
      stop("repo-director")

      assert {:ok, %{move: "unblock"}} = DirectorMoves.move(:unblock, "MOT-40", %{}, opts)

      refute Pauses.stopped?({:ticket, "repo-director", "pr"})
      assert Pauses.why({:ticket, "repo-director", "pr"}) == ["Waiting for MOT-1 to finish"]
    end

    test "lifts a stop and another reason the Director may release together", %{opts: opts} do
      put_issues([%{pr("In Progress") | repo_key: "repo-director"}])
      {:ok, _pause} = Pauses.set({:ticket, "repo-director", "pr"}, @block_report)
      stop("repo-director")

      assert {:ok, %{move: "unblock"}} = DirectorMoves.move(:unblock, "MOT-40", %{}, opts)

      refute Pauses.paused?({:ticket, "repo-director", "pr"})
    end

    test "a release the store refuses comes back as a store error", %{opts: opts} do
      put_issues([%{pr("Todo") | repo_key: "repo-director"}])
      stop("repo-director")
      release = fn _ticket, _held -> {:error, :boom} end

      assert {:error, {:store, "Symphony could not lift the pause on MOT-40. Its log has the details."}} = DirectorMoves.move(:unblock, "MOT-40", %{}, Keyword.put(opts, :release, release))
      assert Pauses.stopped?({:ticket, "repo-director", "pr"})
    end

    test "refuses a ticket with no pause, and one waiting only on what lifts on its own", %{opts: opts} do
      put_issues([pr("In Progress")])
      assert {:error, {:conflict, "MOT-40 has nothing a person can unblock"}} = DirectorMoves.move(:unblock, "MOT-40", %{}, opts)

      put_issues([%{pr("In Progress") | repo_key: "repo-director"}])
      {:ok, _pause} = Pauses.set({:ticket, "repo-director", "pr"}, Pauses.ticket_reason(:dependency, "MOT-1"))

      assert {:error, {:conflict, "MOT-40 has nothing a person can unblock"}} = DirectorMoves.move(:unblock, "MOT-40", %{}, opts)
      assert Pauses.paused?({:ticket, "repo-director", "pr"})
      refute_received {:memory_tracker_comment, _id, _body}
      # A refused move is no action: no audit record, no event.
      assert audit_records() == []
      assert ticket_events("repo-director", "pr", "person.action") == []
    end

    test "the pause is lifted even when Linear refuses the comment", %{opts: opts} do
      put_issues([%{pr("In Progress") | repo_key: "repo-director"}])
      {:ok, _pause} = Pauses.set({:ticket, "repo-director", "pr"}, @block_report)
      Application.put_env(:symphony_elixir, :memory_tracker_create_comment_result, {:error, :comment_failed})

      log = capture_log(fn -> assert {:ok, %{commented: true}} = DirectorMoves.move(:unblock, "MOT-40", %{}, opts) end)

      assert log =~ "but Linear refused the comment"
      refute Pauses.paused?({:ticket, "repo-director", "pr"})
    end
  end

  describe "an answer from the Director writes the Question first (TP-1240)" do
    setup do
      write_workflow_file!(Workflow.workflow_file_path(),
        repos: [[key: "repo-director", workflow: Workflow.workflow_file_path(), team: "MOT"]]
      )

      on_exit(fn -> Application.delete_env(:symphony_elixir, :memory_tracker_create_comment_result) end)

      :ok
    end

    test "Decide answers the Question in the Director's own words, then replies and records the decision", %{opts: opts} do
      put_issues([%{pr("In Progress") | repo_key: "repo-director", description: "Add checkout."}])
      id = ask_signing()
      ticket = {:ticket, "repo-director", "pr"}
      pick = [%{question: signing_request().question, answer: "Sign them with the old key for now"}]

      assert {:ok, %{moved: false, commented: true, undo_window_ms: 10_000}} =
               DirectorMoves.move(:decide, "MOT-40", %{picks: pick, question_id: id, request_comment_id: "comment-1"}, opts)

      assert %{state: :answered, answer: %{text: "Sign them with the old key for now", option: nil, by: %{kind: :person, name: "Director"}, at: %DateTime{}}} =
               Questions.find(ticket, id)

      assert {:ok, nil} = Pauses.get(ticket)
      refute deciding("pr")
      # The ticket's timeline says so in the Director's words.
      assert [%{summary: %{title: "You answered: Sign them with the old key for now"}}] =
               RunStore.list_ticket_events("pr", types: ["question.answered"])

      assert_received {:memory_tracker_reply, "pr", "comment-1", reply}
      assert reply =~ "**Decision:** Sign them with the old key for now"
      # The decision lives on the record alone: the description is not written for it.
      refute_received {:memory_tracker_description_update, "pr", _description}
      assert [%{key: "comment-1", answer: "Sign them with the old key for now"}] = SymphonyElixir.Decisions.stored(%{id: "pr"})

      # The answer is the Question's own event: the decision records no `decision.recorded`.
      types = RunStore.list_ticket_events("pr", []) |> Enum.map(& &1.type)
      assert "question.answered" in types
      refute "decision.recorded" in types
    end

    test "a pick sent with the Director's own words keeps its option, and the reply names it before the words", %{opts: opts} do
      put_issues([%{pr("In Progress") | repo_key: "repo-director", description: "Add checkout."}])
      id = ask_signing()
      words = "We have the keys now; sign everything."
      pick = [%{question: signing_request().question, answer: words, option: "1"}]

      assert {:ok, %{moved: false, commented: true}} =
               DirectorMoves.move(:decide, "MOT-40", %{picks: pick, question_id: id, request_comment_id: "comment-1"}, opts)

      assert %{state: :answered, answer: %{text: ^words, option: 1}} = Questions.find({:ticket, "repo-director", "pr"}, id)
      assert_received {:memory_tracker_reply, "pr", "comment-1", reply}
      assert reply =~ "**Decision:** Add the secrets: We have the keys now; sign everything."
      # The recorded decision keeps the words as the answer.
      # The decision lives on the record alone: the description is not written for it.
      refute_received {:memory_tracker_description_update, "pr", _description}
      assert [%{key: "comment-1", answer: ^words}] = SymphonyElixir.Decisions.stored(%{id: "pr"})
    end

    test "several picks answering one Question keep what each named", %{opts: opts} do
      put_issues([%{pr("In Progress") | repo_key: "repo-director", description: "Add checkout."}])
      id = ask_signing()
      picks = [%{question: "Sign?", answer: "Soon", option: "Add the secrets"}, %{question: "Ship?", answer: "Later"}]

      assert {:ok, %{commented: true}} = DirectorMoves.move(:decide, "MOT-40", %{picks: picks, question_id: id, request_comment_id: "comment-1"}, opts)
      assert_received {:memory_tracker_reply, "pr", "comment-1", reply}
      assert reply == "Decision from the Director:\n\n1. Sign?\n   **Decision:** Add the secrets: Soon\n\n2. Ship?\n   **Decision:** Later"
    end

    test "with Linear down, Decide answers the Question and ends its pause; the reply waits on the record", %{opts: opts} do
      id = ask_signing()
      ticket = {:ticket, "repo-director", "pr"}
      # Linear reads nothing and refuses the reply: the ticket is read from its record.
      put_issues([])
      Application.put_env(:symphony_elixir, :memory_tracker_create_comment_result, {:error, :linear_down})

      log =
        capture_log(fn ->
          assert {:ok, %{moved: false, commented: false, from_state: "In Progress"}} =
                   DirectorMoves.move(:decide, "MOT-40", %{picks: picks(), request_comment_id: "comment-1"}, opts)
        end)

      assert log =~ "Linear refused the reply"
      assert %{state: :answered, answer: %{option: 1, text: "Add the secrets"}} = Questions.find(ticket, id)
      assert {:ok, nil} = Pauses.get(ticket)
      refute deciding("pr")
      refute_received {:memory_tracker_reply, _issue_id, _comment_id, _body}

      record = TicketState.normalize(RunStore.get_ticket_state("pr"))
      assert [{:question_answer, ^id, "comment-1"}] = for(mark <- record.pending_projection, mark.type == :question_answer, do: TicketState.projection_of(mark))

      # Linear answers again: the reply goes under the request; the answer is on the record alone.
      Application.delete_env(:symphony_elixir, :memory_tracker_create_comment_result)
      put_issues([%{pr("In Progress") | repo_key: "repo-director", description: "Add checkout."}])

      assert :ok = DirectorMoves.project_answer("repo-director", "pr", id, "comment-1")
      assert_received {:memory_tracker_reply, "pr", "comment-1", reply}
      assert reply == "Decision from the Director:\n\n1. Add the signing secrets, or ship unsigned builds?\n   **Decision:** Add the secrets"
      # The decision lives on the record alone: the description is not written for it.
      refute_received {:memory_tracker_description_update, "pr", _description}
      assert [%{key: "comment-1", title: "Add the release signing secrets", answer: "Add the secrets"}] = SymphonyElixir.Decisions.stored(%{id: "pr"})

      # With no request comment known, the reply is a comment on the ticket; a reply Linear refuses again stays pending.
      assert :ok = DirectorMoves.project_answer("repo-director", "pr", id, nil)
      assert_received {:memory_tracker_comment, "pr", "Decision from the Director:" <> _rest}
      Application.put_env(:symphony_elixir, :memory_tracker_create_comment_result, {:error, :linear_down})
      assert {:error, :linear_down} = DirectorMoves.project_answer("repo-director", "pr", id, "comment-1")
      # A question no longer answered has nothing to project.
      assert :ok = DirectorMoves.project_answer("repo-director", "pr", "q-none", "comment-1")
    end

    test "any answer to the End-to-end tests step's question ends its pause and writes no other, so the run resumes without an Unblock (TP-1569)",
         %{opts: opts} do
      put_issues([%{pr("In Progress") | repo_key: "repo-director"}])
      ticket = {:ticket, "repo-director", "pr"}
      request = EndToEndTests.question(%{identifier: "MOT-40"}, "the host refused the App end-to-end suite")

      answers = [
        {"Send it back to the code", "Send it back to the code", :words},
        {"Run it again", "Run it again", :again},
        {"Look at the scroll offset first", nil, :words}
      ]

      for {answer, option, resume} <- answers do
        {:ok, question} = Questions.ask(ticket, request, asked_by: %{kind: :symphony, name: "Symphony"}, step: "e2e_tests", asked_in: "In Progress")
        assert Pauses.paused?(ticket)
        refute Questions.held_question?(question)
        assert Questions.held(ticket) == nil

        picks = [%{question: question.question, answer: answer, option: option}]
        assert {:ok, %{moved: false}} = DirectorMoves.move(:decide, "MOT-40", %{picks: picks, question_id: question.id}, opts)

        assert {:ok, nil} = Pauses.get(ticket), "#{answer} left a pause"
        assert %{state: :answered} = answered = Questions.find(ticket, question.id)
        assert Questions.open(ticket) == []
        assert SymphonyElixir.PhaseSteps.machine_resume(answered) == resume
      end
    end

    test "with Linear down and no request known, the refused comment is marked pending with no request", %{opts: opts} do
      id = ask_signing()
      put_issues([])
      Application.put_env(:symphony_elixir, :memory_tracker_create_comment_result, {:error, :linear_down})

      capture_log(fn ->
        assert {:ok, %{commented: false}} = DirectorMoves.move(:decide, "MOT-40", %{picks: picks(), question_id: id}, opts)
      end)

      record = TicketState.normalize(RunStore.get_ticket_state("pr"))
      assert [{:question_answer, ^id, nil}] = for(mark <- record.pending_projection, mark.type == :question_answer, do: TicketState.projection_of(mark))
    end

    test "the Inbox row names the Question and the request: either one finds the other", %{opts: opts} do
      put_issues([%{pr("In Progress") | repo_key: "repo-director"}])
      id = ask_signing()
      ticket = {:ticket, "repo-director", "pr"}
      project_comment("repo-director", "pr", id, "comment-7")

      # By the Question alone: the reply goes under the request its row lists.
      assert {:ok, %{commented: true}} = DirectorMoves.move(:decide, "MOT-40", %{picks: picks(), question_id: id}, opts)
      assert_received {:memory_tracker_reply, "pr", "comment-7", _reply}
      assert %{state: :answered} = Questions.find(ticket, id)
    end

    # TP-1255's walkthrough: a person's "Decision:" comment in Linear answers nothing; the Director's
    # Decide answers the question and the Inbox drops it.
    test "a Decision: comment in Linear changes nothing, and the Director's answer closes the question", %{opts: opts} do
      put_issues([%{pr("In Progress") | repo_key: "repo-director"}])
      id = ask_signing()
      ticket = {:ticket, "repo-director", "pr"}
      settings = fn _repo_key -> Config.settings!() end
      inbox = fn -> FromRecord.items([RunStore.get_ticket_state("pr")], %{}, settings_fun: settings) end

      request = %{"id" => "comment-1", "body" => "## Decision needed: Add the release signing secrets\n\n<!-- symphony:question #{id} -->", "createdAt" => "2026-10-31T03:00:00Z"}
      under = %{"id" => "reply-1", "body" => "Decision: option 2", "createdAt" => "2026-10-31T03:01:00Z", "parent" => %{"id" => "comment-1"}}
      plain = %{"id" => "comment-2", "body" => "Decision: option 2", "createdAt" => "2026-10-31T03:02:00Z"}
      node = %{"id" => "pr", "identifier" => "MOT-40", "comments" => %{"nodes" => [request, under, plain]}}
      polled = Client.normalize_issue_for_test(node)

      assert polled.rulings == []
      assert %{state: :open} = Questions.find(ticket, id)
      assert deciding("pr")
      assert SymphonyElixir.Decisions.stored(%{id: "pr", description: nil}, repo_key: "repo-director") == []
      assert [%{kind: :action, review: %{question_id: ^id}}] = inbox.()

      assert {:ok, _result} = DirectorMoves.move(:decide, "MOT-40", %{picks: picks(), question_id: id}, opts)
      assert %{state: :answered, answer: %{text: "Add the secrets"}} = Questions.find(ticket, id)
      refute deciding("pr")
      assert inbox.() == []
    end

    test "a request comment's row names the Question it answers, whichever the ticket asked last", %{opts: opts} do
      put_issues([%{pr("In Progress") | repo_key: "repo-director"}])
      id = ask_signing()
      ticket = {:ticket, "repo-director", "pr"}
      # A newer request is the one the ticket waits on; the row of the older one names it.
      newer = ask_decision(layout_request())
      project_comment("repo-director", "pr", id, "comment-1")

      assert {:ok, _result} = DirectorMoves.move(:decide, "MOT-40", %{picks: picks(), request_comment_id: "comment-1"}, opts)
      assert %{state: :answered, answer: %{text: "Add the secrets"}} = Questions.find(ticket, id)
      assert %{state: :open} = Questions.find(ticket, newer.id)
    end

    test "a Question the ticket doesn't have, or one already answered, is refused before anything is written", %{opts: opts} do
      put_issues([%{pr("In Progress") | repo_key: "repo-director"}])
      id = ask_signing()

      assert {:error, {:conflict, "MOT-40 has no question q-none"}} = DirectorMoves.move(:decide, "MOT-40", %{picks: picks(), question_id: "q-none"}, opts)
      refute_received {:memory_tracker_reply, _issue_id, _comment_id, _body}
      assert deciding("pr")

      {:ok, _answered} = Questions.answer({:ticket, "repo-director", "pr"}, id, "1")
      # Still waiting on another request, the answered one is already decided: nothing is written.
      layout = ask_decision(layout_request())

      assert {:ok, %{already_decided: true, question_id: ^id, answer: "1", moved: false}} =
               DirectorMoves.move(:decide, "MOT-40", %{picks: picks(), question_id: id}, opts)

      assert %{state: :open} = Questions.find({:ticket, "repo-director", "pr"}, layout.id)
    end

    test "a request comment whose row names a Question the record doesn't hold is refused, naming it", %{opts: opts} do
      put_issues([%{pr("In Progress") | repo_key: "repo-director"}])
      ask_signing()
      project_comment("repo-director", "pr", "q-gone", "comment-gone")

      assert {:error, {:conflict, "MOT-40 has no question q-gone"}} =
               DirectorMoves.move(:decide, "MOT-40", %{picks: picks(), request_comment_id: "comment-gone"}, opts)

      refute_received {:memory_tracker_reply, _issue_id, _comment_id, _body}
      assert deciding("pr")
    end

    test "Undo within its window reopens the Question and pauses the ticket on it again", %{opts: opts, clock: clock} do
      put_issues([%{pr("In Progress") | repo_key: "repo-director"}])
      id = ask_signing()
      ticket = {:ticket, "repo-director", "pr"}

      assert {:ok, %{moved: false, undo_window_ms: 10_000}} = DirectorMoves.move(:decide, "MOT-40", %{picks: picks(), question_id: id, request_comment_id: "comment-1"}, opts)
      refute deciding("pr")
      :counters.put(clock, 1, 9_000)

      assert {:ok, %{move: "undo", undone: "decide", from_state: "In Progress", to_state: "In Progress"}} = DirectorMoves.undo("MOT-40", opts)
      # Nothing moved, so nothing moves back.
      refute_received {:memory_tracker_state_update, "pr", _state}

      assert %{state: :open, answer: nil, reopened_at: %DateTime{}} = Questions.find(ticket, id)
      assert {:ok, %{reasons: [%{kind: :question, waits_on: %{question_id: ^id}}]}} = Pauses.get(ticket)
      assert %{id: ^id} = deciding("pr")
      assert "question.reopened" in Enum.map(RunStore.list_ticket_events("pr", []), & &1.type)

      # The answer given again is a new answer.
      assert {:ok, %{moved: false}} = DirectorMoves.move(:decide, "MOT-40", %{picks: [%{question: "Q", answer: "Ship unsigned"}], question_id: id}, opts)
      assert %{state: :answered, answer: %{option: 2}} = Questions.find(ticket, id)
      assert ["question.answered", "question.answered"] = for(%{type: "question.answered" = type} <- RunStore.list_ticket_events("pr", []), do: type)
    end

    test "Undo of what let the ticket's plan be published changes nothing", %{opts: opts} do
      put_issues([%{pr("Todo") | repo_key: "repo-director"}])
      ticket = {:ticket, "repo-director", "pr"}
      request = PlanTrace.question(:not_converging, [])
      asker = %{kind: :run, name: "Conductor", run_id: PlanTrace.asker()}
      {:ok, %{id: id}} = Questions.ask(ticket, request, asked_by: asker)
      decide = fn -> DirectorMoves.move(:decide, "MOT-40", %{picks: [%{question: "Q", answer: "Go on with this plan"}], question_id: id}, opts) end

      # Before the plan is published, the answer is taken back as any is.
      assert {:ok, _result} = decide.()
      assert {:ok, %{undone: "decide"}} = DirectorMoves.undo("MOT-40", opts)
      assert %{state: :open} = Questions.find(ticket, id)

      assert {:ok, _result} = decide.()
      plan = %{reason: "Grooming", by: "grooming", shape: "single", layers: [], summary: "One.", text: "Do it.", size: %{tokens: 1, runs: 1}}
      {:ok, _plan} = SymphonyElixir.TicketPlan.write("repo-director", "pr", Map.put(plan, :checks, [%{kind: "outcome", statement: "It works.", proof: "test"}]))
      assert {:ok, %{undone: "decide"}} = DirectorMoves.undo("MOT-40", opts)
      assert %{state: :answered} = Questions.find(ticket, id)
      refute Pauses.paused?(ticket)
    end

    test "what the Director answers the plan's loop, picked or in words, is no decision a reviewer reads", %{opts: opts} do
      put_issues([%{pr("Todo") | repo_key: "repo-director"}])
      ticket = {:ticket, "repo-director", "pr"}

      answered = fn answer ->
        {:ok, %{id: id}} = Questions.ask(ticket, PlanTrace.question(:not_converging, []), asked_by: %{kind: :run, name: "Conductor", run_id: PlanTrace.asker()})
        assert {:ok, %{moved: false}} = DirectorMoves.move(:decide, "MOT-40", %{picks: [%{question: "Q", answer: answer}], question_id: id}, opts)
        id
      end

      answered.("Trace again")
      answered.("Go on with this plan")
      answered.("Keep the sort order too.")

      # Linear refuses the reply: what records the answer later leaves it out too.
      Application.put_env(:symphony_elixir, :memory_tracker_create_comment_result, {:error, :linear_down})
      id = answered.("Trace again")
      Application.delete_env(:symphony_elixir, :memory_tracker_create_comment_result)
      assert DirectorMoves.project_answer("repo-director", "pr", id, nil, opts) == :ok

      assert SymphonyElixir.Decisions.stored(%{id: "pr"}) == []
      draft = %SymphonyElixir.TicketEvents.Event{type: "plan.drafted", payload: %{text: "Do it."}}
      facts = Conductor.Facts.plan_trace(RunStore.get_ticket_state("pr"), draft, Conductor.Facts.events("pr"))
      assert facts.decisions == [] and facts.answers == []
      assert facts.messages == ["Keep the sort order too."]

      # Any other answer still is one.
      other = ask_signing()
      assert {:ok, _result} = DirectorMoves.move(:decide, "MOT-40", %{picks: picks(), question_id: other}, opts)
      assert [_signing] = SymphonyElixir.Decisions.stored(%{id: "pr"})
    end

    test "Undo of a Decide that moved the ticket moves it back and reopens its Question", %{opts: opts} do
      put_issues([%{pr("In Progress") | repo_key: "repo-director"}])
      id = ask_signing()

      assert {:ok, %{to_state: "Rework", undo_window_ms: 10_000}} =
               DirectorMoves.move(:decide, "MOT-40", %{picks: picks(), question_id: id, request_comment_id: "comment-1", move: "rework"}, opts)

      put_issues([%{pr("Rework") | repo_key: "repo-director"}])
      assert {:ok, %{to_state: "In Progress"}} = DirectorMoves.undo("MOT-40", opts)
      assert_received {:memory_tracker_state_update, "pr", "In Progress"}
      assert %{state: :open} = Questions.find({:ticket, "repo-director", "pr"}, id)
    end

    test "an Undo the store refuses says so", %{opts: opts} do
      put_issues([%{pr("In Progress") | repo_key: "repo-director"}])
      id = ask_signing()
      ticket = {:ticket, "repo-director", "pr"}
      assert {:ok, _result} = DirectorMoves.move(:decide, "MOT-40", %{picks: picks(), question_id: id, request_comment_id: "comment-1"}, opts)

      # Someone reopened it meanwhile: there is no answer to take back.
      {:ok, _reopened} = Questions.reopen(ticket, id)
      assert {:error, {:store, "Symphony could not reopen the question on MOT-40. The question has no answer to undo."}} = DirectorMoves.undo("MOT-40", opts)
    end
  end

  describe "while the pause projector owns the replies (TP-1252)" do
    setup do
      write_workflow_file!(Workflow.workflow_file_path(),
        repos: [[key: "repo-director", workflow: Workflow.workflow_file_path(), team: "MOT"]]
      )

      Application.put_env(:symphony_elixir, :pause_projector, true)

      on_exit(fn ->
        Application.put_env(:symphony_elixir, :pause_projector, false)
        Application.delete_env(:symphony_elixir, :memory_tracker_create_comment_result)
      end)

      :ok
    end

    @signing_reply "Decision from the Director:\n\n1. Add the signing secrets, or ship unsigned builds?\n   **Decision:** Add the secrets"

    test "Decide writes one reply, the projection of the answer, byte for byte as before", %{opts: opts} do
      put_issues([%{pr("In Progress") | repo_key: "repo-director", description: "Add checkout."}])
      id = ask_signing()
      projected_request("pr", id, "comment-1")

      assert {:ok, %{moved: false, commented: true}} =
               DirectorMoves.move(:decide, "MOT-40", %{picks: picks(), question_id: id, request_comment_id: "comment-1"}, opts)

      assert_received {:memory_tracker_reply, "pr", "comment-1", @signing_reply}
      refute_received {:memory_tracker_reply, _issue_id, _comment_id, _body}
      refute_received {:memory_tracker_comment, _issue_id, _body}
      refute deciding("pr")
    end

    test "with Linear down, Decide ends the wait at once and the reply appears once Linear is back", %{opts: opts} do
      id = ask_signing()
      ticket = {:ticket, "repo-director", "pr"}
      put_issues([])
      Application.put_env(:symphony_elixir, :memory_tracker_create_comment_result, {:error, :linear_down})
      projected_request("pr", id, "comment-1")

      capture_log(fn -> assert {:ok, %{moved: false}} = DirectorMoves.move(:decide, "MOT-40", %{picks: picks(), question_id: id}, opts) end)

      assert %{state: :answered} = Questions.find(ticket, id)
      refute deciding("pr")
      refute_received {:memory_tracker_reply, _issue_id, _comment_id, _body}
      record = TicketState.normalize(RunStore.get_ticket_state("pr"))
      assert Enum.any?(record.pending_projection, &(&1.type == :pause))
      refute Enum.any?(record.pending_projection, &(&1.type == :question_answer))

      # Linear is back: the reconciler's projection posts the reply once.
      Application.delete_env(:symphony_elixir, :memory_tracker_create_comment_result)
      assert :ok = DirectorMoves.project_answer("repo-director", "pr", id, nil)
      assert_received {:memory_tracker_reply, "pr", "comment-1", @signing_reply}
      assert :ok = DirectorMoves.project_answer("repo-director", "pr", id, nil)
      refute_received {:memory_tracker_reply, _issue_id, _comment_id, _body}
    end
  end

  describe "decide" do
    test "a ticket fetched with no repo key is answered and unblocked under the repo its project routes to", %{opts: opts} do
      write_workflow_file!(Workflow.workflow_file_path(),
        repos: [
          [key: "repo-director", workflow: Workflow.workflow_file_path(), team: "MOT", projects: ["Checkout"]],
          [key: "repo-other", workflow: Workflow.workflow_file_path(), team: "MOT", projects: ["Search"]]
        ]
      )

      put_issues([%{pr("In Progress") | team: %{key: "MOT"}, project: %{name: "Checkout"}}])
      set_decision_hold()

      assert {:ok, %{moved: false}} = DirectorMoves.move(:decide, "MOT-40", %{picks: picks(), request_comment_id: "comment-1"}, opts)
      refute deciding("pr")

      {:ok, _pause} = Pauses.set({:ticket, "repo-director", "pr"}, %{kind: :environment, waits_on: %{condition: "block_report"}, text: "The run reported a block", releasable: true})

      assert {:ok, %{move: "unblock"}} = DirectorMoves.move(:unblock, "MOT-40", %{}, opts)
      refute Pauses.paused?({:ticket, "repo-director", "pr"})
    end

    test "a ticket whose repo routes its project by slug id is answered and sent to Rework under that repo", %{opts: opts} do
      write_workflow_file!(Workflow.workflow_file_path(),
        repos: [
          [key: "repo-director", workflow: Workflow.workflow_file_path(), team: "MOT", projects: ["c0ffee12ab34"]],
          [key: "repo-other", workflow: Workflow.workflow_file_path(), team: "MOT", projects: ["5ea4c4ab12cd"]]
        ]
      )

      project = %{id: "0b9d7c1e-project", name: "Checkout", slug_id: "c0ffee12ab34"}
      put_issues([%{pr("In Progress") | team: %{key: "MOT"}, project: project}])
      set_decision_hold()

      assert {:ok, %{moved: true, to_state: "Rework"}} =
               DirectorMoves.move(:decide, "MOT-40", %{picks: picks(), request_comment_id: "comment-1", move: "rework"}, opts)

      refute deciding("pr")

      # A Decide that moves the ticket is its answer and the phase it entered.
      assert ["question.asked", "pause.set", "question.answered", "pause.cleared", "phase.entered"] = Enum.map(ticket_events("repo-director", "pr"), &elem(&1, 0))
    end

    test "records the decision in place: the reply goes under the request and the pause ends", %{opts: opts} do
      put_issues([%{pr("In Progress") | repo_key: "repo-director"}])
      set_decision_hold()

      assert {:ok, result} = DirectorMoves.move(:decide, "MOT-40", %{picks: picks(), request_comment_id: "comment-1"}, opts)

      assert result == %{
               move: "decide",
               issue_id: "pr",
               issue_identifier: "MOT-40",
               from_state: "In Progress",
               to_state: "In Progress",
               moved: false,
               commented: true,
               undo_window_ms: 10_000
             }

      assert_received {:memory_tracker_reply, "pr", "comment-1", comment}
      assert comment == "Decision from the Director:\n\n1. Add the signing secrets, or ship unsigned builds?\n   **Decision:** Add the secrets"
      refute deciding("pr")
      # The decision continues the flow in place: nothing moves.
      refute_received {:memory_tracker_state_update, _issue_id, _state}
      assert [%{name: "decision returned", details: %{move: "decide", from: "In Progress", to: "In Progress"}}] = ticket_signals("pr")
      assert [%{"move" => "decide", "from_state" => "In Progress", "to_state" => "In Progress"}] = audit_records()

      # The question, then the Director's answer naming it: the Decide that moved nothing has no
      # event of its own.
      assert [
               %{type: "question.asked", payload: %{question_id: question_id}},
               %{type: "pause.set"},
               %{type: "question.answered", payload: %{question_id: question_id, answer: "Add the secrets", by: %{kind: :person, name: "Director"}}},
               %{type: "pause.cleared"}
             ] = Enum.reject(RunStore.list_ticket_events("pr", []), &(&1.type == "note"))

      assert [%{payload: %{signal: "decision returned"}}] = RunStore.list_ticket_events("pr", types: ["note"])
    end

    test "records the answer on the ticket's record, never in its description, so the next run reads it", %{opts: opts} do
      put_issues([%{pr("In Progress") | repo_key: "repo-director", description: "Edited in Linear."}])
      set_decision_hold()
      :ok = RunStore.update_ticket_state("pr", %{description: "Add checkout."})

      assert {:ok, %{move: "decide"}} = DirectorMoves.move(:decide, "MOT-40", %{picks: picks(), request_comment_id: "comment-1"}, opts)

      # The decision lives on the record alone: the description is not written for it.
      refute_received {:memory_tracker_description_update, "pr", _description}

      assert [
               %{
                 id: "D1",
                 key: "comment-1",
                 title: "Add the release signing secrets",
                 question: "Add the signing secrets, or ship unsigned builds?",
                 answer: "Add the secrets"
               }
             ] = SymphonyElixir.Decisions.stored(%{id: "pr"})
    end

    test "a pick of an option that unlocks a protected path records the path, which grants it for the ticket", %{opts: opts} do
      put_issues([%{pr("In Progress") | repo_key: "repo-director", description: "Add the hook."}])

      request = %{
        title: "Change the workflow settings",
        question: "May MOT-40 change the workflow settings file?",
        why: "The hook lives there.",
        options: [
          %{label: "Allow this ticket to change the workflow settings file", effect: "the next run changes it", recommended: true, unlocks: ["WORKFLOW.md"]},
          %{label: "Keep it as it is", effect: "nothing changes"}
        ]
      }

      ask_decision(request)
      pick = [%{question: request.question, answer: "Allow this ticket to change the workflow settings file"}]

      assert {:ok, %{move: "decide", moved: false}} = DirectorMoves.move(:decide, "MOT-40", %{picks: pick, request_comment_id: "comment-1"}, opts)

      # The decision lives on the record alone: the description is not written for it.
      refute_received {:memory_tracker_description_update, "pr", _description}
      assert [%{key: "comment-1", unlocks: ["WORKFLOW.md"]}] = SymphonyElixir.Decisions.stored(%{id: "pr"})
      assert [%{key: "comment-1", unlocks: ["WORKFLOW.md"]}] = RunStore.get_ticket_state("pr").decisions
      assert [%{path: "WORKFLOW.md", decision: "D1"}] = SymphonyElixir.PathUnlock.grants(pr("In Progress"))
    end

    test "Decide answers the Question the ticket waits on with the Director's pick", %{opts: opts} do
      put_issues([%{pr("In Progress") | repo_key: "repo-director"}])

      request = %{
        title: "Add the release signing secrets",
        question: "Add the signing secrets, or ship unsigned builds?",
        why: "Every Release run on main fails without them.",
        if_unanswered: "Every Release run on main keeps failing.",
        recommendation_reason: "Signing is a one-time setup.",
        options: [%{label: "Add the secrets", effect: "Releases are signed again.", recommended: true}, %{label: "Ship unsigned", effect: "The agent drops the signing step."}]
      }

      issue = %{id: "pr", state: "In Progress", repo_key: "repo-director"}
      assert :ok = SymphonyElixir.DecisionRequest.ask(issue, request, [])
      ticket = {:ticket, "repo-director", "pr"}
      [%{id: id}] = SymphonyElixir.Questions.open(ticket)

      pick = [%{question: request.question, answer: "Ship unsigned"}]
      assert {:ok, %{move: "decide"}} = DirectorMoves.move(:decide, "MOT-40", %{picks: pick, request_comment_id: "comment-1"}, opts)

      refute deciding("pr")
      assert %{state: :answered, answer: %{option: 2, text: "Ship unsigned", by: %{kind: :person, name: "Director"}}} = SymphonyElixir.Questions.find(ticket, id)
      assert {:ok, nil} = SymphonyElixir.Pauses.get(ticket)
    end

    test "a protected-path Question answered by its id unlocks the path for the ticket's runs, and no other ticket's", %{opts: opts} do
      put_issues([%{pr("In Progress") | repo_key: "repo-director", description: "Add the hook."}])

      request = %{
        title: "Change the agents' shared guides",
        question: "May MOT-40 change the agents' shared guides?",
        options: [
          %{label: "Allow this ticket to change the agents' shared guides", effect: "the next run changes them", recommended: true, unlocks: [".agents/skills"]},
          %{label: "Keep them as they are", effect: "nothing changes"}
        ]
      }

      question = ask_decision(request)
      pick = [%{question: request.question, answer: "Allow this ticket to change the agents' shared guides"}]

      assert {:ok, %{move: "decide"}} = DirectorMoves.move(:decide, "MOT-40", %{picks: pick, question_id: question.id}, opts)

      # The run reads the ticket as it was dispatched, before the Decisions section reached Linear.
      stale = %{pr("In Progress") | repo_key: "repo-director", description: "Add the hook."}
      assert [%{path: ".agents/skills", decision: "D1"}] = SymphonyElixir.PathUnlock.grants(stale)

      assert [%{path: ".agents/skills"}] = SymphonyElixir.PathUnlock.claim(stale, "repo-director", run_id: "run-1")
      assert [%{path: ".agents/skills"}] = SymphonyElixir.PathUnlock.claim(stale, "repo-director", run_id: "run-2")
      assert SymphonyElixir.PathUnlock.claim(%{stale | id: "other", identifier: "MOT-41"}, "repo-director", run_id: "run-3") == []
    end

    test "a pick of an option that unlocks nothing records no path", %{opts: opts} do
      put_issues([%{pr("In Progress") | repo_key: "repo-director", description: "Add the hook."}])

      options = [%{label: "Allow it", effect: "x", unlocks: ["WORKFLOW.md"], recommended: true}, %{label: "Keep it as it is", effect: "nothing changes"}]
      ask_decision(%{title: "t", question: "q", options: options})
      pick = [%{question: "q", answer: "Keep it as it is"}]

      assert {:ok, %{move: "decide"}} = DirectorMoves.move(:decide, "MOT-40", %{picks: pick, request_comment_id: "comment-1"}, opts)

      # The decision lives on the record alone: the description is not written for it.
      refute_received {:memory_tracker_description_update, "pr", _description}
      assert [decision] = SymphonyElixir.Decisions.stored(%{id: "pr"})
      refute Map.has_key?(decision, :unlocks)
    end

    test "a Linear that refuses description writes changes nothing: the decision is recorded on the record", %{opts: opts} do
      put_issues([%{pr("In Progress") | repo_key: "repo-director"}])
      set_decision_hold()
      Application.put_env(:symphony_elixir, :memory_tracker_update_issue_description_result, [{:error, :rate_limited}])
      on_exit(fn -> Application.delete_env(:symphony_elixir, :memory_tracker_update_issue_description_result) end)

      log =
        capture_log(fn ->
          assert {:ok, %{move: "decide"}} = DirectorMoves.move(:decide, "MOT-40", %{picks: picks(), request_comment_id: "comment-1"}, opts)
        end)

      refute log =~ "Failed to record decisions"
      refute_received {:memory_tracker_description_update, "pr", _description}
      assert [%{key: "comment-1", answer: "Add the secrets"}] = SymphonyElixir.Decisions.stored(%{id: "pr"})
      assert_received {:memory_tracker_reply, "pr", "comment-1", _comment}
      refute deciding("pr")
    end

    test "the Director's move, and a decision that directs one, release a stop; a move the Conductor rules does not", %{opts: opts} do
      ticket = {:ticket, "repo-director", "pr"}

      moves = [
        {fn -> DirectorMoves.move(:move, "MOT-40", %{to: "QA"}, opts) end, false},
        {fn -> DirectorMoves.move(:decide, "MOT-40", %{picks: picks(), request_comment_id: "comment-1", move: "rework"}, opts) end, false},
        {fn -> DirectorMoves.move(:move, "MOT-40", %{to: "QA"}, Keyword.put(opts, :by, {:conductor, "run-1"})) end, true}
      ]

      for {move, stopped?} <- moves do
        put_issues([%{pr("In Progress") | repo_key: "repo-director"}])
        set_decision_hold()
        stop("repo-director")
        assert {:ok, %{moved: true}} = move.()
        assert Pauses.stopped?(ticket) == stopped?
      end
    end

    test "a decision that directs a move sends the ticket there through the guard", %{opts: opts} do
      for {move, target} <- [{"rework", "Rework"}, {"DONE", "Done"}] do
        put_issues([%{pr("In Progress") | repo_key: "repo-director"}])
        set_decision_hold()

        assert {:ok, result} =
                 DirectorMoves.move(:decide, "MOT-40", %{picks: picks(), request_comment_id: "comment-1", move: move}, opts)

        assert %{moved: true, to_state: ^target, undo_window_ms: 10_000} = result
        assert_received {:memory_tracker_reply, "pr", "comment-1", _comment}
        assert_received {:memory_tracker_state_update, "pr", ^target}
        refute deciding("pr")
      end

      assert [%{"move" => "decide", "to_state" => "Rework"}, %{"to_state" => "Done"}] = audit_records()
    end

    test "a merge confirmation's question is what Decide does when the pick is Merge: into Merging", %{opts: opts} do
      put_issues([%{pr("QA") | repo_key: "repo-director"}])
      set_merge_hold()

      merge = [%{question: "Merge MOT-40 into its base branch?", answer: "**Merge** (recommended): the ticket moves to Merging"}]
      assert {:ok, result} = DirectorMoves.move(:decide, "MOT-40", %{picks: merge, request_comment_id: "comment-1"}, opts)
      assert %{moved: true, to_state: "Merging", undo_window_ms: 10_000} = result
      assert_received {:memory_tracker_reply, "pr", "comment-1", _comment}
      assert_received {:memory_tracker_state_update, "pr", "Merging"}
      refute deciding("pr")
    end

    test "a Code Review escalation answered Continue to QA moves the ticket into QA", %{opts: opts} do
      put_issues([%{pr("Code Review") | repo_key: "repo-director"}])
      set_code_review_hold("QA")

      continue = [%{question: "How should MOT-40 continue after Code Review escalated it?", answer: "Continue to QA"}]
      assert {:ok, result} = DirectorMoves.move(:decide, "MOT-40", %{picks: continue, request_comment_id: "comment-1"}, opts)
      assert %{moved: true, from_state: "Code Review", to_state: "QA", undo_window_ms: 10_000} = result
      assert_received {:memory_tracker_reply, "pr", "comment-1", _comment}
      assert_received {:memory_tracker_state_update, "pr", "QA"}
      refute deciding("pr")
      assert [%{name: "decision returned", details: %{move: "decide", from: "Code Review", to: "QA"}}] = ticket_signals("pr")
    end

    test "QA's Merge without a QA result moves the ticket to Merging itself, with the skip bound to the head", %{opts: opts} do
      put_issues([%{pr("QA") | repo_key: "repo-director"}])
      set_qa_hold()

      merge = [%{question: "How should it continue?", answer: "Merge without a QA result"}]
      assert {:ok, result} = DirectorMoves.move(:decide, "MOT-40", %{picks: merge, request_comment_id: "comment-1"}, opts)
      assert %{moved: true, from_state: "QA", to_state: "Merging", undo_window_ms: 10_000} = result
      assert_received {:memory_tracker_reply, "pr", "comment-1", _comment}
      assert_received {:memory_tracker_state_update, "pr", "Merging"}
      refute deciding("pr")

      record = RunStore.get_ticket_state("pr")
      assert record.phase == "Merging"
      assert [%{kind: "qa", outcome: "skip", head_sha: "abc123", details: %{reason: "skipped by decision"}}] = ticket_verdicts("pr")
      assert [%{name: "decision returned", details: %{move: "decide", from: "QA", to: "Merging"}}] = ticket_signals("pr")
      # The answer and the phase it entered, one decision.
      assert ["question.asked", "pause.set", "question.answered", "pause.cleared", "verdict.recorded", "phase.entered"] =
               Enum.map(ticket_events("repo-director", "pr"), &elem(&1, 0))
    end

    test "TP-1596: an answer that sends the PR back to review unchanged moves a Rework ticket to Code Review, with no rework run", %{opts: opts} do
      put_issues([%{pr("Rework") | repo_key: "repo-director"}])
      :ok = RunStore.put_rework_base("repo-director", "pr", "abc123")
      {:ok, back} = DecisionMove.back_to_review("Rework", "Rework", "Code Review", nil)

      ask_decision(
        %{
          title: "How to read check c3 of MOT-40",
          question: "Should PR #12 go back to Code Review as it is?",
          options: [
            DecisionMove.option(%{label: "Back to Code Review unchanged", effect: "PR #12 goes back to Code Review unchanged", recommended: true}, back),
            %{label: "Change the check", effect: "The rework run changes it"}
          ]
        },
        asked_in: "Rework"
      )

      pick = [%{question: "Should PR #12 go back to Code Review as it is?", answer: "Back to Code Review unchanged"}]
      assert {:ok, result} = DirectorMoves.move(:decide, "MOT-40", %{picks: pick, request_comment_id: "comment-1"}, opts)
      assert %{moved: true, from_state: "Rework", to_state: "Code Review"} = result
      assert_received {:memory_tracker_state_update, "pr", "Code Review"}
      refute deciding("pr")

      # Left as a finished rework leaves it: Code Review's handoff for the unchanged head, and no
      # Rework base, so the next dispatch is the review of that head and no rework run starts.
      assert RunStore.get_ticket_state("pr").phase == "Code Review"
      assert SymphonyElixir.Handoff.emitted?("repo-director", "pr", "abc123")
      assert RunStore.get_rework_base("repo-director", "pr") == nil
    end

    test "a run's option that sends its pull request back to review unchanged stops the run, with no pause, and moves the ticket", %{opts: opts} do
      put_issues([%{pr("Rework") | repo_key: "repo-director"}])
      orchestrator = start_supervised!({FakeOrchestrator, self()})
      {:ok, move} = DecisionMove.back_to_review("Rework", "Rework", "Code Review", "sha-1")
      back = DecisionMove.option(%{label: "Back to Code Review unchanged", effect: "The pull request goes back as it is", recommended: true}, move)

      question =
        ask_decision(
          %{title: "The check is wrong", question: "Should the pull request go back as it is?", options: [back, %{label: "Change it", effect: "The run changes it"}]},
          asked_by: %{kind: :run, name: "Run", run_id: "run-asked"},
          step: "code"
        )

      pick = [%{question: "Should the pull request go back as it is?", answer: "Back to Code Review unchanged"}]
      assert {:ok, %{moved: true}} = DirectorMoves.move(:decide, "MOT-40", %{picks: pick, request_comment_id: "comment-1"}, Keyword.put(opts, :orchestrator, orchestrator))
      assert_received {:stop_running, "pr", by: :move}

      answered = Questions.find({:ticket, "repo-director", "pr"}, question.id)
      assert Questions.returned_by_pick?(answered)
      refute Questions.returned_by_pick?(%{answered | answer: %{answered.answer | option: 2}})
      refute Questions.returned_by_pick?(question)
    end

    test "a run's option that pauses the ticket stops the run as the Stop does; the run gets no answer, and no later run resumes with it", %{opts: opts} do
      put_issues([%{pr("In Progress") | repo_key: "repo-director"}])
      orchestrator = start_supervised!({FakeOrchestrator, self()})

      question =
        ask_decision(
          %{
            title: "The tests cannot run on this host",
            question: "How should MOT-40 go on?",
            options: [%{label: "Pause the ticket", effect: "The run stops and MOT-40 waits for you", recommended: true, pause: true}, %{label: "Run it again", effect: "The step runs again"}]
          },
          asked_by: %{kind: :run, name: "Run", run_id: "run-asked"},
          step: "code"
        )

      assert [%{pause: true}, other] = question.options
      refute Map.has_key?(other, :pause)

      pick = [%{question: "How should MOT-40 go on?", answer: "Pause the ticket"}]
      assert {:ok, %{moved: false}} = DirectorMoves.move(:decide, "MOT-40", %{picks: pick, request_comment_id: "comment-1"}, Keyword.put(opts, :orchestrator, orchestrator))
      assert_received {:stop_running, "pr"}

      answered = Questions.find({:ticket, "repo-director", "pr"}, question.id)
      assert Questions.paused_by_pick?(answered)
      refute Questions.paused_by_pick?(%{answered | answer: %{answered.answer | option: 2}})
      refute Questions.paused_by_pick?(question)
      # Only the stop's pause holds it: the pick wrote none of its own.
      assert {:ok, %{reasons: [%{kind: :person}]}} = Pauses.get({:ticket, "repo-director", "pr"})
      refute deciding("pr")
    end

    test "QA's Send it back to Rework moves the ticket to Rework, and Run QA again moves nothing", %{opts: opts} do
      put_issues([%{pr("QA") | repo_key: "repo-director"}])
      set_qa_hold()

      rework = [%{question: "How should it continue?", answer: "2"}]
      assert {:ok, %{moved: true, to_state: "Rework"}} = DirectorMoves.move(:decide, "MOT-40", %{picks: rework, request_comment_id: "comment-1"}, opts)
      assert_received {:memory_tracker_state_update, "pr", "Rework"}
      assert ticket_verdicts("pr") == []

      put_issues([%{pr("QA") | repo_key: "repo-director"}])
      set_qa_hold()

      again = [%{question: "How should it continue?", answer: "Run QA again"}]
      assert {:ok, %{moved: false, to_state: "QA"}} = DirectorMoves.move(:decide, "MOT-40", %{picks: again, request_comment_id: "comment-1"}, opts)
      refute_received {:memory_tracker_state_update, "pr", _state}
      refute deciding("pr")
    end

    test "a Conductor question's pick acts: accept without QA skips QA into Merging, Rework records the finding", %{opts: opts} do
      conductor_repo!()

      question = ask_conductor!("QA", "Accept without QA")
      pick = %{picks: [%{question: @conductor_question, answer: "Accept without QA"}], question_id: question.id}
      assert {:ok, result} = DirectorMoves.move(:decide, "MOT-40", pick, opts)
      assert %{moved: true, from_state: "QA", to_state: "Merging"} = result
      assert_received {:memory_tracker_state_update, "pr", "Merging"}
      assert [%{kind: "qa", outcome: "skip", details: %{reason: "skipped by decision"}}] = ticket_verdicts("pr")
      assert RunStore.get_ticket_state("pr").phase == "Merging"
      refute deciding("pr")
      refute Pauses.paused?({:ticket, "repo-director", "pr"})
      # The Inbox lists a ticket's open questions: it has none left.
      assert Questions.open({:ticket, "repo-director", "pr"}) == []

      question = ask_conductor!("QA", "Send it to Rework")
      pick = %{picks: [%{question: @conductor_question, answer: "Send it to Rework"}], question_id: question.id}
      assert {:ok, %{moved: true, to_state: "Rework"}} = DirectorMoves.move(:decide, "MOT-40", pick, opts)
      assert_received {:memory_tracker_state_update, "pr", "Rework"}
      assert [%{actor: %{kind: :agent, run_kind: "conductor"}, payload: finding}] = RunStore.list_ticket_events("pr", types: ["finding.recorded"])
      assert finding == %{class: "unclassified", severity: "unrated", description: "Add a flag QA can set to fail the state request."}
    end

    test "a Conductor question's run again and continue move nothing: the pause clears and the stage goes on", %{opts: opts} do
      conductor_repo!()

      for label <- ["Run QA again", "Leave it as it is"] do
        question = ask_conductor!("QA", label)
        pick = %{picks: [%{question: @conductor_question, answer: label}], question_id: question.id}
        assert {:ok, %{moved: false, to_state: "QA"}} = DirectorMoves.move(:decide, "MOT-40", pick, opts)
        refute_received {:memory_tracker_state_update, "pr", _state}
        refute Pauses.paused?({:ticket, "repo-director", "pr"})
      end
    end

    test "two questions about QA open at once (an older build's record): answering one closes the other", %{opts: opts} do
      conductor_repo!()
      conductor_ticket!("QA")
      machine = set_qa_hold()
      conductor = ask_conductor!("QA", "Accept without QA", skip_check: true)
      assert Enum.map(Questions.open({:ticket, "repo-director", "pr"}), & &1.id) == [machine.id, conductor.id]

      pick = [%{question: @conductor_question, answer: "Leave it as it is"}]
      assert {:ok, %{moved: false}} = DirectorMoves.move(:decide, "MOT-40", %{picks: pick, question_id: conductor.id}, opts)

      assert Questions.open({:ticket, "repo-director", "pr"}) == []
      assert %{state: :withdrawn, withdrawn: %{reason: reason}} = Questions.find({:ticket, "repo-director", "pr"}, machine.id)
      assert reason == ~s(Replaced by your answer to "QA cannot set up a failing state request": Leave it as it is)
      assert [%{payload: %{cause: "superseded"}}] = RunStore.list_ticket_events("pr", types: ["question.withdrawn"])
      refute Pauses.paused?({:ticket, "repo-director", "pr"})
    end

    test "a Cancel pick tries the team's other spelling of Canceled", %{opts: opts} do
      put_issues([%{pr("Code Review") | repo_key: "repo-director"}])

      ask_decision(%{
        title: "Reopen the pull request of MOT-40",
        question: "How should it continue?",
        options: [%{label: "Reopen", effect: "it continues", recommended: true}, cancel_option()]
      })

      # The team spells it Cancelled: the first spelling is not one of its states.
      Application.put_env(:symphony_elixir, :memory_tracker_update_issue_state_result, [{:error, :state_not_found}])

      cancel = [%{question: "How should it continue?", answer: "Cancel"}]
      assert {:ok, %{moved: true, to_state: "Cancelled"}} = DirectorMoves.move(:decide, "MOT-40", %{picks: cancel, request_comment_id: "comment-1"}, opts)
      assert_received {:memory_tracker_state_update, "pr", "Cancelled"}
      assert RunStore.get_ticket_state("pr").phase == "Cancelled"
    after
      Application.delete_env(:symphony_elixir, :memory_tracker_update_issue_state_result)
    end

    test "a decision directing a move into a state the repo has not configured is refused before anything is written", %{opts: opts} do
      put_issues([%{pr("Code Review") | repo_key: "repo-director"}])

      # An option whose move names no state, as a repo with no QA state configured leaves it.
      ask_decision(%{
        title: "Code Review escalated MOT-40",
        question: "How should MOT-40 continue after Code Review escalated it?",
        options: [
          DecisionMove.option(%{label: "Continue to QA", effect: "Symphony moves MOT-40 to QA", recommended: true}, %{to: " "}),
          %{label: "Send to Rework", effect: "the ticket moves to Rework"}
        ]
      })

      continue = [%{question: "How should MOT-40 continue after Code Review escalated it?", answer: "1"}]

      assert {:error, {:invalid, message}} =
               DirectorMoves.move(:decide, "MOT-40", %{picks: continue, request_comment_id: "comment-1"}, opts)

      assert message == "MOT-40's decision moves it to a state not configured for repo repo-director; the question stays open"
      # The question stays open, so the person can decide again once the state is configured.
      refute_received {:memory_tracker_reply, _issue_id, _parent, _body}
      refute_received {:memory_tracker_state_update, _issue_id, _state}
      assert deciding("pr")
      assert audit_records() == []
    end

    test "a merge confirmation answered with anything but an option moves nothing", %{opts: opts} do
      put_issues([%{pr("QA") | repo_key: "repo-director"}])
      set_merge_hold()

      neither = [%{question: "Merge MOT-40 into its base branch?", answer: "Neither: fix the flaky test first"}]
      assert {:ok, %{moved: false}} = DirectorMoves.move(:decide, "MOT-40", %{picks: neither, request_comment_id: "comment-1"}, opts)
      refute_received {:memory_tracker_state_update, "pr", _state}
      refute deciding("pr")
    end

    test "refuses a decision that names no answer, no request, or an unknown move", %{opts: opts} do
      put_issues([%{pr("In Progress") | repo_key: "repo-director"}])
      set_decision_hold()

      assert {:error, {:invalid, "picks must list each decision's question and answer"}} =
               DirectorMoves.move(:decide, "MOT-40", %{request_comment_id: "c"}, opts)

      assert {:error, {:invalid, "picks must list each decision's question and answer"}} =
               DirectorMoves.move(:decide, "MOT-40", %{picks: [%{question: "q", answer: ""}], request_comment_id: "c"}, opts)

      assert {:error, {:invalid, "question_id or request_comment_id is required"}} =
               DirectorMoves.move(:decide, "MOT-40", %{picks: picks()}, opts)

      assert {:error, {:invalid, message}} =
               DirectorMoves.move(:decide, "MOT-40", %{picks: picks(), request_comment_id: "c", move: "nope"}, opts)

      assert message =~ "move must be"

      assert {:error, {:invalid, _message}} =
               DirectorMoves.move(:decide, "MOT-40", %{picks: picks(), request_comment_id: "c", move: 5}, opts)

      refute_received {:memory_tracker_reply, _issue_id, _parent, _body}
    end

    test "refuses a ticket that is not waiting on a decision", %{opts: opts} do
      put_issues([%{pr("In Progress") | repo_key: "repo-director"}])

      assert {:error, {:conflict, "MOT-40 is not waiting on a decision"}} =
               DirectorMoves.move(:decide, "MOT-40", %{picks: picks(), request_comment_id: "c"}, opts)

      refute_received {:memory_tracker_reply, _issue_id, _parent, _body}
    end

    test "answers an open question nothing pauses the ticket on, by its id, and refuses an unknown or closed one, naming which",
         %{opts: opts} do
      put_issues([%{pr("In Progress") | repo_key: "repo-director"}])
      ticket = {:ticket, "repo-director", "pr"}
      request = %{title: "Old title", question: "Ship it?", why: "", if_unanswered: "", recommendation_reason: "", options: []}
      {:ok, _question} = Questions.ask(ticket, request, backfilled: true, id: "backfill-1", at: ~U[2026-10-20 00:00:00Z])
      :ok = RunStore.update_ticket_state("pr", %{pause: nil})
      refute Pauses.paused?(ticket)

      picks = [%{question: "Ship it?", answer: "Yes"}]

      assert {:error, {:conflict, "MOT-40 has no question q-none"}} =
               DirectorMoves.move(:decide, "MOT-40", %{picks: picks, question_id: "q-none"}, opts)

      assert {:ok, %{moved: false}} = DirectorMoves.move(:decide, "MOT-40", %{picks: picks, question_id: "backfill-1"}, opts)
      assert %{state: :answered, answer: %{text: "Yes"}} = Questions.find(ticket, "backfill-1")

      assert {:ok, %{already_decided: true, answer: "Yes", option: nil, moved: false}} =
               DirectorMoves.move(:decide, "MOT-40", %{picks: picks, question_id: "backfill-1"}, opts)
    end

    test "a refused directed move is partial: the decision stays recorded and the question answered", %{opts: opts} do
      put_issues([%{pr("In Progress") | repo_key: "repo-director"}])
      set_decision_hold()
      Application.put_env(:symphony_elixir, :memory_tracker_update_issue_state_result, {:error, :state_not_found})

      assert {:error, {:partial, message}} =
               DirectorMoves.move(:decide, "MOT-40", %{picks: picks(), request_comment_id: "comment-1", move: "rework"}, opts)

      assert message =~ "recorded the decision on MOT-40, but it could not move to Rework; MOT-40 continues in place."
      assert %{phase: "In Progress"} = RunStore.get_ticket_state("pr")
      # The decision is already in Linear, so the refusal reports the move rather than taking it back.
      assert_received {:memory_tracker_reply, "pr", "comment-1", _comment}
      refute deciding("pr")
      assert [%{"move" => "decide", "from_state" => "In Progress", "to_state" => "In Progress"}] = audit_records()
      # Its answer is its one event: a Decide records no person action, even when its move was refused.
      assert ["question.asked", "pause.set", "question.answered", "pause.cleared"] =
               for({type, _payload} <- ticket_events("repo-director", "pr"), type != "note", do: type)
    after
      Application.delete_env(:symphony_elixir, :memory_tracker_update_issue_state_result)
    end

    test "the decision answers at once while the orchestrator is too busy to take the refresh", %{opts: opts} do
      put_issues([%{pr("In Progress") | repo_key: "repo-director"}])
      set_decision_hold()
      test_pid = self()

      # An orchestrator still busy with a poll: it reads one message and handles nothing after it.
      busy =
        spawn(fn ->
          receive do
            message -> send(test_pid, {:orchestrator_got, message})
          end

          Process.sleep(:infinity)
        end)

      on_exit(fn -> Process.exit(busy, :kill) end)

      assert {:ok, %{move: "decide", moved: false}} =
               DirectorMoves.move(:decide, "MOT-40", %{picks: picks(), request_comment_id: "comment-1"}, Keyword.put(opts, :orchestrator, busy))

      assert_received {:memory_tracker_reply, "pr", "comment-1", _comment}
      refute deciding("pr")
      # The refresh is a cast for a cycle on the ticket's repo at once, so nothing waits on its answer.
      assert_receive {:orchestrator_got, {:"$gen_cast", {:request_refresh, "repo-director", :now}}}
    end

    test "decide_comment/1 numbers each question with the answer the Director picked" do
      assert DirectorMoves.decide_comment([%{question: "Close TP-612 as a duplicate?", answer: "Close as duplicate"}]) ==
               "Decision from the Director:\n\n1. Close TP-612 as a duplicate?\n   **Decision:** Close as duplicate"

      assert DirectorMoves.decide_comment([
               %{question: "q1", answer: "a1"},
               %{question: "q2", answer: "a2"}
             ]) == "Decision from the Director:\n\n1. q1\n   **Decision:** a1\n\n2. q2\n   **Decision:** a2"
    end
  end

  describe "errors" do
    test "an unknown ticket is not found", %{opts: opts} do
      put_issues([])
      assert {:error, :issue_not_found} = DirectorMoves.move(:backlog, "MOT-404", %{}, opts)
      assert {:error, :issue_not_found} = DirectorMoves.undo("MOT-404", opts)
    end

    test "a failed comment comes back and asks Linear for no move, and so does a state the team doesn't have", %{opts: opts} do
      put_issues([pr("In Progress")])
      Application.put_env(:symphony_elixir, :memory_tracker_create_comment_result, {:error, :comment_failed})

      assert {:error, {:linear, :comment_failed}} = DirectorMoves.move(:backlog, "MOT-40", %{note: "No"}, opts)
      refute_received {:memory_tracker_state_update, _id, _state}

      put_issues([pr("In Progress")])
      Application.put_env(:symphony_elixir, :memory_tracker_update_issue_state_result, {:error, :state_not_found})
      assert {:error, {:linear, :state_not_found}} = DirectorMoves.move(:backlog, "MOT-40", %{}, opts)
      assert audit_records() == []
    end

    test "a ticket with no record is not found, and a record that can't be read is the store's error", %{opts: opts} do
      put_issues([pr("Todo")])
      RunStore.delete_ticket_state("pr")

      assert DirectorMoves.move(:backlog, "MOT-40", %{}, opts) == {:error, :issue_not_found}

      assert {:error, {:store, "Symphony could not read MOT-40's record. Symphony's store is not running."}} =
               DirectorMoves.move(:backlog, "MOT-40", %{}, Keyword.put(opts, :store, UnreadableStore))

      refute_received {:memory_tracker_state_update, _id, _state}
    end
  end

  describe "the record moves first" do
    setup do
      RunStore.delete_ticket_state("plan")
      RunStore.delete_ticket_state("pr")
      :ok
    end

    test "a backlog move's record is in Backlog at once, and the move is made when Linear can't take it", %{opts: opts} do
      put_issues([%{pr("In Progress") | repo_key: "repo-director"}])
      Application.put_env(:symphony_elixir, :memory_tracker_update_issue_state_result, [{:error, :linear_down}])

      log =
        capture_log(fn ->
          assert {:ok, %{to_state: "Backlog"}} = DirectorMoves.move(:backlog, "MOT-40", %{}, opts)
        end)

      refute_received {:memory_tracker_state_update, "pr", _state}
      assert %{phase: "Backlog"} = RunStore.get_ticket_state("pr")
      assert log =~ "Linear refused the move; the record keeps it issue_id=pr issue_identifier=MOT-40 to=Backlog"
    end

    test "a backlog move whose comment Linear refuses leaves the record in Backlog and logs the failed projection", %{opts: opts} do
      put_issues([%{pr("In Progress") | repo_key: "repo-director"}])
      Application.put_env(:symphony_elixir, :memory_tracker_create_comment_result, [{:error, :linear_down}])

      log =
        capture_log(fn ->
          assert {:error, {:linear, :linear_down}} = DirectorMoves.move(:backlog, "MOT-40", %{note: "Later"}, opts)
        end)

      refute_received {:memory_tracker_state_update, "pr", _state}
      assert %{phase: "Backlog"} = RunStore.get_ticket_state("pr")
      # The reconciler writes the move to Linear (`TicketObservation.reconcile_all/3`).
      assert [%{type: :phase, error: ":linear_down"}] = RunStore.get_ticket_state("pr").pending_projection

      assert log =~
               "Linear refused the Director move's comment; the record keeps the move issue_id=pr issue_identifier=MOT-40 to=Backlog"
    end

    test "backlog, restart and a decision's move each write the record's phase", %{opts: opts} do
      put_issues([%{pr("In Progress") | repo_key: "repo-director"}])
      assert {:ok, _result} = DirectorMoves.move(:backlog, "MOT-40", %{note: "Later"}, opts)
      assert %{phase: "Backlog"} = RunStore.get_ticket_state("pr")

      put_issues([%{pr("In Progress") | repo_key: "repo-director"}])
      set_decision_hold()
      assert {:ok, _result} = DirectorMoves.move(:decide, "MOT-40", %{picks: picks(), request_comment_id: "comment-1", move: "rework"}, opts)
      assert %{phase: "Rework"} = RunStore.get_ticket_state("pr")

      github_activity(state: "OPEN")
      RunStore.delete_ticket_state("pr")
      put_issues([restart_issue()])
      assert {:ok, _result} = DirectorMoves.move(:restart, "MOT-40", %{reason: "No"}, restart_opts(opts))
      assert %{phase: "In Progress"} = RunStore.get_ticket_state("pr")
    end

    test "undo puts the record back as it puts Linear back", %{opts: opts} do
      put_issues([%{pr("In Progress") | repo_key: "repo-director"}])
      assert {:ok, _result} = DirectorMoves.move(:backlog, "MOT-40", %{}, opts)
      assert %{phase: "Backlog"} = RunStore.get_ticket_state("pr")

      put_issues([%{pr("Backlog") | repo_key: "repo-director"}])
      assert {:ok, %{move: "undo", to_state: "In Progress"}} = DirectorMoves.undo("MOT-40", opts)
      assert_received {:memory_tracker_state_update, "pr", "In Progress"}
      assert %{phase: "In Progress"} = RunStore.get_ticket_state("pr")
    end
  end

  describe "undo" do
    test "moves the ticket back within 10 s, once", %{opts: opts, clock: clock} do
      put_issues([%{pr("In Progress") | repo_key: "repo-director"}])
      assert {:ok, _result} = DirectorMoves.move(:backlog, "MOT-40", %{}, opts)
      assert_received {:memory_tracker_state_update, "pr", "Backlog"}

      put_issues([%{pr("Backlog") | repo_key: "repo-director"}])
      :counters.put(clock, 1, 10_000)

      assert {:ok, %{move: "undo", undone: "backlog", from_state: "Backlog", to_state: "In Progress"}} = DirectorMoves.undo("MOT-40", opts)
      assert_received {:memory_tracker_state_update, "pr", "In Progress"}
      assert [%{"move" => "backlog"}, %{"move" => "undo", "from_state" => "Backlog", "to_state" => "In Progress"}] = audit_records()

      assert ticket_events("repo-director", "pr", "person.action") == [
               {"person.action", %{action: "move", move: "backlog", from: "In Progress", to: "Backlog"}},
               {"person.action", %{action: "move", move: "undo", from: "Backlog", to: "In Progress"}}
             ]

      assert {:error, {:conflict, "there is no move on MOT-40 to undo"}} = DirectorMoves.undo("MOT-40", opts)
    end

    test "refuses after 10 s", %{opts: opts, clock: clock} do
      put_issues([pr("In Progress")])
      assert {:ok, _result} = DirectorMoves.move(:backlog, "MOT-40", %{}, opts)
      put_issues([pr("Backlog")])
      :counters.put(clock, 1, 10_001)

      assert {:error, {:conflict, "the move on MOT-40 is more than 10 s old; use Move to… on the ticket page instead"}} = DirectorMoves.undo("MOT-40", opts)
      refute_received {:memory_tracker_state_update, "pr", "In Progress"}
    end

    test "refuses once the ticket moved on", %{opts: opts} do
      put_issues([pr("In Progress")])
      assert {:ok, _result} = DirectorMoves.move(:backlog, "MOT-40", %{}, opts)
      put_issues([pr("Todo")])

      assert {:error, {:conflict, "MOT-40 moved on to Todo since; use Move to… on the ticket page instead"}} = DirectorMoves.undo("MOT-40", opts)
    end

    test "a move back Linear can't take now is made", %{opts: opts} do
      put_issues([pr("In Progress")])
      assert {:ok, _result} = DirectorMoves.move(:backlog, "MOT-40", %{}, opts)
      Application.put_env(:symphony_elixir, :memory_tracker_update_issue_state_result, [{:error, :boom}])

      capture_log(fn -> assert {:ok, %{to_state: "In Progress"}} = DirectorMoves.undo("MOT-40", opts) end)
      assert %{phase: "In Progress"} = RunStore.get_ticket_state("pr")
    end
  end

  test "runs with its default options, under its own name" do
    case DirectorMoves.start_link() do
      {:ok, pid} -> Agent.stop(pid)
      {:error, {:already_started, _pid}} -> :ok
    end

    put_issues([])
    assert {:error, :issue_not_found} = DirectorMoves.move(:backlog, "MOT-404", %{})
    assert {:error, :issue_not_found} = DirectorMoves.undo("MOT-404")
  end

  test "a Decide whose picks are not each a question and its answer is refused before anything is read", %{opts: opts} do
    for picks <- [["B"], [%{question: "Where?"}], [%{question: " ", answer: "B"}]] do
      assert {:error, {:invalid, "picks must list each decision's question and answer"}} =
               DirectorMoves.move(:decide, "MOT-404", %{picks: picks, question_id: "q-1"}, opts)
    end
  end

  test "lists its moves and its undo window" do
    assert DirectorMoves.moves() == [:restart, :backlog, :cancel, :unblock, :decide, :move]
    assert DirectorMoves.undo_window_ms() == 10_000
  end

  test "an audit log that can't be written still makes the move", %{opts: opts} do
    put_issues([pr("In Progress")])
    blocker = Path.join(System.tmp_dir!(), "director-moves-blocker-#{System.unique_integer([:positive])}")
    File.write!(blocker, "")
    Application.put_env(:symphony_elixir, :audit_log_dir, Path.join(blocker, "audit"))

    log = capture_log(fn -> assert {:ok, _result} = DirectorMoves.move(:backlog, "MOT-40", %{}, opts) end)
    assert log =~ "Failed to record director_move audit event"
  after
    Application.put_env(:symphony_elixir, :audit_log_dir, Path.join(System.tmp_dir!(), "unused"))
  end

  describe "a question Symphony paused the ticket on" do
    @director %{kind: :person, name: "Director"}

    # The question the orchestrator asks for a dispatch loop, which pauses the ticket.
    defp ask_and_hold(repo_key, stop) do
      {:ok, question} = Questions.ask({:ticket, repo_key, "pr"}, DispatchLoop.question_attrs(stop, "MOT-40"))
      question
    end

    defp loop, do: %{kind: "implementation", count: 4, window_ms: 600_000, runs: []}

    test "the Inbox lists a dispatch loop, and Unblock lifts it, answering its question with Run it again", %{opts: opts} do
      put_issues([%{pr("In Progress") | repo_key: "repo-director"}])
      question = ask_and_hold("repo-director", loop())

      assert %{kind: :action} = Item.from_question(TicketState.normalize(RunStore.get_ticket_state("pr")), question)

      assert {:ok, %{move: "unblock", moved: false}} = DirectorMoves.move(:unblock, "MOT-40", %{}, opts)

      assert %{state: :answered, answer: %{option: 1, by: @director}} = Questions.find({:ticket, "repo-director", "pr"}, question.id)
      assert {:ok, nil} = Pauses.get({:ticket, "repo-director", "pr"})
      assert_received {:memory_tracker_comment, "pr", "Unblocked by the Director: MOT-40 continues in place."}
    end

    test "Restart lifts a dispatch loop, answering its question with Start it over from main", %{opts: opts} do
      github_activity(state: "OPEN")
      put_issues([restart_issue()])
      question = ask_and_hold("repo-restart", loop())

      assert {:ok, %{to_state: "In Progress"}} = DirectorMoves.move(:restart, "MOT-40", %{reason: "Start over"}, restart_opts(opts))

      assert %{state: :answered, answer: %{option: 2}} = Questions.find({:ticket, "repo-restart", "pr"}, question.id)
      refute Pauses.paused?({:ticket, "repo-restart", "pr"})
    end

    test "answering \"Run it again\" is Unblock: the pause goes and the ticket continues in place", %{opts: opts} do
      put_issues([%{pr("In Progress") | repo_key: "repo-director"}])
      :ok = put_dispatch("repo-director", "pr", %{kind: :implementation, run_id: "run-1", state: "In Progress"})
      question = ask_and_hold("repo-director", loop())

      assert {:ok, %{move: "unblock", moved: false}} = DirectorMoves.answer_held_question("MOT-40", question.id, "Run it again", opts)

      refute Pauses.paused?({:ticket, "repo-director", "pr"})
      assert ticket_dispatches("pr") == []
      assert ticket_dispatches("pr") == []
      assert %{state: :answered, answer: %{option: 1, text: "Run it again", by: @director}} = Questions.find({:ticket, "repo-director", "pr"}, question.id)
    end

    test "\"Run it again\" with the Director's words is Unblock, its words kept, and a replayed Decide is already decided (TP-1417)",
         %{opts: opts} do
      put_issues([%{pr("In Progress") | repo_key: "repo-director"}])
      ticket = {:ticket, "repo-director", "pr"}
      question = ask_and_hold("repo-director", loop())
      words = "Go on, it was the network."
      input = %{question_id: question.id, picks: [%{question: question.question, answer: words, option: "Run it again"}]}

      assert {:ok, %{move: "unblock"}} = DirectorMoves.move(:decide, "MOT-40", input, opts)
      assert %{state: :answered, answer: %{option: 1, text: ^words}} = Questions.find(ticket, question.id)
      refute Pauses.paused?(ticket)

      # A second Decide on the answered question, whatever it picks, is a no-op that says so.
      for again <- [input, %{input | picks: [%{question: question.question, answer: "Keep it paused"}]}] do
        assert {:ok, %{move: "decide", already_decided: true, option: "Run it again", answer: ^words}} = DirectorMoves.move(:decide, "MOT-40", again, opts)
        refute Pauses.paused?(ticket)
      end

      assert {:ok, %{already_decided: true}} = DirectorMoves.answer_held_question("MOT-40", question.id, "Keep it paused", opts)
      refute Pauses.paused?(ticket)
    end

    test "a held answer naming another option keeps the ticket held, saying which", %{opts: opts} do
      put_issues([%{pr("In Progress") | repo_key: "repo-director"}])
      attrs = DispatchLoop.question_attrs(loop(), "MOT-40")
      later = %{label: "Ask me later", effect: "Later.", recommended: false}
      request = %{attrs | options: attrs.options ++ [later]}
      {:ok, question} = Questions.ask({:ticket, "repo-director", "pr"}, request)

      assert {:ok, %{move: "decide"}} = DirectorMoves.answer_held_question("MOT-40", question.id, "Ask me later", opts)
      assert [~s(You answered "Ask me later": ) <> _title] = Pauses.why({:ticket, "repo-director", "pr"})
    end

    test "answering \"Start it over from main\" is Restart, its comment naming the question", %{opts: opts} do
      github_activity(state: "OPEN")
      put_issues([restart_issue()])
      question = ask_and_hold("repo-restart", loop())

      assert {:ok, %{move: "restart", to_state: "In Progress"}} = DirectorMoves.answer_held_question("MOT-40", question.id, "2", restart_opts(opts))

      assert_received {:close_pr, @restart_pr_url}
      assert_received {:memory_tracker_comment, "pr", comment}
      assert comment =~ ~s(You answered "Start it over from main" to: MOT-40 ran 4 times in 10 minutes without finishing)
      assert_received {:memory_tracker_state_update, "pr", "In Progress"}
      refute Pauses.paused?({:ticket, "repo-restart", "pr"})
      assert %{state: :answered, answer: %{option: 2}} = Questions.find({:ticket, "repo-restart", "pr"}, question.id)
    end

    test "answering \"Keep it paused\" or in the Director's own words leaves the ticket held", %{opts: opts} do
      put_issues([%{pr("In Progress") | repo_key: "repo-director"}])

      for {answer, said} <- [{"Keep it paused", "You kept it paused: "}, {"Let me look first", "You answered in your own words: "}] do
        question = ask_and_hold("repo-director", loop())

        assert {:ok, %{move: "decide", moved: false, commented: false}} = DirectorMoves.answer_held_question("MOT-40", question.id, answer, opts)

        assert %{state: :answered, answer: %{text: ^answer}} = Questions.find({:ticket, "repo-director", "pr"}, question.id)
        assert [why] = Pauses.why({:ticket, "repo-director", "pr"})
        assert String.starts_with?(why, said)
        assert {:ok, %{set_by: @director}} = Pauses.get({:ticket, "repo-director", "pr"})
        refute_received {:memory_tracker_comment, "pr", _body}

        # The pause still waits on a person: Unblock lifts it.
        assert {:ok, %{move: "unblock"}} = DirectorMoves.move(:unblock, "MOT-40", %{}, opts)
        assert_received {:memory_tracker_comment, "pr", "Unblocked by the Director" <> _rest}
        refute Pauses.paused?({:ticket, "repo-director", "pr"})
      end
    end

    test "a loop kept paused is lifted by Restart too", %{opts: opts} do
      github_activity(state: "OPEN")
      put_issues([restart_issue()])
      question = ask_and_hold("repo-restart", loop())

      assert {:ok, %{move: "decide"}} = DirectorMoves.answer_held_question("MOT-40", question.id, "Keep it paused", restart_opts(opts))
      assert Pauses.paused?({:ticket, "repo-restart", "pr"})

      assert {:ok, %{to_state: "In Progress"}} = DirectorMoves.move(:restart, "MOT-40", %{reason: "Start over"}, restart_opts(opts))
      refute Pauses.paused?({:ticket, "repo-restart", "pr"})
    end

    test "refuses a question the ticket doesn't have, one already answered and a blank answer", %{opts: opts} do
      put_issues([%{pr("In Progress") | repo_key: "repo-director"}])
      question = ask_and_hold("repo-director", loop())

      assert {:error, {:conflict, "MOT-40 has no question q-none"}} = DirectorMoves.answer_held_question("MOT-40", "q-none", "1", opts)
      assert {:error, {:store, message}} = DirectorMoves.answer_held_question("MOT-40", question.id, "  ", opts)
      assert message == "Symphony could not answer the question on MOT-40. The answer is empty."

      assert {:ok, _result} = DirectorMoves.answer_held_question("MOT-40", question.id, "Keep it paused", opts)

      assert {:ok, %{already_decided: true, option: "Keep it paused", answer: "Keep it paused"}} =
               DirectorMoves.answer_held_question("MOT-40", question.id, "1", opts)

      assert {:error, :issue_not_found} = DirectorMoves.answer_held_question("MOT-404", question.id, "1", opts)

      # A withdrawn question is not already decided: it is refused, naming its state.
      withdrawn = ask_and_hold("repo-director", loop())
      {:ok, _withdrawn} = Questions.withdraw({:ticket, "repo-director", "pr"}, withdrawn.id, "The run started.")
      refusal = "MOT-40's question #{withdrawn.id} is withdrawn, not open"
      assert {:error, {:conflict, ^refusal}} = DirectorMoves.answer_held_question("MOT-40", withdrawn.id, "1", opts)
      picks = [%{question: withdrawn.question, answer: "Run it again"}]
      assert {:error, {:conflict, ^refusal}} = DirectorMoves.move(:decide, "MOT-40", %{picks: picks, question_id: withdrawn.id}, opts)
    end
  end

  describe "a run that spent its token budget (TP-1418)" do
    defp budget_facts, do: %{name: "MOT-40", total_tokens: 100_008_209, limit: 100_000_000, pushed: false, unpushed_commits: 0, changed_files: 58}

    defp ask_budget(repo_key) do
      {:ok, question} = TokenBudget.ask({:ticket, repo_key, "pr"}, budget_facts())
      question
    end

    test ~s(answering "Give it another budget" is Unblock: the pause goes and the ticket continues in place), %{opts: opts} do
      put_issues([%{pr("In Progress") | repo_key: "repo-director"}])
      ticket = {:ticket, "repo-director", "pr"}
      question = ask_budget("repo-director")

      assert Pauses.why(ticket) == ["Its token budget is spent (100M)"]
      assert Questions.held(ticket).id == question.id

      assert {:ok, %{move: "unblock", moved: false}} = DirectorMoves.answer_held_question("MOT-40", question.id, "Give it another budget", opts)

      refute Pauses.paused?(ticket)
      assert %{state: :answered, answer: %{option: 1, text: "Give it another budget", by: @director}} = Questions.find(ticket, question.id)
    end

    test "Unblock, the Inbox's Decide and a person's move answer it with Give it another budget", %{opts: opts} do
      ticket = {:ticket, "repo-director", "pr"}

      put_issues([%{pr("In Progress") | repo_key: "repo-director"}])
      question = ask_budget("repo-director")
      assert {:ok, %{move: "unblock"}} = DirectorMoves.move(:unblock, "MOT-40", %{}, opts)
      assert %{state: :answered, answer: %{text: "Give it another budget"}} = Questions.find(ticket, question.id)

      question = ask_budget("repo-director")
      picks = [%{question: question.question, answer: "Go on", option: "Give it another budget"}]
      assert {:ok, %{move: "unblock"}} = DirectorMoves.move(:decide, "MOT-40", %{question_id: question.id, picks: picks}, opts)
      assert %{state: :answered, answer: %{option: 1, text: "Go on"}} = Questions.find(ticket, question.id)
      refute Pauses.paused?(ticket)
    end

    test ~s(answering "Keep it paused" leaves it held; "Start it over from main" restarts it), %{opts: opts} do
      put_issues([%{pr("In Progress") | repo_key: "repo-director"}])
      question = ask_budget("repo-director")

      assert {:ok, %{move: "decide"}} = DirectorMoves.answer_held_question("MOT-40", question.id, "Keep it paused", opts)
      assert ["You kept it paused: MOT-40 spent its token budget"] = Pauses.why({:ticket, "repo-director", "pr"})

      github_activity(state: "OPEN")
      put_issues([restart_issue()])
      question = ask_budget("repo-restart")

      assert {:ok, %{move: "restart", to_state: "In Progress"}} = DirectorMoves.answer_held_question("MOT-40", question.id, "Start it over from main", restart_opts(opts))
      refute Pauses.paused?({:ticket, "repo-restart", "pr"})
    end
  end

  describe "a ticket an idle run parked in Backlog (TP-1326)" do
    # What the agent runner leaves when it parks an idle run: its move signal, then its question, or,
    # when the question can't be asked, a reason Unblock releases.
    defp park(repo_key, from_state, question? \\ true) do
      ticket = {:ticket, repo_key, "pr"}
      :ok = TicketSignals.record(repo_key, "pr", "blocked", %{to: "Backlog", reason: "idle_park", from: from_state})

      if question? do
        {:ok, question} = Questions.ask(ticket, IdlePark.question_attrs("MOT-40", 2))
        question
      else
        reason = %{kind: :environment, waits_on: %{condition: "idle_park"}, text: "parked", releasable: true}
        {:ok, _pause} = Pauses.set(ticket, reason)
        nil
      end
    end

    defp parked?(repo_key), do: Pauses.paused?({:ticket, repo_key, "pr"})

    test "the Inbox lists its question; Unblock moves it back to the phase it left, lifts the pause and dispatches it", %{opts: opts} do
      put_issues([%{pr("Backlog") | repo_key: "repo-director"}])
      :ok = put_dispatch("repo-director", "pr", %{kind: :implementation, run_id: "run-1", state: "In Progress"})
      question = park("repo-director", "In Progress")

      assert %{kind: :action} = Item.from_question(TicketState.normalize(RunStore.get_ticket_state("pr")), question)

      assert {:ok, %{move: "unblock", from_state: "Backlog", to_state: "In Progress", moved: true, undo_window_ms: nil}} =
               DirectorMoves.move(:unblock, "MOT-40", %{}, opts)

      assert_received {:memory_tracker_state_update, "pr", "In Progress"}
      assert %{phase: "In Progress"} = RunStore.get_ticket_state("pr")
      assert ticket_dispatches("pr") == []
      assert %{state: :answered, answer: %{option: 1, text: "Run it again"}} = Questions.find({:ticket, "repo-director", "pr"}, question.id)
      assert {:ok, nil} = Pauses.get({:ticket, "repo-director", "pr"})

      assert_received {:memory_tracker_comment, "pr", "Unblocked by the Director: MOT-40 goes back to In Progress with its workspace and branch as they are."}
    end

    test ~s(answering "Run it again" resumes it in the phase it left; "Leave it parked" keeps it paused), %{opts: opts} do
      put_issues([%{pr("Backlog") | repo_key: "repo-director"}])
      question = park("repo-director", "Rework")

      assert {:ok, %{move: "decide", moved: false}} = DirectorMoves.answer_held_question("MOT-40", question.id, "Leave it parked", opts)
      assert parked?("repo-director")

      {:ok, _pause} = Pauses.clear_reasons({:ticket, "repo-director", "pr"}, fn _reason -> true end, by: Pauses.director())
      question = park("repo-director", "Rework")

      assert {:ok, %{move: "unblock", to_state: "Rework"}} = DirectorMoves.answer_held_question("MOT-40", question.id, "Run it again", opts)
      assert_received {:memory_tracker_state_update, "pr", "Rework"}
      refute parked?("repo-director")
    end

    test ~s(the Inbox's Decide answers its question: "Run it again" resumes it, another question id is refused), %{opts: opts} do
      put_issues([%{pr("Backlog") | repo_key: "repo-director"}])
      question = park("repo-director", "In Progress")
      picks = [%{question: question.question, answer: " Run it again "}]

      assert {:error, {:conflict, "MOT-40 has no question q-other"}} =
               DirectorMoves.move(:decide, "MOT-40", %{picks: picks, question_id: "q-other"}, opts)

      assert {:ok, %{move: "unblock", to_state: "In Progress", moved: true}} =
               DirectorMoves.move(:decide, "MOT-40", %{picks: picks, question_id: " #{question.id} "}, opts)

      assert_received {:memory_tracker_state_update, "pr", "In Progress"}
      refute parked?("repo-director")
      assert %{state: :answered, answer: %{option: 1}} = Questions.find({:ticket, "repo-director", "pr"}, question.id)
    end

    test "a ticket parked before parks asked a question goes back by its park signal", %{opts: opts} do
      put_issues([%{pr("Backlog") | repo_key: "repo-director"}])
      :ok = TicketSignals.record("repo-director", "pr", "blocked", %{to: "Backlog", reason: "idle_park"})

      assert {:ok, %{move: "unblock", to_state: "In Progress", moved: true}} = DirectorMoves.move(:unblock, "MOT-40", %{}, opts)
      assert_received {:memory_tracker_state_update, "pr", "In Progress"}
    end

    test "a ticket parked before TP-1326 boots to its question in the Inbox, and Unblock resumes it (TP-1331)", %{opts: opts} do
      put_issues([%{pr("Backlog") | repo_key: "repo-director"}])
      # TP-1248's record as the build before TP-1326 left it: parked, no question, no pause.
      :ok = TicketSignals.record("repo-director", "pr", "blocked", %{to: "Backlog", reason: "idle_park"})
      :ok = RunStore.update_ticket_state("pr", %{issue_identifier: "MOT-40"})
      ticket = {:ticket, "repo-director", "pr"}

      assert %{backfilled: ["MOT-40"]} = IdlePark.Backfill.run(["repo-director"], workspace: fn _repo, _name -> nil end)
      assert %{backfilled: []} = IdlePark.Backfill.run(["repo-director"], workspace: fn _repo, _name -> nil end)

      assert [question] = Questions.open(ticket)
      assert %{kind: :action} = Item.from_question(TicketState.normalize(RunStore.get_ticket_state("pr")), question)
      assert parked?("repo-director")

      assert {:ok, %{move: "unblock", to_state: "In Progress", moved: true}} = DirectorMoves.move(:unblock, "MOT-40", %{}, opts)
      assert_received {:memory_tracker_state_update, "pr", "In Progress"}
      assert %{state: :answered, answer: %{option: 1}} = Questions.find(ticket, question.id)
      refute parked?("repo-director")
    end

    test "a Backlog ticket no park put there, or one that can't move back, is not resumed", %{opts: opts} do
      put_issues([%{pr("Backlog") | repo_key: "repo-director"}])
      :ok = TicketSignals.record("repo-director", "pr", "blocked", %{to: "Backlog", reason: "idle_park"})
      :ok = TicketSignals.record("repo-director", "pr", "decision returned", %{move: "backlog", to: "Backlog"})

      assert {:error, {:conflict, "MOT-40 has nothing a person can unblock"}} = DirectorMoves.move(:unblock, "MOT-40", %{}, opts)

      park("repo-director", "In Progress")
      Application.put_env(:symphony_elixir, :memory_tracker_update_issue_state_result, {:error, :state_not_found})

      assert {:error, {:linear, :state_not_found}} = DirectorMoves.move(:unblock, "MOT-40", %{}, opts)
      assert parked?("repo-director")
    end

    test "Restart lifts a park's pause, even one whose question was never asked", %{opts: opts} do
      github_activity(state: "OPEN")
      put_issues([restart_issue(state: "Backlog")])
      park("repo-restart", "In Progress", false)

      assert {:ok, %{to_state: "In Progress"}} = DirectorMoves.move(:restart, "MOT-40", %{reason: "Start over"}, restart_opts(opts))
      refute parked?("repo-restart")
    end
  end

  describe "a run's block report naming no blocker (TP-1234)" do
    # The question the guard asks for an agent's block report, which pauses the ticket.
    defp report_block(repo_key) do
      ticket = {:ticket, repo_key, "pr"}
      ctx = %{settings: %Schema{}, from_state: "In Progress", open_blockers: [], ticket: ticket, issue_identifier: "MOT-40"}
      {:hold, :blocked, _attrs} = SymphonyElixir.TransitionGuard.resolve_request(%{"id" => "backlog", "name" => "Backlog"}, ctx)
      [question] = Questions.open({:ticket, repo_key, "pr"})
      question
    end

    test ~s(the Inbox lists it with its question, and Unblock answers "Unblock and run again" and lifts it), %{opts: opts} do
      put_issues([%{pr("In Progress") | repo_key: "repo-director"}])
      question = report_block("repo-director")
      assert question.title == "The run on MOT-40 cannot continue on its own"

      assert %{kind: :action} = Item.from_question(TicketState.normalize(RunStore.get_ticket_state("pr")), question)

      assert {:ok, %{move: "unblock", moved: false}} = DirectorMoves.move(:unblock, "MOT-40", %{}, opts)

      assert %{state: :answered, answer: %{option: 1, text: "Unblock and run again"}} = Questions.find({:ticket, "repo-director", "pr"}, question.id)
      assert {:ok, nil} = Pauses.get({:ticket, "repo-director", "pr"})
    end

    test ~s(answering "Unblock and run again" resumes the ticket in place; "Keep it paused" leaves it held), %{opts: opts} do
      put_issues([%{pr("In Progress") | repo_key: "repo-director"}])
      question = report_block("repo-director")

      assert {:ok, %{move: "decide", moved: false}} = DirectorMoves.answer_held_question("MOT-40", question.id, "Keep it paused", opts)
      assert ["You kept it paused: The run on MOT-40 cannot continue on its own"] = Pauses.why({:ticket, "repo-director", "pr"})

      {:ok, nil} = Pauses.clear({:ticket, "repo-director", "pr"})
      question = report_block("repo-director")

      assert {:ok, %{move: "unblock", moved: false}} = DirectorMoves.answer_held_question("MOT-40", question.id, "Unblock and run again", opts)
      assert %{state: :answered, answer: %{option: 1}} = Questions.find({:ticket, "repo-director", "pr"}, question.id)
      assert {:ok, nil} = Pauses.get({:ticket, "repo-director", "pr"})
      assert_received {:memory_tracker_comment, "pr", "Unblocked by the Director: MOT-40 continues in place."}
    end

    test "Restart leaves the block report's question, as it always left the access hold", %{opts: opts} do
      github_activity(state: "OPEN")
      put_issues([restart_issue()])
      question = report_block("repo-restart")

      assert {:ok, %{to_state: "In Progress"}} = DirectorMoves.move(:restart, "MOT-40", %{reason: "Start over"}, restart_opts(opts))

      assert %{state: :open} = Questions.find({:ticket, "repo-restart", "pr"}, question.id)
      assert Pauses.paused?({:ticket, "repo-restart", "pr"})
    end
  end

  defp github_activity(fields) do
    Application.put_env(:symphony_elixir, :director_moves_test_activity, {:ok, Map.merge(%{pr_url: @restart_pr_url, pr_node_id: "PR_node"}, Map.new(fields))})
  end

  defp layout_request do
    %{
      title: "Pick a layout",
      question: "Which of the two layouts should the settings pane use?",
      why: "The run built both. Only you can pick.",
      if_unanswered: "The run waits for your pick.",
      recommendation_reason: "The list fits the laptop screen.",
      options: [%{label: "The list", effect: "The pane shows a list.", recommended: true}, %{label: "The grid", effect: "The pane shows a grid."}]
    }
  end

  describe "the Conductor's own move of its ticket (TP-1656)" do
    @reason "Nothing is left to code, and the person said to go on to QA."

    # MOT-40 in `phase`, groomed, in a repository Symphony routes to.
    defp conducted!(phase) do
      conductor_repo!()
      conductor_ticket!(phase)
      {:ok, _asked} = SymphonyElixir.TicketPlan.record_ask("repo-director", "pr", "Add checkout.")

      plan = %{
        shape: "single",
        layers: ["logic"],
        summary: "Checkout works.",
        text: "Approach: add checkout.",
        checks: [%{id: "c1", kind: "outcome", statement: "Checkout works.", proof: "test"}],
        size: %{tokens: 1, runs: 1},
        reason: "Grooming",
        by: "grooming"
      }

      {:ok, _written} = SymphonyElixir.TicketPlan.write("repo-director", "pr", plan)
      %{pr(phase) | repo_key: "repo-director"}
    end

    defp turn_plan(junction) do
      settings = Config.settings_for_repo!("repo-director")
      %{junction: junction, issue_id: "pr", repo_key: "repo-director", run_profile: Config.run(settings, :conductor), timeout_ms: 5_000}
    end

    # A turn that answers with `attrs` and tells the test its prompt.
    defp moving_turn(attrs) do
      test = self()

      fn _plan, _issue, _run_id, prompt ->
        send(test, {:conductor_prompt, prompt})
        {:ok, [Jason.encode!(Map.merge(%{"instructions" => "Go on.", "update" => "I moved it on."}, attrs))], 10}
      end
    end

    defp move_to(stage), do: %{"move" => %{"stage" => stage, "reason" => @reason}}

    test "a person's message on a ticket in Rework that the Conductor answers with a move to QA leaves it in QA, with no question", %{opts: opts} do
      issue = conducted!("Rework")
      orchestrator = start_supervised!({FakeOrchestrator, self()})
      {:ok, message} = SymphonyElixir.Messages.send_message("repo-director", "pr", "Just continue to QA, if there's nothing to code")

      conductor = [
        settings: %Schema.Conductor{enabled: true},
        turn: moving_turn(move_to("QA")),
        running: fn _id -> nil end,
        moves: Keyword.put(opts, :orchestrator, orchestrator)
      ]

      assert Conductor.message(issue, message, "repo-director", conductor) == :ok

      # The turn's facts name the stages it may move the ticket to, as a person's move takes them.
      assert_received {:conductor_prompt, prompt}
      assert prompt =~ ~s("stages": [)
      for stage <- DirectorMoves.phases(Config.settings!()), do: assert(prompt =~ ~s("#{stage}"))

      assert_received {:memory_tracker_state_update, "pr", "QA"}
      assert_receive {:request_refresh, "repo-director", :now}
      assert %{phase: "QA", phase_owner: :symphony} = RunStore.get_ticket_state("pr")
      assert Questions.open({:ticket, "repo-director", "pr"}) == []
      refute Pauses.paused?({:ticket, "repo-director", "pr"})

      # The move is the Conductor turn's, with its reason; its reply hangs under the message.
      assert [%{actor: %{kind: :agent, run_kind: "conductor", run_id: "conductor-" <> _ = run_id}} = moved] =
               RunStore.list_ticket_events("pr", types: ["ticket.moved"])

      assert %{run_id: ^run_id, payload: payload} = moved

      assert payload == %{from: "Rework", to: "QA", note: @reason, run_stopped: false}
      assert moved.summary.title == "Moved to QA from Rework"
      assert %{kind: "run", name: "conductor", run_id: ^run_id} = Journal.by(moved)
      assert [%{run_id: ^run_id, parent: parent}] = RunStore.list_ticket_events("pr", types: ["conductor.update"])
      assert parent == message.id
      assert [%{"move" => "move", "from_state" => "Rework", "to_state" => "QA", "by" => "Conductor", "run_id" => ^run_id}] = audit_records()
    end

    test "a person's move records as it always did: the Director's, with no Conductor on its audit record", %{opts: opts} do
      conducted!("Rework")

      assert {:ok, %{to_state: "QA", moved: true}} = DirectorMoves.move(:move, "MOT-40", %{to: "QA", note: "Go on"}, opts)
      assert [%{actor: %{kind: :person, name: "the Director"}}] = RunStore.list_ticket_events("pr", types: ["ticket.moved"])
      assert [audit] = audit_records()
      refute Map.has_key?(audit, "by")
      refute Map.has_key?(audit, "run_id")
    end

    test "a move is carried out at every junction the Conductor has a turn at, and the run it came before does not start", %{opts: opts} do
      issue = conducted!("Rework")

      junctions = ~w(after_coding after_qa_fail after_qa_blocked after_rework after_run_failed before_merge during_run sub_ticket_ended child_message)

      Enum.reduce(junctions, "Rework", fn junction, from ->
        to = if from == "QA", do: "In Progress", else: "QA"
        turn = moving_turn(move_to(to))
        assert Conductor.run(turn_plan(junction), %{issue | state: from}, turn: turn, facts: %{}, moves: opts) == :again, junction
        assert RunStore.get_ticket_state("pr").phase == to, junction
        to
      end)

      assert length(RunStore.list_ticket_events("pr", types: ["ticket.moved"])) == length(junctions)
      assert Enum.all?(RunStore.list_ticket_events("pr", types: ["ticket.moved"]), &match?(%{actor: %{run_kind: "conductor"}, payload: %{note: @reason}}, &1))
    end

    test "a stage a person's move refuses is refused for the Conductor: the ticket stays, and the rest of the turn is kept", %{opts: opts} do
      issue = conducted!("Rework")

      assert {:error, {:conflict, why}} = DirectorMoves.move(:move, "MOT-40", %{to: "Shipping"}, opts)
      assert why =~ "Shipping is not a phase of MOT-40's workflow"

      log = capture_log(fn -> assert Conductor.run(turn_plan("after_rework"), issue, turn: moving_turn(move_to("Shipping")), facts: %{}, moves: opts) == :ok end)

      assert log =~ "Conductor's move to Shipping was refused"
      assert log =~ "is not a phase of MOT-40's workflow"
      refute_received {:memory_tracker_state_update, "pr", _state}
      assert RunStore.get_ticket_state("pr").phase == "Rework"
      assert RunStore.list_ticket_events("pr", types: ["ticket.moved"]) == []
      assert [%{payload: %{text: "Go on."}}] = RunStore.list_ticket_events("pr", types: ["conductor.instructions"])
      assert [%{payload: %{text: "I moved it on."}}] = RunStore.list_ticket_events("pr", types: ["conductor.update"])
      assert Questions.open({:ticket, "repo-director", "pr"}) == []

      # A move to the stage the ticket is in moves nothing, and the run starts.
      assert Conductor.run(turn_plan("after_rework"), issue, turn: moving_turn(move_to("QA")), facts: %{}, moves: opts) == :again
      log = capture_log(fn -> assert Conductor.run(turn_plan("after_rework"), %{issue | state: "QA"}, turn: moving_turn(move_to("QA")), facts: %{}, moves: opts) == :ok end)
      assert log =~ "Conductor's move to QA moved nothing"
      assert [_moved] = RunStore.list_ticket_events("pr", types: ["ticket.moved"])
    end

    # A turn inside the ticket's own run moves it to `stage`; the stop that move makes kills that run.
    defp move_from_own_run(issue, stage, opts) do
      test = self()

      run_task =
        spawn(fn ->
          receive do
            {:go, moves} -> send(test, {:ran, Conductor.run(turn_plan("after_rework"), issue, turn: moving_turn(move_to(stage)), facts: %{}, moves: moves)})
          end
        end)

      watch = Process.monitor(run_task)
      orchestrator = start_supervised!({KillingOrchestrator, {self(), run_task}})
      send(run_task, {:go, Keyword.put(opts, :orchestrator, orchestrator)})

      # The stop ends the run the turn runs in; the move goes on in its own task and is recorded.
      assert_receive {:DOWN, ^watch, :process, ^run_task, :killed}, 5_000
      assert_receive {:request_refresh, "repo-director", :now}, 5_000
      refute_received {:ran, _answer}
      assert_received {:stop_running, "pr"}

      assert %{phase: ^stage} = RunStore.get_ticket_state("pr")

      assert [%{actor: %{kind: :agent, run_kind: "conductor", run_id: run_id}, payload: payload}] =
               RunStore.list_ticket_events("pr", types: ["ticket.moved"])

      assert payload == %{from: "Rework", to: stage, note: @reason, run_stopped: true}
      assert [%{"move" => "move", "to_state" => ^stage, "by" => "Conductor", "run_id" => ^run_id}] = audit_records()
      refute Pauses.paused?({:ticket, "repo-director", "pr"})
    end

    test "a move into Backlog from a turn inside the ticket's own run is recorded, though the stop ends that run", %{opts: opts} do
      move_from_own_run(conducted!("Rework"), "Backlog", opts)
    end

    test "a move into a closed stage from a turn inside the ticket's own run is recorded, though the stop ends that run", %{opts: opts} do
      issue = conducted!("Rework")
      {:ok, _waived} = SymphonyElixir.TicketChecks.waive("repo-director", "pr", "c1", "Nothing is left to prove.", by: :person)

      move_from_own_run(issue, "Done", opts)
    end

    test "a move into Done the plan's open checks hold back is refused, for a person and the Conductor alike", %{opts: opts} do
      issue = conducted!("Rework")
      orchestrator = start_supervised!({FakeOrchestrator, self()})
      moves = Keyword.put(opts, :orchestrator, orchestrator)

      assert {:error, {:conflict, why}} = DirectorMoves.move(:move, "MOT-40", %{to: "Done"}, moves)
      assert why == "MOT-40's plan has open checks c1, so it can't move to Done"

      log = capture_log(fn -> assert Conductor.run(turn_plan("after_rework"), issue, turn: moving_turn(move_to("Done")), facts: %{}, moves: moves) == :ok end)

      assert log =~ "Conductor's move to Done was refused"
      assert log =~ "plan has open checks c1"
      refute_received {:stop_running, "pr"}
      refute_received {:memory_tracker_state_update, "pr", _state}
      assert RunStore.get_ticket_state("pr").phase == "Rework"
      assert RunStore.list_ticket_events("pr", types: ["ticket.moved"]) == []
      assert audit_records() == []
    end

    test "a move that crashes is a refused one: the ticket stays, and the turn goes on", %{opts: opts} do
      issue = conducted!("Rework")
      moves = Keyword.put(opts, :store, :not_a_store)

      log = capture_log(fn -> assert Conductor.run(turn_plan("after_rework"), issue, turn: moving_turn(move_to("QA")), facts: %{}, moves: moves) == :ok end)

      assert log =~ "Conductor's move to QA was refused"
      assert log =~ ":crashed"
      assert RunStore.get_ticket_state("pr").phase == "Rework"
      assert RunStore.list_ticket_events("pr", types: ["ticket.moved"]) == []
    end

    test "a move given with a question is dropped: the person decides", %{opts: opts} do
      issue = conducted!("Rework")

      question = %{
        "title" => "Should MOT-40 go on to QA?",
        "question" => "MOT-40 has nothing left to code. Should it go on to QA?",
        "why" => "The last rework changed nothing.",
        "if_unanswered" => "MOT-40 stays in Rework.",
        "recommendation_reason" => "QA judges the change as it is.",
        "options" => [
          %{"label" => "Go on", "effect" => "MOT-40 stays where it is and goes on.", "recommended" => true, "action" => "continue"},
          %{"label" => "Cancel it", "effect" => "MOT-40 is cancelled.", "action" => "cancel"}
        ]
      }

      turn = moving_turn(Map.put(move_to("QA"), "ask_person", question))
      log = capture_log(fn -> assert Conductor.run(turn_plan("after_rework"), issue, turn: turn, facts: %{}, moves: opts) == :held end)

      assert log =~ "Conductor's move to QA dropped"
      assert RunStore.get_ticket_state("pr").phase == "Rework"
      assert RunStore.list_ticket_events("pr", types: ["ticket.moved"]) == []
    end
  end

  describe "an answer in the Director's own words to a held question goes to the Conductor (TP-1657)" do
    @held {:ticket, "repo-director", "pr"}
    @tp1645 "Continue to QA, why is it trying to make a change?"

    # MOT-40, groomed, in `phase`, held on a dispatch loop's question.
    defp held!(phase) do
      conducted!(phase)
      {:ok, question} = Questions.ask(@held, DispatchLoop.question_attrs(loop(), "MOT-40"))
      question
    end

    # A Conductor turn that answers with `attrs`, and tells the test its prompt and why the ticket
    # is paused while it runs.
    defp reading_turn(attrs) do
      test = self()

      fn _plan, _issue, _run_id, prompt ->
        send(test, {:reading, prompt, Pauses.why(@held)})
        {:ok, [Jason.encode!(Map.merge(%{"update" => "I read your answer."}, attrs))], 10}
      end
    end

    defp failing_turn, do: fn _plan, _issue, _run_id, _prompt -> {:error, :boom, 0} end

    # The Director's moves, and the Conductor whose turn is `turn`, its message turn started at once.
    defp with_conductor(opts, turn, more \\ []) do
      moves = Keyword.put(opts, :orchestrator, start_supervised!({FakeOrchestrator, self()}))
      conductor = Keyword.merge([settings: %Schema.Conductor{enabled: true}, turn: turn, start: fn task -> task.() end, running: fn _id -> nil end, moves: moves], more)
      Keyword.put(moves, :conductor, conductor)
    end

    defp answer_message!(question, words) do
      assert [%{payload: %{text: ^words, question_id: question_id}} = message] =
               RunStore.list_ticket_events("pr", types: ["message.sent"])

      assert question_id == question.id
      message
    end

    defp reply_under!(message) do
      assert [%{parent: parent, payload: %{text: text}}] = RunStore.list_ticket_events("pr", types: ["conductor.update"])
      assert parent == message.id
      text
    end

    test "a ticket parked in Rework, answered \"Continue to QA\", is moved to QA by the Conductor and nothing holds it (TP-1645)", %{opts: opts} do
      question = held!("Rework")
      opts = with_conductor(opts, reading_turn(move_to("QA")))

      assert {:ok, %{move: "decide", conductor: true, moved: false}} = DirectorMoves.answer_held_question("MOT-40", question.id, @tp1645, opts)

      # The turn is given the words and the question they answer, and the ticket waits on it.
      assert_received {:reading, prompt, ["The Conductor is reading your answer: " <> _title]}
      assert prompt =~ ~s("text": #{Jason.encode!(@tp1645)})
      assert prompt =~ ~s("answers_question": {)
      assert prompt =~ ~s("question_id": "#{question.id}")
      assert prompt =~ ~s("title": #{Jason.encode!(question.title)})
      for option <- question.options, do: assert(prompt =~ ~s("label": #{Jason.encode!(option.label)}))
      assert prompt =~ "Symphony asks the person the question again"

      message = answer_message!(question, @tp1645)
      assert reply_under!(message) == "I read your answer."
      assert_received {:memory_tracker_state_update, "pr", "QA"}
      assert %{phase: "QA"} = RunStore.get_ticket_state("pr")
      assert [%{actor: %{run_kind: "conductor"}, payload: %{from: "Rework", to: "QA"}}] = RunStore.list_ticket_events("pr", types: ["ticket.moved"])

      assert %{state: :answered, answer: %{text: @tp1645, option: nil, by: @director}} = Questions.find(@held, question.id)
      assert Questions.open(@held) == []
      refute Pauses.paused?(@held)
    end

    test "words that say to run it again, or that steer the next run, lift the pause in place", %{opts: opts} do
      steer = %{"steer" => %{"message" => "The network failed; nothing in the code is wrong.", "when" => "next_turn"}}

      for attrs <- [%{"resume" => true}, steer] do
        question = held!("In Progress")
        opts = with_conductor(opts, reading_turn(attrs))

        assert {:ok, %{conductor: true}} = DirectorMoves.answer_held_question("MOT-40", question.id, "It was the network, go on.", opts)

        assert_received {:reading, _prompt, ["The Conductor is reading your answer: " <> _title]}
        assert_received {:memory_tracker_comment, "pr", "Unblocked by the Director: MOT-40 continues in place."}
        assert %{phase: "In Progress"} = RunStore.get_ticket_state("pr")
        assert %{state: :answered} = Questions.find(@held, question.id)
        refute Pauses.paused?(@held)
        stop_supervised!(FakeOrchestrator)
      end

      assert [%{payload: %{text: "The network failed; nothing in the code is wrong."}}] = RunStore.list_ticket_events("pr", types: ["conductor.instructions"])
    end

    test "words the Conductor cannot tell the meaning of get its reply, and the question is asked again", %{opts: opts} do
      question = held!("Rework")
      opts = with_conductor(opts, reading_turn(%{"update" => "I could not tell whether you want QA or another run."}))

      assert {:ok, %{conductor: true}} = DirectorMoves.answer_held_question("MOT-40", question.id, "Hmm.", opts)

      message = answer_message!(question, "Hmm.")
      assert reply_under!(message) == "I could not tell whether you want QA or another run."
      assert %{state: :open, answer: nil, taken_back: ["Hmm."]} = Questions.find(@held, question.id)
      assert {:ok, %{reasons: [%{kind: :question, waits_on: %{question_id: question_id}}]}} = Pauses.get(@held)
      assert question_id == question.id
      refute Enum.any?(Pauses.why(@held), &String.starts_with?(&1, "You answered in your own words"))
      assert RunStore.get_ticket_state("pr").phase == "Rework"
    end

    test "a move the Conductor makes that is refused has the question asked again", %{opts: opts} do
      question = held!("Rework")
      opts = with_conductor(opts, reading_turn(move_to("Shipping")))

      capture_log(fn -> assert {:ok, %{conductor: true}} = DirectorMoves.answer_held_question("MOT-40", question.id, "Ship it.", opts) end)

      assert %{state: :open} = Questions.find(@held, question.id)
      assert {:ok, %{reasons: [%{kind: :question}]}} = Pauses.get(@held)
      assert RunStore.get_ticket_state("pr").phase == "Rework"
    end

    test "a Conductor that asks its own question leaves the ticket on it, and the held one answered", %{opts: opts} do
      question = held!("Rework")

      ask = %{
        "title" => "Should MOT-40 go on to QA or run again?",
        "question" => "Your answer can mean QA or another run. Which one do you want for MOT-40?",
        "why" => "The words name both.",
        "if_unanswered" => "MOT-40 stays in Rework.",
        "recommendation_reason" => "QA judges the change as it is.",
        "options" => [
          %{"label" => "Go on to QA", "effect" => "MOT-40 stays where it is and goes on.", "recommended" => true, "action" => "continue"},
          %{"label" => "Cancel it", "effect" => "MOT-40 is cancelled.", "action" => "cancel"}
        ]
      }

      opts = with_conductor(opts, reading_turn(%{"ask_person" => ask}))
      assert {:ok, %{conductor: true}} = DirectorMoves.answer_held_question("MOT-40", question.id, "QA or again, you pick.", opts)

      assert %{state: :answered} = Questions.find(@held, question.id)
      assert [%{title: "Should MOT-40 go on to QA or run again?"} = asked] = Questions.open(@held)
      assert {:ok, %{reasons: [%{kind: :question, waits_on: %{question_id: asked_id}}]}} = Pauses.get(@held)
      assert asked_id == asked.id
    end

    test "a turn that fails waits on its retry, and the third failure replies and asks the question again", %{opts: opts} do
      question = held!("Rework")
      opts = with_conductor(opts, failing_turn())

      capture_log(fn -> assert {:ok, %{conductor: true}} = DirectorMoves.answer_held_question("MOT-40", question.id, "Go on.", opts) end)

      message = answer_message!(question, "Go on.")
      assert ["The Conductor is reading your answer: " <> _title] = Pauses.why(@held)
      assert RunStore.list_ticket_events("pr", types: ["conductor.update"]) == []

      capture_log(fn -> assert Conductor.Message.tend("pr", opts[:conductor]) == :owed end)
      assert ["The Conductor is reading your answer: " <> _title] = Pauses.why(@held)

      capture_log(fn -> assert Conductor.Message.tend("pr", opts[:conductor]) == :done end)
      assert reply_under!(message) =~ "Its question is asked again"
      assert %{state: :open} = Questions.find(@held, question.id)
      assert {:ok, %{reasons: [%{kind: :question}]}} = Pauses.get(@held)
    end

    test "a person's move while the Conductor reads the answer lifts the wait with the move", %{opts: opts} do
      question = held!("Rework")
      opts = with_conductor(opts, failing_turn())

      capture_log(fn -> assert {:ok, %{conductor: true}} = DirectorMoves.answer_held_question("MOT-40", question.id, "Go on.", opts) end)
      assert Pauses.paused?(@held)

      assert {:ok, %{to_state: "QA", moved: true}} = DirectorMoves.move(:move, "MOT-40", %{to: "QA"}, opts)
      refute Pauses.paused?(@held)

      # The turn's later tries, and its last failure, ask nothing again: the move answered the words.
      capture_log(fn -> Conductor.Message.tend("pr", opts[:conductor]) end)
      capture_log(fn -> assert Conductor.Message.tend("pr", opts[:conductor]) == :done end)
      assert %{state: :answered} = Questions.find(@held, question.id)
      refute Pauses.paused?(@held)
    end

    test "an answer that can't be given to the Conductor, or a run again that fails, has the question asked again", %{opts: opts} do
      question = held!("Rework")
      refused = Keyword.put(with_conductor(opts, reading_turn(%{})), :send_message, fn _repo_key, _issue_id, _text, _opts -> {:error, :store_down} end)

      log = capture_log(fn -> assert {:ok, %{conductor: true}} = DirectorMoves.answer_held_question("MOT-40", question.id, "Go on.", refused) end)
      assert log =~ "Couldn't give MOT-40's answer to its Conductor"
      assert %{state: :open} = Questions.find(@held, question.id)
      assert {:ok, %{reasons: [%{kind: :question}]}} = Pauses.get(@held)
      stop_supervised!(FakeOrchestrator)

      run_again = fn "MOT-40", _moves -> {:error, :linear_down} end
      failing = with_conductor(opts, reading_turn(%{"resume" => true}), run_again: run_again)
      log = capture_log(fn -> assert {:ok, %{conductor: true}} = DirectorMoves.answer_held_question("MOT-40", question.id, "Run it.", failing) end)
      assert log =~ "Conductor could not run the ticket again"
      assert %{state: :open} = Questions.find(@held, question.id)
      assert {:ok, %{reasons: [%{kind: :question}]}} = Pauses.get(@held)
    end

    test "an answer that picks an option does what the option does, with the Conductor on", %{opts: opts} do
      question = held!("In Progress")
      opts = with_conductor(opts, reading_turn(%{"resume" => true}))

      assert {:ok, %{move: "unblock"}} = DirectorMoves.answer_held_question("MOT-40", question.id, "Run it again", opts)
      refute Pauses.paused?(@held)

      {:ok, kept} = Questions.ask(@held, DispatchLoop.question_attrs(loop(), "MOT-40"))
      assert {:ok, %{move: "decide"} = result} = DirectorMoves.answer_held_question("MOT-40", kept.id, "Keep it paused", opts)
      refute Map.has_key?(result, :conductor)
      assert ["You kept it paused: " <> _title] = Pauses.why(@held)

      # Words given with a picked option follow the option.
      assert {:ok, %{move: "unblock"}} = DirectorMoves.move(:unblock, "MOT-40", %{}, opts)
      {:ok, worded} = Questions.ask(@held, DispatchLoop.question_attrs(loop(), "MOT-40"))
      assert {:ok, %{move: "unblock"}} = DirectorMoves.answer_held_question("MOT-40", worded.id, "Go, it was the network.", Keyword.put(opts, :option, "Run it again"))
      refute Pauses.paused?(@held)

      refute_received {:reading, _prompt, _why}
      assert RunStore.list_ticket_events("pr", types: ["message.sent"]) == []
    end

    test "a question that can't be asked again is logged, and the wait on the Conductor still goes", %{opts: opts} do
      question = held!("Rework")
      opts = with_conductor(opts, failing_turn())

      capture_log(fn -> assert {:ok, %{conductor: true}} = DirectorMoves.answer_held_question("MOT-40", question.id, "Go on.", opts) end)
      assert ["The Conductor is reading your answer: " <> _title] = Pauses.why(@held)

      log = capture_log(fn -> assert Conductor.Message.ask_again("repo-director", "pr", ["no-such-question"]) == :ok end)
      assert log =~ "Could not ask question no-such-question again"
      refute Enum.any?(Pauses.why(@held), &String.starts_with?(&1, "The Conductor is reading your answer"))
    end

    test "run_again/2 lifts a held ticket in place, as Unblock does", %{opts: opts} do
      conducted!("In Progress")
      :ok = Pauses.stop(@held, DateTime.utc_now())

      assert {:ok, %{move: "unblock"}} = DirectorMoves.run_again("MOT-40", opts)
      refute Pauses.paused?(@held)
    end
  end

  describe "the answer to a question a run asked goes to the Conductor before the run goes on (MA-9)" do
    @waive_label "Waive the check and hand off now"

    # MOT-40, groomed with a check nobody can prove, whose run asked the person to waive it.
    defp run_asked!(asked_by \\ %{kind: :run, name: "The run"}) do
      conducted!("In Progress")

      checks = [
        %{id: "c1", kind: "outcome", statement: "Checkout works.", proof: "test"},
        %{id: "c2", kind: "evidence", statement: "The manifest names the service.", proof: "test"}
      ]

      plan = %{shape: "single", layers: ["logic"], summary: "Checkout works.", text: "Approach: add checkout.", checks: checks, size: %{tokens: 1, runs: 1}}
      {:ok, _written} = SymphonyElixir.TicketPlan.write("repo-director", "pr", Map.merge(plan, %{reason: "A check was added.", by: "recalibration"}), change_outcomes: true)

      request = %{
        title: "Let MOT-40 hand off with one check unproved",
        question: "Should MOT-40 hand off with the manifest check unproved?",
        why: "No test in this repository can read the manifest, so the run cannot prove the check.",
        if_unanswered: "MOT-40 waits on this step and the run keeps its session open.",
        recommendation_reason: "QA walks the service anyway, which shows what the check asks.",
        options: [
          %{label: @waive_label, effect: "The check is waived and the run hands off.", recommended: true},
          %{label: "Keep the run working", effect: "The run tries again."}
        ]
      }

      {:ok, question} = Questions.ask(@held, request, asked_by: asked_by)
      question
    end

    defp decide_pick(question, label, opts), do: DirectorMoves.move(:decide, "MOT-40", %{picks: [%{question: question.question, answer: label}], question_id: question.id}, opts)

    test "the picked option's waiver is carried out by a turn the ticket waits on, and the question is not asked again", %{opts: opts} do
      question = run_asked!()
      waiver = %{"waive" => [%{"check_id" => "c2", "reason" => "No test here can read the manifest; QA's walk shows the service."}]}
      opts = with_conductor(opts, reading_turn(waiver))

      assert {:ok, %{move: "decide", moved: false}} = decide_pick(question, @waive_label, opts)

      # The turn ran with the question, its options and the pick, while the ticket waited on it.
      assert_received {:reading, prompt, ["The Conductor is reading your answer: " <> _title]}
      assert prompt =~ ~s("answers_question": {)
      assert prompt =~ ~s("picked": #{Jason.encode!(@waive_label)})
      for option <- question.options, do: assert(prompt =~ ~s("label": #{Jason.encode!(option.label)}))
      assert prompt =~ "The answer is final: never ask it again"
      refute prompt =~ "it was not one of the question's options"

      # What the option promised is done, the answer stands, and nothing holds the ticket.
      assert [%{id: "c1", state: :open}, %{id: "c2", state: :waived}] = SymphonyElixir.TicketChecks.list("pr")
      assert %{state: :answered, answer: %{option: 1}} = Questions.find(@held, question.id)
      assert Questions.open(@held) == []
      refute Pauses.paused?(@held)
      assert reply_under!(answer_message!(question, @waive_label)) == "I read your answer."
    end

    test "an answer in the person's own words goes the same way, and a turn that changes nothing still lets the run go on", %{opts: opts} do
      question = run_asked!()
      opts = with_conductor(opts, reading_turn(%{}))

      assert {:ok, %{move: "decide"}} = decide_pick(question, "Prove it by hand in QA instead.", opts)

      assert_received {:reading, prompt, ["The Conductor is reading your answer: " <> _title]}
      assert prompt =~ ~s("picked": null)
      assert %{state: :answered, answer: %{option: nil}} = Questions.find(@held, question.id)
      assert Questions.open(@held) == []
      refute Pauses.paused?(@held)
    end

    for {name, case_name} <- [{"fails", :fails}, {"cannot run now", :unavailable}, {"is never started because its message can't be recorded", :refused}] do
      test "a turn that #{name} never holds the run, and the question is not asked again", %{opts: opts} do
        question = run_asked!()

        opts =
          case unquote(case_name) do
            :fails -> with_conductor(opts, failing_turn())
            :unavailable -> with_conductor(opts, reading_turn(%{}), available?: fn _profile -> false end)
            :refused -> opts |> with_conductor(reading_turn(%{})) |> Keyword.put(:send_message, fn _repo_key, _issue_id, _text, _opts -> {:error, :store_down} end)
          end

        capture_log(fn -> assert {:ok, %{move: "decide"}} = decide_pick(question, @waive_label, opts) end)

        assert %{state: :answered, answer: %{option: 1}} = Questions.find(@held, question.id)
        assert Questions.open(@held) == []
        refute Pauses.paused?(@held)
        refute_received {:reading, _prompt, _why}
      end
    end

    test "the Conductor's own question, and a ticket whose messages are not the Conductor's, are answered as before", %{opts: opts} do
      question = run_asked!(%{kind: :run, name: "Conductor"})
      conducted = with_conductor(opts, reading_turn(%{}))
      assert {:ok, %{move: "decide"}} = decide_pick(question, @waive_label, conducted)
      stop_supervised!(FakeOrchestrator)

      question = run_asked!()
      off = with_conductor(opts, reading_turn(%{}), settings: %Schema.Conductor{enabled: false})
      assert {:ok, %{move: "decide"}} = decide_pick(question, @waive_label, off)

      refute_received {:reading, _prompt, _why}
      assert RunStore.list_ticket_events("pr", types: ["message.sent"]) == []
      refute Pauses.paused?(@held)
    end
  end

  describe "move: a ticket Symphony owns into any phase (TP-1327)" do
    # A ticket whose phase Symphony wrote, as every move of Symphony's or the Director's leaves it.
    defp owned(repo_key, state) do
      RunStore.delete_ticket_state("pr")
      :ok = TicketSignals.record_phase(repo_key, "pr", state)
      put_issues([%{pr(state) | repo_key: repo_key}])
    end

    test "a Backlog ticket a park left moves to In Progress: its question is answered, it dispatches at once, nothing is reset", %{opts: opts} do
      owned("repo-director", "Backlog")
      :ok = put_dispatch("repo-director", "pr", %{kind: :implementation, run_id: "run-1", state: "In Progress"})
      question = park("repo-director", "In Progress")
      orchestrator = start_supervised!({FakeOrchestrator, self()})

      assert {:ok, result} =
               DirectorMoves.move(:move, "MOT-40", %{to: " in progress ", note: " Its work is all committed "}, Keyword.put(opts, :orchestrator, orchestrator))

      assert result == %{
               move: "move",
               issue_id: "pr",
               issue_identifier: "MOT-40",
               from_state: "Backlog",
               to_state: "In Progress",
               moved: true,
               commented: false,
               undo_window_ms: 10_000
             }

      assert_received {:memory_tracker_state_update, "pr", "In Progress"}
      assert_receive {:request_refresh, "repo-director", :now}
      refute_received {:stop_running, _id}
      refute_received {:remove_workspaces, _identifier}
      refute_received {:close_pr, _url}
      refute_received {:memory_tracker_comment, _id, _body}

      assert %{phase: "In Progress", phase_owner: :symphony} = RunStore.get_ticket_state("pr")
      assert ticket_dispatches("pr") == []
      assert %{state: :answered, answer: %{text: "Run it again"}} = Questions.find({:ticket, "repo-director", "pr"}, question.id)
      refute parked?("repo-director")

      assert [%{actor: %{kind: :person, name: "the Director"}, payload: payload} = event] =
               RunStore.list_ticket_events("pr", types: ["ticket.moved"])

      # The stand-in orchestrator has a run of every ticket: the move ended it, and paused nothing.
      assert payload == %{from: "Backlog", to: "In Progress", note: "Its work is all committed", run_stopped: true}
      assert event.summary.title == "Moved to In Progress from Backlog"
      assert RunStore.list_ticket_events("pr", types: ["person.action"]) == []
      assert [%{"move" => "move", "from_state" => "Backlog", "to_state" => "In Progress"}] = audit_records()
    end

    test "a park whose question was never asked has its reason released too; a block report's question stays", %{opts: opts} do
      owned("repo-director", "Backlog")
      park("repo-director", "In Progress", false)
      {:ok, report} = Questions.ask({:ticket, "repo-director", "pr"}, SymphonyElixir.TransitionGuard.block_report_question("MOT-40"))

      assert {:ok, %{to_state: "Todo", moved: true}} = DirectorMoves.move(:move, "MOT-40", %{to: "Todo"}, opts)

      assert %{state: :open} = Questions.find({:ticket, "repo-director", "pr"}, report.id)
      {:ok, %{reasons: reasons}} = Pauses.get({:ticket, "repo-director", "pr"})
      refute Enum.any?(reasons, &match?(%{waits_on: %{condition: "idle_park"}}, &1))
    end

    test "a ticket in QA moves back to Code Review on its pull request, for a review of its current head", %{opts: opts} do
      owned("repo-director", "QA")
      :ok = SymphonyElixir.TicketPullRequest.record_created("repo-director", "pr", "https://github.com/example/repo/pull/7", "auto/MOT-40")
      orchestrator = start_supervised!({FakeOrchestrator, self()})

      assert {:ok, %{from_state: "QA", to_state: "Code Review", moved: true}} =
               DirectorMoves.move(:move, "MOT-40", %{to: "Code Review"}, Keyword.put(opts, :orchestrator, orchestrator))

      assert_received {:memory_tracker_state_update, "pr", "Code Review"}
      assert_receive {:request_refresh, "repo-director", :now}
      refute_received {:close_pr, _url}
      assert %{phase: "Code Review"} = RunStore.get_ticket_state("pr")
      assert ["https://github.com/example/repo/pull/7"] = SymphonyElixir.TicketPullRequest.current_urls(%{pr("Code Review") | repo_key: "repo-director"})
    end

    test "a person's move ends the run of the phase the ticket left", %{opts: opts} do
      owned("repo-cancel", "QA")
      orchestrator = start_supervised!({FakeOrchestrator, self()})

      assert {:ok, %{to_state: "Rework"}} = DirectorMoves.move(:move, "MOT-40", %{to: "Rework"}, Keyword.put(opts, :orchestrator, orchestrator))

      assert_received {:stop_running, "pr", by: :move}
      assert [%{payload: %{from: "QA", to: "Rework", run_stopped: true}}] = RunStore.list_ticket_events("pr", types: ["ticket.moved"])
      refute Pauses.paused?({:ticket, "repo-cancel", "pr"})
    end

    test "a move into Backlog stops the running turn without the stop's pause; other pause reasons stay", %{opts: opts} do
      owned("repo-cancel", "In Progress")
      {:ok, _pause} = CiWait.pause("repo-cancel", "pr", "26758a2471558f89fc0411dcf1f81aa82c0e1dc4")
      orchestrator = start_supervised!({FakeOrchestrator, self()})

      assert {:ok, %{to_state: "Backlog"}} = DirectorMoves.move(:move, "MOT-40", %{to: "Backlog"}, Keyword.put(opts, :orchestrator, orchestrator))

      assert_received {:stop_running, "pr"}
      assert_received {:memory_tracker_state_update, "pr", "Backlog"}
      assert [%{payload: payload}] = RunStore.list_ticket_events("pr", types: ["ticket.moved"])
      assert payload == %{from: "In Progress", to: "Backlog", run_stopped: true}
      {:ok, %{reasons: reasons}} = Pauses.get({:ticket, "repo-cancel", "pr"})
      assert [%{waits_on: %{condition: condition}}] = reasons
      refute condition == "operator_stop"
    end

    test "undo within the window puts the record and Linear back to the phase before", %{opts: opts, clock: clock} do
      owned("repo-director", "QA")
      assert {:ok, %{to_state: "Done"}} = DirectorMoves.move(:move, "MOT-40", %{to: "Done"}, opts)
      assert_received {:memory_tracker_state_update, "pr", "Done"}

      put_issues([%{pr("Done") | repo_key: "repo-director"}])
      :counters.add(clock, 1, 5_000)

      assert {:ok, %{move: "undo", undone: "move", from_state: "Done", to_state: "QA"}} = DirectorMoves.undo("MOT-40", opts)
      assert_received {:memory_tracker_state_update, "pr", "QA"}
      assert %{phase: "QA", phase_owner: :symphony} = RunStore.get_ticket_state("pr")
    end

    test "a ticket with no sub-tickets can't be moved to wait on them (MA-21)", %{opts: opts} do
      owned("repo-director", "Todo")
      SubIssueWait.reset_for_test("Waiting on sub-tickets")

      assert DirectorMoves.move(:move, "MOT-40", %{to: "Waiting on sub-tickets"}, opts) ==
               {:error, {:conflict, "MOT-40 has no sub-tickets, so it can't move to Waiting on sub-tickets"}}

      assert %{phase: "Todo"} = RunStore.get_ticket_state("pr")
      refute_received {:memory_tracker_state_update, _id, _state}

      # With one it waits on it.
      child = %{issue_identifier: "MOT-41", phase: "Todo", parent: %{identifier: "MOT-40"}}
      :ok = RunStore.put_ticket_state(TicketState.new("repo-director", "waits-child", child))
      on_exit(fn -> RunStore.delete_ticket_state("waits-child") end)

      assert {:ok, %{to_state: "Waiting on sub-tickets", moved: true}} =
               DirectorMoves.move(:move, "MOT-40", %{to: "Waiting on sub-tickets"}, opts)
    end

    test "a move to the phase it is in answers without writing anything", %{opts: opts} do
      owned("repo-director", "Code Review")

      assert {:ok, %{from_state: "Code Review", to_state: "Code Review", moved: false, undo_window_ms: nil}} =
               DirectorMoves.move(:move, "MOT-40", %{to: "code review"}, opts)

      refute_received {:memory_tracker_state_update, _id, _state}
      assert RunStore.list_ticket_events("pr", types: ["ticket.moved"]) == []
      assert audit_records() == []
      assert {:error, {:conflict, "there is no move on MOT-40 to undo"}} = DirectorMoves.undo("MOT-40", opts)
    end

    test "the phase the ticket leaves is the record's, not the one Linear still shows", %{opts: opts, clock: clock} do
      owned("repo-director", "Todo")
      # Linear still shows QA; the record says Todo.
      Application.put_env(:symphony_elixir, :memory_tracker_issues, [%{pr("QA") | repo_key: "repo-director"}])

      assert {:ok, %{from_state: "Todo", to_state: "Todo", moved: false}} = DirectorMoves.move(:move, "MOT-40", %{to: "Todo"}, opts)
      refute_received {:memory_tracker_state_update, _id, _state}

      assert {:ok, %{from_state: "Todo", to_state: "QA", moved: true}} = DirectorMoves.move(:move, "MOT-40", %{to: "QA"}, opts)
      assert_received {:memory_tracker_state_update, "pr", "QA"}
      assert %{phase: "QA", phase_owner: :symphony} = RunStore.get_ticket_state("pr")
      assert [%{payload: %{from: "Todo", to: "QA"}}] = RunStore.list_ticket_events("pr", types: ["ticket.moved"])
      assert [%{"move" => "move", "from_state" => "Todo", "to_state" => "QA"}] = audit_records()

      :counters.add(clock, 1, 1_000)
      assert {:ok, %{move: "undo", undone: "move", to_state: "Todo"}} = DirectorMoves.undo("MOT-40", opts)
      assert_received {:memory_tracker_state_update, "pr", "Todo"}
      assert %{phase: "Todo"} = RunStore.get_ticket_state("pr")
    end

    # TP-1712 c8: the move writes the record's phase itself; no read of Linear brings it back. The
    # ticket's Linear state is left where it was, and the record moves anyway.
    test "a ticket filed in Todo (phase owner external) moves to Backlog on its record, with no read of Linear", %{opts: opts} do
      RunStore.delete_ticket_state("pr")
      put_issues([%{pr("Todo") | repo_key: "repo-director"}])
      {:ok, :updated} = observe_existing("repo-director", %{pr("Todo") | repo_key: "repo-director"})
      assert %{phase: "Todo", phase_owner: :external} = RunStore.get_ticket_state("pr")
      Application.put_env(:symphony_elixir, :memory_tracker_update_issue_state_result, [{:error, :linear_down}])

      log = capture_log(fn -> assert {:ok, %{from_state: "Todo", to_state: "Backlog", moved: true}} = DirectorMoves.move(:move, "MOT-40", %{to: "Backlog"}, opts) end)

      refute_received {:memory_tracker_fetch_issue_states_by_ids, _ids}
      assert %{phase: "Backlog", phase_owner: :symphony} = RunStore.get_ticket_state("pr")
      assert log =~ "Linear refused the move"
    end

    test "refuses a phase the repo doesn't name", %{opts: opts} do
      owned("repo-director", "QA")
      assert {:error, {:invalid, "to is required"}} = DirectorMoves.move(:move, "MOT-40", %{to: " "}, opts)

      assert {:error, {:conflict, "Shipping is not a phase of MOT-40's workflow; it names Backlog, Todo, In Progress" <> _rest}} =
               DirectorMoves.move(:move, "MOT-40", %{to: "Shipping"}, opts)

      refute_received {:memory_tracker_state_update, _id, _state}
    end

    test "a team without the state leaves the record where it was; a move Linear can't take now is made", %{opts: opts} do
      owned("repo-director", "QA")
      Application.put_env(:symphony_elixir, :memory_tracker_update_issue_state_result, [{:error, :state_not_found}])

      assert {:error, {:conflict, "MOT-40's team has no Epic Review state, so it can't move there"}} =
               DirectorMoves.move(:move, "MOT-40", %{to: "Epic Review"}, opts)

      assert %{phase: "QA"} = RunStore.get_ticket_state("pr")

      Application.put_env(:symphony_elixir, :memory_tracker_update_issue_state_result, [{:error, :linear_down}])
      log = capture_log(fn -> assert {:ok, %{to_state: "Todo"}} = DirectorMoves.move(:move, "MOT-40", %{to: "Todo"}, opts) end)

      assert log =~ "Linear refused the move; the record keeps it issue_id=pr issue_identifier=MOT-40 to=Todo reason=:linear_down"
      assert %{phase: "Todo"} = RunStore.get_ticket_state("pr")
      assert [_event] = RunStore.list_ticket_events("pr", types: ["ticket.moved"])
    end

    test "a move to Done the team has no state for takes nothing of the ticket's; one made takes its sandbox and its saved work", %{opts: opts} do
      owned("default", "QA")
      held = sandbox_and_saved_work!("default", "pr")
      Application.put_env(:symphony_elixir, :memory_tracker_update_issue_state_result, [{:error, :state_not_found}])

      assert {:error, {:conflict, "MOT-40's team has no Done state, so it can't move there"}} = DirectorMoves.move(:move, "MOT-40", %{to: "Done"}, opts)
      assert %{phase: "QA"} = RunStore.get_ticket_state("pr")
      assert sandbox_and_saved_work(held) == :kept

      assert {:ok, %{to_state: "Done"}} = DirectorMoves.move(:move, "MOT-40", %{to: "Done"}, opts)
      assert sandbox_and_saved_work(held) == :removed
    end

    test "phases/1 lists every phase the workflow names, once each, in board order" do
      settings = Config.settings!()
      phases = DirectorMoves.phases(settings)

      assert phases == Enum.map(StateMachine.phases(settings), & &1.name)
      assert Enum.take(phases, 3) == ["Backlog", "Todo", "In Progress"]
      assert Enum.all?(["Code Review", "QA", "Epic Review", "CI Fix", @waiting, "Done", "Canceled"], &(&1 in phases))
      refute "Plan Review" in phases
      assert phases == Enum.uniq_by(phases, &String.downcase/1)
    end
  end

  # The tickets as Linear holds them (the memory tracker the moves write to) and as Symphony's record
  # holds them, which the moves read: a ticket that routes to a repository gets its record, or the
  # record it has takes the ticket's state and fields.
  defp put_issues(issues) do
    Application.put_env(:symphony_elixir, :memory_tracker_issues, issues)
    Enum.each(issues, &put_record/1)
  end

  defp put_record(%Issue{} = issue) do
    case Resolver.with_repo_key(issue, Config.system!().repos) do
      %Issue{repo_key: repo_key} when is_binary(repo_key) -> put_record(issue, repo_key)
      # A ticket no route names, and no test placed in a repository, is the primary repository's.
      _unrouted when is_nil(issue.repo_key) -> put_record(issue, Config.repo_key!())
      _unrouted -> :ok
    end
  end

  defp put_record(%Issue{} = issue, repo_key) do
    fields = %{
      issue_identifier: issue.identifier,
      title: issue.title,
      phase: issue.state,
      labels: issue.labels,
      parent: issue.parent,
      description: issue.description,
      priority: issue.priority,
      assignee: issue.assignee_id,
      url: issue.url
    }

    case RunStore.get_ticket_state(issue.id) do
      nil -> :ok = RunStore.put_ticket_state(Map.merge(%{repo_key: repo_key, issue_id: issue.id}, fields))
      _record -> :ok = RunStore.update_ticket_state(issue.id, fields)
    end

    # Each of its sub-issues is a record of its own, which names it as parent and holds its state.
    for %{id: sub_id} = sub when is_binary(sub_id) <- List.wrap(issue.sub_issues) do
      child = %{issue_identifier: sub.identifier, phase: sub.state, parent: %{identifier: issue.identifier}}

      case RunStore.get_ticket_state(sub_id) do
        nil -> :ok = RunStore.put_ticket_state(Map.merge(%{repo_key: repo_key, issue_id: sub_id}, child))
        _record -> :ok = RunStore.update_ticket_state(sub_id, child)
      end
    end

    :ok
  end

  defp conductor_ticket!(phase) do
    put_issues([%{pr(phase) | repo_key: "repo-director"}])
    :ok = RunStore.put_ticket_state(%{repo_key: "repo-director", issue_id: "pr", issue_identifier: "MOT-40", phase: phase})
  end

  defp conductor_repo! do
    repo = [key: "repo-director", workflow: Workflow.workflow_file_path(), team: "MOT", projects: ["Checkout"]]
    write_workflow_file!(Workflow.workflow_file_path(), repos: [repo])
  end

  # A question the Conductor asks on MOT-40 in `phase`, through its own turn, with an option of each
  # action; `skip_check: true` asks it beside an open question, as an older build did.
  defp ask_conductor!(phase, recommended, opts \\ []) do
    unless opts[:skip_check], do: conductor_ticket!(phase)

    options =
      [
        %{"label" => "Accept without QA", "effect" => "MOT-40 merges on its review and CI alone.", "action" => "accept_without_qa"},
        %{"label" => "Send it to Rework", "effect" => "MOT-40 goes back to Rework.", "action" => "rework", "finding" => "Add a flag QA can set to fail the state request."},
        %{"label" => "Run QA again", "effect" => "QA runs once more.", "action" => "rerun"},
        %{"label" => "Leave it as it is", "effect" => "MOT-40 stays where it is.", "action" => "continue"}
      ]
      |> Enum.map(&Map.put(&1, "recommended", &1["label"] == recommended))

    question = %{
      "title" => "QA cannot set up a failing state request",
      "question" => @conductor_question,
      "why" => "QA ran 7 times and stopped at the same step each time.",
      "if_unanswered" => "MOT-40 stays in QA.",
      "recommendation_reason" => "The unit tests already prove the step.",
      "options" => options
    }

    settings = Config.settings_for_repo!("repo-director")
    plan = %{junction: "after_qa_blocked", issue_id: "pr", repo_key: "repo-director", run_profile: Config.run(settings, :conductor), timeout_ms: 5_000}
    reply = {:ok, [Jason.encode!(%{"instructions" => "Look at the QA report.", "ask_person" => question})], 10}
    turn = fn _plan, _issue, _run_id, _prompt -> reply end

    if opts[:skip_check] do
      # An older build asked without reading the open question.
      {:ok, asked} = reply |> elem(1) |> hd() |> Answer.parse()
      request = %{asked.ask_person | options: Enum.map(asked.ask_person.options, &Map.drop(&1, [:action, :finding]))}
      {:ok, question} = Questions.ask({:ticket, "repo-director", "pr"}, request, request: true, asked_in: phase, asked_by: %{kind: :run, name: "Conductor", run_id: "conductor-old"})
      question
    else
      assert Conductor.run(plan, %{pr(phase) | repo_key: "repo-director"}, turn: turn, facts: %{}) == :held
      Questions.open({:ticket, "repo-director", "pr"}) |> List.last()
    end
  end

  # The request comment the pause projector posted for the question, as the ticket's record keeps it.
  defp projected_request(issue_id, question_id, comment_id) do
    projected = TicketState.normalize(RunStore.get_ticket_state(issue_id)).projected || %{labels: [], section: nil}
    comments = Map.put(Map.get(projected, :comments) || %{}, question_id, %{comment: comment_id, reply: nil})
    :ok = RunStore.update_ticket_state(issue_id, %{projected: Map.put(projected, :comments, comments)})
  end

  defp picks, do: [%{question: "Add the signing secrets, or ship unsigned builds?", answer: "Add the secrets"}]

  # A decision request asked as `SymphonyElixir.DecisionRequest.ask/4` asks it: a Question shown by
  # a request comment (`request: true`), filled out to the writing standard.
  defp ask_decision(request, opts \\ []) do
    request = Map.merge(%{why: "Only you can decide.", if_unanswered: "MOT-40 waits.", recommendation_reason: "It is the safe pick."}, request)
    {:ok, question} = Questions.ask({:ticket, "repo-director", "pr"}, request, [request: true] ++ opts)
    question
  end

  defp deciding(issue_id), do: Questions.deciding({:ticket, "repo-director", issue_id})

  defp set_merge_hold do
    ask_decision(
      %{
        title: "Merge MOT-40",
        question: "Merge MOT-40 into its base branch?",
        options: [%{label: "Merge", effect: "the ticket moves to Merging", recommended: true}, %{label: "Send to Rework", effect: "the ticket moves to Rework"}]
      },
      confirm: "Merging"
    )
  end

  # The question `SymphonyElixir.CodeReview` asks on an escalation: its confirmation continues into
  # the repo's QA state.
  defp set_code_review_hold(qa_state) do
    ask_decision(
      %{
        title: "Code Review escalated MOT-40",
        question: "How should MOT-40 continue after Code Review escalated it?",
        options: [
          %{label: "Continue to #{qa_state}", effect: "the ticket moves to #{qa_state} and its QA run starts", recommended: true},
          %{label: "Send to Rework", effect: "the ticket moves to Rework with these reasons", recommended: false}
        ]
      },
      confirm: qa_state,
      asked_in: "Code Review"
    )
  end

  # The question QA asks when it can't finish its check (`SymphonyElixir.QaVerification`): its last
  # two options carry the move their pick makes.
  defp set_qa_hold do
    ask_decision(
      %{
        title: "QA could not finish its check of MOT-40",
        question: "How should it continue?",
        options: [
          %{label: "Run QA again", effect: "QA runs once more", recommended: true},
          DecisionMove.option(%{label: "Send it back to Rework", effect: "Symphony moves MOT-40 to Rework"}, %{to: "Rework"}),
          DecisionMove.option(%{label: "Merge without a QA result", effect: "Symphony moves MOT-40 to Merging"}, %{
            to: "Merging",
            verdict: %{kind: "qa", outcome: "skip", head_sha: "abc123", reason: "skipped by decision"}
          })
        ]
      },
      asked_in: "QA"
    )
  end

  defp cancel_option, do: DecisionMove.option(%{label: "Cancel", effect: "Symphony moves the ticket to Canceled"}, %{to: "Canceled"})

  defp signing_request do
    %{
      title: "Add the release signing secrets",
      question: "Add the signing secrets, or ship unsigned builds?",
      why: "Every Release run on main fails without them.",
      if_unanswered: "Every Release run on main keeps failing.",
      recommendation_reason: "Signing is a one-time setup.",
      options: [%{label: "Add the secrets", effect: "Releases are signed again.", recommended: true}, %{label: "Ship unsigned", effect: "The agent drops the signing step."}]
    }
  end

  # The signing question asked on MOT-40 through the one writer, its record holding what Linear last showed.
  defp ask_signing do
    assert :ok = SymphonyElixir.DecisionRequest.ask(%{id: "pr", state: "In Progress", repo_key: "repo-director"}, signing_request(), [])
    assert_received {:memory_tracker_comment, "pr", _body}
    :ok = RunStore.update_ticket_state("pr", %{issue_identifier: "MOT-40", phase: "In Progress"})
    [%{id: id}] = Questions.open({:ticket, "repo-director", "pr"})
    id
  end

  defp set_decision_hold, do: ask_decision(signing_request())

  # The Director's Stop as the orchestrator leaves it: the pause reason, then the hold beside it.
  defp stop(repo_key), do: :ok = Pauses.stop({:ticket, repo_key, "pr"}, ~U[2026-10-20 08:41:25Z])

  defp pr(state), do: %Issue{id: "pr", identifier: "MOT-40", title: "Add checkout", state: state, labels: []}

  defp audit_records do
    :ok = AuditLog.Writer.flush()
    # From yesterday on: the entry may have been written just before midnight UTC.
    today = Date.utc_today()
    {:ok, stream} = AuditLog.query(event_type: "director_move", from: Date.add(today, -1), to: today)
    Enum.to_list(stream)
  end

  defp restore_app_env(key, nil), do: Application.delete_env(:symphony_elixir, key)
  defp restore_app_env(key, value), do: Application.put_env(:symphony_elixir, key, value)

  # The request comment the pause projector wrote for the Question, as the ticket's record keeps it.
  defp project_comment(_repo_key, issue_id, question_id, comment_id) do
    projected = %{labels: [], section: nil, comments: %{question_id => %{comment: comment_id, reply: nil}}}
    :ok = RunStore.update_ticket_state(issue_id, %{projected: projected})
  end
end
