defmodule SymphonyElixir.RemoteRuns.FinishedRunTest do
  # What Symphony decides once a remote run ends (SymphonyElixir.RemoteRuns.FinishedRun): the
  # scenarios of the in-app run's progress tests (agent_runner_progress_*_test.exs), each driven by
  # the run's `run.finished` report and the clone's facts it carries, with the same outcome.
  use SymphonyElixir.TestSupport
  import SymphonyElixir.AgentRunnerProgressSupport

  alias SymphonyElixir.AgentRunnerProgressSupport.ProgressGitHub

  alias SymphonyElixir.{
    DirectorMoves,
    Handoff,
    IdlePark,
    Pauses,
    PrWatchSupport,
    Questions,
    RunStore,
    TicketEvents,
    TicketPullRequest,
    TicketState
  }

  alias SymphonyElixir.AgentTools.Linear.CommentRegistry
  alias SymphonyElixir.Dispatch.HostRunHold
  alias SymphonyElixir.PrWatch.Attempts
  alias SymphonyElixir.RemoteRuns.{FinishedRun, HostRun, Report, TicketContext}

  @pr_url "https://github.com/example/repo/pull/337"
  @now_ms 1_791_000_000_000
  @rate_limited {:error, {:linear_rate_limited, 1_791_000_030_000}}
  @pending_checks [%{name: "backend-ci", status: "IN_PROGRESS", conclusion: nil}]
  @green_checks [%{name: "backend-ci", status: "COMPLETED", conclusion: "SUCCESS"}]
  @red_checks [%{name: "backend-ci", status: "COMPLETED", conclusion: "FAILURE"}]
  @env_keys [
    :progress_agent_recipient,
    :progress_pr_head_result,
    :memory_tracker_update_issue_state_result,
    :memory_tracker_create_comment_result
  ]

  # What a Director's move asks of the orchestrator, GitHub and the workspaces.
  defmodule MoveOrchestrator do
    use GenServer

    def start_link(_arg), do: GenServer.start_link(__MODULE__, nil)

    @impl true
    def init(state), do: {:ok, state}

    @impl true
    def handle_call({:stop_running, _issue_id, _opts}, _from, state), do: {:reply, {:error, :not_running}, state}

    @impl true
    def handle_cast(_message, state), do: {:noreply, state}
  end

  defmodule MoveGitHub do
    def fetch_activity(_pr_url, _opts), do: {:ok, %{state: "CLOSED"}}
    def close(_pr_url, _opts), do: :ok
  end

  defmodule MoveWorkspace do
    def remove_issue_workspaces_checked(_issue), do: :ok
  end

  setup do
    Application.put_env(:symphony_elixir, :progress_agent_recipient, self())
    Application.put_env(:symphony_elixir, :memory_tracker_recipient, self())
    Application.put_env(:symphony_elixir, :progress_pr_head_result, {:ok, %{commit_sha: "sha-rework", checks: []}})
    RunStore.delete_ticket_state("issue-progress")

    on_exit(fn ->
      RunStore.delete_ticket_state("issue-progress")

      Enum.each(@env_keys, &Application.delete_env(:symphony_elixir, &1))
    end)

    :ok
  end

  defp pr_head(sha, checks \\ []), do: Application.put_env(:symphony_elixir, :progress_pr_head_result, {:ok, %{commit_sha: sha, checks: checks}})

  describe "a Rework run" do
    test "whose new commits are the PR head moves to Code Review" do
      pr_head("sha-rework")

      assert finish_remote_run!("Rework", start_head: "sha-old", head: "sha-rework", handoff: "sha-rework") == :decided

      assert_received {:memory_tracker_state_update, "issue-progress", "Code Review"}
      assert_signal("handoff", %{to: "Code Review", reason: "after rework", head: "sha-rework", move: true})
      assert {"run.decided", %{result: "decided"}} = remote_decision()
    end

    test "whose head reached its PR past the tool hooks records the signal and moves to Code Review" do
      pr_head("sha-rework")

      assert finish_remote_run!("Rework", start_head: "sha-old", head: "sha-rework") == :decided

      assert_received {:memory_tracker_state_update, "issue-progress", "Code Review"}
      assert_handoff_recorded("sha-rework", "pushed_pr_head")
      assert RunStore.get_rework_base("default", "issue-progress") == nil
    end

    test "on a head that never moved, handed off by its handoff step, hands that head off (TP-1186)" do
      pr_head("sha-old")

      assert finish_remote_run!("Rework", start_head: "sha-old") == :decided

      assert_received {:memory_tracker_state_update, "issue-progress", "Code Review"}
      assert_handoff_recorded("sha-old", "machine_handoff")
    end

    test "with review comments pending emits nothing and moves nothing, in Rework or In Progress" do
      for state <- ["Rework", "In Progress"] do
        put_pending_review()
        pr_head("sha-new")

        finish_remote_run!(state, start_head: "sha-old", head: "sha-new")

        refute_received {:memory_tracker_state_update, "issue-progress", _state}
        refute Handoff.emitted?("default", "issue-progress", "sha-new")
        assert {"run.awaiting", %{reason: "Review comments on the pull request wait for the ticket's next run", ends_on: "next_run"}} = remote_decision()
      end
    end

    test "whose PR head can't be read moves nothing and waits on GitHub" do
      Application.put_env(:symphony_elixir, :progress_pr_head_result, {:error, :gh_unavailable})

      log = capture_log(fn -> assert finish_remote_run!("Rework", start_head: "sha-old", head: "sha-rework") == :awaiting end)

      assert log =~ "Could not read the PR head for rework issue_id=issue-progress issue_identifier=TP-337"
      refute_received {:memory_tracker_state_update, "issue-progress", _state}
      assert {"run.awaiting", %{reason: "GitHub could not be read for the ticket's pull request"}} = remote_decision()
    end
  end

  describe "a run whose list ends on the handoff step" do
    test "moves the ticket and records the signal for the head it pushed" do
      pr_head("sha-new")

      assert finish_remote_run!("In Progress", start_head: "sha-old", head: "sha-new") == :decided

      assert_received {:memory_tracker_state_update, "issue-progress", "Code Review"}
      assert_signal("handoff", %{to: "Code Review", reason: "after its handoff step", head: "sha-new", move: true})
      assert_handoff_recorded("sha-new", "machine_handoff")
    end

    test "moves the ticket and records the signal for a head CI already runs on, or passed: its pull request was open before the step's push" do
      for {checks, ci} <- [{@pending_checks, "running"}, {@green_checks, "green"}] do
        head = "sha-#{ci}"
        pr_head(head, checks)

        assert finish_remote_run!("In Progress", start_head: "sha-old", head: head) == :decided

        assert_received {:memory_tracker_state_update, "issue-progress", "Code Review"}
        assert_signal("handoff", %{to: "Code Review", reason: "with CI #{ci} on its pushed head", head: head, move: true})
        assert_handoff_recorded(head, "machine_handoff")
      end
    end

    test "with a review comment that came while it worked leaves the ticket to its next run, though CI already runs on its head" do
      put_pending_review()
      pr_head("sha-new", @pending_checks)

      assert finish_remote_run!("In Progress", start_head: "sha-old", head: "sha-new") == :awaiting

      refute_received {:memory_tracker_state_update, "issue-progress", _state}
      refute Handoff.emitted?("default", "issue-progress", "sha-new")
      assert {"run.awaiting", %{reason: "Review comments on the pull request wait for the ticket's next run", ends_on: "next_run"}} = remote_decision()
    end

    test "that left the PR on another head moves nothing and waits on GitHub" do
      pr_head("sha-old")

      assert finish_remote_run!("In Progress", start_head: "sha-old", head: "sha-new") == :awaiting

      refute_received {:memory_tracker_state_update, "issue-progress", _state}
      refute Handoff.emitted?("default", "issue-progress", "sha-new")
      assert {"run.awaiting", %{handed_off: true, head: "sha-new"}} = remote_decision()
    end

    test "whose move fails records the run's decision failed" do
      pr_head("sha-new")
      Application.put_env(:symphony_elixir, :memory_tracker_update_issue_state_result, {:error, :state_not_found})

      log = capture_log(fn -> assert finish_remote_run!("In Progress", start_head: "sha-old", head: "sha-new") == :failed end)

      assert {"run.decided", %{result: "failed", error: error}} = remote_decision()
      assert error == "Symphony could not decide what comes after the run. Symphony could not move the ticket to its next state."
      assert log =~ "could not decide the end of run"
    end

    test "a hold raised while the run ran keeps the ticket where it is" do
      pr_head("sha-new")
      {:ok, _pause} = Pauses.set({:ticket, "default", "issue-progress"}, Pauses.ticket_reason(:dependency, "TP-12"))

      assert finish_remote_run!("In Progress", start_head: "sha-old", head: "sha-new") == :decided

      refute_received {:memory_tracker_state_update, "issue-progress", _state}
    end
  end

  describe "a run that changed nothing" do
    test "on a ticket with no PR is parked in its phase with its question" do
      log = capture_log(fn -> assert finish_remote_run!("In Progress", start_head: "sha-same", pr_url: nil) == :decided end)

      refute_received {:memory_tracker_state_update, "issue-progress", _state}
      assert [%{options: [%{label: "Run it again"} | _]}] = Questions.open({:ticket, "default", "issue-progress"})
      assert {:ok, %{reasons: reasons}} = Pauses.get({:ticket, "default", "issue-progress"})
      assert Enum.any?(reasons, &match?(%{waits_on: %{condition: "idle_park"}}, &1))
      assert log =~ "Symphony has no open PR recorded for it, so CI on its head was not checked"
    end
  end

  test "a failed or stopped run is not decided: its work waits in the sandbox for the ticket's next run" do
    for outcome <- ["failed", "stopped"] do
      assert finish_remote_run!("In Progress", start_head: "sha-old", head: "sha-new", outcome: outcome) == :skipped
      refute_received {:memory_tracker_state_update, "issue-progress", _state}
    end
  end

  test "a run.finished applied for a run with a kept spec is decided in a task, from the spec's ticket and list" do
    run_id = "run-spec-#{System.unique_integer([:positive])}"
    write_workflow_file!(Workflow.workflow_file_path())
    on_ticket_record(%Issue{id: "issue-progress", identifier: "TP-337", state: "In Progress", repo_key: "default"})
    SymphonyElixir.TestSupport.put_ticket_phase("default", "issue-progress", "In Progress")
    run = %{repo_key: "default", run_id: run_id, issue_id: "issue-progress", issue_identifier: "TP-337"}
    :ok = RunStore.put_run(Map.put(run, :started_at, DateTime.utc_now()))
    spec = %{run_id: run_id, ticket: %{repo_key: "default", issue_id: "issue-progress", identifier: "TP-337"}, steps: [%{id: "code"}, %{id: "handoff"}]}
    :ok = RunStore.put_run_spec(run_id, spec)

    payload = %{
      "run_id" => run_id,
      "outcome" => "passed",
      "head" => "sha-same",
      "workspace" => %{"start_head" => "sha-same", "head" => "sha-same", "clean" => true, "unpushed_commits" => 0, "took_base" => false}
    }

    capture_log(fn ->
      assert Report.apply(run_id, [%{"seq" => 1, "type" => "run.finished", "payload" => payload}]) == {:ok, 1}
      assert_eventually(fn -> match?([_], TicketEvents.query("issue-progress", types: ["run.decided"], limit: :all)) end)
    end)

    assert RunStore.get_run_spec(run_id) == nil
    assert [%{payload: %{result: "decided", run_id: ^run_id}}] = TicketEvents.query("issue-progress", types: ["run.decided"], limit: :all)
  end

  describe "a run waiting on GitHub" do
    test "is decided again when GitHub reports on its head, and once decided is not waiting any more" do
      pr_head("sha-old")
      assert finish_remote_run!("In Progress", start_head: "sha-old", head: "sha-new") == :awaiting
      assert [%{run_id: run_id}] = FinishedRun.awaiting()
      # What the run's tools remembered of it is kept while its end waits, and forgotten once decided.
      registry = CommentRegistry.for_run(run_id)
      :ok = CommentRegistry.record(registry, "comment-1")

      FinishedRun.redecide_reported(%{head: "sha-other", pr_urls: []}, github: ProgressGitHub)
      refute_received {:memory_tracker_state_update, "issue-progress", _state}
      assert CommentRegistry.owned?(registry, "comment-1")

      pr_head("sha-new")
      FinishedRun.redecide_reported(%{head: "sha-new", pr_urls: []}, github: ProgressGitHub)

      assert_received {:memory_tracker_state_update, "issue-progress", "Code Review"}
      assert {"run.decided", %{result: "decided", run_id: ^run_id}} = remote_decision()
      assert FinishedRun.awaiting() == []
      refute CommentRegistry.owned?(registry, "comment-1")
    end

    test "is decided with no move once its registry says the run asked a person for a decision" do
      pr_head("sha-old")
      assert finish_remote_run!("In Progress", start_head: "sha-old", head: "sha-new") == :awaiting
      assert [%{run_id: run_id}] = FinishedRun.awaiting()
      :ok = CommentRegistry.record_human_action_request(CommentRegistry.for_run(run_id))

      pr_head("sha-new")
      FinishedRun.redecide_reported(%{head: "sha-new", pr_urls: []}, github: ProgressGitHub)

      refute_received {:memory_tracker_state_update, "issue-progress", _state}
      assert {"run.decided", %{result: "decided", run_id: ^run_id}} = remote_decision()
    end

    test "is decided again at startup" do
      pr_head("sha-old")
      assert finish_remote_run!("In Progress", start_head: "sha-old", head: "sha-new") == :awaiting

      pr_head("sha-new")
      FinishedRun.redecide_awaiting(github: ProgressGitHub)

      assert_received {:memory_tracker_state_update, "issue-progress", "Code Review"}
      assert FinishedRun.awaiting() == []
    end

    test "is decided by one decision at a time: two reports on its head move the ticket once" do
      pr_head("sha-old")
      assert finish_remote_run!("In Progress", start_head: "sha-old", head: "sha-new") == :awaiting
      [finished] = FinishedRun.awaiting()
      pr_head("sha-new")

      results =
        1..2
        |> Enum.map(fn _report -> Task.async(fn -> FinishedRun.decide(finished, github: ProgressGitHub) end) end)
        |> Task.await_many(10_000)

      assert Enum.sort(results) == [:decided, :skipped]
      assert "issue-progress" |> TicketEvents.query(types: ["run.decided"]) |> length() == 1
      assert_received {:memory_tracker_state_update, "issue-progress", "Code Review"}
      refute_received {:memory_tracker_state_update, "issue-progress", "Code Review"}
    end

    test "a decision on one ticket waits on no other ticket's" do
      held = %{run_id: "run-held", repo_key: "default", issue_id: "issue-progress", handed_off: true, payload: %{outcome: "passed"}}
      other = %{held | run_id: "run-other", issue_id: "issue-other"}
      test = self()

      holder =
        spawn(fn ->
          :global.trans({{FinishedRun, "issue-progress"}, self()}, fn ->
            send(test, :holding)
            receive do: (:release -> :ok)
          end)
        end)

      assert_receive :holding
      waiting = Task.async(fn -> FinishedRun.decide(held, github: ProgressGitHub) end)

      capture_log(fn -> assert FinishedRun.decide(other, github: ProgressGitHub) == :failed end)
      assert Task.yield(waiting, 200) == nil

      send(holder, :release)
      capture_log(fn -> assert Task.await(waiting, 10_000) in [:failed, :decided, :awaiting] end)
    end

    test "stops waiting once a newer run of the ticket is dispatched" do
      pr_head("sha-old")
      assert finish_remote_run!("In Progress", start_head: "sha-old", head: "sha-new") == :awaiting

      {:ok, _event} = TicketEvents.record("default", "issue-progress", "run.dispatched", %{run_id: "run-newer", host_id: "hst_1", kind: "implementation"}, run_id: "run-newer")

      assert FinishedRun.awaiting() == []
    end
  end

  describe "a run that pushed its head and opened no pull request" do
    @no_pr [start_head: "sha-old", head: "sha-new", pr_url: nil]

    test "is followed at once by the ticket's next run, which is told to open it" do
      refute FinishedRun.pull_request_owed?("issue-progress")
      assert finish_remote_run!("In Progress", @no_pr) == :awaiting

      assert {"run.awaiting", %{reason: "The run pushed its work and opened no pull request; the ticket's next run opens it", ends_on: "next_run", owes: "pull_request"}} = remote_decision()
      assert HostRunHold.reason("issue-progress") == nil
      ticket = %{repo_key: "default", issue_id: "issue-progress"}
      assert %{pull_request_owed: true, pull_request: nil} = TicketContext.gather(ticket, :implementation, run_id: "run-next", phase: "In Progress")
      refute_received {:memory_tracker_comment, "issue-progress", _note}

      # The next run opens it on the head it found, and hands it off.
      pr_head("sha-new")
      assert finish_remote_run!("In Progress", start_head: "sha-new") == :decided
      assert_received {:memory_tracker_state_update, "issue-progress", "Code Review"}
    end

    test "after another that did the same is parked with a question, and a person's Unblock starts the count again" do
      assert finish_remote_run!("In Progress", @no_pr) == :awaiting
      capture_log(fn -> assert finish_remote_run!("In Progress", Keyword.merge(@no_pr, start_head: "sha-new", head: "sha-third")) == :decided end)

      assert [%{title: "TP-337 is paused in In Progress: its runs open no pull request", why: why}] = Questions.open({:ticket, "default", "issue-progress"})
      assert why =~ "Two runs in a row on TP-337 pushed their work to GitHub and opened no pull request"
      assert_received {:memory_tracker_comment, "issue-progress", note}
      assert note =~ "two runs in a row pushed their work and opened no pull request"

      next_run()
      assert FinishedRun.pull_request_owed?("issue-progress")

      # With the ticket's events out of reach nothing says one is owed, and that is said.
      unread = fn -> FinishedRun.pull_request_owed?("issue-progress") end
      log = capture_log(fn -> refute run_store_table_unreadable(:symphony_run_store_ticket_events, unread) end)
      assert log =~ "Whether ticket issue-progress owes a pull request could not be read"
      assert finish_remote_run!("In Progress", Keyword.merge(@no_pr, start_head: "sha-third", head: "sha-fourth")) == :awaiting
    end

    test "waits as it is when it is asked again about the same run" do
      assert finish_remote_run!("In Progress", @no_pr) == :awaiting
      assert FinishedRun.redecide_awaiting(github: ProgressGitHub) == :ok
      assert [_one] = TicketEvents.query("issue-progress", types: ["run.awaiting"])
      assert Questions.open({:ticket, "default", "issue-progress"}) == []
    end

    test "for one closed on an older head owes another, and for one closed on this head owes none" do
      for {closed_head, owes} <- [{"sha-closed", "pull_request"}, {"sha-new", nil}] do
        RunStore.delete_ticket_state("issue-progress")
        :ok = TicketPullRequest.record_created("default", "issue-progress", @pr_url, "auto/TP-337")
        :ok = TicketPullRequest.mark_finished("default", @pr_url, "closed")
        pr_head(closed_head)

        assert finish_remote_run!("In Progress", @no_pr) == :awaiting
        {"run.awaiting", payload} = remote_decision()
        assert Map.get(payload, :owes) == owes
      end

      # A closed one GitHub cannot read is left to GitHub's next report.
      RunStore.delete_ticket_state("issue-progress")
      Application.put_env(:symphony_elixir, :progress_pr_head_result, {:error, :gh_unavailable})
      assert finish_remote_run!("In Progress", @no_pr) == :awaiting
      assert {"run.awaiting", %{ends_on: "github"}} = remote_decision()
    end
  end

  describe "a run's wait" do
    # A run whose head GitHub's branch does not have, of a ticket with no PR, waits on GitHub.
    defp finish_awaiting!(opts \\ []) do
      assert finish_remote_run!("In Progress", [start_head: "sha-old", head: "sha-new", pushed_head: "sha-old", pr_url: nil] ++ opts) == :awaiting
      [finished] = FinishedRun.awaiting()
      finished
    end

    test "is recorded once while what it waits on stays the same, and again when it changes" do
      finished = finish_awaiting!()
      assert %{reason: "The ticket has no open pull request", head: "sha-new", since: %DateTime{}} = finished

      assert FinishedRun.decide(finished, github: ProgressGitHub) == :awaiting
      assert "issue-progress" |> TicketEvents.query(types: ["run.awaiting"]) |> length() == 1

      assert FinishedRun.decide(%{finished | reason: "CI runs on the run's head"}, github: ProgressGitHub) == :awaiting
      assert "issue-progress" |> TicketEvents.query(types: ["run.awaiting"]) |> length() == 2
      # The bound runs from the first wait, not the newest.
      assert FinishedRun.awaiting_of("issue-progress").since == finished.since
    end

    test "past its bound parks the run with a question that says what it waited on" do
      finished = finish_awaiting!()

      capture_log(fn -> assert FinishedRun.decide(finished, github: ProgressGitHub, wait_bound_ms: 0) == :decided end)

      assert [%{title: "TP-337 is paused in In Progress: its run's end waited on GitHub for an hour"}] = Questions.open({:ticket, "default", "issue-progress"})
      assert_received {:memory_tracker_comment, "issue-progress", note}
      assert note =~ "its run's end waited on GitHub for an hour and nothing was decided (The ticket has no open pull request)."
      assert FinishedRun.awaiting() == []
    end

    test "on CI past its bound parks the run as well" do
      pr_head("sha-new", @pending_checks)
      assert finish_remote_run!("CI Fix", start_head: "sha-new") == :awaiting
      [finished] = FinishedRun.awaiting()

      capture_log(fn -> assert FinishedRun.decide(finished, github: ProgressGitHub, wait_bound_ms: 0) == :decided end)

      assert [%{title: "TP-337 is paused in CI Fix: its run's end waited on GitHub for an hour"}] = Questions.open({:ticket, "default", "issue-progress"})
    end

    test "that passed its bound while Symphony was stopped is parked at startup" do
      finish_awaiting!()

      capture_log(fn -> FinishedRun.redecide_awaiting(github: ProgressGitHub, now: fn -> DateTime.add(DateTime.utc_now(), 2, :hour) end) end)

      assert [%{title: "TP-337 is paused in In Progress: its run's end waited on GitHub for an hour"}] = Questions.open({:ticket, "default", "issue-progress"})
    end

    test "is decided again once its bound is due, once however often startup decides it" do
      opts = [github: ProgressGitHub, wait_bound_ms: 300]
      finish_awaiting!(runner_opts: opts)

      capture_log(fn ->
        FinishedRun.redecide_awaiting(opts)
        FinishedRun.redecide_awaiting(opts)
        assert_receive {:memory_tracker_comment, "issue-progress", "Symphony parked this issue" <> _rest}, 5_000
        refute_receive {:memory_tracker_comment, "issue-progress", _second}, 500
      end)
    end

    # Each move as the control API makes it, so the events it writes are the real ones (SY-46).
    for {move, input} <- [
          {:move, %{to: "Code Review"}},
          {:backlog, %{}},
          {:cancel, %{}},
          {:restart, %{reason: "The approach is wrong"}}
        ] do
      test "ends at a person's #{move}: neither the gate nor the bound holds the ticket where it went" do
        finished = finish_awaiting!(runner_opts: [wait_bound_ms: 400])
        assert {_reason, :host_run_awaiting} = HostRunHold.reason("issue-progress")

        capture_log(fn -> assert {:ok, _moved} = DirectorMoves.move(unquote(move), "TP-337", unquote(Macro.escape(input)), move_opts()) end)

        assert_over(finished)
      end
    end

    for {type, payload, state} <- [
          {"ticket.moved", %{from: "In Progress", to: "Code Review"}, "Code Review"},
          {"person.action", %{action: "move", move: "backlog", from: "In Progress", to: "Backlog"}, "Backlog"},
          {"phase.entered", %{signal: "decision returned", from: "In Progress", to: "Rework"}, "Rework"}
        ] do
      test "of a run whose ticket a person moved to #{state} while it worked never starts to hold it" do
        run_id = "run-moved-under"
        sent = %{run_id: run_id, host_id: "hst_1", kind: "implementation"}
        {:ok, _event} = TicketEvents.record("default", "issue-progress", "run.dispatched", sent, run_id: run_id, phase: "In Progress")
        actor = if unquote(type) == "phase.entered", do: :machine, else: %{kind: :person, name: "Director"}
        record_event!(unquote(type), unquote(Macro.escape(payload)), actor)

        # Its end is still decided, as the run worked to its end.
        ended = [start_head: "sha-old", head: "sha-new", pr_url: nil, run_id: run_id, runner_opts: [wait_bound_ms: 200]]
        assert finish_remote_run!(unquote(state), ended) == :awaiting

        assert HostRunHold.reason("issue-progress") == nil
        refute_receive {:memory_tracker_comment, "issue-progress", _note}, 600
      end
    end

    test "goes on through an Unblock in its phase and the move that sent the run, recorded late: its handoff is made once GitHub reports" do
      run_id = "run-unblocked"
      sent = %{run_id: run_id, host_id: "hst_1", kind: "implementation"}
      {:ok, _event} = TicketEvents.record("default", "issue-progress", "run.dispatched", sent, run_id: run_id, phase: "In Progress")
      director = %{kind: :person, name: "Director"}
      record_event!("person.action", %{action: "restart", from: "Rework", to: "In Progress"}, director)
      record_event!("person.action", %{action: "unblock", from: "In Progress", to: "In Progress"}, director)

      pr_head("sha-old")
      assert finish_remote_run!("In Progress", start_head: "sha-old", head: "sha-new", handoff: "sha-new", run_id: run_id) == :awaiting
      :ok = Pauses.stop({:ticket, "default", "issue-progress"}, DateTime.utc_now())
      capture_log(fn -> assert {:ok, %{moved: false}} = DirectorMoves.move(:unblock, "TP-337", %{}, move_opts()) end)
      assert {_reason, :host_run_awaiting} = HostRunHold.reason("issue-progress")

      pr_head("sha-new")
      assert FinishedRun.redecide_reported(%{head: "sha-new", pr_urls: []}, github: ProgressGitHub) == :ok
      assert_received {:memory_tracker_state_update, "issue-progress", "Code Review"}
    end

    test "ends when the ticket enters a phase by a rule, or a person starts its next run on this Mac" do
      finish_awaiting!()
      record_event!("phase.entered", %{from: "In Progress", to: "CI Fix"}, :machine)
      assert FinishedRun.awaiting() == []

      finish_awaiting!()
      record_event!("run.started_by_person", %{by: "director"}, %{kind: :person, name: "Director"})
      assert FinishedRun.awaiting() == []
    end

    test "ends its bound when a newer run of the ticket took over" do
      finish_awaiting!(runner_opts: [wait_bound_ms: 200])
      newer_run!()

      refute_receive {:memory_tracker_comment, "issue-progress", _note}, 600
    end
  end

  defp assert_over(finished) do
    assert HostRunHold.reason("issue-progress") == nil
    assert FinishedRun.decide(finished, github: ProgressGitHub, wait_bound_ms: 0) == :skipped
    refute_receive {:memory_tracker_comment, "issue-progress", "Symphony paused" <> _note}, 700
    refute Enum.any?(Questions.open({:ticket, "default", "issue-progress"}), &(&1.title =~ "waited on GitHub"))
  end

  defp move_opts, do: [server: start_supervised!({DirectorMoves, name: :finished_run_moves}), orchestrator: start_supervised!(MoveOrchestrator), github: MoveGitHub, workspace: MoveWorkspace]

  defp record_event!(type, payload, actor), do: {:ok, _event} = TicketEvents.record("default", "issue-progress", type, payload, actor: actor)

  defp newer_run! do
    payload = %{run_id: "run-newer", host_id: "hst_1", kind: "implementation"}
    {:ok, _event} = TicketEvents.record("default", "issue-progress", "run.dispatched", payload, run_id: "run-newer")
  end

  describe "a decision Linear refuses" do
    defp linear_wait_opts do
      parent = self()
      [linear_retry_opts: [now_ms_fun: fn -> @now_ms end, sleep_fun: &send(parent, {:linear_wait_slept, &1})]]
    end

    test "on its move is made: the record keeps the move, and the run is decided without waiting" do
      pr_head("sha-rework")
      Application.put_env(:symphony_elixir, :memory_tracker_update_issue_state_result, [@rate_limited])

      opts = [start_head: "sha-old", head: "sha-rework", handoff: "sha-rework", runner_opts: linear_wait_opts()]
      capture_log(fn -> assert finish_remote_run!("Rework", opts) == :decided end)

      refute_received {:linear_wait_slept, _ms}
      assert %{phase: "Code Review", pending_projection: [%{type: :phase}]} = RunStore.get_ticket_state("issue-progress")
    end

    test "on the note of its return to Merging is deferred owing no note, then decided again" do
      pr_head("sha-same", @green_checks)
      :ok = put_pending_ci_failure(approved: true)
      Application.put_env(:symphony_elixir, :memory_tracker_create_comment_result, [@rate_limited])
      parent = self()
      sleep_fun = &send(parent, {:linear_wait_slept, &1})
      runner_opts = [linear_retry_opts: [max_wait_ms: 0, now_ms_fun: fn -> @now_ms end, sleep_fun: sleep_fun]]

      capture_log(fn ->
        assert finish_remote_run!("In Progress", start_head: "sha-same", handoff: "sha-same", runner_opts: runner_opts) == :awaiting
        assert_receive {:linear_wait_slept, 30_000}, 5_000
        eventually(fn -> match?({"run.decided", _payload}, remote_decision()) end)
      end)

      assert [%{payload: %{ends_on: "linear"} = deferred}] = TicketEvents.query("issue-progress", types: ["run.awaiting"])
      refute Map.has_key?(deferred, :owed_note)
    end

    test "waits a rate limit out on its park's note, then parks" do
      Application.put_env(:symphony_elixir, :memory_tracker_create_comment_result, [@rate_limited])

      opts = [start_head: "sha-same", pr_url: nil, runner_opts: linear_wait_opts()]
      capture_log(fn -> assert finish_remote_run!("In Progress", opts) == :decided end)

      assert_received {:linear_wait_slept, 30_000}
      assert_received {:memory_tracker_comment, "issue-progress", "Symphony parked this issue where it is" <> _rest}
    end

    test "still rate-limited when its wait runs out is deferred until the limit resets, then decided" do
      Application.put_env(:symphony_elixir, :memory_tracker_create_comment_result, [@rate_limited])
      parent = self()
      sleep = &send(parent, {:linear_wait_slept, &1})
      runner_opts = [linear_retry_opts: [max_wait_ms: 0, now_ms_fun: fn -> @now_ms end, sleep_fun: sleep]]

      capture_log(fn ->
        assert finish_remote_run!("In Progress", start_head: "sha-same", pr_url: nil, runner_opts: runner_opts) == :awaiting
        assert_receive {:linear_wait_slept, 30_000}, 5_000
        eventually(fn -> match?({"run.decided", %{result: "decided"}}, remote_decision()) end)
      end)

      assert [%{payload: %{reason: "Linear's rate limit holds the decision until it resets", ends_on: "linear", owed_note: owed}}] =
               TicketEvents.query("issue-progress", types: ["run.awaiting"])

      # The park the first decision made holds the ticket; the second posts the note it owes, once.
      assert [%{title: "TP-337 is paused in In Progress: its run changed nothing"}] = Questions.open({:ticket, "default", "issue-progress"})
      assert owed =~ "Symphony parked this issue where it is, in In Progress"
      assert_received {:memory_tracker_comment, "issue-progress", ^owed}
      refute_received {:memory_tracker_comment, "issue-progress", _again}
    end

    test "whose owed park note Linear refuses again waits again for the same note" do
      Application.put_env(:symphony_elixir, :memory_tracker_create_comment_result, [@rate_limited, @rate_limited])
      parent = self()
      sleep = &send(parent, {:linear_wait_slept, &1})
      runner_opts = [linear_retry_opts: [max_wait_ms: 0, now_ms_fun: fn -> @now_ms end, sleep_fun: sleep]]

      capture_log(fn ->
        assert finish_remote_run!("In Progress", start_head: "sha-same", pr_url: nil, runner_opts: runner_opts) == :awaiting
        eventually(fn -> match?({"run.decided", %{result: "decided"}}, remote_decision()) end)
      end)

      # The same wait is recorded once: the second refusal keeps it, note and all.
      assert [%{payload: %{owed_note: "Symphony parked this issue where it is" <> _rest = owed}}] = TicketEvents.query("issue-progress", types: ["run.awaiting"])
      assert_received {:linear_wait_slept, 30_000}
      assert_received {:linear_wait_slept, 30_000}
      assert_received {:memory_tracker_comment, "issue-progress", ^owed}
      refute_received {:memory_tracker_comment, "issue-progress", _again}
    end

    test "with no reset is deferred a minute, and not decided again once another run took over" do
      unavailable = {:error, {:linear_api_status, 503, "down"}}
      Application.put_env(:symphony_elixir, :memory_tracker_create_comment_result, [unavailable])
      parent = self()

      sleep = fn ms ->
        newer_run!()
        send(parent, {:linear_wait_slept, ms})
      end

      runner_opts = [linear_retry_opts: [max_wait_ms: 0, sleep_fun: sleep]]

      capture_log(fn ->
        assert finish_remote_run!("In Progress", start_head: "sha-same", pr_url: nil, runner_opts: runner_opts) == :awaiting
        assert_receive {:linear_wait_slept, 60_000}, 5_000
        Process.sleep(200)
      end)

      assert {"run.awaiting", %{reason: "Linear did not answer; the decision is made again in a minute"}} = remote_decision()
    end
  end

  describe "a decision that raises" do
    test "is recorded failed with what it raised" do
      pr_head("sha-new")

      opts = [start_head: "sha-old", head: "sha-new", runner_opts: [head_sync: :not_a_list]]
      capture_log(fn -> assert finish_remote_run!("In Progress", opts) == :failed end)

      assert {"run.decided", %{result: "failed", error: error}} = remote_decision()
      assert error == "Symphony could not decide what comes after the run. Symphony hit an error in its own code; its log has the details."
    end
  end

  describe "a decision made" do
    test "dispatches the ticket's next run at once" do
      if Process.whereis(SymphonyElixir.Orchestrator) == nil do
        Process.register(self(), SymphonyElixir.Orchestrator)
        pr_head("sha-new")

        assert finish_remote_run!("In Progress", start_head: "sha-old", head: "sha-new") == :decided
        assert_received {:"$gen_cast", {:request_refresh, "default", :now}}
      end
    end

    test "to wait for the ticket's next run dispatches it at once, and one to wait for GitHub does not" do
      if Process.whereis(SymphonyElixir.Orchestrator) == nil do
        Process.register(self(), SymphonyElixir.Orchestrator)

        assert finish_remote_run!("In Progress", start_head: "sha-old", head: "sha-new", pushed_head: "sha-old", pr_url: nil) == :awaiting
        refute_received {:"$gen_cast", {:request_refresh, "default", :now}}

        assert finish_remote_run!("In Progress", start_head: "sha-old", head: "sha-new", pr_url: nil) == :awaiting
        assert_received {:"$gen_cast", {:request_refresh, "default", :now}}

        # SY-83: nor does one whose push was refused or failed wait for GitHub.
        left = [start_head: "sha-old", head: "sha-new", pushed_head: "sha-old", unpushed_commits: 1, pr_url: nil]
        assert finish_remote_run!("In Progress", left) == :awaiting
        assert_received {:"$gen_cast", {:request_refresh, "default", :now}}
      end
    end

    test "of a passed run completes the review comments it answered as its end arrives, so they hold nothing" do
      put_pending_review()
      pr_head("sha-new")

      assert finish_remote_run!("Rework", start_head: "sha-old", head: "sha-new", at_run_end: true) == :decided

      assert [%{pending_reviewer_comments: [], last_addressed_comment_id: "comment-337"}] = RunStore.list_pr_reviews("default")
      assert_received {:memory_tracker_state_update, "issue-progress", "Code Review"}
      assert {"run.decided", %{result: "decided"}} = remote_decision()
    end

    test "of a passed run whose review comments can't be completed logs so" do
      spec = %{ticket: %{repo_key: "default", issue_id: "issue-none"}, steps: []}

      log =
        capture_log(fn ->
          run_store_table_unreadable(:symphony_run_store_pr_reviews, fn ->
            :ok = FinishedRun.start("run-comments", spec, %{outcome: "passed"})
            Process.sleep(500)
          end)
        end)

      assert log =~ "Ticket issue-none's review comments were not completed at the end of run run-comments"
    end

    test "that could not start its task logs so, and tells the run's waiting task its end could not be decided" do
      spec = %{ticket: %{repo_key: "default", issue_id: "issue-progress"}, steps: [%{id: "handoff"}]}
      {:ok, _owner} = Registry.register(HostRun, "run-no-task", nil)

      log = capture_log(fn -> assert FinishedRun.start("run-no-task", spec, %{outcome: "passed"}, task_supervisor: :no_such_supervisor) == :ok end)

      assert log =~ "A remote run's decision could not be started"
      assert_received {HostRun, "run-no-task", {:failed, "The decision on the run's end could not start: " <> _why}}
    end

    test "that raises tells the run's waiting task its end could not be decided, so the ticket is not held running" do
      # A QA run whose verdict's apply raises: Linear's read of the ticket raised rather than answered.
      spec = %{kind: "qa", ticket: %{repo_key: "default", issue_id: "issue-progress"}, qa: %{epic_review: false}}
      {:ok, _owner} = Registry.register(HostRun, "run-raises", nil)
      raising = fn _issue_id -> raise "Linear answered 500" end

      log =
        capture_log(fn ->
          assert FinishedRun.start("run-raises", spec, %{outcome: "passed"}, fetch_issue: raising) == :ok
          assert_receive {HostRun, "run-raises", {:failed, "The decision on the run's end failed: " <> error}}, 2_000
          assert error =~ "Linear answered 500"
        end)

      assert log =~ "The decision on the end of run run-raises failed"
    end
  end

  describe "the orchestrator's task waiting on the run" do
    # Waits on `run_id` as the run's task does (`SymphonyElixir.RemoteRuns.HostRun`).
    defp wait_on(run_id) do
      {:ok, _owner} = Registry.register(HostRun, run_id, nil)
      run_id
    end

    test "is told the run's end as Symphony decided it" do
      pr_head("sha-new")
      run_id = wait_on("run-told-decided")
      assert finish_remote_run!("In Progress", start_head: "sha-old", head: "sha-new", run_id: run_id) == :decided
      assert_received {HostRun, ^run_id, :decided}

      next_run()
      pr_head("sha-old")
      run_id = wait_on("run-told-awaiting")
      assert finish_remote_run!("In Progress", start_head: "sha-old", head: "sha-awaited", run_id: run_id) == :awaiting
      assert_received {HostRun, ^run_id, {:awaiting, "sha-awaited", reason}}
      assert is_binary(reason)
    end

    test "is told a decision that failed" do
      pr_head("sha-new")
      Application.put_env(:symphony_elixir, :memory_tracker_update_issue_state_result, {:error, :state_not_found})
      run_id = wait_on("run-told-failed")

      capture_log(fn -> assert finish_remote_run!("In Progress", start_head: "sha-old", head: "sha-new", run_id: run_id) == :failed end)

      assert_received {HostRun, ^run_id, {:failed, error}}
      assert error == "Symphony could not decide what comes after the run. Symphony could not move the ticket to its next state."
    end

    test "is told a run that did not pass, and a run decided before" do
      run_id = wait_on("run-told-stopped")
      assert finish_remote_run!("In Progress", start_head: "sha-old", outcome: "stopped", run_id: run_id) == :skipped
      assert_received {HostRun, ^run_id, {:ended, "stopped", nil}}

      pr_head("sha-new")
      run_id = wait_on("run-told-twice")
      assert finish_remote_run!("In Progress", start_head: "sha-old", head: "sha-new", run_id: run_id) == :decided
      assert_received {HostRun, ^run_id, :decided}
      run_finished = "issue-progress" |> TicketEvents.query(types: ["run.finished"]) |> List.last()
      finished = %{run_id: run_id, repo_key: "default", issue_id: "issue-progress", handed_off: true, payload: run_finished.payload}

      assert FinishedRun.decide(finished) == :skipped
      assert_received {HostRun, ^run_id, :skipped}
    end
  end

  describe "a decision the store can't back" do
    test "a run decided once is not decided again" do
      pr_head("sha-new")
      assert finish_remote_run!("In Progress", start_head: "sha-old", head: "sha-new") == :decided
      {"run.decided", %{run_id: run_id}} = remote_decision()
      run_finished = "issue-progress" |> TicketEvents.query(types: ["run.finished"]) |> List.last()

      finished = %{run_id: run_id, repo_key: "default", issue_id: "issue-progress", handed_off: true, payload: run_finished.payload}

      assert FinishedRun.decide(finished) == :skipped
    end

    test "a ticket whose run events can't be read is not decided: its waiting task is told it failed" do
      finished = %{run_id: "run-none", repo_key: "default", issue_id: "issue-none", handed_off: true, payload: %{outcome: "passed"}}
      {:ok, _owner} = Registry.register(HostRun, "run-none", nil)

      log = capture_log(fn -> assert run_store_table_unreadable(:symphony_run_store_ticket_events, fn -> FinishedRun.decide(finished) end) == :skipped end)

      assert log =~ "The end of run run-none of ticket issue-none was not decided: its events could not be read"
      assert_received {HostRun, "run-none", {:failed, "The ticket's run events could not be read"}}
    end

    test "a ticket with no record is decided failed" do
      finished = %{run_id: "run-none", repo_key: "default", issue_id: "issue-none", handed_off: true, payload: %{outcome: "passed"}}

      log = capture_log(fn -> assert FinishedRun.decide(finished) == :failed end)

      assert log =~ "could not decide the end of run run-none"
    end

    test "a decision whose record is refused is logged" do
      finished = %{run_id: "run-refused", repo_key: "", issue_id: "issue-none", handed_off: true, payload: %{outcome: "passed"}}

      log = capture_log(fn -> assert FinishedRun.decide(finished) == :failed end)

      assert log =~ "The decision on run run-refused was not recorded (run.decided)"
    end

    test "with the tickets unreadable, no run is waiting" do
      read_awaiting = fn -> run_store_table_unreadable(:symphony_run_store_ticket_index, &FinishedRun.awaiting/0) end
      log = capture_log(fn -> assert read_awaiting.() == [] end)

      assert log =~ "The runs waiting on GitHub could not be read"
    end
  end

  describe "a CI Fix run with checks running on the head it started on (TP-1175)" do
    test "ends in a wait on CI: no hold, no move" do
      pending = [%{name: "macos-e2e", status: "QUEUED", conclusion: nil, url: "https://ci/1"}, %{name: "specs", status: "COMPLETED", conclusion: "SUCCESS"}]
      :ok = put_pending_ci_failure(approved: false)
      pr_head("sha-same", pending)

      capture_log(fn -> assert finish_remote_run!("CI Fix", start_head: "sha-same", repos: designed_repos()) == :awaiting end)

      assert {"run.awaiting", %{reason: "CI runs on the run's head", head: "sha-same"}} = remote_decision()
      refute_received {:memory_tracker_state_update, _issue_id, _state}
      assert {:ok, nil} = Pauses.get({:ticket, "default", "issue-progress"})
      assert Questions.open({:ticket, "default", "issue-progress"}) == []
    end
  end

  describe "a CI Fix run sent for tests that failed for the first time, with no rerun before it" do
    test "that changed nothing is decided without a park or a question: the check's rerun is next, whether its workflow run still goes or not" do
      for checks <- [@red_checks, [%{name: "e2e", status: "IN_PROGRESS", conclusion: nil} | @red_checks]] do
        SymphonyElixir.PrWatchSupport.put_watch!("default", "issue-progress",
          phase: :ci_fix,
          head_sha: "sha-same",
          facts: %{ci: :red, new_test_failure: true},
          ci_failure: %{commit_sha: "sha-same", failed_checks: [], log_excerpt: "", approved: false}
        )

        pr_head("sha-same", checks)
        log = capture_log(fn -> assert finish_remote_run!("CI Fix", start_head: "sha-same", repos: designed_repos()) == :decided end)

        assert log =~ "which changed nothing; the PR watcher reruns the failed check on sha-same"
        refute_received {:memory_tracker_state_update, _issue_id, _state}
        assert {:ok, nil} = Pauses.get({:ticket, "default", "issue-progress"})
        assert Questions.open({:ticket, "default", "issue-progress"}) == []
      end
    end
  end

  describe "a CI Fix run whose work was taking the base branch in (TP-1587)" do
    test "ends in a wait on CI for its head: no park, no question" do
      :ok = put_pending_ci_failure(approved: false)
      pr_head("sha-merged")

      facts = [start_head: "sha-start", head: "sha-merged", took_base: true, repos: designed_repos()]
      log = capture_log(fn -> assert finish_remote_run!("CI Fix", facts) == :awaiting end)

      assert log =~ "its work took the base branch in, waiting for CI on its head sha-merged"
      assert {"run.awaiting", %{reason: "CI runs on the run's head", head: "sha-merged"}} = remote_decision()
      refute_received {:memory_tracker_state_update, _issue_id, _state}
      assert {:ok, nil} = Pauses.get({:ticket, "default", "issue-progress"})
    end

    test "a run with work of its own is left to GitHub, and one whose head never moved is parked" do
      :ok = put_pending_ci_failure(approved: false)
      pr_head("sha-merged")

      facts = [start_head: "sha-start", head: "sha-merged", repos: designed_repos()]
      capture_log(fn -> assert finish_remote_run!("CI Fix", facts) == :awaiting end)
      refute_received {:memory_tracker_comment, "issue-progress", "Symphony parked this issue" <> _note}

      capture_log(fn -> assert finish_remote_run!("CI Fix", start_head: "sha-merged", repos: designed_repos()) == :decided end)
      assert_received {:memory_tracker_comment, "issue-progress", "Symphony parked this issue where it is" <> _note}
    end

    test "SY-83: a head with commits no remote has waits for nothing on GitHub: the ticket's next run goes at once" do
      :ok = put_pending_ci_failure(approved: false)
      pr_head("sha-merged")

      facts = [start_head: "sha-start", head: "sha-merged", took_base: true, unpushed_commits: 1, pushed_head: "sha-start"]
      capture_log(fn -> assert finish_remote_run!("CI Fix", [repos: designed_repos()] ++ facts) == :awaiting end)

      reason = "The run left commits that are not on GitHub, which only the ticket's next run can push"
      assert {"run.awaiting", %{reason: ^reason, ends_on: "next_run"}} = remote_decision()
      assert HostRunHold.reason("issue-progress") == nil
    end
  end

  describe "a run whose pushed head GitHub has not attached to its PR yet (TP-1422)" do
    @stale_red {:ok, %{commit_sha: "sha-dirty", head_ref_name: "auto/TP-337", base_ref_name: "main", checks: @red_checks}}
    @picked_up {:ok, %{commit_sha: "sha-fixed", head_ref_name: "auto/TP-337", base_ref_name: "main", checks: @pending_checks}}

    setup do
      :ok = put_pending_conflict()
    end

    test "waits for GitHub instead of parking while the PR head lags the branch it pushed, and hands off once GitHub picks it up" do
      Application.put_env(:symphony_elixir, :progress_pr_head_result, @stale_red)

      log = capture_log(fn -> assert finish_remote_run!("In Progress", start_head: "sha-dirty", head: "sha-fixed", handoff: "sha-fixed") == :awaiting end)

      refute_received {:memory_tracker_state_update, "issue-progress", _state}
      refute log =~ "Parking"

      Application.put_env(:symphony_elixir, :progress_pr_head_result, @picked_up)
      log = capture_log(fn -> FinishedRun.redecide_reported(%{head: "sha-fixed", pr_urls: []}, github: ProgressGitHub) end)

      assert_received {:memory_tracker_state_update, "issue-progress", "Code Review"}
      assert log =~ "CI is running on issue_id=issue-progress issue_identifier=TP-337's pushed head sha-fixed on its PR; moving to Code Review"
    end

    test "a run that changed nothing on a head GitHub lags behind waits for it, saying so" do
      Application.put_env(:symphony_elixir, :progress_pr_head_result, @stale_red)

      log = capture_log(fn -> assert finish_remote_run!("In Progress", start_head: "sha-fixed", handed_off: false) == :awaiting end)

      assert log =~ "Not parking issue_id=issue-progress issue_identifier=TP-337; waiting for GitHub to pick up its pushed head sha-fixed on its PR"
      notes = "issue-progress" |> TicketEvents.query(types: ["note"]) |> Enum.map(& &1.payload.text)
      assert ["Waiting for GitHub to pick up sha-fixe: the branch is at it, but PR #337 still shows sha-dirt"] = Enum.filter(notes, &(&1 =~ "GitHub"))
    end

    test "still parks when the branch is not at the run's head either: the PR is right, the head is not pushed" do
      Application.put_env(:symphony_elixir, :progress_pr_head_result, @stale_red)

      facts = [start_head: "sha-fixed", pushed_head: "sha-dirty", handed_off: false]
      capture_log(fn -> assert finish_remote_run!("In Progress", facts) == :decided end)

      refute_received {:memory_tracker_state_update, "issue-progress", _state}
      assert_received {:memory_tracker_comment, "issue-progress", "Symphony parked this issue where it is" <> _note}
    end
  end

  describe "a CI-fix run that pushes nothing" do
    test "on an approved PR goes back to Merging once CI on its head is green" do
      :ok = put_pending_ci_failure(approved: true)
      pr_head("sha-same", @green_checks)

      log = capture_log(fn -> assert finish_remote_run!("In Progress", start_head: "sha-same") == :decided end)

      assert_received {:memory_tracker_state_update, "issue-progress", "Merging"}
      assert_received {:memory_tracker_comment, "issue-progress", "Symphony moved this issue back to Merging: " <> note}
      assert note =~ "CI on the PR head `sha-same` is green, so the approval still covers the PR and auto-merge turns back on"
      refute log =~ "Parking"
      assert_signal("handoff", %{to: "Merging", kind: :ci_fix, head: "sha-same", move: true})
    end

    test "on a PR that was not approved, or whose head is not the commit that failed, goes to the post-PR state once CI on its head is green" do
      for failure <- [[approved: false], [approved: true, commit_sha: "sha-red"]] do
        :ok = put_pending_ci_failure(failure)
        pr_head("sha-same", @green_checks)

        log = capture_log(fn -> assert finish_remote_run!("In Progress", start_head: "sha-same", handoff: "sha-same") == :decided end)

        assert_received {:memory_tracker_state_update, "issue-progress", "Code Review"}
        refute_received {:memory_tracker_comment, "issue-progress", "Symphony moved" <> _note}
        assert log =~ "CI is green on issue_id=issue-progress issue_identifier=TP-337's PR head sha-same after a CI fix run with no new commit; moving to Code Review"
      end
    end

    test "waits while CI on its head runs, then goes back to Merging once it is green" do
      :ok = put_pending_ci_failure(approved: true)
      pr_head("sha-same", @pending_checks)

      log = capture_log(fn -> assert finish_remote_run!("In Progress", start_head: "sha-same") == :awaiting end)
      assert log =~ "Not parking issue_id=issue-progress issue_identifier=TP-337; waiting for CI on its pushed head sha-same"
      assert {"run.awaiting", %{reason: "CI runs on the run's head", ends_on: "github"}} = remote_decision()

      # A check that failed for Symphony's own runner is no failure of the fix: it has to run again.
      :ok = PrWatchSupport.put_broken_job!(1, 2, "sha-same")
      broken = %{name: "images", status: "COMPLETED", conclusion: "FAILURE", job_id: 1, run_id: nil}
      status = %{commit_sha: "sha-same", pr_url: @pr_url, checks: @green_checks ++ [broken]}
      Application.put_env(:symphony_elixir, :progress_pr_head_result, {:ok, status})
      capture_log(fn -> FinishedRun.redecide_reported(%{head: "sha-same", pr_urls: []}, github: ProgressGitHub) end)
      assert {"run.awaiting", %{reason: "A check failed on the run's head for its runner, not for the code, and has to run again"}} = remote_decision()

      pr_head("sha-same", @green_checks)
      capture_log(fn -> FinishedRun.redecide_reported(%{head: "sha-same", pr_urls: []}, github: ProgressGitHub) end)

      assert_received {:memory_tracker_state_update, "issue-progress", "Merging"}
    end

    test "is still parked when the check on its head is still red, has no checks or is not the PR head" do
      for {sha, checks} <- [{"sha-same", @red_checks}, {"sha-same", []}, {"sha-other", @green_checks}] do
        :ok = put_pending_ci_failure(approved: true)
        pr_head(sha, checks)
        lift_pause()

        capture_log(fn -> finish_remote_run!("In Progress", start_head: "sha-same", pushed_head: if(sha == "sha-other", do: "sha-other", else: "sha-same")) end)

        assert_received {:memory_tracker_comment, "issue-progress", "Symphony parked this issue where it is" <> _note}
        refute_received {:memory_tracker_state_update, "issue-progress", _state}
      end
    end

    test "in Rework after a CI failure moves to Code Review on a green or running head, without a question" do
      for checks <- [@green_checks, @pending_checks] do
        :ok = put_pending_ci_failure(approved: false)
        pr_head("sha-same", checks)

        assert finish_remote_run!("Rework", start_head: "sha-same") == :decided

        assert_received {:memory_tracker_state_update, "issue-progress", "Code Review"}
        assert Questions.open({:ticket, "default", "issue-progress"}) == []
        assert_handoff_recorded("sha-same", "pushed_pr_head")
        assert RunStore.get_rework_base("default", "issue-progress") == nil
      end
    end

    test "in Rework with unresolved reviewer comments keeps the no-progress guard on a green head" do
      :ok = put_pending_ci_failure(approved: false)
      put_pending_review()
      pr_head("sha-same", @green_checks)

      capture_log(fn -> finish_remote_run!("Rework", start_head: "sha-same") end)

      refute_received {:memory_tracker_state_update, "issue-progress", "Code Review"}
      assert [%{title: "TP-337 is paused in Rework: " <> _why}] = Questions.open({:ticket, "default", "issue-progress"})
    end

    test "records the run's decision failed when its move back to Merging or to the post-PR state fails" do
      pr_head("sha-same", @green_checks)
      Application.put_env(:symphony_elixir, :memory_tracker_update_issue_state_result, {:error, :state_not_found})

      for approved <- [true, false] do
        :ok = put_pending_ci_failure(approved: approved)
        capture_log(fn -> assert finish_remote_run!("In Progress", start_head: "sha-same", handoff: "sha-same") == :failed end)
        assert {"run.decided", %{result: "failed", error: error}} = remote_decision()
        assert error == "Symphony could not decide what comes after the run. Symphony could not move the ticket back after its CI fix."
      end
    end
  end

  describe "a CI Fix run that returns to its origin" do
    test "a repair returns to the origin it came from, clearing it" do
      for origin <- ["Code Review", "Merging"] do
        :ok = put_pending_ci_failure(approved: true)
        :ok = SymphonyElixir.CiFix.record_origin("default", "issue-progress", origin)
        pr_head("sha-same", @green_checks)

        capture_log(fn -> assert finish_remote_run!("CI Fix", start_head: "sha-same", repos: designed_repos()) == :decided end)

        assert_received {:memory_tracker_state_update, "issue-progress", ^origin}
        assert SymphonyElixir.CiFix.origin("issue-progress") == nil
      end
    end

    test "a repair that pushed a new head returns to its origin with the approval re-bound to it" do
      :ok = put_pending_ci_failure(approved: true)
      :ok = SymphonyElixir.CiFix.record_origin("default", "issue-progress", "Code Review")
      :ok = put_verdict("default", "issue-progress", "code_review", "sha-same", "approve")
      pr_head("sha-new", @green_checks)

      assert finish_remote_run!("CI Fix", start_head: "sha-same", head: "sha-new", repos: designed_repos()) == :decided

      assert_received {:memory_tracker_state_update, "issue-progress", "Code Review"}
      assert [%{head_sha: "sha-new", outcome: "approve"} | _] = Handoff.verdicts("default", "issue-progress", "code_review")
      assert_signal("ci fix return", %{to: "Code Review", kind: :ci_fix, head: "sha-new", move: true})
    end

    test "a repair from Merging that pushed a new head under a QA pass returns to QA, which decides whether the pass covers it" do
      :ok = put_pending_ci_failure(approved: true)
      :ok = SymphonyElixir.CiFix.record_origin("default", "issue-progress", "Merging")
      :ok = put_verdict("default", "issue-progress", "qa", "sha-same", "pass")
      pr_head("sha-new", @green_checks)

      assert finish_remote_run!("CI Fix", start_head: "sha-same", head: "sha-new", repos: designed_repos()) == :decided

      assert_received {:memory_tracker_state_update, "issue-progress", "QA"}
      assert [%{head_sha: "sha-same", outcome: "pass"}] = Handoff.verdicts("default", "issue-progress", "qa")
      assert_signal("ci fix return", %{to: "QA", kind: :ci_fix, head: "sha-new", move: true})
    end

    test "a repair that lost its origin goes to the post-PR state rather than guessing" do
      :ok = put_pending_ci_failure(approved: false)
      pr_head("sha-same", @green_checks)

      log = capture_log(fn -> finish_remote_run!("CI Fix", start_head: "sha-same", repos: designed_repos()) end)

      assert_received {:memory_tracker_state_update, "issue-progress", "Code Review"}
      assert log =~ "No CI Fix origin recorded for issue_id=issue-progress issue_identifier=TP-337"
    end

    test "a repair whose return move fails records the run's decision failed" do
      :ok = put_pending_ci_failure(approved: true)
      :ok = SymphonyElixir.CiFix.record_origin("default", "issue-progress", "Code Review")
      pr_head("sha-same", @green_checks)
      Application.put_env(:symphony_elixir, :memory_tracker_update_issue_state_result, {:error, :state_not_found})

      capture_log(fn -> assert finish_remote_run!("CI Fix", start_head: "sha-same", repos: designed_repos()) == :failed end)

      assert {"run.decided", %{result: "failed"}} = remote_decision()
      assert SymphonyElixir.CiFix.origin("issue-progress") == "Code Review"
    end

    test "a run with no CI failure or conflict on record that pushed nothing is parked on a green head" do
      pr_head("sha-same", @green_checks)

      capture_log(fn -> assert finish_remote_run!("CI Fix", start_head: "sha-same", repos: designed_repos()) == :decided end)

      assert idle_parked?()
      refute_received {:memory_tracker_state_update, "issue-progress", _state}
    end
  end

  describe "a merge-conflict run that pushes nothing" do
    test "on an approved PR goes back to Merging once it is mergeable and green" do
      :ok = put_pending_conflict(approved: true, head_sha: "sha-same")
      put_green_pr_head("MERGEABLE")

      capture_log(fn -> assert finish_remote_run!("In Progress", start_head: "sha-same") == :decided end)

      assert_received {:memory_tracker_state_update, "issue-progress", "Merging"}
      assert_received {:memory_tracker_comment, "issue-progress", "Symphony moved this issue back to Merging: " <> note}
      assert note =~ "the merge conflict run found nothing to resolve and pushed no commit"
    end

    test "goes to the post-PR state when the PR was not approved, or its head is not the one that conflicted" do
      for {approved, conflict_head} <- [{false, "sha-same"}, {true, "sha-dirty"}] do
        :ok = put_pending_conflict(approved: approved, head_sha: conflict_head)
        put_green_pr_head("MERGEABLE")

        capture_log(fn -> assert finish_remote_run!("In Progress", start_head: "sha-same", handoff: "sha-same") == :decided end)

        assert_received {:memory_tracker_state_update, "issue-progress", "Code Review"}
        refute_received {:memory_tracker_comment, "issue-progress", "Symphony moved" <> _note}
      end
    end

    test "is still parked while the PR conflicts or GitHub has not worked out whether it does, even with a CI failure pending too" do
      for {mergeable, ci_failure?} <- [{"CONFLICTING", false}, {"UNKNOWN", false}, {"CONFLICTING", true}] do
        :ok = put_pending_conflict(approved: true, head_sha: "sha-same")
        if ci_failure?, do: :ok = put_pending_ci_failure(approved: true)
        put_green_pr_head(mergeable)
        lift_pause()

        capture_log(fn -> finish_remote_run!("In Progress", start_head: "sha-same") end)

        assert_received {:memory_tracker_comment, "issue-progress", "Symphony parked this issue where it is" <> _note}
        refute_received {:memory_tracker_state_update, "issue-progress", _state}
      end
    end
  end

  describe "a fix run that pushed a commit and then waits on CI" do
    test "in Rework moves to Code Review while CI on its pushed head runs or once it is green" do
      for {checks, ci} <- [{@pending_checks, "running"}, {@green_checks, "green"}] do
        :ok = put_pending_ci_failure(approved: false)
        pr_head("sha-fixed", checks)

        log = capture_log(fn -> assert finish_remote_run!("Rework", start_head: "sha-same", head: "sha-fixed", handoff: "sha-fixed") == :decided end)

        assert_received {:memory_tracker_state_update, "issue-progress", "Code Review"}
        assert RunStore.get_rework_base("default", "issue-progress") == nil
        assert log =~ "CI is #{ci} on issue_id=issue-progress issue_identifier=TP-337's pushed head sha-fixed on its PR; moving to Code Review"
      end
    end

    test "in Rework moves on when an earlier run of the rework pushed the head" do
      :ok = put_pending_ci_failure(approved: false)
      :ok = RunStore.put_rework_base("default", "issue-progress", "sha-same")
      pr_head("sha-fixed", @green_checks)

      assert finish_remote_run!("Rework", start_head: "sha-fixed", handoff: "sha-fixed") == :decided

      assert_received {:memory_tracker_state_update, "issue-progress", "Code Review"}
    end

    test "outside Rework moves to Code Review through the pushed-head hand-off" do
      :ok = put_pending_ci_failure(approved: true)
      pr_head("sha-fixed", @pending_checks)

      assert finish_remote_run!("In Progress", start_head: "sha-same", head: "sha-fixed", handoff: "sha-fixed") == :decided

      assert_received {:memory_tracker_state_update, "issue-progress", "Code Review"}
    end

    test "is not moved when its pushed head is red" do
      for state <- ["Rework", "In Progress"] do
        :ok = put_pending_ci_failure(approved: false)
        pr_head("sha-fixed", @red_checks)

        capture_log(fn -> finish_remote_run!(state, start_head: "sha-same", head: "sha-fixed") end)

        refute_received {:memory_tracker_state_update, "issue-progress", _state}
      end
    end

    test "records the decision failed when its move to Code Review fails, keeping the rework base" do
      :ok = put_pending_ci_failure(approved: false)
      pr_head("sha-fixed", @green_checks)
      Application.put_env(:symphony_elixir, :memory_tracker_update_issue_state_result, {:error, :state_not_found})

      capture_log(fn -> assert finish_remote_run!("Rework", start_head: "sha-same", head: "sha-fixed") == :failed end)

      assert {"run.decided", %{error: error}} = remote_decision()
      assert error == "Symphony could not decide what comes after the run. Symphony could not move the ticket to Code Review."
      assert RunStore.get_rework_base("default", "issue-progress") == "sha-same"
    end
  end

  describe "a run on an issue whose PR is already open" do
    setup do
      :ok = put_pending_conflict()
    end

    test "moves to Code Review as soon as CI runs on the head it pushed" do
      pr_head("sha-fixed", @pending_checks)

      facts = [start_head: "sha-dirty", head: "sha-fixed", handoff: "sha-fixed", handed_off: false]
      log = capture_log(fn -> assert finish_remote_run!("In Progress", facts) == :decided end)

      assert_received {:memory_tracker_state_update, "issue-progress", "Code Review"}
      assert log =~ "CI is running on issue_id=issue-progress issue_identifier=TP-337's pushed head sha-fixed on its PR; moving to Code Review"
      refute log =~ "Parking"
      assert_signal("handoff", %{to: "Code Review", reason: "with CI running on its pushed head", head: "sha-fixed", move: true})
    end

    test "waits on GitHub for the checks of the head it pushed to show up, then moves to Code Review" do
      pr_head("sha-fixed")

      assert finish_remote_run!("In Progress", start_head: "sha-dirty", head: "sha-fixed", handoff: "sha-fixed", handed_off: false) == :awaiting
      refute_received {:memory_tracker_state_update, "issue-progress", _state}

      pr_head("sha-fixed", @pending_checks)
      capture_log(fn -> FinishedRun.redecide_reported(%{head: "sha-fixed", pr_urls: []}, github: ProgressGitHub) end)

      assert_received {:memory_tracker_state_update, "issue-progress", "Code Review"}
    end

    test "without the retired auto_review block moves to Code Review as soon as its pushed head is green" do
      pr_head("sha-fixed", @green_checks)
      facts = [start_head: "sha-dirty", head: "sha-fixed", handoff: "sha-fixed", handed_off: false, auto_review: nil]

      log = capture_log(fn -> assert finish_remote_run!("In Progress", facts) == :decided end)

      assert_received {:memory_tracker_state_update, "issue-progress", "Code Review"}
      assert log =~ "CI is green on issue_id=issue-progress issue_identifier=TP-337's pushed head sha-fixed on its PR; moving to Code Review"
    end

    test "hands off as CI running, not green, while a rerun of its pushed head's failed jobs is starting" do
      passed = [%{name: "backend-ci", status: "COMPLETED", conclusion: "SUCCESS", run_id: "987"}]
      ci_status = %{commit_sha: "sha-fixed", checks: passed, workflow_runs: [%{id: "987", status: "QUEUED", conclusion: nil}]}
      Application.put_env(:symphony_elixir, :progress_pr_head_result, {:ok, ci_status})
      facts = [start_head: "sha-dirty", head: "sha-fixed", handoff: "sha-fixed", handed_off: false, auto_review: nil]

      log = capture_log(fn -> assert finish_remote_run!("In Progress", facts) == :decided end)

      assert_received {:memory_tracker_state_update, "issue-progress", "Code Review"}
      assert log =~ "CI is running on issue_id=issue-progress issue_identifier=TP-337's pushed head sha-fixed on its PR; moving to Code Review"
      refute log =~ "CI is green"
    end

    test "is parked when it pushed nothing, and waits on GitHub, saying why, when its head is red, has no checks or is not the PR head" do
      capture_log(fn ->
        pr_head("sha-same", @green_checks)
        assert finish_remote_run!("In Progress", start_head: "sha-same", handed_off: false) == :decided
        assert idle_parked?()

        # A red head, a closed PR and a conflicting one end at the next run; the rest at GitHub's next report.
        for {pr_head_result, reason, ends_on} <- [
              {{:ok, %{commit_sha: "sha-fixed", checks: @red_checks}}, "CI failed on the run's head", "next_run"},
              {{:ok, %{commit_sha: "sha-fixed", checks: @red_checks, state: "CLOSED"}}, "The ticket's pull request is closed", "next_run"},
              {{:ok, %{commit_sha: "sha-fixed", checks: []}}, "No CI check has reported on the run's head yet", "github"},
              {{:ok, %{commit_sha: "sha-fixed", checks: [], mergeable: "CONFLICTING"}}, "The pull request conflicts with its base; CI does not run on it", "next_run"},
              {{:ok, %{commit_sha: "sha-dirty", checks: @green_checks}}, "GitHub has not attached the run's head to its pull request yet", "github"},
              {{:ok, %{commit_sha: "sha-dirty", checks: @pending_checks}}, "GitHub has not attached the run's head to its pull request yet", "github"},
              {{:error, :gh_unavailable}, "GitHub could not be read for the ticket's pull request", "github"}
            ] do
          lift_pause()
          Application.put_env(:symphony_elixir, :progress_pr_head_result, pr_head_result)

          assert finish_remote_run!("In Progress", start_head: "sha-dirty", head: "sha-fixed", handed_off: false) == :awaiting
          assert {"run.awaiting", %{reason: ^reason, ends_on: ^ends_on}} = remote_decision()
          refute idle_parked?()
        end
      end)

      refute_received {:memory_tracker_state_update, "issue-progress", "Code Review"}
    end

    test "with no head the clone could read moves nothing, and waits on its ticket's PR" do
      pr_head(nil, @green_checks)

      run_id = wait_on("run-no-head")
      assert finish_remote_run!("In Progress", handed_off: false, run_id: run_id) == :awaiting
      assert {"run.awaiting", %{reason: "The run's head could not be read from its clone"}} = remote_decision()
      assert_received {HostRun, ^run_id, {:awaiting, nil, _reason}}
      refute_received {:memory_tracker_state_update, _issue_id, _state}

      # No head to match: GitHub's next report on the ticket's PR decides it again; another PR's does not.
      FinishedRun.redecide_reported(%{head: nil, pr_urls: ["https://github.com/example/repo/pull/1"]}, github: ProgressGitHub)
      refute_received {HostRun, ^run_id, _end}
      FinishedRun.redecide_reported(%{head: nil, pr_urls: [@pr_url]}, github: ProgressGitHub)
      assert_received {HostRun, ^run_id, {:awaiting, nil, _reason}}
      assert awaiting_count() == 1
    end

    test "with no head and no PR, is decided again at startup only" do
      run_id = wait_on("run-no-pr")
      assert finish_remote_run!("In Progress", handed_off: false, pr_url: nil, run_id: run_id) == :awaiting
      assert_received {HostRun, ^run_id, {:awaiting, nil, _reason}}

      FinishedRun.redecide_reported(%{head: nil, pr_urls: [@pr_url]}, github: ProgressGitHub)
      refute_received {HostRun, ^run_id, _end}
      FinishedRun.redecide_awaiting(github: ProgressGitHub)
      assert_received {HostRun, ^run_id, {:awaiting, nil, _reason}}
    end

    test "landing on a green pushed head is left to the Merging flow" do
      pr_head("sha-fixed", @green_checks)

      capture_log(fn -> finish_remote_run!("Merging", start_head: "sha-dirty", head: "sha-fixed", handed_off: false) end)

      refute_received {:memory_tracker_state_update, _issue_id, _state}
      assert {"run.awaiting", %{reason: "CI passed on the run's head; the ticket waits where it is", ends_on: "next_run"}} = remote_decision()
      # The ticket's landing run is not held behind the wait.
      assert HostRunHold.reason("issue-progress") == nil
    end

    test "landing whose CI can't be read is not held on CI: it waits on GitHub" do
      Application.put_env(:symphony_elixir, :progress_pr_head_result, {:error, :gh_unavailable})

      log = capture_log(fn -> finish_remote_run!("Merging", start_head: "sha-dirty", head: "sha-fixed", handed_off: false) end)

      assert log =~ "Could not read CI status for landing issue_id=issue-progress issue_identifier=TP-337"
      refute_received {:memory_tracker_state_update, _issue_id, _state}
      assert {"run.awaiting", %{reason: "GitHub could not be read for the ticket's pull request"}} = remote_decision()
    end
  end

  describe "an In Progress run whose PR is already on its head" do
    test "hands off to Code Review" do
      pr_head("sha-pushed")

      assert finish_remote_run!("In Progress", start_head: "sha-pushed", handed_off: false, repos: designed_repos()) == :decided

      assert_received {:memory_tracker_state_update, "issue-progress", "Code Review"}
      assert_signal("handoff", %{to: "Code Review", reason: "with its PR already on its head", head: "sha-pushed", move: true})
    end

    test "hands nothing off when its PR head can't be read" do
      Application.put_env(:symphony_elixir, :progress_pr_head_result, {:error, :unavailable})

      capture_log(fn -> finish_remote_run!("In Progress", start_head: "sha-pushed", handed_off: false, repos: designed_repos()) end)

      refute_received {:memory_tracker_state_update, "issue-progress", _state}
    end

    test "records the decision failed when the move fails" do
      pr_head("sha-pushed")
      Application.put_env(:symphony_elixir, :memory_tracker_update_issue_state_result, {:error, :state_not_found})

      facts = [start_head: "sha-pushed", handed_off: false, repos: designed_repos()]
      capture_log(fn -> assert finish_remote_run!("In Progress", facts) == :failed end)

      assert {"run.decided", %{error: error}} = remote_decision()
      assert error == "Symphony could not decide what comes after the run. Symphony could not move the ticket to Code Review."
    end
  end

  describe "a Rework a person answered a question in, whose run changes nothing (TP-1596)" do
    @reading %{
      title: "How to read check c3",
      question: "Should PR #337 go back to Code Review as it is?",
      why: "The check reads two ways.",
      if_unanswered: "The ticket waits.",
      recommendation_reason: "The code already does it.",
      options: [%{label: "Back to Code Review unchanged", effect: "PR #337 goes back to Code Review.", recommended: true}, %{label: "Change it", effect: "The rework changes it."}]
    }

    @answer_reason "after the answer “Back to Code Review unchanged”"

    test "hands its unchanged PR head back to Code Review with the answer as the reason, with no park and no second question" do
      entered_rework!()
      answered!()

      assert finish_remote_run!("Rework", start_head: "sha-rework", handed_off: false) == :decided

      assert_received {:memory_tracker_state_update, "issue-progress", "Code Review"}
      assert_signal("handoff", %{to: "Code Review", reason: @answer_reason, head: "sha-rework", move: true})
      assert_handoff_recorded("sha-rework", "answered_rework")
      refute idle_parked?()
      assert Questions.open({:ticket, "default", "issue-progress"}) == []
      assert RunStore.get_rework_base("default", "issue-progress") == nil
    end

    test "a handoff the run's handoff step emitted for the head is kept, and the move still carries the answer" do
      entered_rework!()
      answered!()

      assert finish_remote_run!("Rework", start_head: "sha-rework", handoff: "sha-rework") == :decided

      assert_received {:memory_tracker_state_update, "issue-progress", "Code Review"}
      assert_signal("handoff", %{to: "Code Review", reason: @answer_reason, head: "sha-rework", move: true})
      refute Enum.any?(ticket_signals("issue-progress"), &match?(%{name: "handoff", details: %{source: "answered_rework"}}, &1))
    end

    test "an answer from before the ticket last entered Rework parks the run as before" do
      answered!()
      entered_rework!()

      capture_log(fn -> finish_remote_run!("Rework", start_head: "sha-rework", handed_off: false) end)

      refute_received {:memory_tracker_state_update, _issue_id, "Code Review"}
      assert idle_parked?()
    end

    test "with uncommitted edits, or the PR on another head, the run is not handed back" do
      entered_rework!()
      answered!()

      capture_log(fn -> finish_remote_run!("Rework", start_head: "sha-rework", handed_off: false, clean: false) end)
      refute_received {:memory_tracker_state_update, _issue_id, "Code Review"}

      pr_head("sha-other")
      capture_log(fn -> finish_remote_run!("Rework", start_head: "sha-rework", handed_off: false) end)
      refute_received {:memory_tracker_state_update, _issue_id, "Code Review"}
    end

    test "records the decision failed when its move to Code Review fails" do
      entered_rework!()
      answered!()
      Application.put_env(:symphony_elixir, :memory_tracker_update_issue_state_result, {:error, :state_not_found})

      capture_log(fn -> assert finish_remote_run!("Rework", start_head: "sha-rework", handed_off: false) == :failed end)

      assert {"run.decided", %{error: error}} = remote_decision()
      assert error == "Symphony could not decide what comes after the run. Symphony could not move the ticket to its next state."
    end

    defp entered_rework! do
      {:ok, _event} = TicketEvents.record("default", "issue-progress", "phase.entered", %{to: "Rework", from: "Code Review"})
    end

    defp answered! do
      ticket = {:ticket, "default", "issue-progress"}
      {:ok, question} = Questions.ask(ticket, @reading, request: true)
      {:ok, _answered} = Questions.answer(ticket, question.id, "Back to Code Review unchanged", by: Pauses.director())
    end
  end

  describe "a run's handoff to Code Review" do
    test "of a ticket a person moved to another phase while the run ran leaves it there" do
      pr_head("sha-new")

      capture_log(fn -> finish_remote_run!("Merging", start_head: "sha-old", head: "sha-new") end)

      refute_received {:memory_tracker_state_update, "issue-progress", _state}
      refute Handoff.emitted?("default", "issue-progress", "sha-new")
      assert RunStore.get_rework_base("default", "issue-progress") == nil
    end

    test "of a pushed head with no signal does not advance on a pending rework signal" do
      :ok = put_pending_conflict()
      pr_head("sha-fixed", @green_checks)

      facts = [start_head: "sha-dirty", head: "sha-fixed", handed_off: false, repos: designed_repos()]
      capture_log(fn -> assert finish_remote_run!("In Progress", facts) == :failed end)

      assert {"run.decided", %{error: error}} = remote_decision()
      assert error == "Symphony could not decide what comes after the run. The run did not say it was ready to hand off."
      refute_received {:memory_tracker_state_update, "issue-progress", "Code Review"}
      assert Enum.any?(ticket_signals("issue-progress"), &(&1.name == "handoff_missing"))
    end

    test "of a groomed ticket with an open check a test proves is refused, and goes once the check is proved" do
      checks = [
        %{id: "c1", kind: "outcome", statement: "The handoff waits.", proof: "test"},
        %{id: "c2", kind: "qa", statement: "The page shows it.", proof: "qa", action: "Open it", expect: "It shows"}
      ]

      write_plan!(checks)
      pr_head("sha-rework")
      facts = [start_head: "sha-old", head: "sha-rework", handoff: "sha-rework", repos: designed_repos()]

      log = capture_log(fn -> assert finish_remote_run!("Rework", facts) == :failed end)

      assert log =~ "its plan's checks c1 are open"
      assert {"run.decided", %{error: error}} = remote_decision()
      assert error == "Symphony could not decide what comes after the run. Some of the plan's checks are not proved yet."
      refute_received {:memory_tracker_state_update, "issue-progress", "Code Review"}
      assert [%{payload: %{text: note}}] = TicketEvents.query("issue-progress", types: ["note"])
      assert note =~ "- [c1] The handoff waits. (test)"

      proof = %{check_id: "c1", by: "test", test: "test/handoff_test.exs"}
      {:ok, _proved} = SymphonyElixir.TicketChecks.prove("default", "issue-progress", proof, actor: {:agent, "run-1", "rework"})

      assert finish_remote_run!("Rework", facts) == :decided
      assert_received {:memory_tracker_state_update, "issue-progress", "Code Review"}
    end

    test "refused for open checks a second run in a row asks the person what to do" do
      write_plan!([%{id: "c1", kind: "outcome", statement: "The handoff waits.", proof: "test"}])
      pr_head("sha-rework")
      ticket = {:ticket, "default", "issue-progress"}

      for run_id <- ["run-a", "run-b"] do
        {:ok, _started} = TicketEvents.record("default", "issue-progress", "run.started", %{run_id: run_id, run_kind: "rework"}, run_id: run_id)
        facts = [start_head: "sha-old", head: "sha-rework", handoff: "sha-rework", repos: designed_repos(), run_id: run_id]

        capture_log(fn -> assert finish_remote_run!("Rework", facts) == :failed end)

        if run_id == "run-a", do: assert(Questions.open(ticket) == [])
      end

      assert [%{title: "TP-337: checks of its plan are still not proved", options: [_back, waive, _cancel]}] = Questions.open(ticket)
      assert %{label: "Waive them and pass it on", move: %{to: "Code Review", waive: [%{check_id: "c1"}]}} = waive
      refute_received {:memory_tracker_state_update, "issue-progress", "Code Review"}
    end

    test "records this head's own signal when the signal on record is another head's" do
      :ok = Handoff.emit("default", "issue-progress", %{head: "sha-other", branch: "auto/TP-337"})
      pr_head("sha-rework")

      assert finish_remote_run!("Rework", start_head: "sha-old", head: "sha-rework", repos: designed_repos()) == :decided

      assert_handoff_recorded("sha-rework", "pushed_pr_head")
      assert_received {:memory_tracker_state_update, "issue-progress", "Code Review"}
    end

    test "records a later head's own signal: an earlier run's move record does not stand in for it" do
      pr_head("sha-rework")
      assert finish_remote_run!("Rework", start_head: "sha-old", head: "sha-rework", handoff: "sha-rework", repos: designed_repos()) == :decided
      assert_received {:memory_tracker_state_update, "issue-progress", "Code Review"}

      pr_head("sha-new")
      refute Handoff.emitted?("default", "issue-progress", "sha-new")

      assert finish_remote_run!("Rework", start_head: "sha-rework", head: "sha-new", repos: designed_repos()) == :decided

      assert_handoff_recorded("sha-new", "pushed_pr_head")
    end
  end

  describe "a Rework whose handoff step pushed its unchanged head (TP-1186)" do
    for pending <- [:review_comment, :ci_failure, :conflict] do
      test "stays in Rework with a #{pending} pending" do
        put_pending(unquote(pending))
        pr_head("sha-rework")

        capture_log(fn -> finish_remote_run!("Rework", start_head: "sha-rework", handoff: "sha-rework") end)

        refute_received {:memory_tracker_state_update, _issue_id, "Code Review"}
      end
    end

    defp put_pending(:review_comment), do: put_pending_review()
    defp put_pending(:ci_failure), do: :ok = put_pending_ci_failure(approved: false, commit_sha: "sha-rework")
    defp put_pending(:conflict), do: :ok = put_pending_conflict(head_sha: "sha-rework")
  end

  describe "a parked run" do
    test "is paused on a reason Unblock releases when its question can't be asked" do
      # An identifier the question's plain-words check refuses.
      issue = %Issue{id: "issue-progress", identifier: "`TP-337`", state: "In Progress", repo_key: "default"}

      log = capture_log(fn -> finish_remote_run!("In Progress", start_head: "sha-same", pr_url: nil, issue: issue) end)

      refute_received {:memory_tracker_state_update, "issue-progress", "Backlog"}

      assert {:ok, %{reasons: [%{kind: :environment, waits_on: %{condition: "idle_park"}, releasable: true}]}} =
               Pauses.get({:ticket, "default", "issue-progress"})

      assert Questions.open({:ticket, "default", "issue-progress"}) == []
      assert log =~ "Failed to ask the hold's question"
    end

    test "waits on the head the watcher read, whose CI stands, as the park pushed nothing (TP-1175)" do
      ticket = {:ticket, "default", "issue-progress"}
      :ok = PrWatchSupport.put_watch!("default", "issue-progress", phase: :in_progress, head_sha: "sha-same", identifier: "TP-337")

      capture_log(fn -> finish_remote_run!("In Progress", start_head: "sha-same", pr_url: nil) end)

      record = TicketState.normalize(RunStore.get_ticket_state("issue-progress"))
      assert %{waits_on: %{head: "sha-same", ci: "green"} = waits_on} = IdlePark.reason(record)
      refute Map.has_key?(waits_on, :earlier_head)
      assert IdlePark.settle(ticket, record, %{head_sha: "sha-same", facts: %{ci: :green}}) == :held
    end

    test "with commits its sandbox could not push leaves the PR as the watcher read it (TP-1175)" do
      ticket = {:ticket, "default", "issue-progress"}
      :ok = PrWatchSupport.put_watch!("default", "issue-progress", phase: :in_progress, head_sha: "sha-same", identifier: "TP-337")

      capture_log(fn -> finish_remote_run!("In Progress", start_head: "sha-same", unpushed_commits: 1, pr_url: nil) end)

      record = TicketState.normalize(RunStore.get_ticket_state("issue-progress"))
      assert %{waits_on: %{head: "sha-same", ci: "green"} = waits_on} = IdlePark.reason(record)
      refute Map.has_key?(waits_on, :earlier_head)
      assert IdlePark.settle(ticket, record, %{head_sha: "sha-same", facts: %{ci: :red}}) == :lifted
    end

    test "on a closed or merged PR is parked as a ticket with no in-flight PR" do
      for finished <- ["closed", "merged"] do
        :ok = TicketPullRequest.record_created("default", "issue-progress", @pr_url, "auto/TP-337")
        :ok = TicketPullRequest.mark_finished("default", @pr_url, finished)
        lift_pause()

        log = capture_log(fn -> assert finish_remote_run!("In Progress", start_head: "sha-same", pr_url: nil) == :decided end)

        refute_received {:pr_head_fetched, _pr_url}
        refute_received {:memory_tracker_state_update, "issue-progress", "Backlog"}
        assert log =~ "Symphony has no open PR recorded for it, so CI on its head was not checked"
      end
    end
  end

  describe "a Rework run that changed nothing on its pushed PR head" do
    for {case_name, pr_head_result} <- [
          {"green", {:ok, %{commit_sha: "sha-pushed", checks: [%{name: "macos-e2e", status: "COMPLETED", conclusion: "SUCCESS"}]}}},
          {"with no checks", {:ok, %{commit_sha: "sha-pushed", checks: []}}},
          {"unreadable", {:error, :gh_unavailable}}
        ] do
      test "is parked, never sent to Backlog, when CI on the PR head is #{case_name}" do
        Application.put_env(:symphony_elixir, :progress_pr_head_result, unquote(Macro.escape(pr_head_result)))

        capture_log(fn -> finish_remote_run!("Rework", start_head: "sha-pushed", handed_off: false) end)

        refute_received {:memory_tracker_state_update, "issue-progress", _state}
        assert idle_parked?()
      end
    end
  end

  describe "a CI Fix run with checks running on the head it started on, its failure cleared (TP-1175)" do
    test "still waits on CI once the watcher cleared the failure that dispatched it" do
      pending = [%{name: "backend-ci", status: "IN_PROGRESS", conclusion: nil, url: "https://ci/pending"}]
      :ok = put_pending_ci_failure(approved: false)
      pr_head("sha-same", pending)

      PrWatchSupport.put_watch!("default", "issue-progress",
        phase: :ci_fix,
        head_sha: "sha-same",
        pr_url: @pr_url,
        facts: %{ci: :pending},
        decision: %{rule: "R24", kind: :wait, owner: :ci, reason: "Checks are running on the PR head"}
      )

      capture_log(fn -> assert finish_remote_run!("CI Fix", start_head: "sha-same", repos: designed_repos()) == :awaiting end)

      assert {"run.awaiting", %{reason: "CI runs on the run's head", head: "sha-same"}} = remote_decision()
      refute_received {:memory_tracker_state_update, _issue_id, _state}
      assert {:ok, nil} = Pauses.get({:ticket, "default", "issue-progress"})
      assert Questions.open({:ticket, "default", "issue-progress"}) == []
    end
  end

  test "a run that pushed a head whose failed jobs the PR watcher reran hands off as CI running" do
    passed = [%{name: "backend-ci", status: "COMPLETED", conclusion: "SUCCESS", run_id: "987"}]
    :ok = PrWatchSupport.put_watch!("default", "issue-progress", phase: :in_progress, head_sha: "sha-dirty", identifier: "TP-337")
    PrWatchSupport.update_watch!("default", "issue-progress", &%{&1 | attempts: %{Attempts.new() | reruns: %{"sha-fixed" => ["dialyzer"]}}})
    pr_head("sha-fixed", passed)
    facts = [start_head: "sha-dirty", head: "sha-fixed", handoff: "sha-fixed", handed_off: false, auto_review: nil]

    log = capture_log(fn -> assert finish_remote_run!("In Progress", facts) == :decided end)

    assert_received {:memory_tracker_state_update, "issue-progress", "Code Review"}
    assert log =~ "CI is running on issue_id=issue-progress issue_identifier=TP-337's pushed head sha-fixed on its PR; moving to Code Review"
  end

  defp write_plan!(checks) do
    plan = %{reason: "Grooming", by: "grooming", shape: "single", layers: ["engine"], summary: "s", text: "t", checks: checks}
    plan = Map.put(plan, :size, %{tokens: 1, runs: 1})
    {:ok, _plan} = SymphonyElixir.TicketPlan.write("default", "issue-progress", plan)
  end

  defp awaiting_count, do: "issue-progress" |> TicketEvents.query(types: ["run.awaiting"]) |> length()

  defp idle_parked? do
    case Pauses.get({:ticket, "default", "issue-progress"}) do
      {:ok, %{reasons: reasons}} -> Enum.any?(reasons, &match?(%{waits_on: %{condition: "idle_park"}}, &1))
      _no_pause -> false
    end
  end

  defp put_green_pr_head(mergeable), do: Application.put_env(:symphony_elixir, :progress_pr_head_result, {:ok, %{commit_sha: "sha-same", mergeable: mergeable, checks: @green_checks}})

  defp lift_pause, do: Pauses.clear_reasons({:ticket, "default", "issue-progress"}, fn _reason -> true end, by: Pauses.director())

  defp put_pending_review do
    :ok =
      RunStore.put_pr_review(%{
        repo_key: "default",
        issue_id: "issue-progress",
        issue_identifier: "TP-337",
        pr_url: @pr_url,
        workspace_path: "/tmp",
        status: "rework_requested",
        pending_last_addressed_comment_id: "comment-337",
        pending_reviewer_comments: [%{id: "comment-337", kind: "inline_comment", author: "Reviewer", body: "Rename this."}],
        updated_at: ~U[2026-10-03 12:00:00Z]
      })
  end

  defp assert_eventually(check, tries \\ 100) do
    cond do
      check.() -> :ok
      tries == 0 -> flunk("never happened")
      true -> Process.sleep(20) && assert_eventually(check, tries - 1)
    end
  end
end
