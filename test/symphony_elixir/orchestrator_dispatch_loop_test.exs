defmodule SymphonyElixir.OrchestratorDispatchLoopTest do
  use SymphonyElixir.TestSupport

  alias SymphonyElixir.AgentRunner.RunFailedError
  alias SymphonyElixir.{Artifacts, CiWait, ClaudeCode, Codex, DispatchLoop, Handoff, InstructionsHold, Paths}
  alias SymphonyElixir.Config.Cache
  alias SymphonyElixir.Inbox.Item
  alias SymphonyElixir.{Pauses, Questions, TicketEvents, TicketSignals, TicketState}
  alias SymphonyElixir.PhaseSteps.LocalSink

  @repo_key "loop-repo"
  @issue_id "issue-dispatch-loop"
  @identifier "MT-966"

  setup do
    workflow = Workflow.workflow_file_path()

    write_workflow_file!(workflow,
      tracker_terminal_states: ["Closed", "Cancelled", "Canceled", "Duplicate", "Done"],
      repos: [[key: @repo_key, workflow: workflow, team: "Loop"]]
    )

    Application.put_env(:symphony_elixir, :memory_tracker_recipient, self())

    Application.put_env(:symphony_elixir, :memory_tracker_issues, [
      %Issue{id: @issue_id, identifier: @identifier, title: "Loops", state: "In Progress"}
    ])

    on_exit(fn ->
      RunStore.delete_ci_check(@repo_key, @issue_id)
      Application.delete_env(:symphony_elixir, :memory_tracker_recipient)
      Application.delete_env(:symphony_elixir, :memory_tracker_issues)
    end)

    :ok
  end

  test "a ticket re-dispatched with no progress asks what now and is held after the limit, with the reason readable in the Inbox" do
    :ok = RunStore.clear()
    put_observed_head!("sha-same")

    # The four runs the limit allows went by on the same state and PR head, each ending quietly.
    for n <- 1..4 do
      run = %{kind: :implementation, run_id: "run-#{n}", state: "In Progress", head: "sha-same"}
      :ok = put_dispatch(@repo_key, @issue_id, run)
      :ok = put_dispatch_outcome(@repo_key, @issue_id, "run-#{n}", %{exit: "ended normally", head: "sha-same"})
    end

    log =
      capture_log(fn ->
        pid = start_retry(:LoopHeld)
        state = wait_for_state(pid, &(not MapSet.member?(&1.claimed, @issue_id)))

        refute Map.has_key?(state.running, @issue_id)
        refute Map.has_key?(state.retry_attempts, @issue_id)
      end)

    assert [error_line] = log |> String.split("\n") |> Enum.filter(&(&1 =~ "dispatch_loop"))
    assert error_line =~ "[error] Holding issue_id=#{@issue_id} issue_identifier=#{@identifier} instead of dispatching it again"
    assert error_line =~ "dispatch_loop: 4 implementation runs in 10 minutes without a state change, a new PR head or a decision"
    assert error_line =~ "ended normally, no new PR head, no handoff signal"

    # Symphony asks one question, with three ways forward, and the ticket is paused on it.
    ticket = {:ticket, @repo_key, @issue_id}
    assert [question] = Questions.open(ticket)
    assert question.title == "#{@identifier} ran 4 times in 10 minutes without finishing"
    assert question.asked_by == %{kind: :symphony, name: "Symphony", run_id: nil}
    assert Enum.map(question.options, & &1.label) == ["Run it again", "Start it over from main", "Keep it paused"]
    question_id = question.id
    assert {:ok, %{reasons: [%{kind: :question, waits_on: %{question_id: ^question_id}}]}} = Pauses.get(ticket)

    record = RunStore.get_ticket_state(@issue_id)
    refute Map.has_key?(record, :holds)
    assert [%{name: "dispatch_loop", details: %{kind: "implementation", count: 4, window_ms: 600_000}} | _rest] = ticket_signals(@issue_id)

    # The question and the pause it holds the ticket on, then the `dispatch_loop` signal next to them, a note naming it.
    assert [{"question.asked", %{question_id: ^question_id}}, {"pause.set", _pause}, {"note", %{signal: "dispatch_loop", text: note}}] =
             ticket_events(@repo_key, @issue_id, ["question.asked", "pause.set", "note"])

    assert note =~ "(dispatch_loop)"

    # The hold is the dispatch-loop guard's action on the ticket.
    assert [%{rule: "Dispatch-loop guard", action: "paused", text: hold_text}] =
             @issue_id |> TicketEvents.query(types: ["rule.action"]) |> Enum.map(& &1.payload) |> Enum.filter(&(&1.rule == "Dispatch-loop guard"))

    assert hold_text =~ "dispatch_loop: 4 implementation runs in 10 minutes"

    # The Inbox, and `/api/v1/state`'s `waiting_on_you` built from it, lists the ticket by its question.
    item = Item.from_question(TicketState.normalize(record), question)
    assert %{kind: :action, ask: ask, review: %{question_id: ^question_id}} = item
    assert ask == question.title
  end

  test "a question the store refuses leaves the ticket unpaused, so the next dispatch finds the loop and tries again" do
    :ok = RunStore.clear()
    put_observed_head!("sha-same")

    for n <- 1..4 do
      run = %{kind: :implementation, run_id: "run-#{n}", state: "In Progress", head: "sha-same"}
      :ok = put_dispatch(@repo_key, @issue_id, run)
    end

    {:atomic, :ok} = :mnesia.change_table_access_mode(:symphony_run_store_ticket_events, :read_only)
    on_exit(fn -> :mnesia.change_table_access_mode(:symphony_run_store_ticket_events, :read_write) end)

    log =
      capture_log(fn ->
        pid = start_retry(:LoopQuestionRefused)
        wait_for_state(pid, &(not MapSet.member?(&1.claimed, @issue_id)))
      end)

    {:atomic, :ok} = :mnesia.change_table_access_mode(:symphony_run_store_ticket_events, :read_write)

    assert log =~ "Failed to ask the question for issue_id=#{@issue_id} issue_identifier=#{@identifier}"
    assert Questions.open({:ticket, @repo_key, @issue_id}) == []
    # The reason that stands in for the question is refused by the same store.
    refute Pauses.paused?({:ticket, @repo_key, @issue_id})
  end

  test "a ticket under the limit is dispatched, and the run is recorded with its kind, state and PR head" do
    put_observed_head!("sha-now")
    # The ticket's earlier runs: one implementation run, and a run of another kind its number skips.
    {:ok, _event} = TicketEvents.record(@repo_key, @issue_id, "run.started", %{run_id: "run-old", run_kind: "implementation", run_number: 1})
    {:ok, _event} = TicketEvents.record(@repo_key, @issue_id, "run.started", %{run_id: "run-review", run_kind: "code_review", run_number: 1})

    capture_log(fn ->
      pid = start_retry(:LoopUnder)
      run_id = started_run_id(pid)

      assert [%{kind: "implementation", run_id: ^run_id, state: "In Progress", head: "sha-now", outcome: nil} | _older] =
               ticket_dispatches(@issue_id)

      # The run's `run.started` event, next to its dispatch, numbered after the earlier implementation run.
      assert [_old, _review, started] = RunStore.list_ticket_events(@issue_id, types: ["run.started"])

      assert %{run_id: ^run_id, phase: "In Progress", actor: %{kind: :machine}, idempotency: "run.started:" <> ^run_id} = started
      assert started.payload == %{run_id: run_id, run_kind: "implementation", run_number: 2, state: "In Progress", head: "sha-now", model: "gpt-test"}

      refute Pauses.paused?({:ticket, @repo_key, @issue_id})
    end)
  end

  test "SY-77: a run dispatched before the CI watcher read the last push starts on that push, and the guard counts from it" do
    :ok = RunStore.clear()
    # Four runs went by on the old head, the last of which pushed; the watcher still holds the old head.
    put_observed_head!("sha-old")

    for n <- 1..4 do
      :ok = put_dispatch(@repo_key, @issue_id, %{kind: :implementation, run_id: "run-#{n}", state: "In Progress", head: "sha-old"})
    end

    {:ok, _event} = TicketEvents.record(@repo_key, @issue_id, "git.pushed", %{run_id: "run-4", branch: "auto/TP-1", head: "sha-new"})

    capture_log(fn ->
      pid = start_retry(:LoopPushed)
      run_id = started_run_id(pid)

      assert [%{run_id: ^run_id, head: "sha-new"} | _older] = ticket_dispatches(@issue_id)
      refute Pauses.paused?({:ticket, @repo_key, @issue_id})
    end)
  end

  test "a run's start records the model and effort its profile resolved" do
    workflow = Workflow.workflow_file_path()

    write_workflow_file!(workflow,
      repos: [[key: @repo_key, workflow: workflow, team: "Loop"]],
      agent_model: "claude-sonnet-5-5",
      agent_run_profiles: %{"implementation" => %{"model" => "claude-opus-5-5", "effort" => "high"}}
    )

    put_observed_head!("sha-now")

    capture_log(fn ->
      pid = start_retry(:LoopModel)
      run_id = started_run_id(pid)

      assert [started] = RunStore.list_ticket_events(@issue_id, types: ["run.started"])
      assert %{run_id: ^run_id, run_kind: "implementation", model: "claude-opus-5-5", effort: "high"} = started.payload
      assert started.summary.detail == "Claude Opus 5.5 · in In Progress · at sha-now"
    end)
  end

  test "a lower limit set in the watchdog settings holds sooner" do
    workflow = Workflow.workflow_file_path()

    write_workflow_file!(workflow,
      repos: [[key: @repo_key, workflow: workflow, team: "Loop"]],
      watchdog: %{enabled: true, tick_interval_ms: 60_000, no_progress_threshold_ms: 600_000, dispatch_loop_runs: 1}
    )

    :ok = put_dispatch(@repo_key, @issue_id, %{kind: :implementation, run_id: "run-1", state: "In Progress"})

    log =
      capture_log(fn ->
        pid = start_retry(:LoopLowLimit)
        wait_for_state(pid, &(not MapSet.member?(&1.claimed, @issue_id)))
      end)

    assert log =~ "instead of dispatching it again: dispatch_loop: 1 implementation run in 10 minutes"
    assert Pauses.paused?({:ticket, @repo_key, @issue_id})
  end

  describe "how a run ends" do
    setup do
      :ok = put_dispatch(@repo_key, @issue_id, %{kind: :implementation, run_id: "run-1", state: "In Progress"})
      :ok
    end

    test "a normal exit is recorded with the PR head the run left" do
      put_observed_head!("sha-pushed")
      down(:DownNormal, :normal)

      assert [%{run_id: "run-1", outcome: %{exit: "ended normally", head: "sha-pushed"}}] =
               ticket_dispatches(@issue_id)

      assert [{"run.ended", %{run_id: "run-1", exit: "ended normally", head: "sha-pushed", counted: true}}] = ticket_events(@repo_key, @issue_id, "run.ended")
    end

    test "a run that leaves commits no remote has records its unpushed head" do
      workspace = Path.join(System.tmp_dir!(), "dispatch-loop-unpushed-#{System.unique_integer([:positive])}")
      origin = workspace <> "-origin.git"
      on_exit(fn -> File.rm_rf(workspace) && File.rm_rf(origin) end)
      File.mkdir_p!(workspace)

      for args <- [["init", "-q"], ["init", "-q", "--bare", origin], ["remote", "add", "origin", origin]], do: {_out, 0} = System.cmd("git", args, cd: workspace)
      {_out, 0} = System.cmd("git", ["-c", "user.email=t@example.com", "-c", "user.name=t", "commit", "-q", "--allow-empty", "-m", "pushed"], cd: workspace)
      {_out, 0} = System.cmd("git", ["push", "-q", "origin", "HEAD:refs/heads/auto/TP-1"], cd: workspace)
      {_out, 0} = System.cmd("git", ["-c", "user.email=t@example.com", "-c", "user.name=t", "commit", "-q", "--allow-empty", "-m", "unpushed"], cd: workspace)
      {head, 0} = System.cmd("git", ["rev-parse", "HEAD"], cd: workspace)
      head = String.trim(head)

      pid = start_orchestrator(:DownUnpushed)
      send_down(pid, "run-1", "In Progress", :normal, workspace_path: workspace)

      assert [{"run.ended", %{run_id: "run-1", unpushed_head: ^head}}] = ticket_events(@repo_key, @issue_id, "run.ended")
    end

    # TP-1682: what a run changed is Symphony's own fact, read from git when the run ends.
    defp changed_workspace! do
      workspace = Path.join(System.tmp_dir!(), "dispatch-loop-changed-#{System.unique_integer([:positive])}")
      on_exit(fn -> File.rm_rf(workspace) end)
      File.mkdir_p!(workspace)

      git = fn args ->
        {out, 0} = System.cmd("git", ["-c", "user.email=t@example.com", "-c", "user.name=t" | args], cd: workspace, stderr_to_stdout: true)
        String.trim(out)
      end

      git.(["init", "-q"])
      for file <- ["kept.txt", "gone.txt"], do: File.write!(Path.join(workspace, file), file)
      git.(["add", "."])
      git.(["commit", "-q", "-m", "start"])
      {workspace, git.(["rev-parse", "HEAD"]), git}
    end

    test "a run that changed code records its commits and every file it changed, from git alone" do
      {workspace, start, git} = changed_workspace!()
      File.write!(Path.join(workspace, "fix.txt"), "fix")
      git.(["add", "fix.txt"])
      git.(["commit", "-q", "-m", "Fix the thing"])
      head = git.(["rev-parse", "HEAD"])
      # Left in the tree: an edit made through a shell command, an untracked file and a deleted one.
      {_out, 0} = System.cmd("sh", ["-c", "echo more >> kept.txt"], cd: workspace)
      File.write!(Path.join(workspace, "notes.txt"), "new")
      File.rm!(Path.join(workspace, "gone.txt"))

      pid = start_orchestrator(:DownChanged)
      send_down(pid, "run-1", "In Progress", :normal, workspace_path: workspace, start_head: start)

      assert [{"run.changed", payload}] = ticket_events(@repo_key, @issue_id, "run.changed")
      assert %{run_id: "run-1", start_head: ^start, head: ^head, commit_count: 1, file_count: 4} = payload
      assert [%{sha: ^head, subject: "Fix the thing"}] = payload.commits

      assert Enum.sort_by(payload.files, & &1.path) == [
               %{path: "fix.txt", status: "added"},
               %{path: "gone.txt", status: "deleted"},
               %{path: "kept.txt", status: "modified"},
               %{path: "notes.txt", status: "added"}
             ]

      assert [%{run_id: "run-1", idempotency: "run.changed:run-1", actor: %{kind: :machine}}] =
               RunStore.list_ticket_events(@issue_id, types: ["run.changed"])
    end

    test "a run that changed nothing, or reported no start head, records no change" do
      {workspace, start, _git} = changed_workspace!()

      send_down(start_orchestrator(:DownUnchanged), "run-1", "In Progress", :normal, workspace_path: workspace, start_head: start)
      send_down(start_orchestrator(:DownNoStartHead), "run-2", "In Progress", :normal, workspace_path: workspace)

      assert ticket_events(@repo_key, @issue_id, "run.changed") == []
      assert [{"run.ended", %{run_id: "run-1"}}, {"run.ended", %{run_id: "run-2"}}] = ticket_events(@repo_key, @issue_id, "run.ended")
    end

    test "a git read that fails or raises is logged and the run still ends" do
      {workspace, _start, _git} = changed_workspace!()
      on_exit(fn -> Application.delete_env(:symphony_elixir, :run_changes_reader) end)

      unread_pid = start_orchestrator(:DownUnreadable)
      unread = send_down(unread_pid, "run-1", "In Progress", :normal, workspace_path: workspace, start_head: "not-a-commit")

      Application.put_env(:symphony_elixir, :run_changes_reader, fn _workspace, _host, _start -> raise "git is gone" end)
      raised_pid = start_orchestrator(:DownReadRaised)
      raised = send_down(raised_pid, "run-2", "In Progress", :normal, workspace_path: workspace, start_head: "abc")

      assert unread =~ "Run changes unread from git issue_id=#{@issue_id} issue_identifier=#{@identifier} run_id=run-1 start_head=not-a-commit"
      assert raised =~ "Run changes read failed issue_id=#{@issue_id} issue_identifier=#{@identifier} run_id=run-2: git is gone"
      assert ticket_events(@repo_key, @issue_id, "run.changed") == []
      assert [{"run.ended", %{run_id: "run-1"}}, {"run.ended", %{run_id: "run-2"}}] = ticket_events(@repo_key, @issue_id, "run.ended")
    end

    test "only an end that is a failure says so" do
      pid = start_orchestrator(:DownFailedMark)

      ends = [
        {"run-crash", :boom},
        {"run-breaker", {:tool_failure_circuit_breaker, %{count: 5}}},
        {"run-ok", :normal},
        {"run-linear", {:linear_unavailable, :timeout}}
      ]

      for {run_id, reason} <- ends, do: send_down(pid, run_id, "In Progress", reason)

      ended = ticket_events(@repo_key, @issue_id, "run.ended")
      failed = Map.new(ended, fn {"run.ended", payload} -> {payload.run_id, payload[:failed]} end)
      assert failed == %{"run-crash" => true, "run-breaker" => true, "run-ok" => nil, "run-linear" => nil}
    end

    test "a run that fails on a head an earlier run handed off is a failure, and one that fails after its own handoff is not" do
      put_observed_head!("sha-handed-off")
      :ok = Handoff.emit(@repo_key, @issue_id, %{head: "sha-handed-off"})
      pid = start_orchestrator(:DownAfterHandoff)
      now = DateTime.utc_now()

      send_down(pid, "run-qa", "In Progress", :boom, started_at: DateTime.add(now, 60, :second))
      send_down(pid, "run-own", "In Progress", :boom, started_at: DateTime.add(now, -60, :second))
      send_down(pid, "run-unknown-start", "In Progress", :boom, started_at: nil)

      ended = for {"run.ended", payload} <- ticket_events(@repo_key, @issue_id, "run.ended"), into: %{}, do: {payload.run_id, payload}
      assert %{failed: true, exit: "failed (" <> _} = ended["run-qa"]
      assert %{failed: true, exit: "failed (" <> _} = ended["run-unknown-start"]
      assert %{exit: "handoff"} = ended["run-own"]
      refute Map.has_key?(ended["run-own"], :failed)
    end

    test "with the Conductor on, a run it must read first is retried, never held or healed around it" do
      path = Workflow.symphony_file_path()
      File.write!(path, File.read!(path) <> "conductor:\n  enabled: true\n")
      Cache.clear()
      pid = start_orchestrator(:DownConductorReads)

      breaker = {:tool_failure_circuit_breaker, %{count: 5}}
      setup_block = {:setup_block, {:verification_failed, :health_timeout}}

      for reason <- [breaker, setup_block] do
        log = send_down(pid, "run-#{elem(reason, 0)}", "In Progress", reason)
        state = :sys.get_state(pid)

        assert log =~ "the Conductor reads it before the next run"
        assert Map.has_key?(state.retry_attempts, @issue_id)
        assert Pauses.why({:ticket, @repo_key, @issue_id}) == []
      end
    end

    test "a failure is recorded with its reason" do
      down(:DownFailed, :boom)

      assert [%{run_id: "run-1", outcome: %{exit: "failed (Symphony hit an error it has no words for yet; its log has the details.)", head: nil}}] =
               ticket_dispatches(@issue_id)

      assert [{"run.ended", %{run_id: "run-1", exit: "failed (Symphony hit an error it has no words for yet; its log has the details.)", counted: true} = payload}] =
               ticket_events(@repo_key, @issue_id, "run.ended")

      refute Map.has_key?(payload, :head)
    end

    test "a host run whose runner stopped before it reported says so, from its host and its run.finished, with no ids or terms" do
      error = "The runner of run run-1 on host symphony-host ended (exit status 1)"
      finished = %{run_id: "run-1", outcome: "lost", error: error, ended_because: "runner_ended", runner_status: "exit status 1"}
      :ok = TicketSignals.record_event(@repo_key, @issue_id, "run.finished", finished, run_id: "run-1")
      run = %{repo_key: @repo_key, run_id: "run-1", issue_id: @issue_id, issue_identifier: @identifier, status: "running"}
      :ok = RunStore.put_run(run)

      reason = {:host_run_ended, "lost", finished.error}
      failure = RunFailedError.exception(issue_context: "issue_id=#{@issue_id} issue_identifier=#{@identifier}", reason: reason)
      pid = start_orchestrator(:DownHostRunLost)
      log = send_down(pid, "run-1", "In Progress", {failure, []}, host_run: %{host_id: "host-1", host_name: "symphony-host"})

      sentence = "The runner on symphony-host stopped before it reported, with exit status 1."
      assert [{"run.ended", %{run_id: "run-1", exit: exit}}] = ticket_events(@repo_key, @issue_id, "run.ended")
      assert exit == "failed (#{sentence})"
      assert [%{error: ^sentence}] = Enum.filter(RunStore.list_runs(@repo_key, :all), &(&1.run_id == "run-1"))
      assert log =~ "host_run_ended"
    end

    test "a run an unreachable model API stopped counts no attempt" do
      down(:DownUnreachable, {:model_api_unreachable, %{provider: "anthropic", error: "connection refused"}})
      # Only this run's: another test's dispatch of the same ticket can land in the store meanwhile.
      refute Enum.any?(ticket_dispatches(@issue_id), &(&1.run_id == "run-1"))

      assert [{"run.ended", %{run_id: "run-1", exit: "model API unreachable", counted: false}}] = ticket_events(@repo_key, @issue_id, "run.ended")
    end

    test "a run a usage limit stopped records its end uncounted" do
      down(:DownUsageLimited, {:usage_limited, %{provider: "anthropic"}})
      assert [{"run.ended", %{exit: "usage limit", counted: false}}] = ticket_events(@repo_key, @issue_id, "run.ended")
    end

    test "a run that handed off its head ends with exit handoff, its duration, tokens, run number and model" do
      put_observed_head!("sha-handed-off")

      {:ok, _event} =
        TicketEvents.record(@repo_key, @issue_id, "run.started", %{run_id: "run-handoff", run_kind: "implementation", run_number: 3, model: "claude-opus-5-5", effort: "high"})

      :ok = Handoff.emit(@repo_key, @issue_id, %{head: "sha-handed-off"})

      pid = start_orchestrator(:DownHandoff)
      send_down(pid, "run-handoff", "In Progress", :normal, started_at: DateTime.add(DateTime.utc_now(), -90, :second), total_tokens: 12_345)

      assert [%{payload: payload, run_id: "run-handoff", idempotency: "run.ended:run-handoff", actor: %{kind: :machine}} = ended] =
               RunStore.list_ticket_events(@issue_id, types: ["run.ended"], run_id: "run-handoff")

      assert %{run_id: "run-handoff", run_kind: "implementation", run_number: 3, exit: "handoff", head: "sha-handed-off", tokens: 12_345, counted: true} = payload
      # The run's model and effort, from its start.
      assert %{model: "claude-opus-5-5", effort: "high"} = payload
      assert payload.duration_ms >= 90_000
      assert ended.summary.title == "Code #3 ended: handoff"

      # The same run's end delivered again is the same event.
      send_down(pid, "run-handoff", "In Progress", :normal)
      assert [%{id: id}] = RunStore.list_ticket_events(@issue_id, types: ["run.ended"], run_id: "run-handoff")
      assert id == ended.id
    end

    test "a run with no start time or token count records neither" do
      pid = start_orchestrator(:DownNoStart)
      send_down(pid, "run-1", "In Progress", :boom, started_at: nil, total_tokens: nil)

      assert [{"run.ended", payload}] = ticket_events(@repo_key, @issue_id, "run.ended")
      refute Map.has_key?(payload, :duration_ms)
      refute Map.has_key?(payload, :tokens)
    end

    test "a run.ended the ledger refuses is logged, and the run still counts as dispatched" do
      pid = start_orchestrator(:DownRefused)
      log = send_down(pid, "run-1", "In Progress", :boom, total_tokens: -1)

      assert log =~ "Failed to record the run.ended event on issue_id=#{@issue_id}"
      assert [%{run_id: "run-1", outcome: nil}] = ticket_dispatches(@issue_id)
      assert ticket_events(@repo_key, @issue_id, "run.ended") == []
    end

    test "a run's end asks every PR watcher to read at once, so the branch upkeep deferred during the run fires" do
      {:ok, _owner} = Registry.register(SymphonyElixir.Repo.Registry, {:pr_watch, "run-end-test"}, nil)

      down(:DownWakesWatcher, :normal)
      assert_receive :tick_now
    end

    test "a PR run records no run event" do
      pid = start_orchestrator(:DownPrRun)
      send_down(pid, "run-1", "In Progress", :normal, run_kind: :pr)
      assert ticket_events(@repo_key, @issue_id, "run.ended") == []
    end
  end

  describe "a run its ticket's hold stopped" do
    @build_commit "d1dffa9c0d3a4e5f60718293a4b5c6d7e8f90123"

    setup do
      :ok = RunStore.clear()
      :ok = put_dispatch(@repo_key, @issue_id, %{kind: :implementation, run_id: "run-1", state: "In Progress"})
      :ok
    end

    test "schedules no continuation, releases its claim and counts towards no loop" do
      :ok = InstructionsHold.hold(@repo_key, %{id: @issue_id, identifier: @identifier}, %{commit: @build_commit})
      pid = start_orchestrator(:HeldNoContinuation)

      log = send_down(pid, "run-1", "In Progress", :normal)
      state = :sys.get_state(pid)

      assert log =~ "its ticket is held, so no continuation is scheduled"
      refute Map.has_key?(state.retry_attempts, @issue_id)
      refute MapSet.member?(state.claimed, @issue_id)
      assert RunStore.list_retries(@repo_key) == []

      assert [{"run.ended", %{run_id: "run-1", exit: "stopped: its ticket waits on a hold", counted: false}}] =
               ticket_events(@repo_key, @issue_id, "run.ended")

      assert ticket_dispatches(@issue_id) == []
    end

    test "a hold set while a run works stops it, no run starts until the hold lifts, then exactly one starts" do
      put_observed_head!("sha-held")
      ticket = {:ticket, @repo_key, @issue_id}
      pid = start_orchestrator(:HeldThenLifted)

      # The merge that changes the instructions holds the ticket while its run works; the runner
      # stops the run, which ends normally.
      :ok = InstructionsHold.hold(@repo_key, %{id: @issue_id, identifier: @identifier}, %{commit: @build_commit})
      send_down(pid, "run-1", "In Progress", :normal)
      refute Map.has_key?(:sys.get_state(pid).retry_attempts, @issue_id)

      # A continuation already on its way when the hold was set starts nothing either.
      log =
        capture_log(fn ->
          send_retry(pid)
          state = wait_for_state(pid, &(not MapSet.member?(&1.claimed, @issue_id)))
          refute Map.has_key?(state.running, @issue_id)
          refute Map.has_key?(state.retry_attempts, @issue_id)
        end)

      refute log =~ "dispatch_loop"
      refute log =~ "without the handoff signal"
      assert Questions.open(ticket) == []
      assert [_first_run] = RunStore.list_ticket_events(@issue_id, types: ["run.started"])

      # The build installs: the hold lifts, and the ticket's next run starts once.
      {:ok, _pause} = Pauses.clear(ticket)

      capture_log(fn ->
        send_retry(pid)
        state = wait_for_state(pid, &Map.has_key?(&1.running, @issue_id))
        run_id = state.running[@issue_id].run_id

        assert [_first_run, %{run_id: ^run_id}] = RunStore.list_ticket_events(@issue_id, types: ["run.started"])
        assert map_size(state.running) == 1
        refute Map.has_key?(state.retry_attempts, @issue_id)
      end)
    end
  end

  describe "a run on a host held, not failed" do
    setup do
      :ok = RunStore.clear()
      run = %{repo_key: @repo_key, run_id: "run-held", issue_id: @issue_id, issue_identifier: @identifier, status: "running"}
      :ok = RunStore.put_run(run)
      :ok
    end

    test "a start its host refused for good schedules no retry, counts no attempt, and runs the next pass at once" do
      pid = start_orchestrator(:HostRefused)
      hold = {:start_refused, "linux-vm", "run.start for run run-held carries the runner for \"linux-amd64\", this host runs linux-arm64"}
      # The next poll is an hour away, so only a pass asked for at once, which may have run before the state is read
      # and set its own next poll, brings it nearer.
      far_poll_at = System.monotonic_time(:millisecond) + 3_600_000
      :sys.replace_state(pid, &%{&1 | next_poll_due_at_ms: far_poll_at, cycle_requested: false})

      log = send_down(pid, "run-held", "In Progress", {:shutdown, {:host_held, hold}})
      state = :sys.get_state(pid)

      assert log =~ "is held on its host: host linux-vm refuses its runs"
      assert log =~ "no retry is scheduled"
      refute log =~ "Retrying"
      refute Map.has_key?(state.retry_attempts, @issue_id)
      # No claim is checked here: the next pass runs at once and may claim the ticket again before
      # the state is read.
      assert RunStore.list_retries(@repo_key) == []
      # The next pass reads the dispatch gate at once, not after a backoff.
      assert state.cycle_requested or state.next_poll_due_at_ms < far_poll_at

      assert [{"run.ended", %{run_id: "run-held", exit: "held: host linux-vm refuses its runs: " <> _why, counted: false}}] =
               ticket_events(@repo_key, @issue_id, "run.ended")

      assert [%{status: "held", error: "host linux-vm refuses its runs: " <> _why}] =
               Enum.filter(RunStore.list_runs(@repo_key, :all), &(&1.run_id == "run-held"))
    end

    test "a dispatch that lost the race for a host's slot waits for the next poll and counts towards no dispatch loop" do
      # The first pass is over and found no ticket, so only what the run's end asks for could claim it again.
      Application.put_env(:symphony_elixir, :memory_tracker_issues, [])
      pid = start_orchestrator(:HostRaceHeld)
      in_half_a_minute = System.monotonic_time(:millisecond) + 30_000
      far_poll? = &(is_integer(&1.next_poll_due_at_ms) and &1.next_poll_due_at_ms > in_half_a_minute)
      %{next_poll_due_at_ms: next_poll_at} = wait_for_state(pid, far_poll?)

      log = send_down(pid, "run-held", "In Progress", {:shutdown, {:host_held, :no_free_slot}})
      state = :sys.get_state(pid)

      assert log =~ "is held on its host: every host that takes its runs is full"
      refute log =~ "Retrying"
      refute Map.has_key?(state.retry_attempts, @issue_id)
      refute MapSet.member?(state.claimed, @issue_id)
      # No cycle reads the same gate before the next poll, or a run's end, frees a slot.
      refute state.cycle_requested
      assert state.next_poll_due_at_ms == next_poll_at

      assert [{"run.ended", %{run_id: "run-held", exit: "held: " <> _why, counted: false}}] = ticket_events(@repo_key, @issue_id, "run.ended")
    end

    test "a run that found no place on a host never started: it leaves no run, and a pass runs at once" do
      Application.put_env(:symphony_elixir, :memory_tracker_issues, [])
      pid = start_orchestrator(:HostPlaceLost)
      far_poll_at = System.monotonic_time(:millisecond) + 3_600_000
      :sys.replace_state(pid, &%{&1 | next_poll_due_at_ms: far_poll_at, cycle_requested: false})

      log = send_down(pid, "run-placeless", "In Progress", {:shutdown, {:host_held, :no_free_slot}}, records_own_start: true)
      state = :sys.get_state(pid)

      assert log =~ "every host that takes its runs is full; it never started"
      refute Map.has_key?(state.retry_attempts, @issue_id)
      refute MapSet.member?(state.claimed, @issue_id)
      assert ticket_events(@repo_key, @issue_id, "run.ended") == []
      assert state.cycle_requested or state.next_poll_due_at_ms < far_poll_at
    end

    test "a host that lost its last place to GitHub, or its memory, before the run started counts towards no dispatch loop" do
      pid = start_orchestrator(:HostPlaceHeld)

      for {hold, run_id, words} <- [
            {{:kept_for_github, "linux-1"}, "run-kept", "linux-1 keeps its free room for GitHub jobs"},
            {{:mac_full, "mac"}, "run-mac", "mac runs as many macOS VMs"},
            {{:mac_place_for_github, "mac"}, "run-jobs", "GitHub jobs before it in the queue"},
            {{:low_memory, "linux-1", 1843, 3072}, "run-low", "linux-1 is low on memory"},
            # A host whose agent updates to the build Symphony serves: the run waits for it, never failed.
            {{:host_updating, "linux-2"}, "run-updating", "host linux-2 is updating its agent"},
            {{:host_resizing, "linux-2"}, "run-resizing", "host linux-2 takes no new run until it has its new size"}
          ] do
        assert send_down(pid, run_id, "In Progress", {:shutdown, {:host_held, hold}}) =~ words
        assert {"run.ended", %{counted: false}} = List.last(ticket_events(@repo_key, @issue_id, "run.ended"))
      end

      refute Map.has_key?(:sys.get_state(pid).retry_attempts, @issue_id)
    end

    test "a dispatch held for want of a Claude connection counts towards no dispatch loop" do
      pid = start_orchestrator(:HostClaudeNotConnected)
      send_down(pid, "run-held", "In Progress", {:shutdown, {:host_held, :claude_not_connected}})

      assert [{"run.ended", %{run_id: "run-held", exit: "held: Claude is not connected" <> _why, counted: false}}] = ticket_events(@repo_key, @issue_id, "run.ended")
    end

    test "a dispatch held for an expired Claude connection counts towards no dispatch loop" do
      pid = start_orchestrator(:HostClaudeExpired)
      send_down(pid, "run-held", "In Progress", {:shutdown, {:host_held, :claude_connection_expired}})

      assert [{"run.ended", %{run_id: "run-held", exit: "held: Symphony's Claude connection has expired" <> _why, counted: false}}] =
               ticket_events(@repo_key, @issue_id, "run.ended")
    end

    test "a dispatch held where the gate let it through, on its clone, manifest or base, counts towards the dispatch-loop guard" do
      pid = start_orchestrator(:HostDisagreementHeld)
      :sys.replace_state(pid, &%{&1 | cycle_requested: false})

      send_down(pid, "run-held", "In Progress", {:shutdown, {:host_held, :no_manifest}})

      refute :sys.get_state(pid).cycle_requested
      assert [{"run.ended", %{run_id: "run-held", exit: "held: " <> _why, counted: true}}] = ticket_events(@repo_key, @issue_id, "run.ended")
    end

    test "on a busy pool, tickets that each lose the race for a slot more times than the guard allows are dispatched again, never paused" do
      tickets = [{@issue_id, @identifier}, {"issue-busy-2", "MT-967"}, {"issue-busy-3", "MT-968"}]
      issues = for {id, identifier} <- tickets, do: %Issue{id: id, identifier: identifier, title: "Busy", state: "In Progress"}
      Application.put_env(:symphony_elixir, :memory_tracker_issues, issues)
      file_tickets!(issues, @repo_key)
      pid = start_orchestrator(:BusyPool)

      # Every waiting ticket passes the gate for the one free slot, and every dispatch but one loses
      # it: each ticket loses six races in a row, past the four the guard allows in ten minutes.
      for round <- 1..6, {issue_id, _identifier} = ticket <- tickets do
        run_id = "run-#{issue_id}-#{round}"
        :ok = put_dispatch(@repo_key, issue_id, %{kind: :implementation, run_id: run_id, state: "In Progress"})
        send_down(pid, run_id, "In Progress", {:shutdown, {:host_held, :no_free_slot}}, ticket: ticket)
      end

      log =
        capture_log(fn ->
          for ticket <- tickets, do: send_retry(pid, ticket)
          # Each ticket's next run starts: its seventh.
          wait_for_state(pid, fn _state -> Enum.all?(tickets, fn {issue_id, _identifier} -> length(ticket_events(@repo_key, issue_id, "run.started")) == 7 end) end)
        end)

      refute log =~ "dispatch_loop"

      for {issue_id, _identifier} <- tickets do
        assert Questions.open({:ticket, @repo_key, issue_id}) == []
        refute Pauses.paused?({:ticket, @repo_key, issue_id})
        ended = ticket_events(@repo_key, issue_id, "run.ended")
        assert length(ended) == 6
        assert Enum.all?(ended, fn {"run.ended", payload} -> payload.counted == false end)
      end
    end

    test "a pull request's run held on its host ends as a failed one does, saying it was held" do
      pid = start_orchestrator(:HostHeldPullRequestRun)
      log = send_down(pid, "run-held", "In Progress", {:shutdown, {:host_held, :no_free_slot}}, run_kind: :pr)

      assert log =~ "PR runs are not retried"
      assert ticket_events(@repo_key, @issue_id, "run.ended") == []

      assert [%{status: "held", error: "The run is held: every host that takes its runs is full."}] =
               Enum.filter(RunStore.list_runs(@repo_key, :all), &(&1.run_id == "run-held"))
    end
  end

  describe "a run Grooming left to the ticket's next dispatch" do
    setup do
      :ok = RunStore.clear()
    end

    test "never started: no continuation follows it, its claim is released and it records no end" do
      pid = start_orchestrator(:GroomAgain)

      log = send_down(pid, "run-groomed", "Todo", {:shutdown, :groom_again}, records_own_start: true)
      state = :sys.get_state(pid)

      assert log =~ "reason=:groom_again"
      refute log =~ "no continuation is scheduled"
      refute log =~ "Agent task exited"
      refute Map.has_key?(state.retry_attempts, @issue_id)
      refute MapSet.member?(state.claimed, @issue_id)
      assert RunStore.list_retries(@repo_key) == []
      assert ticket_events(@repo_key, @issue_id, "run.ended") == []
      assert ticket_dispatches(@issue_id) == []
    end
  end

  describe "a run that started after the Conductor's turn and ended with its ticket held" do
    setup do
      :ok = RunStore.clear()
    end

    test "is completed in the run history though the ticket's events cannot be read" do
      pid = start_orchestrator(:HeldUnreadable)
      run = %{run_id: "run-held", repo_key: @repo_key, issue_id: @issue_id}
      :ok = RunStore.put_run(Map.merge(run, %{status: "running", started_at: DateTime.utc_now()}))

      request = %{
        title: "Which list?",
        question: "Is it the ticket list or the run list?",
        why: "The ask names no list.",
        if_unanswered: "The ticket stays paused.",
        recommendation_reason: "It has the filter.",
        options: [%{label: "The ticket list", effect: "It goes on.", recommended: true}, %{label: "The run list", effect: "It goes on.", recommended: false}]
      }

      {:ok, _question} = Questions.ask({:ticket, @repo_key, @issue_id}, request, [])

      run_store_table_unreadable(:symphony_run_store_ticket_events, fn ->
        assert send_down(pid, "run-held", "In Progress", :normal, records_own_start: true) =~ "reason=:held"
        :sys.get_state(pid)
      end)

      assert [%{status: "success"}] = RunStore.list_runs(@repo_key, :all)
    end
  end

  describe "a step of a ticket's plan that cannot run now" do
    setup do
      :ok = RunStore.clear()
    end

    test "is tried again later as a failed run is, and leaves no run" do
      pid = start_orchestrator(:GroomWait)
      log = send_down(pid, "run-groomed", "Todo", {:shutdown, {:conductor_wait, "the Conductor's model API could not be reached"}}, records_own_start: true)
      state = :sys.get_state(pid)

      assert log =~ "The Conductor's turn before the run waits for issue_id=#{@issue_id}: the Conductor's model API could not be reached"
      assert %{attempt: 1, error: "The Conductor's turn before the next run waits: the Conductor's model API could not be reached."} = state.retry_attempts[@issue_id]
      assert ticket_events(@repo_key, @issue_id, "run.ended") == []
      assert ticket_dispatches(@issue_id) == []
    end
  end

  describe "a run's transcript" do
    @session "5f0c6a52-0e4b-4c4f-9d8e-2a1b3c4d5e6f"
    @workspace "/Users/tonypine/symphony-workspaces/symphony/TP-1082"
    @transcript ~s({"type":"user","message":"Implement TP-1082"}\n{"type":"assistant"}\n)

    setup do
      :ok = RunStore.clear()
      root = Path.join(System.tmp_dir!(), "symphony-claude-projects-#{System.unique_integer([:positive])}")
      File.mkdir_p!(root)
      File.rm_rf!(Paths.artifacts_dir())
      Application.put_env(:symphony_elixir, :claude_projects_dir, root)

      on_exit(fn ->
        Application.delete_env(:symphony_elixir, :claude_projects_dir)
        File.rm_rf(root)
        File.rm_rf(Paths.artifacts_dir())
      end)

      %{root: root, own: Path.join([root, "-Users-tonypine-symphony-workspaces-symphony-TP-1082", @session <> ".jsonl"])}
    end

    defp not_kept_notes, do: for(%{payload: %{text: text}} <- TicketEvents.query(@issue_id, types: ["note"], limit: :all), text =~ "could not be kept", do: text)

    test "a Claude Code run ends naming its transcript, which opens from the artifacts directory", %{own: own} do
      write!(own, @transcript)
      pid = start_orchestrator(:TranscriptKept)
      log = await_tasks(fn -> send_down(pid, "run-1", "In Progress", :normal, claude_run()) end)

      assert [%{payload: payload, artifacts: [id], summary: summary}] = run_ended()
      assert payload.transcript == id
      assert String.ends_with?(summary.detail, "transcript")
      assert {:ok, %{kind: "transcript", mime: "application/x-ndjson", run_id: "run-1", repo_key: @repo_key, issue_id: @issue_id, references: 1}} = Artifacts.get(id)
      assert {:ok, path} = Artifacts.path(id)
      assert File.read!(path) == @transcript
      refute log =~ "transcript"
    end

    test "a run whose transcript can't be found ends as before, with no transcript and no error", %{own: own} do
      pid = start_orchestrator(:TranscriptMissing)
      log = send_down(pid, "run-1", "In Progress", :normal, claude_run())

      assert [%{payload: payload, artifacts: []}] = run_ended()
      refute Map.has_key?(payload, :transcript)
      refute payload.exit =~ "failed"
      refute log =~ "transcript"
      refute log =~ "[error]"

      # A Codex run, a run on a remote worker and a run with no session id have none, even beside a transcript.
      write!(own, @transcript)

      for {run_id, entry} <- [
            {"run-codex", agent_module: Codex.AppServer},
            {"run-remote", worker_host: "worker-1"},
            {"run-unnamed", session_id: nil}
          ] do
        send_down(pid, run_id, "In Progress", :normal, Keyword.merge(claude_run(), entry))
        assert [%{artifacts: [], payload: payload}] = run_ended(run_id)
        refute Map.has_key?(payload, :transcript)
      end

      assert Artifacts.list() == []
    end

    test "a run on a host ends with the session its runner sent, on this Mac or not" do
      run = %{repo_key: @repo_key, issue_id: @issue_id, run_id: "run-1"}
      {:ok, [id]} = LocalSink.ingest_artifact(run, @transcript, %{kind: "transcript", label: "Session", extension: ".jsonl"})
      session = %{"session_id" => @session}
      reported = &TicketEvents.record(@repo_key, @issue_id, "agent.event", %{run_id: "run-1", kind: &1, data: &2}, [run_id: "run-1"] ++ &3)
      {:ok, _event} = reported.("session", session, [])
      {:ok, _event} = reported.("transcript", Map.put(session, "run_ids", ["run-1"]), artifacts: [id])
      pid = start_orchestrator(:TranscriptSent)

      send_down(pid, "run-1", "In Progress", :normal, Keyword.put(claude_run(), :worker_host, "linux-vm"))

      assert [%{artifacts: [^id]}] = run_ended()
    end

    test "a reported path outside Claude Code's projects folder, or not .jsonl, is not ingested", %{root: root} do
      outside = write!(Path.join(System.tmp_dir!(), "symphony-outside-#{System.unique_integer([:positive])}/session.jsonl"), @transcript)
      on_exit(fn -> File.rm_rf(Path.dirname(outside)) end)
      not_jsonl = write!(Path.join([root, "-w", "session.txt"]), @transcript)
      pid = start_orchestrator(:TranscriptOutside)

      for {run_id, reported} <- [{"run-1", outside}, {"run-2", not_jsonl}] do
        log = send_down(pid, run_id, "In Progress", :normal, Keyword.put(claude_run(), :transcript_path, reported))

        assert log =~ "Ignoring the reported transcript path #{inspect(reported)}"
        assert [%{artifacts: [], payload: payload}] = run_ended(run_id)
        refute Map.has_key?(payload, :transcript)
      end

      assert Artifacts.list() == []
    end

    test "two runs with byte-identical transcripts share one artifact", %{root: root, own: own} do
      write!(own, @transcript)
      reported = write!(Path.join([root, "-elsewhere", "copy.jsonl"]), @transcript)
      pid = start_orchestrator(:TranscriptShared)

      await_tasks(fn -> send_down(pid, "run-1", "In Progress", :normal, claude_run()) end)
      await_tasks(fn -> send_down(pid, "run-2", "In Progress", :normal, Keyword.put(claude_run(), :transcript_path, reported)) end)

      assert [%{id: id, references: 2, run_id: "run-1"}] = Artifacts.list()
      ended = run_ended()
      assert Enum.map(ended, &{&1.run_id, &1.artifacts, &1.payload.transcript}) == [{"run-1", [id], id}, {"run-2", [id], id}]

      # The same run's end delivered again ingests nothing a second time.
      await_tasks(fn -> send_down(pid, "run-2", "In Progress", :normal, claude_run()) end)
      assert [%{references: 2}] = Artifacts.list()
      assert length(run_ended()) == 2
    end

    test "the orchestrator handles the end of the run without waiting on the copy, which keeps the time the run ended", %{own: own} do
      write!(own, @transcript)
      pid = start_orchestrator(:TranscriptAsync)
      test_pid = self()

      # The artifacts table is locked, so the copy waits until the test lets it go.
      locker =
        spawn(fn ->
          :mnesia.transaction(fn ->
            :mnesia.lock({:table, :symphony_run_store_artifacts}, :write)
            send(test_pid, :locked)
            receive do: (:release -> :ok)
          end)
        end)

      assert_receive :locked
      before_end = DateTime.utc_now()

      await_tasks(fn ->
        send_down(pid, "run-1", "In Progress", :normal, claude_run())
        refute Map.has_key?(:sys.get_state(pid).running, @issue_id)
        assert run_ended() == []
        released = DateTime.utc_now()
        send(locker, :release)
        send(test_pid, {:released, released})
      end)

      assert_received {:released, released}
      assert [%{at: at, artifacts: [_id]}] = run_ended()
      assert DateTime.compare(at, before_end) != :lt and DateTime.compare(at, released) != :gt
    end

    test "a transcript larger than one artifact is kept in parts, all on run.ended", %{own: own} do
      write_workflow_file!(Workflow.workflow_file_path())
      File.write!(Workflow.symphony_file_path(), "ledger:\n  artifact_max_bytes: 200\n", [:append])
      Cache.clear()
      entries = for number <- 1..3, do: Jason.encode!(%{n: number, text: String.duplicate("x", 100)}) <> "\n"
      write!(own, Enum.join(entries))
      pid = start_orchestrator(:TranscriptInParts)

      log = await_tasks(fn -> send_down(pid, "run-1", "In Progress", :normal, claude_run()) end)

      assert [%{artifacts: [first | _rest] = ids, payload: %{transcript: first}}] = run_ended()
      kept = for id <- ids, {:ok, path} = Artifacts.path(id), do: File.read!(path)
      assert kept == entries
      assert {:ok, %{kind: "transcript", label: "Agent session #{@session}, part 1 of 3"}} = Artifacts.get(first)
      refute log =~ "without its transcript"
    end

    test "a transcript the store refuses leaves run.ended without it, logged once", %{own: own} do
      write!(own, "not json lines\n")
      pid = start_orchestrator(:TranscriptRefused)
      log = await_tasks(fn -> send_down(pid, "run-1", "In Progress", :normal, claude_run()) end)

      assert [_once] = Regex.scan(~r/Recording run.ended without its transcript on issue_id=#{@issue_id} run_id=run-1: :unsupported_mime/, log)
      assert [%{artifacts: [], payload: payload}] = run_ended()
      refute Map.has_key?(payload, :transcript)
      assert Artifacts.list() == []
      assert ["The agent's session of run run-1 could not be kept: " <> _why] = not_kept_notes()
    end

    test "a copy that can't start leaves run.ended without the transcript, logged", %{own: own} do
      write!(own, @transcript)
      pid = start_orchestrator(:TranscriptNoTask)
      assert :ok = Supervisor.terminate_child(SymphonyElixir.Supervisor, SymphonyElixir.TaskSupervisor)

      log = send_down(pid, "run-1", "In Progress", :normal, claude_run())

      assert log =~ "Recording run.ended without its transcript on issue_id=#{@issue_id} run_id=run-1: :task_supervisor_unavailable"
      assert [%{artifacts: [], payload: payload}] = run_ended()
      refute Map.has_key?(payload, :transcript)
      assert ["The agent's session of run run-1 could not be kept: " <> _why] = not_kept_notes()
    end
  end

  for {cut_off, exit} <- [
        host_restarted: "cut off: its host restarted",
        out_of_memory: "cut off: its host ran out of memory for its runs",
        symphony_unreachable: "cut off: its host could not reach Symphony"
      ] do
    test "runs cut off by #{cut_off} count no try and no dispatch, ask nobody, and are followed at once" do
      :ok = RunStore.clear()
      pid = start_orchestrator(:"CutOffUncounted_#{unquote(cut_off)}")

      for n <- 1..5 do
        :ok = put_dispatch(@repo_key, @issue_id, %{kind: :implementation, run_id: "run-#{n}", state: "In Progress"})
        send_down(pid, "run-#{n}", "In Progress", {unquote(cut_off), "Host symphony-host cut off run run-#{n}."})
        retry = :sys.get_state(pid).retry_attempts[@issue_id]
        assert %{delay_type: :host_restart, attempt: 1, error: nil} = retry
        assert retry.due_at_ms - System.monotonic_time(:millisecond) <= 1_000
      end

      assert ticket_dispatches(@issue_id) == []
      ended = ticket_events(@repo_key, @issue_id, "run.ended")
      assert Enum.map(ended, fn {_type, payload} -> {payload.exit, payload.counted} end) == List.duplicate({unquote(exit), false}, 5)
      refute Pauses.paused?({:ticket, @repo_key, @issue_id})
    end
  end

  describe "an epic review waiting for CI" do
    @sha "26758a2471558f89fc0411dcf1f81aa82c0e1dc4"
    @runs [%{workflow_name: "release", url: "https://github.com/acme/app/actions/runs/1"}, %{workflow_name: "macos", url: nil, id: 2}]

    test "five waits in ten minutes count no run and set no dispatch-loop hold" do
      :ok = RunStore.clear()
      pid = start_orchestrator(:CiWaitUncounted)

      for n <- 1..5 do
        run = %{kind: :epic_review, run_id: "run-#{n}", state: "Epic Review"}
        :ok = put_dispatch(@repo_key, @issue_id, run)
        send_down(pid, "run-#{n}", "Epic Review", {:ci_pending, %{sha: @sha, runs: @runs}})
        assert %{delay_type: :ci_wait} = :sys.get_state(pid).retry_attempts[@issue_id]
      end

      assert ticket_dispatches(@issue_id) == []
      assert [%{name: "ci_wait_started", details: %{sha: @sha}}] = Enum.filter(ticket_signals(@issue_id), &(&1.name =~ "ci_wait"))
      # The orchestrator's signal also yields its event.
      assert [{"note", %{text: "Waiting for CI · sha #{@sha} (ci_wait_started)"}}] = ticket_events(@repo_key, @issue_id, "note")
      # Each run still records its end, uncounted.
      ended = ticket_events(@repo_key, @issue_id, "run.ended")
      assert Enum.map(ended, fn {_type, payload} -> {payload.run_id, payload.exit, payload.counted} end) == for(n <- 1..5, do: {"run-#{n}", "waiting for CI", false})

      attempt = %{kind: :epic_review, state: "Epic Review", head: nil}
      assert DispatchLoop.check(ticket_dispatches(@issue_id), attempt, DispatchLoop.limits(Config.settings!().watchdog), DateTime.utc_now()) == :ok
      refute Pauses.paused?({:ticket, @repo_key, @issue_id})
    end

    test "a wait that lasted an hour holds the ticket, naming the commit and the workflows still running" do
      started = DateTime.add(DateTime.utc_now(), -61 * 60, :second)
      :ok = put_signal(@repo_key, @issue_id, "ci_wait_started", %{sha: @sha}, started)
      pid = start_orchestrator(:CiWaitHeld)

      log = send_down(pid, "run-1", "Epic Review", {:ci_pending, %{sha: @sha, runs: @runs}})

      state = :sys.get_state(pid)
      refute Map.has_key?(state.retry_attempts, @issue_id)
      refute MapSet.member?(state.claimed, @issue_id)

      assert log =~ "[error] Holding #{@identifier} instead of waiting longer for CI: ci_wait: CI on 26758a247155 was still running after 61 minutes"
      assert log =~ "Still running: release (https://github.com/acme/app/actions/runs/1), macos (2)"

      # The ticket waits for CI on the commit, which the Director may release (TP-1250).
      assert {:ok, %{reasons: [%{text: "Waiting for CI on 26758a247155 to finish", releasable: true}]}} = Pauses.get({:ticket, @repo_key, @issue_id})

      # The wait's signal ends it: once unblocked, the next wait on the commit starts from zero.
      assert [%{name: "ci_wait", details: %{sha: @sha}} | _rest] = ticket_signals(@issue_id)
      assert CiWait.since(ticket_signals(@issue_id), @sha) == nil
    end

    test "a pause the store fails to write leaves the wait running, so the next exit tries it again" do
      started = DateTime.add(DateTime.utc_now(), -61 * 60, :second)
      :ok = put_signal(@repo_key, @issue_id, "ci_wait_started", %{sha: @sha}, started)
      pid = start_orchestrator(:CiWaitHoldFailed)

      {:atomic, :ok} = :mnesia.change_table_access_mode(:symphony_run_store_ticket_index, :read_only)
      on_exit(fn -> :mnesia.change_table_access_mode(:symphony_run_store_ticket_index, :read_write) end)

      log = send_down(pid, "run-1", "Epic Review", {:ci_pending, %{sha: @sha, runs: @runs}})

      assert log =~ "[error] Failed to hold #{@identifier} after waiting for CI too long; retrying after CI"
      refute log =~ "Holding #{@identifier}"
      assert %{delay_type: :ci_wait} = :sys.get_state(pid).retry_attempts[@issue_id]
      refute Pauses.paused?({:ticket, @repo_key, @issue_id})

      assert CiWait.since(ticket_signals(@issue_id), @sha) == started

      {:atomic, :ok} = :mnesia.change_table_access_mode(:symphony_run_store_ticket_index, :read_write)
      send_down(pid, "run-2", "Epic Review", {:ci_pending, %{sha: @sha, runs: @runs}})

      assert Pauses.paused?({:ticket, @repo_key, @issue_id})
      refute MapSet.member?(:sys.get_state(pid).claimed, @issue_id)
    end

    test "a wait on a newer commit starts again from zero" do
      started = DateTime.add(DateTime.utc_now(), -61 * 60, :second)
      :ok = put_signal(@repo_key, @issue_id, "ci_wait_started", %{sha: "older"}, started)
      pid = start_orchestrator(:CiWaitNewCommit)

      send_down(pid, "run-1", "Epic Review", {:ci_pending, %{sha: @sha, runs: @runs}})

      assert %{delay_type: :ci_wait} = :sys.get_state(pid).retry_attempts[@issue_id]
      refute Pauses.paused?({:ticket, @repo_key, @issue_id})
      assert [%{name: "ci_wait_started", details: %{sha: @sha}} | _rest] = ticket_signals(@issue_id)
    end
  end

  defp claude_run do
    [agent_module: ClaudeCode.AppServer, worker_host: nil, workspace_path: @workspace, session_id: @session]
  end

  defp run_ended(run_id \\ nil) do
    opts = if run_id, do: [types: ["run.ended"], run_id: run_id], else: [types: ["run.ended"]]
    RunStore.list_ticket_events(@issue_id, opts)
  end

  defp write!(path, contents) do
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, contents)
    path
  end

  # Runs `fun`, then waits for the tasks it started under the shared TaskSupervisor, and returns
  # the log of both.
  defp await_tasks(fun) do
    before = Task.Supervisor.children(SymphonyElixir.TaskSupervisor)

    capture_log(fn ->
      fun.()

      for task <- Task.Supervisor.children(SymphonyElixir.TaskSupervisor) -- before do
        ref = Process.monitor(task)
        assert_receive {:DOWN, ^ref, :process, ^task, _reason}, 5_000
      end
    end)
  end

  defp put_observed_head!(commit_sha) do
    :ok = RunStore.put_ci_check(%{repo_key: @repo_key, issue_id: @issue_id, status: "watching", last_observed_sha: commit_sha})
  end

  defp start_retry(name) do
    file_tickets!(Application.get_env(:symphony_elixir, :memory_tracker_issues, []), @repo_key)
    {:ok, pid} = Orchestrator.start_link(name: Module.concat(__MODULE__, name))
    on_exit(fn -> if Process.alive?(pid), do: Process.exit(pid, :normal) end)
    retry_token = make_ref()

    retry = %{
      attempt: 1,
      timer_ref: nil,
      retry_token: retry_token,
      due_at_ms: System.monotonic_time(:millisecond),
      identifier: @identifier,
      repo_key: @repo_key,
      delay_type: :continuation
    }

    :sys.replace_state(pid, fn state -> %{state | claimed: MapSet.new([@issue_id]), retry_attempts: %{@issue_id => retry}} end)
    send(pid, {:retry_issue, @issue_id, retry_token})
    pid
  end

  # A continuation retry of the ticket, delivered to a running orchestrator as its timer would.
  defp send_retry(pid, {issue_id, identifier} \\ {@issue_id, @identifier}) do
    retry_token = make_ref()

    retry = %{
      attempt: 1,
      timer_ref: nil,
      retry_token: retry_token,
      due_at_ms: System.monotonic_time(:millisecond),
      identifier: identifier,
      repo_key: @repo_key,
      delay_type: :continuation
    }

    :sys.replace_state(pid, fn state -> %{state | claimed: MapSet.put(state.claimed, issue_id), retry_attempts: Map.put(state.retry_attempts, issue_id, retry)} end)
    send(pid, {:retry_issue, issue_id, retry_token})
  end

  defp down(name, reason), do: name |> start_orchestrator() |> send_down("run-1", "In Progress", reason)

  defp start_orchestrator(name) do
    {:ok, pid} = Orchestrator.start_link(name: Module.concat(__MODULE__, name))
    on_exit(fn -> if Process.alive?(pid), do: Process.exit(pid, :normal) end)
    pid
  end

  # `entry` overrides the running entry's fields; `ticket: {issue_id, identifier}` names another ticket.
  defp send_down(pid, run_id, issue_state, reason, entry \\ []) do
    ref = make_ref()
    {{issue_id, identifier}, entry} = Keyword.pop(entry, :ticket, {@issue_id, @identifier})

    running_entry =
      Map.merge(
        %{
          pid: self(),
          ref: ref,
          run_id: run_id,
          repo_key: @repo_key,
          identifier: identifier,
          issue: %Issue{id: issue_id, identifier: identifier, state: issue_state, repo_key: @repo_key},
          started_at: DateTime.utc_now(),
          # The periodic snapshot can land between the state swap and the DOWN below, and it
          # reads these fields of every running entry.
          last_codex_timestamp: nil,
          last_codex_message: nil,
          last_codex_event: nil
        },
        Map.new(entry)
      )

    :sys.replace_state(pid, fn state -> %{state | running: %{issue_id => running_entry}, claimed: MapSet.new([issue_id])} end)

    capture_log(fn ->
      send(pid, {:DOWN, ref, :process, self(), reason})
      wait_for_state(pid, &(not Map.has_key?(&1.running, issue_id)))
    end)
  end

  # The ticket's running run once its start is on the ledger: its task records it after it took its place on a host.
  defp started_run_id(pid) do
    run_id = wait_for_state(pid, &Map.has_key?(&1.running, @issue_id)).running[@issue_id].run_id
    eventually(fn -> Enum.any?(RunStore.list_ticket_events(@issue_id, types: ["run.started"]), &(&1.run_id == run_id)) end)
    run_id
  end

  defp wait_for_state(pid, predicate, attempts \\ 100) do
    state = :sys.get_state(pid)

    cond do
      predicate.(state) ->
        state

      attempts == 0 ->
        flunk("timed out waiting for orchestrator state: #{inspect(state)}")

      true ->
        Process.sleep(10)
        wait_for_state(pid, predicate, attempts - 1)
    end
  end
end
