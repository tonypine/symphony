defmodule SymphonyElixir.OrchestratorTest do
  use SymphonyElixir.TestSupport

  alias SymphonyElixir.{DirectorMoves, Inbox, Pauses, Questions, TicketState}

  setup do
    test_root = Path.join(System.tmp_dir!(), "symphony-orchestrator-steps-#{System.unique_integer([:positive])}")
    File.mkdir_p!(test_root)

    write_workflow_file!(Workflow.workflow_file_path(),
      tracker_terminal_states: ["Done", "Canceled"],
      workspace_root: Path.join(test_root, "workspaces"),
      max_concurrent_agents: 1,
      agent_stall_timeout_ms: 1_000,
      watchdog: %{enabled: true, tick_interval_ms: 60_000, no_progress_threshold_ms: 1_000},
      quality_gate: %{enabled: false}
    )

    on_exit(fn ->
      Pauses.clear(:symphony)
      Application.delete_env(:symphony_elixir, :memory_tracker_issues)
      File.rm_rf(test_root)
    end)

    :ok
  end

  @machine %{id: "build", title: "Build", mode: "machine"}

  defp machine_notice, do: {:machine, Map.merge(@machine, %{started_at: DateTime.utc_now(), deadline: DateTime.add(DateTime.utc_now(), 600, :second)})}
  defp turn_wanted, do: {:turn_wanted, self(), %{id: "code", title: "Write the code", mode: "delegated"}}

  defp step(state, notice, issue_id \\ "walk-1") do
    {:noreply, state} = Orchestrator.handle_info({:run_step, issue_id, notice}, state)
    state
  end

  defp snapshot_of(state) do
    {:reply, snapshot, _state} = Orchestrator.handle_call(:snapshot, {self(), make_ref()}, state)
    snapshot
  end

  defp running_of(state, issue_id), do: state |> snapshot_of() |> Map.fetch!(:running) |> Enum.find(&(&1.issue_id == issue_id))

  test "TP-1615: while a machine step runs the ticket is on that step with no session and keeps its slot: no other ticket starts" do
    walking = issue("walk-1", "TP-1", "In Progress")
    todo = issue("todo-1", "TP-2", "Todo")
    state = run(orchestrator_state(1), walking, session_id: "sess-1", agent_session: %{session: 1})

    refute Orchestrator.should_dispatch_issue_for_test(todo, state)

    state = step(state, machine_notice())

    refute Orchestrator.should_dispatch_issue_for_test(todo, state)
    assert Orchestrator.available_slots_for_test(state) == 0
    assert %{session_id: nil, agent_session: nil, step: %{id: "build", mode: "machine", waiting: nil}} = state.running["walk-1"]
    assert %{session_id: nil, step: snapshot_step} = running_of(state, "walk-1")
    assert %{id: "build", title: "Build", mode: "machine", started_at: %DateTime{}, waiting: nil} = snapshot_step
    assert state.cycle_requested or is_reference(state.tick_timer_ref)
  end

  test "TP-1615: the next agent turn of a run comes at once, between its turns its ticket keeps its slot, and nothing else starts" do
    state = orchestrator_state(1) |> run(issue("walk-1", "TP-1", "In Progress")) |> step(machine_notice())
    todo = issue("todo-1", "TP-2", "Todo")

    granted = step(state, turn_wanted())
    assert_received {:run_step_turn, "walk-1"}
    assert %{step: %{id: "code", waiting: nil}} = granted.running["walk-1"]
    refute Orchestrator.should_dispatch_issue_for_test(todo, granted)

    # Even with more runs than slots (the count lowered under them), the turn waits on no slot.
    crowded = state |> run(issue("other-1", "TP-3", "In Progress")) |> step(turn_wanted())
    assert_received {:run_step_turn, "walk-1"}
    assert %{step: %{waiting: nil}} = crowded.running["walk-1"]
    assert Orchestrator.available_slots_for_test(crowded) == 0
  end

  test "while Symphony is paused a run's next agent turn waits for the pause to lift" do
    {:ok, _pause} = Pauses.set(:symphony, Pauses.dispatch_reason("deploy window"))
    state = orchestrator_state(1) |> run(issue("walk-1", "TP-1", "In Progress")) |> step(machine_notice()) |> step(turn_wanted())

    refute_received {:run_step_turn, "walk-1"}
    assert %{step: %{waiting: "pause"}} = running_of(state, "walk-1")

    {:ok, nil} = Pauses.clear(:symphony)
    state = step(state, turn_wanted())
    assert_received {:run_step_turn, "walk-1"}
    assert %{step: %{waiting: nil}} = state.running["walk-1"]
  end

  describe "an update's pause and a run between turns" do
    setup do
      :ok = RunStore.clear()
      :ok
    end

    defp update_waits(issue_id) do
      for %{type: "note", payload: %{signal: "update_wait"} = payload} <- RunStore.list_ticket_events(issue_id, []), do: payload
    end

    test "the turn waits with no session, and the ticket says what holds it, once per hold" do
      {:ok, _pause} = Pauses.set(:symphony, Pauses.dispatch_reason("updating to v0.0.1.856"))
      walked = issue("walk-1", "TP-1", "In Progress")
      state = orchestrator_state(1) |> run(walked, session_id: "sess-1") |> step(machine_notice()) |> step(turn_wanted())

      refute_received {:run_step_turn, "walk-1"}
      assert %{session_id: nil, step: %{waiting: "pause"}} = running_of(state, "walk-1")

      assert [%{text: text, signal_details: %{version: "0.0.1.856", step: "code"}}] = update_waits("walk-1")
      assert text =~ "Its next agent turn waits for the update"

      # Every later cycle holds the same turn: one signal for the hold.
      {:noreply, state} = Orchestrator.handle_info({:ticket_record, "default", "walk-1", :changed, [:pause]}, state)
      assert %{step: %{waiting: "pause"}} = running_of(state, "walk-1")
      assert [_one] = update_waits("walk-1")

      # The update called off, the run goes on.
      {:ok, nil} = Pauses.clear(:symphony)
      {:noreply, state} = Orchestrator.handle_info({:ticket_record, "default", "walk-1", :changed, [:pause]}, state)
      assert_received {:run_step_turn, "walk-1"}
      assert %{step: %{waiting: nil}} = state.running["walk-1"]
    end

    test "a pause of the Director's records no update on the ticket" do
      {:ok, _pause} = Pauses.set(:symphony, Pauses.dispatch_reason("deploy window"))
      state = orchestrator_state(1) |> run(issue("walk-1", "TP-1", "In Progress")) |> step(machine_notice()) |> step(turn_wanted())

      assert %{step: %{waiting: "pause"}} = running_of(state, "walk-1")
      assert update_waits("walk-1") == []
    end
  end

  test "neither watchdog stops a run on a machine step or waiting for its turn" do
    long_ago = DateTime.add(DateTime.utc_now(), -3_600, :second)
    building = {:machine, Map.merge(@machine, %{started_at: long_ago, deadline: DateTime.add(DateTime.utc_now(), 600, :second)})}

    state =
      orchestrator_state(3)
      |> run(issue("walk-1", "TP-1", "In Progress"), last_codex_timestamp: long_ago, last_event_at: long_ago)
      |> run(issue("walk-2", "TP-2", "In Progress"), last_codex_timestamp: long_ago, last_event_at: long_ago)
      |> run(issue("walk-3", "TP-3", "In Progress"), last_event_at: long_ago, session_id: "sess-3")
      |> run(issue("walk-4", "TP-4", "In Progress"), last_event_at: long_ago, session_id: "sess-4")
      |> step(building, "walk-1")
      |> put_in([Access.key(:running), "walk-1", :last_event_at], long_ago)
      |> step(building, "walk-3")
      |> put_in([Access.key(:running), "walk-3", :last_event_at], long_ago)
      |> put_in([Access.key(:running), "walk-2", :step], %{id: "code", title: "Write the code", mode: "delegated", waiting: :slot, waiter: self(), started_at: long_ago})
      |> put_in([Access.key(:running), "walk-4", :step], %{id: "code", title: "Write the code", mode: "delegated", waiting: :pause, waiter: self(), started_at: long_ago})

    state = Orchestrator.run_watchdogs_for_test(state)

    assert Enum.sort(Map.keys(state.running)) == ["walk-1", "walk-2", "walk-3", "walk-4"]
  end

  describe "a step paused on a Question" do
    setup do
      :ok = RunStore.clear()
      :ok
    end

    defp ask!(issue_id, repo_key \\ "default") do
      request = %{
        title: "Pick the settings layout",
        question: "Which layout should the settings page use: one column or two?",
        why: "The ticket shows both layouts. Only you can say which one it wants.",
        if_unanswered: "The ticket stays paused on its code step.",
        recommendation_reason: "One column matches the rest of the app.",
        options: [%{label: "One column", effect: "The run builds one column.", recommended: true}, %{label: "Two columns", effect: "The run builds two."}]
      }

      {:ok, question} = Questions.ask({:ticket, repo_key, issue_id}, request, asked_by: %{kind: :run, name: "The run"}, request: true)
      question
    end

    defp answer_wanted(question), do: {:answer_wanted, self(), %{id: "code", title: "Write the code", mode: "delegated"}, question.id}

    test "TP-1615: holds no session but keeps its slot, shows on its step as paused on the answer, and the answer gives it its turn at once" do
      question = ask!("walk-1")
      state = orchestrator_state(1) |> run(issue("walk-1", "TP-1", "In Progress"), session_id: "sess-1", agent_session: %{session: 1})

      state = step(state, answer_wanted(question))
      refute_received {:run_step_turn, "walk-1"}
      refute Orchestrator.should_dispatch_issue_for_test(issue("todo-1", "TP-2", "Todo"), state)
      assert %{session_id: nil, agent_session: nil} = state.running["walk-1"]
      assert %{session_id: nil, step: %{id: "code", waiting: "answer", question_id: question_id}} = running_of(state, "walk-1")
      assert question_id == question.id

      # The watchdogs hold off: it waits on a person.
      long_ago = DateTime.add(DateTime.utc_now(), -3_600, :second)
      aged = state |> put_in([Access.key(:running), "walk-1", :last_event_at], long_ago) |> Orchestrator.run_watchdogs_for_test()
      assert Map.has_key?(aged.running, "walk-1")

      # A pause change that leaves it open changes nothing; the answer's gives it its turn.
      {:noreply, state} = Orchestrator.handle_info({:ticket_record, "default", "walk-1", :changed, [:pause]}, state)
      refute_received {:run_step_turn, "walk-1"}

      {:ok, _answered} = Questions.answer({:ticket, "default", "walk-1"}, question.id, "Two columns")
      {:noreply, state} = Orchestrator.handle_info({:ticket_record, "default", "walk-1", :changed, [:pause]}, state)
      assert_received {:run_step_turn, "walk-1"}
      assert %{step: %{waiting: nil}} = state.running["walk-1"]
    end

    for {kind, step} <- [{"machine", %{id: "tests", title: "Tests and coverage", mode: "machine"}}, {"agent", %{id: "code", title: "Write the code", mode: "delegated"}}] do
      test "a #{kind} step's Question lists in the Inbox the moment it pauses, as a question with no run does, and answering it there resumes the step" do
        server = :"step_question_inbox_#{System.unique_integer([:positive])}"
        start_supervised!({DirectorMoves, name: server})
        walking = issue("walk-1", "TP-1", "In Progress")
        repo_key = Config.repo_key!()
        ticket = {:ticket, repo_key, "walk-1"}
        inbox = [name: {:test, make_ref()}, github_repos: %{}, pull_request: fn url -> flunk("read #{url} from GitHub") end]

        :ok = RunStore.put_ticket_state(TicketState.new(repo_key, "walk-1", %{issue_identifier: "TP-1", title: "Ticket TP-1", phase: "In Progress"}))
        Application.put_env(:symphony_elixir, :memory_tracker_issues, [walking])
        question = ask!("walk-1", repo_key)
        state = %{orchestrator_state(1) | repo_key: repo_key} |> run(walking)

        # The turn that asked it still runs: the ticket is working.
        assert state |> snapshot_of() |> Inbox.items(inbox) == []

        state = step(state, {:answer_wanted, self(), unquote(Macro.escape(step)), question.id})

        assert [%{kind: :action, identifier: "TP-1", review: %{question_id: question_id}} = row] = state |> snapshot_of() |> Inbox.items(inbox)
        assert question_id == question.id
        assert row == %{running: []} |> Inbox.items(inbox) |> hd()
        assert {:ok, %{reasons: [%{kind: :question}]}} = Pauses.get(ticket)

        pick = [%{question: question.question, answer: "Two columns"}]
        assert {:ok, %{move: "decide"}} = DirectorMoves.move(:decide, "TP-1", %{picks: pick, question_id: question.id}, server: server)
        assert {:ok, nil} = Pauses.get(ticket)

        {:noreply, state} = Orchestrator.handle_info({:ticket_record, repo_key, "walk-1", :changed, [:pause]}, state)
        assert_received {:run_step_turn, "walk-1"}
        assert state |> snapshot_of() |> Inbox.items(inbox) == []
      end
    end

    test "an answer while Symphony is paused waits for the pause to lift, and one already given grants the turn at once" do
      question = ask!("walk-1")
      {:ok, _answered} = Questions.answer({:ticket, "default", "walk-1"}, question.id, "1")
      {:ok, _pause} = Pauses.set(:symphony, Pauses.dispatch_reason("deploy window"))

      state = orchestrator_state(1) |> run(issue("walk-1", "TP-1", "In Progress")) |> step(answer_wanted(question))
      refute_received {:run_step_turn, "walk-1"}
      assert %{step: %{waiting: "pause", question_id: nil}} = running_of(state, "walk-1")

      {:ok, nil} = Pauses.clear(:symphony)
      state = step(state, answer_wanted(question))
      assert_received {:run_step_turn, "walk-1"}
      assert %{step: %{waiting: nil}} = state.running["walk-1"]
    end

    test "a Question withdrawn (Cancel) ends the run, once" do
      question = ask!("walk-1")
      state = orchestrator_state(1) |> run(issue("walk-1", "TP-1", "In Progress")) |> step(answer_wanted(question))

      {:ok, _withdrawn} = Questions.withdraw({:ticket, "default", "walk-1"}, question.id, "The ticket was cancelled.")
      {:noreply, state} = Orchestrator.handle_info({:ticket_record, "default", "walk-1", :changed, [:pause]}, state)
      assert_received {:run_step_question_ended, "walk-1"}
      assert %{step: %{waiting: "ended"}} = running_of(state, "walk-1")

      {:noreply, _state} = Orchestrator.handle_info({:ticket_record, "default", "walk-1", :changed, [:pause]}, state)
      refute_received {:run_step_question_ended, "walk-1"}
      refute_received {:run_step_turn, "walk-1"}
    end
  end

  describe "a coding run on a host" do
    setup do
      :ok = RunStore.clear()
      :ok
    end

    defp on_host(state, issue_id, run_id, host_id \\ "host-7") do
      {:noreply, state} = Orchestrator.handle_info({:host_run, issue_id, %{run_id: run_id, host_id: host_id}}, state)
      state
    end

    test "is marked with its host once its task sent it there, and never by another run's task" do
      state = orchestrator_state(1) |> run(issue("walk-1", "TP-1", "In Progress"), run_id: "run-host")

      assert on_host(state, "walk-1", "run-earlier") == state
      assert on_host(state, "gone", "run-host") == state

      state = on_host(state, "walk-1", "run-host")
      assert %{host_run: %{host_id: "host-7"}} = state.running["walk-1"]
      assert %{step: nil} = running_of(state, "walk-1")
    end

    test "sets up until its task says its agent works, naming the step it is on" do
      state = orchestrator_state(1) |> run(issue("walk-1", "TP-1", "In Progress"), run_id: "run-host") |> on_host("walk-1", "run-host")
      assert %{host_run: %{setup: %{phase: "setting_up"}}} = state.running["walk-1"]

      step = %{phase: "setting_up", step: "Pull the run image", started_at: "t1", bytes_done: 4, bytes_total: 10}
      {:noreply, state} = Orchestrator.handle_info({:host_run_setup, "walk-1", "run-host", step}, state)
      assert %{host_run: %{setup: ^step}} = state.running["walk-1"]

      # Another run's setup, or one of a ticket not running, changes nothing.
      assert {:noreply, ^state} = Orchestrator.handle_info({:host_run_setup, "walk-1", "run-earlier", %{phase: "running"}}, state)
      assert {:noreply, ^state} = Orchestrator.handle_info({:host_run_setup, "gone", "run-host", %{phase: "running"}}, state)

      {:noreply, state} = Orchestrator.handle_info({:host_run_setup, "walk-1", "run-host", %{phase: "running"}}, state)
      assert %{host_run: %{setup: %{phase: "running"}}} = state.running["walk-1"]
    end

    test "counts its turns and keeps its last message and live lines from what its agent reported" do
      state = orchestrator_state(1) |> run(issue("walk-1", "TP-1", "In Progress"), run_id: "run-host") |> on_host("walk-1", "run-host")
      at = DateTime.utc_now()
      turns = state.running["walk-1"].turn_count

      updates = [
        %{event: :session_started, timestamp: at, session_id: "s-1", payload: %{session_id: "s-1"}},
        %{event: :tool_use, timestamp: at, payload: %{method: "item/tool/call", params: %{tool: "Edit", file: "lib/a.ex"}}},
        %{event: :agent_text, timestamp: at, payload: %{method: "agent_message_delta", params: %{msg: %{content: "Writing the change."}}}}
      ]

      state =
        Enum.reduce(updates, state, fn update, state ->
          {:noreply, state} = Orchestrator.handle_info({:codex_worker_update, "walk-1", update}, state)
          state
        end)

      running = running_of(state, "walk-1")
      assert running.turn_count == turns + 1
      assert %{event: :agent_text} = running.last_codex_message
      assert [%{event: :session_started}, %{event: :tool_use}, %{event: :agent_text}] = running.transcript_buffer
    end

    test "is left to its host by both watchdogs, however long it shows nothing here" do
      long_ago = DateTime.add(DateTime.utc_now(), -3_600, :second)

      silent = [run_id: "run-host", last_codex_timestamp: long_ago, last_event_at: long_ago, started_at: long_ago]

      state =
        orchestrator_state(1)
        |> run(issue("walk-1", "TP-1", "In Progress"), silent)
        |> on_host("walk-1", "run-host")
        |> Orchestrator.run_watchdogs_for_test()

      assert Map.keys(state.running) == ["walk-1"]
    end

    test "shows on the step of the question it asked, which the Inbox lists, until it is answered" do
      walking = issue("walk-1", "TP-1", "In Progress")
      repo_key = Config.repo_key!()
      inbox = [name: {:test, make_ref()}, github_repos: %{}, pull_request: fn url -> flunk("read #{url} from GitHub") end]
      :ok = RunStore.put_ticket_state(TicketState.new(repo_key, "walk-1", %{issue_identifier: "TP-1", title: "Ticket TP-1", phase: "In Progress"}))
      Application.put_env(:symphony_elixir, :memory_tracker_issues, [walking])

      state =
        %{orchestrator_state(1) | repo_key: repo_key}
        |> run(walking, run_id: "run-host", repo_key: repo_key)
        |> on_host("walk-1", "run-host")

      assert state |> snapshot_of() |> Inbox.items(inbox) == []

      request = %{
        title: "Pick the settings layout",
        question: "Which layout should the settings page use: one column or two?",
        why: "The ticket shows both layouts. Only you can say which one it wants.",
        if_unanswered: "The ticket stays paused on its code step.",
        recommendation_reason: "One column matches the rest of the app.",
        options: [%{label: "One column", effect: "The run builds one column.", recommended: true}, %{label: "Two columns", effect: "The run builds two."}]
      }

      {:ok, question} = Questions.ask({:ticket, repo_key, "walk-1"}, request, asked_by: %{kind: :run, name: "The run", run_id: "run-host"}, step: "code")

      assert %{step: %{id: "code", waiting: "answer", question_id: question_id}} = running_of(state, "walk-1")
      assert question_id == question.id
      assert [%{kind: :action, identifier: "TP-1", review: %{question_id: ^question_id}}] = state |> snapshot_of() |> Inbox.items(inbox)

      {:ok, _answered} = Questions.answer({:ticket, repo_key, "walk-1"}, question.id, "Two columns")
      assert %{step: nil} = running_of(state, "walk-1")
    end
  end

  test "a step notice for a run that already ended changes nothing" do
    state = orchestrator_state(1)
    assert step(state, machine_notice(), "gone") == state
  end

  # SY-98: a cycle that found the gate's task in flight ended at once and cleared
  # `poll_check_in_progress` while the cycle that started the task went on. The deferred cycle the
  # task's end asked for was a tick at 0; the first cycle's end (here a cycle skipped because the
  # poll task is in flight, in CI the readiness check's result) replaced it with the repo's next
  # poll, 30 seconds away, so the ticket waited for that poll.
  test "a cycle that ends keeps a tick asked for sooner rather than moving it to the next poll" do
    token = make_ref()

    state = %{
      orchestrator_state(1)
      | poll_interval_ms: 30_000,
        repo_poll_task_ref: make_ref(),
        tick_timer_ref: make_ref(),
        tick_token: token,
        next_poll_due_at_ms: System.monotonic_time(:millisecond)
    }

    {:noreply, ended} = Orchestrator.handle_info(:run_poll_cycle, state)

    assert ended.tick_token == token
    refute ended.poll_check_in_progress
    {:noreply, ticked} = Orchestrator.handle_info({:tick, token}, ended)
    assert ticked.poll_check_in_progress
    assert_receive :run_poll_cycle, 1_000

    # With no tick due sooner, the cycle's end schedules the next one as before.
    no_tick = %{state | tick_timer_ref: nil, tick_token: nil, next_poll_due_at_ms: nil}
    {:noreply, idle} = Orchestrator.handle_info(:run_poll_cycle, no_tick)
    assert is_reference(idle.tick_timer_ref)
    refute idle.tick_token == token
    Process.cancel_timer(idle.tick_timer_ref)
  end

  test "a cycle asked for while a poll still reads runs once that poll ends, however it ends" do
    answered = fn ref -> {ref, {:repo_poll_result, :unreadable}} end
    crashed = fn ref -> {:DOWN, ref, :process, self(), :killed} end

    for poll_end <- [answered, crashed] do
      ref = make_ref()
      # The next poll is far away, and the poll in flight read its records before the change that asks.
      state = %{orchestrator_state(1) | poll_interval_ms: 60_000, repo_poll_task_ref: ref}

      capture_log(fn ->
        {:noreply, state} = Orchestrator.handle_info(:run_poll_cycle, state)
        assert state.cycle_deferred

        {:noreply, state} = Orchestrator.handle_info(poll_end.(ref), state)
        refute state.cycle_deferred
        assert state.next_poll_due_at_ms <= System.monotonic_time(:millisecond)
        assert_receive {:tick, token}
        assert token == state.tick_token
      end)

      # With the gate's task in flight it waits for that task's end: a cycle at once would only be deferred again.
      gated = %{state | quality_gate_tasks: %{make_ref() => :poll}}

      capture_log(fn ->
        {:noreply, gated} = Orchestrator.handle_info(:run_poll_cycle, gated)
        {:noreply, gated} = Orchestrator.handle_info(poll_end.(ref), gated)
        assert gated.cycle_deferred
        assert gated.next_poll_due_at_ms > System.monotonic_time(:millisecond)
      end)
    end
  end

  defp issue(id, identifier, state) do
    %Issue{id: id, identifier: identifier, title: "Ticket #{identifier}", description: "Do it", state: state, priority: 3, labels: [], url: "https://example.org/#{identifier}"}
  end

  defp run(state, %Issue{} = issue, attrs \\ []) do
    entry =
      Map.merge(
        %{
          pid: self(),
          ref: make_ref(),
          identifier: issue.identifier,
          issue: issue,
          run_profile: %{kind: :implementation, model: nil, effort: nil, provider: "anthropic"},
          session_id: nil,
          turn_count: 1,
          last_codex_message: nil,
          last_codex_timestamp: nil,
          last_codex_event: nil,
          started_at: DateTime.utc_now()
        },
        Map.new(attrs)
      )

    %{state | running: Map.put(state.running, issue.id, entry), claimed: MapSet.put(state.claimed, issue.id)}
  end

  defp orchestrator_state(max_total) do
    %Orchestrator.State{
      repo_key: "default",
      max_concurrent_agents: max_total,
      running: %{},
      claimed: MapSet.new(),
      codex_totals: %{input_tokens: 0, output_tokens: 0, total_tokens: 0, seconds_running: 0},
      retry_attempts: %{}
    }
  end
end
