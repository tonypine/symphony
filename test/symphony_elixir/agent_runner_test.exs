defmodule SymphonyElixir.AgentRunnerTest do
  use SymphonyElixir.TestSupport

  alias SymphonyElixir.AgentRunner.RunFailedError

  alias SymphonyElixir.AgentTools.Linear.CommentRegistry
  alias SymphonyElixir.{Artifacts, Pauses, Questions, TicketEvents}
  alias SymphonyElixir.Codex.DynamicTool
  alias SymphonyElixir.Config.Cache
  alias SymphonyElixir.PhaseSteps.Transcript

  @issue_id "issue-walk"
  @run_id "run-walk"
  @ticket {:ticket, "default", "issue-walk"}

  # The step list the walked runs follow: a code review's `phases` list, since a coding run walks
  # Symphony's central list in its runner's sandbox (`SymphonyElixir.Runner.Walk`), never here. A
  # types check and the related tests run between the code step and the hand off.
  @steps """
  phases:
    code_review:
      steps:
        - {id: code, title: Write the code, mode: delegated}
        - {id: types, title: Types and slow checks, mode: machine, command: mix compile --warnings-as-errors, on_fail: code}
        - {id: tests_related, title: Related tests, mode: machine, command: mix cover.changed, on_fail: code}
        - {id: handoff, title: Hand off, mode: delegated}
  """

  defmodule WalkAgent do
    # Coding-agent stand-in: reports each session start and stop and each turn with its prompt, and
    # in each turn changes `lib/app.ex` in the workspace, as an agent writing code does (unless
    # `:walk_agent_writes` is false), then does what
    # the test's script says (`:walk_agent_script`, called with the turn's number, prompt and
    # options); by default it records the delegated step the prompt names as passed, as an agent
    # does through `ticket_record`.
    def start_session(workspace, opts) do
      count = Application.get_env(:symphony_elixir, :walk_agent_sessions, 0) + 1
      Application.put_env(:symphony_elixir, :walk_agent_sessions, count)
      recipient = Application.fetch_env!(:symphony_elixir, :walk_agent_recipient)
      send(recipient, {:session_started, count})
      send(recipient, {:session_unlocks, count, Keyword.get(opts, :unlocked_paths)})
      {:ok, %{session: count, workspace: workspace}}
    end

    def run_turn(%{session: session, workspace: workspace}, prompt, _issue, opts) do
      count = Application.get_env(:symphony_elixir, :walk_agent_turns, 0) + 1
      Application.put_env(:symphony_elixir, :walk_agent_turns, count)
      if Application.get_env(:symphony_elixir, :walk_agent_writes, true), do: write_code(workspace, count)
      put_turn_phase(count)
      recipient = Application.fetch_env!(:symphony_elixir, :walk_agent_recipient)
      send(recipient, {:turn, count, session, prompt})
      send(recipient, {:turn_resumes, count, Keyword.get(opts, :resume_session_id)})
      script = Application.get_env(:symphony_elixir, :walk_agent_script, &record_step/3)

      case script.(count, prompt, opts) do
        {:return, result} -> result
        _done -> {:ok, %{session_id: "sess-#{count}"}}
      end
    end

    def record_step(_count, prompt, opts) do
      with [_match, id] <- Regex.run(~r/This turn is the `(\w+)` step/, prompt),
           true <- prompt =~ "End this step by recording `step.completed`" do
        payload = %{step_id: id, title: id, mode: "delegated", outcome: "passed"}
        run_id = Keyword.get(opts, :run_id)
        {:ok, _event} = TicketEvents.record("default", "issue-walk", "step.completed", payload, actor: {:agent, run_id, "implementation"}, run_id: run_id)
      end

      :ok
    end

    # The ticket stays in progress on its record for the test's number of turns, then is done: what
    # the run reads of it after each turn.
    defp put_turn_phase(count) do
      if active_turns = Application.get_env(:symphony_elixir, :walk_active_turns) do
        run_turn = count - Application.get_env(:symphony_elixir, :walk_agent_turns_base, 0)
        SymphonyElixir.TestSupport.put_ticket_phase("default", "issue-walk", if(run_turn > active_turns, do: "Done", else: "In Progress"))
      end
    end

    defp write_code(workspace, count) do
      File.mkdir_p!(Path.join(workspace, "lib"))
      File.write!(Path.join(workspace, "lib/app.ex"), "# turn #{count}\n")
    end

    def stop_session(%{session: session}) do
      send(Application.fetch_env!(:symphony_elixir, :walk_agent_recipient), {:session_stopped, session})
      :ok
    end
  end

  setup do
    :ok = RunStore.clear()
    test_root = Path.join(System.tmp_dir!(), "symphony-agent-runner-walk-#{System.unique_integer([:positive])}")
    workspace = Path.join(test_root, "TP-900")
    File.mkdir_p!(workspace)
    File.write!(Path.join(workspace, "mix.exs"), "")
    init_repository!(workspace)
    write_workflow_file!(Workflow.workflow_file_path(), workspace_root: test_root, max_turns: 6)
    write_symphony_steps!(@steps)
    Application.put_env(:symphony_elixir, :walk_agent_recipient, self())

    on_exit(fn ->
      keys = [:walk_agent_recipient, :walk_agent_sessions, :walk_agent_turns, :walk_agent_script, :walk_agent_writes]
      for key <- keys ++ [:walk_active_turns, :walk_agent_turns_base], do: Application.delete_env(:symphony_elixir, key)

      File.rm_rf(test_root)
    end)

    %{workspace: workspace}
  end

  # A git workspace whose base branch, `origin/main`, holds the project, as a clone does.
  defp init_repository!(workspace) do
    git!(workspace, ["init", "-q", "-b", "main"])
    git!(workspace, ["config", "user.email", "test@example.com"])
    git!(workspace, ["config", "user.name", "Test"])
    git!(workspace, ["add", "."])
    git!(workspace, ["commit", "-q", "-m", "base"])
    git!(workspace, ["update-ref", "refs/remotes/origin/main", "HEAD"])
  end

  defp git!(workspace, args), do: assert({_output, 0} = System.cmd("git", ["-C", workspace | args], stderr_to_stdout: true))

  # The step commands: the changed-files script reports an Elixir change, and each other command
  # answers from the first of `results` whose pattern it holds (the last answer repeating), else
  # passes; each is told to the test.
  defp step_runner(results) do
    parent = self()

    fn command, _env, _timeout_ms ->
      if command =~ "git merge-base", do: {:ok, {"M\tlib/app.ex\n", 0}}, else: answer(command, results, parent)
    end
  end

  defp answer(command, results, parent) do
    send(parent, {:step_command, command})

    case Enum.find(results, fn {pattern, _answers} -> command =~ pattern end) do
      nil ->
        {:ok, {"", 0}}

      {pattern, answers} ->
        count = Process.get({:walk_answers, pattern}, 0)
        Process.put({:walk_answers, pattern}, count + 1)
        Enum.at(answers, count) || List.last(answers)
    end
  end

  # Runs the issue in a task, as the orchestrator does, with the test as its orchestrator. The ticket
  # stays in progress for `active_turns` turns (`keep_in_progress/1`).
  defp start_run(ctx, results, active_turns, extra \\ []) do
    issue = %Issue{id: @issue_id, identifier: "TP-900", title: "Walk the steps", description: "Walk", state: "In Progress"}
    keep_in_progress(active_turns)

    runner = Keyword.get(extra, :runner, step_runner(results))

    Task.async(fn ->
      try do
        AgentRunner.run(
          on_ticket_record(issue),
          self_or(ctx),
          [
            workspace_path: ctx.workspace,
            agent_module: WalkAgent,
            step_command_runner: runner,
            run_id: @run_id,
            run_profile: Keyword.get_lazy(extra, :run_profile, &code_review_profile/0)
          ] ++ Keyword.drop(extra, [:runner, :run_profile])
        )
      rescue
        error -> {:raised, error}
      end
    end)
  end

  defp self_or(%{orchestrator: pid}), do: pid
  defp self_or(_ctx), do: nil

  # The ticket's record is in progress (unless a test already put it in a phase) and stays so for
  # `active_turns` turns of the next run, then is done.
  defp keep_in_progress(active_turns) do
    if RunStore.get_ticket_state(@issue_id) == nil, do: put_ticket_phase("default", @issue_id, "In Progress")
    Application.put_env(:symphony_elixir, :walk_active_turns, active_turns)
    turns_so_far = Application.get_env(:symphony_elixir, :walk_agent_turns, 0)
    Application.put_env(:symphony_elixir, :walk_agent_turns_base, turns_so_far)
  end

  defp step_events, do: @issue_id |> TicketEvents.query(types: ["step.started", "step.completed"], limit: 200) |> Enum.sort_by(& &1.seq)

  test "a failed build ends the session, frees the slot, and the next turn's new session writes the code again with the output", ctx do
    ctx = Map.put(ctx, :orchestrator, self())
    task = start_run(ctx, [{"mix compile", [{:ok, {"error: undefined function boom/0", 1}}, {:ok, {"compiled", 0}}]}], 2)

    # The code step: one turn in the first session.
    assert_receive {:session_started, 1}, 5_000
    assert_receive {:turn, 1, 1, first_prompt}
    assert first_prompt =~ "This turn is the `code` step (Write the code)"

    # The build runs with the session stopped, and the orchestrator hears of it.
    assert_receive {:session_stopped, 1}
    assert_receive {:run_step, @issue_id, {:machine, %{id: "types", mode: "machine", deadline: %DateTime{}}}}
    assert_receive {:step_command, "mix compile --warnings-as-errors"}
    refute_received {:session_started, 2}

    # The next agent turn waits for the orchestrator's slot.
    assert_receive {:run_step, @issue_id, {:turn_wanted, runner, %{id: "code", mode: "delegated"}}}
    refute_receive {:session_started, 2}, 100
    send(runner, {:run_step_turn, @issue_id})

    assert_receive {:session_started, 2}
    assert_receive {:turn, 2, 2, retry_prompt}
    assert retry_prompt =~ "This turn is the `code` step"
    assert retry_prompt =~ "The `types` step (Types and slow checks) failed"
    assert retry_prompt =~ "error: undefined function boom/0"
    assert retry_prompt =~ "Symphony runtime context:"

    # The types check passes, then the related tests, and the handoff turn starts.
    assert_receive {:session_stopped, 2}
    assert_receive {:run_step, @issue_id, {:turn_wanted, runner, %{id: "handoff"}}}, 5_000
    send(runner, {:run_step_turn, @issue_id})
    assert_receive {:turn, 3, 3, handoff_prompt}
    assert handoff_prompt =~ "This turn is the `handoff` step"
    refute handoff_prompt =~ "step (Types) failed"

    assert :ok = Task.await(task, 10_000)
    assert_receive {:session_stopped, 3}

    completed = for %{type: "step.completed", payload: payload} <- step_events(), do: {payload.step_id, payload.outcome, Map.get(payload, :returns_to)}

    assert completed == [
             {"code", "passed", nil},
             {"types", "failed", "code"},
             {"code", "passed", nil},
             {"types", "passed", nil},
             {"tests_related", "passed", nil},
             {"handoff", "passed", nil}
           ]
  end

  test "a run starts from the ticket it was given: its prompt carries the record's description (TP-1708)", ctx do
    write_workflow_file!(Workflow.workflow_file_path(),
      workspace_root: Path.dirname(ctx.workspace),
      max_turns: 6,
      prompt: "Ticket description: {{ issue.description }}"
    )

    issue = %Issue{id: @issue_id, identifier: "TP-900", title: "Walk the steps", description: "From the record", state: "In Progress"}
    nothing_changed = fn _command, _env, _timeout -> {:ok, {"", 0}} end
    keep_in_progress(1)

    task =
      Task.async(fn ->
        AgentRunner.run(on_ticket_record(issue), nil, run_profile: local_run_profile(), workspace_path: ctx.workspace, agent_module: WalkAgent, step_command_runner: nothing_changed, run_id: @run_id)
      end)

    assert_receive {:turn, 1, 1, first_prompt}, 5_000
    assert first_prompt =~ "Ticket description: <linear_issue_body>\nFrom the record\n</linear_issue_body>"
    assert :ok = Task.await(task, 10_000)

    # The run-start enrichment is gone from the tracker and the Linear client alike.
    refute function_exported?(SymphonyElixir.Tracker, :enrich_issue, 1)
    refute function_exported?(SymphonyElixir.Linear.Client, :fetch_issue_enrichment, 1)
  end

  test "a test that hangs twice pauses the run on a Question with no session; going on past it resumes the run at once", ctx do
    ctx = Map.put(ctx, :orchestrator, self())
    task = start_run(ctx, [{"mix cover.changed", [{:timeout, "hanging"}]}], 5)

    assert_receive {:turn, 1, 1, _prompt}, 5_000
    assert_receive {:run_step, @issue_id, {:answer_wanted, runner, %{id: "tests_related", mode: "machine"}, question_id}}, 5_000
    assert_received {:session_stopped, 1}
    assert [%{id: ^question_id, step: "tests_related", state: :open}] = Questions.open(@ticket)
    assert %{payload: %{step_id: "tests_related", outcome: "paused", question_id: ^question_id}} = step_events() |> List.last()

    {:ok, _answered} = Questions.answer(@ticket, question_id, "Go on past it")
    send(runner, {:run_step_turn, @issue_id})

    assert_receive {:turn, 2, 2, handoff_prompt}, 5_000
    assert handoff_prompt =~ "This turn is the `handoff` step"
    assert :ok = Task.await(task, 10_000)
  end

  test "a hung step run again runs once more, and the person's own words go to the agent step it returns to", ctx do
    ctx = Map.put(ctx, :orchestrator, self())
    task = start_run(ctx, [{"mix cover.changed", [{:timeout, "hanging"}, {:timeout, "hanging"}, {:ok, {"ok", 0}}]}], 6)

    assert_receive {:run_step, @issue_id, {:answer_wanted, runner, %{id: "tests_related"}, question_id}}, 5_000
    {:ok, _answered} = Questions.answer(@ticket, question_id, "Run it again")
    send(runner, {:run_step_turn, @issue_id})

    # The third attempt passes, and the run hands off.
    assert_receive {:run_step, @issue_id, {:turn_wanted, ^runner, %{id: "handoff"}}}, 5_000
    send(runner, {:run_step_turn, @issue_id})
    assert_receive {:turn, 2, 2, _handoff}, 5_000
    assert :ok = Task.await(task, 10_000)

    # Another run: the tests hang twice again, and the person answers in their own words.
    Application.put_env(:symphony_elixir, :walk_agent_turns, 0)
    task = start_run(ctx, [{"mix cover.changed", [{:timeout, "hanging"}]}], 6)
    assert_receive {:run_step, @issue_id, {:answer_wanted, runner, %{id: "tests_related"}, question_id}}, 5_000
    {:ok, _answered} = Questions.answer(@ticket, question_id, "Skip the slow suite and say so in the PR")
    send(runner, {:run_step_turn, @issue_id})

    assert_receive {:turn, 2, _session, code_prompt}, 5_000
    assert code_prompt =~ "This turn is the `code` step"
    assert code_prompt =~ "Answer: Skip the slow suite and say so in the PR"
    assert code_prompt =~ ~r/The `tests_related` step .* paused on that question\. .*The whole output is in \S+symphony-step-output-tests_related\.log\./
    assert code_prompt =~ "hanging"
    Task.shutdown(task, :brutal_kill)
  end

  test "an agent that asks a person pauses its step with no session; the answer resumes the same step in the same run, with the question and the answer", ctx do
    ctx = Map.put(ctx, :orchestrator, self())

    Application.put_env(:symphony_elixir, :walk_agent_script, fn
      1, _prompt, opts -> ask_through_tool(opts, layout_request())
      count, prompt, opts -> WalkAgent.record_step(count, prompt, opts)
    end)

    task = start_run(ctx, [], 5)

    assert_receive {:turn, 1, 1, _prompt}, 5_000
    assert_receive {:run_step, @issue_id, {:answer_wanted, runner, %{id: "code", mode: "delegated"}, question_id}}, 5_000
    assert_received {:session_stopped, 1}
    assert %{payload: %{step_id: "code", outcome: "paused", question_id: ^question_id}, run_id: @run_id} = List.last(step_events())
    # Asked through the agent's tool, at the step the run walks, by this run.
    assert %{step: "code", asked_by: %{kind: :run, run_id: @run_id}} = Questions.find(@ticket, question_id)
    assert Pauses.paused?(@ticket)

    # The orchestrator lets it go once the question is answered.
    {:ok, _answered} = Questions.answer(@ticket, question_id, "2")
    send(runner, {:run_step_turn, @issue_id})

    assert_receive {:session_started, 2}, 5_000
    assert_receive {:turn, 2, 2, resumed}
    assert_receive {:turn_resumes, 2, "sess-1"}
    assert resumed =~ "This turn is the `code` step"
    assert resumed =~ "Question: Which layout should the settings page use: one column or two?"
    assert resumed =~ "Answer: 2"
    assert resumed =~ "Symphony runtime context:"

    # The run goes on: its next steps are under the same run.
    assert_receive {:run_step, @issue_id, {:turn_wanted, ^runner, %{id: "handoff"}}}, 5_000
    send(runner, {:run_step_turn, @issue_id})
    assert_receive {:turn, 3, 3, _handoff}
    assert_receive {:turn_resumes, 3, nil}
    assert :ok = Task.await(task, 10_000)

    assert step_events() |> Enum.map(& &1.run_id) |> Enum.uniq() == [@run_id]
  end

  test "a step whose turn asked two questions resumes once both are answered, with both answers", ctx do
    ctx = Map.put(ctx, :orchestrator, self())

    Application.put_env(:symphony_elixir, :walk_agent_script, fn
      1, _prompt, _opts ->
        {:ok, _layout} = Questions.ask(@ticket, layout_request(), asked_by: %{kind: :run, name: "The run", run_id: @run_id}, request: true)

        {:ok, _colour} =
          Questions.ask(@ticket, %{layout_request() | title: "Pick the accent colour", question: "Which accent colour: blue or green?"},
            asked_by: %{kind: :run, name: "The run", run_id: @run_id},
            request: true
          )

      count, prompt, opts ->
        WalkAgent.record_step(count, prompt, opts)
    end)

    task = start_run(ctx, [], 5)

    assert_receive {:run_step, @issue_id, {:answer_wanted, runner, %{id: "code"}, first}}, 5_000
    {:ok, _answered} = Questions.answer(@ticket, first, "Keep the sidebar narrow.", option: "Two columns")
    send(runner, {:run_step_turn, @issue_id})

    # The second question still waits: no turn yet.
    assert_receive {:run_step, @issue_id, {:answer_wanted, ^runner, %{id: "code"}, second}}, 5_000
    assert second != first
    refute_received {:session_started, 2}
    {:ok, _answered} = Questions.answer(@ticket, second, "1")
    send(runner, {:run_step_turn, @issue_id})

    assert_receive {:turn, 2, 2, resumed}, 5_000
    assert resumed =~ "paused this step on 2 questions"
    assert resumed =~ "Question: Which layout should the settings page use: one column or two?\n\nPicked: Two columns\n\nAnswer: Keep the sidebar narrow."
    assert resumed =~ "Question: Which accent colour: blue or green?\n\nPicked: One column\n\nAnswer: 1"
    Task.shutdown(task, :brutal_kill)
  end

  test "an answer changed after the step resumed on it opens the next turn as a correction, recorded on the ticket, and only once", ctx do
    ctx = Map.put(ctx, :orchestrator, self())
    test = self()

    Application.put_env(:symphony_elixir, :walk_agent_script, fn
      1, _prompt, opts ->
        ask_through_tool(opts, layout_request())

      2, _prompt, _opts ->
        # The person takes the answer back and gives another while the resumed turn works; it records nothing.
        [question] = Questions.answered(@ticket)
        {:ok, _reopened} = Questions.reopen(@ticket, question.id)
        {:ok, _answered} = Questions.answer(@ticket, question.id, "2")
        send(test, :changed)
        {:ok, %{}}

      count, prompt, opts ->
        WalkAgent.record_step(count, prompt, opts)
    end)

    task = start_run(ctx, [], 6)
    assert_receive {:run_step, @issue_id, {:answer_wanted, runner, %{id: "code"}, question_id}}, 5_000
    {:ok, _answered} = Questions.answer(@ticket, question_id, "1")
    send(runner, {:run_step_turn, @issue_id})

    assert_receive {:turn, 2, 2, resumed}, 5_000
    refute resumed =~ "The person changed an answer"
    assert_receive :changed, 5_000
    assert_receive {:turn, 3, _session, corrected}, 5_000
    assert corrected =~ "Redo what depended on the earlier answer"
    assert corrected =~ "Picked: Two columns"
    assert corrected =~ "Answer taken back: 1"

    # Taken once the turn that opened with it ran: as a correction, and as the answer the run goes on from.
    corrections = recorded("question.answer_corrected")
    assert [%{run_id: @run_id, payload: %{question_id: ^question_id, delivery_id: delivery_id}}] = corrections
    assert delivery_id == "#{question_id}:1"
    delivered = RunStore.list_ticket_events(@issue_id, types: ["question.answer_delivered"])

    assert [%{payload: %{run_id: @run_id, delivery_id: ^question_id, kind: "code_review"}}, %{payload: changed}] = delivered
    assert changed.delivery_id == delivery_id

    Task.shutdown(task, :brutal_kill)
  end

  test "an answer changed after a run that is gone resumed on it opens the next run's first turn", ctx do
    ctx = Map.put(ctx, :orchestrator, self())
    {:ok, question} = Questions.ask(@ticket, layout_request(), asked_by: %{kind: :run, name: "The run", run_id: "run-gone"}, step: "code", request: true)
    {:ok, _answered} = Questions.answer(@ticket, question.id, "1")
    taken = %{question_id: question.id, run_id: "run-gone", delivery_id: question.id, kind: "code_review"}
    {:ok, _event} = TicketEvents.record("default", @issue_id, "question.answer_delivered", taken, run_id: "run-gone")
    {:ok, _reopened} = Questions.reopen(@ticket, question.id)
    {:ok, _answered} = Questions.answer(@ticket, question.id, "2")

    # A coding run's changed answer is that kind's: this Code Review run never takes it.
    {:ok, coding} =
      Questions.ask(@ticket, %{layout_request() | title: "Pick the accent colour", question: "Which accent colour?"},
        asked_by: %{kind: :run, name: "The run", run_id: "run-coding"},
        step: "code",
        request: true
      )

    {:ok, _answered} = Questions.answer(@ticket, coding.id, "1")

    {:ok, _event} =
      TicketEvents.record("default", @issue_id, "question.answer_delivered", %{taken | question_id: coding.id, run_id: "run-coding", delivery_id: coding.id, kind: "rework"}, run_id: "run-coding")

    {:ok, _reopened} = Questions.reopen(@ticket, coding.id)
    {:ok, _answered} = Questions.answer(@ticket, coding.id, "2")

    task = start_run(ctx, [], 5)
    assert_receive {:turn, 1, 1, first}, 5_000
    assert first =~ "Redo what depended on the earlier answer"
    [corrections | _rest] = String.split(first, "Symphony runtime context:")
    refute corrections =~ "Which accent colour?"
    corrected = recorded("question.answer_corrected")
    assert [%{run_id: @run_id, payload: %{question_id: question_id}}] = corrected
    assert question_id == question.id
    Task.shutdown(task, :brutal_kill)
  end

  # SY-17: the agent ended its step paused on an id it made up, before asking anything. The run
  # never waits on that id: with no question asked in the turn, the step fails with the plain cause.
  test "a step the agent ends paused with no question asked in its turn fails, never waiting on the id it typed", ctx do
    ctx = Map.put(ctx, :orchestrator, self())

    Application.put_env(:symphony_elixir, :walk_agent_script, fn
      1, _prompt, opts ->
        run_id = Keyword.get(opts, :run_id)
        payload = %{step_id: "code", title: "Write the code", mode: "delegated", outcome: "paused", question_id: "allow-backend-ci-edit"}
        {:ok, _event} = TicketEvents.record("default", @issue_id, "step.completed", payload, actor: {:agent, run_id, "implementation"}, run_id: run_id)

      count, prompt, opts ->
        WalkAgent.record_step(count, prompt, opts)
    end)

    assert :ok = ctx |> start_run([], 5) |> Task.await(10_000)
    refute_received {:run_step, @issue_id, {:answer_wanted, _runner, _step, _question_id}}
    refute_received {:session_started, 2}

    assert %{payload: %{step_id: "code", outcome: "failed", returns_to: "code", reason: reason}} = List.last(step_events())
    assert reason =~ "paused on a question, but asked none in its turn"
  end

  test "a protected-path request the agent asks mid-step resumes the step in a session that may write the path the answer unlocks", ctx do
    ctx = Map.put(ctx, :orchestrator, self())

    request = %{
      layout_request()
      | title: "Change the workflow settings",
        options: [
          %{label: "Allow this ticket to change the workflow settings file", effect: "The run changes it.", recommended: true, unlocks: ["WORKFLOW.md"]},
          %{label: "Keep it as it is", effect: "The run leaves it."}
        ]
    }

    Application.put_env(:symphony_elixir, :walk_agent_script, fn
      1, _prompt, _opts -> {:ok, _question} = Questions.ask(@ticket, request, asked_by: %{kind: :run, name: "The run", run_id: @run_id}, request: true)
      count, prompt, opts -> WalkAgent.record_step(count, prompt, opts)
    end)

    task = start_run(ctx, [], 5)

    assert_receive {:session_unlocks, 1, []}, 5_000
    assert_receive {:run_step, @issue_id, {:answer_wanted, runner, %{id: "code"}, question_id}}, 5_000
    {:ok, _answered} = Questions.answer(@ticket, question_id, "1")
    send(runner, {:run_step_turn, @issue_id})

    assert_receive {:session_unlocks, 2, ["WORKFLOW.md"]}, 5_000
    assert_receive {:turn, 2, 2, resumed}
    assert resumed =~ "Protected paths unlocked for this run:"
    assert resumed =~ "`WORKFLOW.md`"
    Task.shutdown(task, :brutal_kill)
  end

  test "a paused step whose question is withdrawn (Cancel), or that has no orchestrator to wait with, ends the run", ctx do
    Application.put_env(:symphony_elixir, :walk_agent_script, fn count, _prompt, _opts ->
      {:ok, _question} = Questions.ask(@ticket, %{layout_request() | title: "Pick the settings layout #{count}"}, asked_by: %{kind: :run, name: "The run", run_id: @run_id}, request: true)
    end)

    task = start_run(Map.put(ctx, :orchestrator, self()), [], 5)
    assert_receive {:run_step, @issue_id, {:answer_wanted, runner, _step, _question_id}}, 5_000
    send(runner, {:run_step_question_ended, @issue_id})
    assert :ok = Task.await(task, 10_000)

    assert :ok = ctx |> start_run([], 5) |> Task.await(10_000)
    assert_received {:session_started, 2}
    refute_received {:session_started, 3}
  end

  test "an answer the run can't resume on ends it: the ticket moved on, or something else holds it", ctx do
    ctx = Map.put(ctx, :orchestrator, self())

    Application.put_env(:symphony_elixir, :walk_agent_script, fn count, _prompt, _opts ->
      {:ok, _question} = Questions.ask(@ticket, %{layout_request() | title: "Pick the settings layout #{count}"}, asked_by: %{kind: :run, name: "The run", run_id: @run_id}, request: true)
    end)

    task = start_run(ctx, [], 5)
    assert_receive {:run_step, @issue_id, {:answer_wanted, runner, _step, question_id}}, 5_000
    {:ok, _answered} = Questions.answer(@ticket, question_id, "1")
    {:ok, _pause} = Pauses.set(@ticket, %{kind: :person, waits_on: %{action: "unblock"}})
    send(runner, {:run_step_turn, @issue_id})
    assert :ok = Task.await(task, 10_000)
    refute_received {:session_started, 2}

    {:ok, _cleared} = Pauses.clear_reason(@ticket, %{kind: :person, waits_on: %{action: "unblock"}})
    task = start_run(ctx, [], 5)
    assert_receive {:run_step, @issue_id, {:answer_wanted, runner, _step, question_id}}, 5_000
    # The ticket moves on while its question waits.
    :ok = put_ticket_phase("default", @issue_id, "Rework")
    {:ok, _answered} = Questions.answer(@ticket, question_id, "1")
    send(runner, {:run_step_turn, @issue_id})
    assert :ok = Task.await(task, 10_000)
    refute_received {:session_started, 3}
  end

  test "a run that is gone by the answer leaves the next run to resume the step on it", ctx do
    ctx = Map.put(ctx, :orchestrator, self())
    {:ok, question} = Questions.ask(@ticket, layout_request(), asked_by: %{kind: :run, name: "The run", run_id: "run-gone"}, request: true)
    payload = %{step_id: "code", title: "Write the code", mode: "delegated", outcome: "paused", question_id: question.id}
    {:ok, _event} = TicketEvents.record("default", @issue_id, "step.completed", payload, run_id: "run-gone")
    {:ok, _answered} = Questions.answer(@ticket, question.id, "1")

    task = start_run(ctx, [], 5)
    assert_receive {:turn, 1, 1, resumed}, 5_000
    assert resumed =~ "This turn is the `code` step"
    assert resumed =~ "Answer: 1"
    assert_receive {:run_step, @issue_id, {:turn_wanted, runner, %{id: "handoff"}}}, 5_000
    send(runner, {:run_step_turn, @issue_id})
    assert :ok = Task.await(task, 10_000)
  end

  test "a run that is gone after asking two questions at a step leaves the next run to wait for the one still open, then resume on both", ctx do
    ctx = Map.put(ctx, :orchestrator, self())
    asker = %{kind: :run, name: "The run", run_id: "run-gone"}
    {:ok, layout} = Questions.ask(@ticket, layout_request(), asked_by: asker, step: "code", request: true)
    colour_request = %{layout_request() | title: "Pick the accent colour", question: "Which accent colour: blue or green?"}
    {:ok, colour} = Questions.ask(@ticket, colour_request, asked_by: asker, step: "code", request: true)
    payload = %{step_id: "code", title: "Write the code", mode: "delegated", outcome: "paused", question_id: colour.id}
    {:ok, _event} = TicketEvents.record("default", @issue_id, "step.completed", payload, run_id: "run-gone")
    {:ok, _answered} = Questions.answer(@ticket, colour.id, "1")

    task = start_run(ctx, [], 5)
    layout_id = layout.id
    assert_receive {:run_step, @issue_id, {:answer_wanted, runner, %{id: "code"}, ^layout_id}}, 5_000
    refute_received {:turn, 1, 1, _prompt}
    {:ok, _answered} = Questions.answer(@ticket, layout.id, "2")
    send(runner, {:run_step_turn, @issue_id})

    assert_receive {:turn, 1, 1, resumed}, 5_000
    assert resumed =~ "paused this step on 2 questions"
    assert resumed =~ "Which layout should the settings page use"
    assert resumed =~ "Which accent colour: blue or green?"
    Task.shutdown(task, :brutal_kill)
  end

  test "a run that is gone leaves the next run nothing to resume when a question it waits for is withdrawn", ctx do
    ctx = Map.put(ctx, :orchestrator, self())
    asker = %{kind: :run, name: "The run", run_id: "run-gone"}
    {:ok, layout} = Questions.ask(@ticket, layout_request(), asked_by: asker, step: "code", request: true)
    {:ok, colour} = Questions.ask(@ticket, %{layout_request() | title: "Pick the accent colour"}, asked_by: asker, step: "code", request: true)
    payload = %{step_id: "code", title: "Write the code", mode: "delegated", outcome: "paused", question_id: colour.id}
    {:ok, _event} = TicketEvents.record("default", @issue_id, "step.completed", payload, run_id: "run-gone")
    {:ok, _answered} = Questions.answer(@ticket, colour.id, "1")

    task = start_run(ctx, [], 5)
    layout_id = layout.id
    assert_receive {:run_step, @issue_id, {:answer_wanted, runner, %{id: "code"}, ^layout_id}}, 5_000
    send(runner, {:run_step_question_ended, @issue_id})
    assert :ok = Task.await(task, 10_000)
    refute_received {:turn, 1, 1, _prompt}
  end

  # The run `run-gone`, which Symphony's start ended because Symphony stopped while it worked (an update's restart).
  defp interrupted_by_restart!(step_events) do
    :ok =
      RunStore.put_run(%{
        run_id: "run-gone",
        repo_key: "default",
        issue_id: @issue_id,
        issue_identifier: "TP-900",
        state: "In Progress",
        status: "running",
        session_id: "sess-gone"
      })

    for {type, payload} <- step_events do
      {:ok, _event} = TicketEvents.record("default", @issue_id, type, payload, run_id: "run-gone")
    end

    {:ok, _count} = RunStore.interrupt_running_runs("default", RunStore.restart_error())
    :ok
  end

  @code_started {"step.started", %{step_id: "code", title: "Write the code", mode: "delegated"}}

  # c7 (TP-1590): a run paused midway by an update's restart goes on where it paused, in the same session.
  test "a run the restart stopped mid-step goes on at that step in the interrupted turn's session", ctx do
    ctx = Map.put(ctx, :orchestrator, self())
    interrupted_by_restart!([@code_started])

    task = start_run(ctx, [], 5)
    assert_receive {:turn, 1, 1, resumed}, 5_000
    assert resumed =~ "This turn is the `code` step"
    assert resumed =~ "This run was cut off while this step's turn was under way"
    assert_receive {:turn_resumes, 1, "sess-gone"}

    assert_receive {:run_step, @issue_id, {:turn_wanted, runner, %{id: "handoff"}}}, 5_000
    send(runner, {:run_step_turn, @issue_id})
    assert_receive {:turn_resumes, 2, nil}
    assert :ok = Task.await(task, 10_000)

    assert [{"code", "passed"}, {"types", "passed"} | _rest] =
             for(%{type: "step.completed", payload: p} <- step_events(), do: {p.step_id, p.outcome})
  end

  test "a run the restart stopped between steps goes on at the next step and runs none that ended again", ctx do
    ctx = Map.put(ctx, :orchestrator, self())
    interrupted_by_restart!([@code_started, {"step.completed", %{step_id: "code", title: "Write the code", mode: "delegated", outcome: "passed"}}])

    task = start_run(ctx, [], 5)
    assert_receive {:step_command, "mix compile --warnings-as-errors"}, 5_000
    refute_received {:turn, _count, _session, _prompt}

    assert_receive {:run_step, @issue_id, {:turn_wanted, runner, %{id: "handoff"}}}, 5_000
    send(runner, {:run_step_turn, @issue_id})
    assert_receive {:turn, 1, 1, handoff}
    assert handoff =~ "This turn is the `handoff` step"
    assert :ok = Task.await(task, 10_000)

    code_ends = for %{type: "step.completed", payload: %{step_id: "code"}} = event <- step_events(), do: event.run_id
    assert code_ends == ["run-gone"], "the code step ran once, before the restart"
  end

  test "a run the restart stopped before an agent step goes on there with a note of the restart, in a new session", ctx do
    ctx = Map.put(ctx, :orchestrator, self())
    completed = {"step.completed", %{step_id: "types", title: "Types", mode: "machine", outcome: "failed", returns_to: "code"}}
    interrupted_by_restart!([{"step.started", %{step_id: "types", title: "Types", mode: "machine", command: "mix compile --warnings-as-errors"}}, completed])

    task = start_run(ctx, [], 5)
    assert_receive {:turn, 1, 1, prompt}, 5_000
    assert prompt =~ "This turn is the `code` step"
    assert prompt =~ "This run was cut off between its steps"
    assert prompt =~ "The `types` step (Types and slow checks) failed"
    assert_receive {:turn_resumes, 1, nil}

    assert_receive {:run_step, @issue_id, {:turn_wanted, runner, %{id: "handoff"}}}, 5_000
    send(runner, {:run_step_turn, @issue_id})
    assert :ok = Task.await(task, 10_000)
  end

  test "a session the restart stopped that can't be resumed is replaced by a new session at the same step", ctx do
    ctx = Map.put(ctx, :orchestrator, self())
    interrupted_by_restart!([@code_started])

    Application.put_env(:symphony_elixir, :walk_agent_script, fn count, prompt, opts ->
      if Keyword.get(opts, :resume_session_id) == "sess-gone",
        do: {:return, {:error, :no_conversation_found}},
        else: WalkAgent.record_step(count, prompt, opts)
    end)

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        task = start_run(ctx, [], 5)
        assert_receive {:turn_resumes, 1, "sess-gone"}, 5_000
        assert_receive {:session_stopped, 1}
        assert_receive {:session_started, 2}
        assert_receive {:turn, 2, 2, fresh}
        assert fresh =~ "This turn is the `code` step"
        assert fresh =~ "This run was cut off"
        assert_receive {:turn_resumes, 2, nil}

        assert_receive {:run_step, @issue_id, {:turn_wanted, runner, %{id: "handoff"}}}, 5_000
        send(runner, {:run_step_turn, @issue_id})
        assert :ok = Task.await(task, 10_000)
      end)

    assert log =~ "Could not resume session sess-gone"
  end

  test "a usage limit on the resumed session is the run's, not a reason for a new session", ctx do
    ctx = Map.put(ctx, :orchestrator, self())
    interrupted_by_restart!([@code_started])
    limited = {:usage_limited, %{provider: "anthropic"}}
    script = fn _count, _prompt, _opts -> {:return, {:error, limited}} end
    Application.put_env(:symphony_elixir, :walk_agent_script, script)

    Process.flag(:trap_exit, true)
    task = start_run(ctx, [], 5)
    assert_receive {:turn_resumes, 1, "sess-gone"}, 5_000
    assert {{:usage_limited, %{provider: "anthropic"}}, _call} = catch_exit(Task.await(task, 10_000))
    refute_received {:session_started, 2}
  end

  test "a delegated step whose agent records no end is retried once with a reminder, then fails back to itself with a note", ctx do
    ctx = Map.put(ctx, :orchestrator, self())
    Application.put_env(:symphony_elixir, :walk_agent_script, fn _count, _prompt, _opts -> :ok end)
    task = start_run(ctx, [], 5)

    assert_receive {:turn, 1, 1, first}, 5_000
    refute first =~ "Reminder"
    assert_receive {:turn, 2, 1, reminder}
    assert reminder =~ "Reminder: the last turn ended without recording `step.completed` for the `code` step."
    assert :ok = Task.await(task, 10_000)
    refute_received {:turn, 3, _session, _prompt}
    refute_received {:run_step, @issue_id, _notice}

    assert [%{payload: %{step_id: "code"}}] = for(%{type: "step.started"} = event <- step_events(), do: event)
    assert [%{payload: failed, actor: %{kind: :machine}}] = step_completed()
    assert %{step_id: "code", outcome: "failed", returns_to: "code", returns_to_title: "Write the code"} = failed
    assert failed.reason == "The agent ended two turns of the Write the code step without recording how it ended."
    assert TicketEvents.query(@issue_id, types: ["note"]) == []
  end

  test "each agent step's end carries its slice of the session transcript, even the end of a turn that failed", ctx do
    projects = Path.join(Path.dirname(ctx.workspace), "projects")
    Application.put_env(:symphony_elixir, :claude_projects_dir, projects)
    on_exit(fn -> Application.delete_env(:symphony_elixir, :claude_projects_dir) end)
    session_path = Path.join([projects, String.replace(ctx.workspace, ~r/[^A-Za-z0-9]/, "-"), "sess-recorded.jsonl"])
    File.mkdir_p!(Path.dirname(session_path))
    fixture = File.read!(Path.expand("../fixtures/session_transcript/session.jsonl", __DIR__))
    {code_entries, handoff_entries} = fixture |> String.split("\n", trim: true) |> Enum.split(10)

    # The code turn writes the first part of the session and returns it; the handoff turn writes the
    # rest and fails, so only the session it started says which transcript is its.
    Application.put_env(:symphony_elixir, :walk_agent_script, fn
      1, prompt, opts ->
        Keyword.fetch!(opts, :on_message).({:session_started, "sess-recorded"})
        File.write!(session_path, Enum.map_join(code_entries, &(&1 <> "\n")))
        WalkAgent.record_step(1, prompt, opts)
        {:return, {:ok, %{session_id: "sess-recorded"}}}

      2, prompt, opts ->
        Keyword.fetch!(opts, :on_message).({:session_started, "sess-recorded"})
        File.write!(session_path, Enum.map_join(handoff_entries, &(&1 <> "\n")), [:append])
        WalkAgent.record_step(2, prompt, opts)
        {:return, {:error, :turn_failed}}
    end)

    nothing_changed = fn _command, _env, _timeout -> {:ok, {"", 0}} end
    task = start_run(ctx, [], 1, runner: nothing_changed)
    Task.await(task, 10_000)

    slices =
      for %{type: "step.completed", actor: %{kind: :agent}, payload: %{step_id: id}, artifacts: [artifact_id]} <- step_events() do
        assert {:ok, %{kind: "transcript"}} = Artifacts.get(artifact_id)
        {:ok, path} = Artifacts.path(artifact_id)
        {id, path |> File.read!() |> String.split("\n", trim: true) |> Enum.map(&Jason.decode!(&1, keys: :atoms))}
      end

    assert [{"code", code}, {"handoff", handoff}] = slices
    assert code ++ handoff == Transcript.lines(fixture)
    assert List.last(code) == %{kind: "say", text: "The code step is done.", at: "2026-11-06T15:10:06.000Z"}
  end

  test "a step's section of the turn's prompt names its tools as the run's harness calls them", ctx do
    claude = %{code_review_profile() | harness: "claude"}
    task = start_run(ctx, [], 1, run_profile: claude)

    assert_receive {:turn, 1, 1, prompt}, 5_000
    assert prompt =~ "This turn is the `code` step"
    assert prompt =~ ~s(End this step by recording `step.completed` for it with `mcp__symphony__ticket_record` \(payload `step_id: "code"`)
    Task.shutdown(task, :brutal_kill)
  end

  test "an agent step may fail back to an earlier step, or to one the list lacks, which ends the walk", ctx do
    ctx = Map.put(ctx, :orchestrator, self())

    Application.put_env(:symphony_elixir, :walk_agent_script, fn
      count, prompt, opts when count in [1, 3] -> WalkAgent.record_step(count, prompt, opts)
      2, _prompt, opts -> record_agent!("handoff", %{outcome: "failed", returns_to: "code"}, opts)
      _count, _prompt, opts -> record_agent!("handoff", %{outcome: "failed", returns_to: "nowhere"}, opts)
    end)

    task = start_run(ctx, [], 5, runner: fn _command, _env, _timeout -> {:ok, {"", 0}} end)

    # The checks between the code step and the hand off run with the session stopped, so each hand
    # off waits for the slot; the hand off failing back to the code step stays in its session.
    assert_receive {:run_step, @issue_id, {:turn_wanted, runner, %{id: "handoff"}}}, 5_000
    send(runner, {:run_step_turn, @issue_id})
    assert_receive {:turn, 2, 2, handoff}, 5_000
    assert handoff =~ "This turn is the `handoff` step"
    assert_receive {:turn, 3, 2, code}
    assert code =~ "This turn is the `code` step"
    assert_receive {:run_step, @issue_id, {:turn_wanted, ^runner, %{id: "handoff"}}}, 5_000
    send(runner, {:run_step_turn, @issue_id})
    assert_receive {:turn, 4, 3, handoff_again}, 5_000
    assert handoff_again =~ "This turn is the `handoff` step"
    assert_receive {:turn, 5, 3, plain}
    refute plain =~ "Step runner:"
    Task.shutdown(task, :brutal_kill)
  end

  # A step list of `phases`: the coding kinds follow Symphony's central list, so an orchestrated step
  # is one of another kind's list, here a code review's.
  describe "an orchestrated step" do
    setup ctx do
      write_symphony_steps!("""
      phases:
        code_review:
          steps:
            - {id: code, title: Write the code, mode: delegated}
            - {id: layout, title: Pick a layout, mode: orchestrated, prompt: Pick the layout the ticket wants., answer: {layout: string}, on_fail: code}
            - {id: build, mode: machine, command: make build, on_fail: code}
      """)

      ctx
    end

    test "its answer is checked: one that misses is retried once, a good one is the step's answer in the next turns' prompts", ctx do
      ctx = Map.put(ctx, :orchestrator, self())
      test = self()
      # The agent writes its answer in the run's own temp folder, where the prompt says.
      answer = fn opts, text -> opts |> Keyword.fetch!(:agent_tmp_dir) |> Path.join("symphony-step-answer-layout.json") |> File.write!(text) end

      Application.put_env(:symphony_elixir, :walk_agent_script, fn
        2, _prompt, opts ->
          answer.(opts, ~s({"columns": 2}))

        3, _prompt, opts ->
          # The refused answer is still there to correct.
          send(test, {:read_back, opts |> Keyword.fetch!(:agent_tmp_dir) |> Path.join("symphony-step-answer-layout.json") |> File.read()})
          answer.(opts, ~s({"layout": "two columns"}))

        count, prompt, opts ->
          WalkAgent.record_step(count, prompt, opts)
      end)

      task = start_run(ctx, [], 6, runner: local_runner(), run_profile: code_review_profile())

      assert_receive {:turn, 2, 1, first}, 5_000
      assert first =~ "Pick the layout the ticket wants."
      assert first =~ ~r"writing your answer as one JSON object to `/\S+/symphony-step-answer-layout.json`, with the fields `layout` \(string\)"
      assert_receive {:turn, 3, 1, retry}
      assert retry =~ "Your last answer was refused: the answer lacks `layout` (string). The file is as you left it"
      assert_receive {:read_back, {:ok, ~s({"columns": 2})}}

      # The build fails back to the code step, whose prompt now carries the layout's answer.
      assert_receive {:run_step, @issue_id, {:turn_wanted, runner, %{id: "code"}}}, 5_000
      send(runner, {:run_step_turn, @issue_id})
      assert_receive {:turn, 4, 2, again}
      assert again =~ ~s|`layout` (Pick a layout): {"layout":"two columns"}|
      Task.shutdown(task, :brutal_kill)

      assert TicketEvents.query(@issue_id, types: ["note"]) == []

      assert [%{payload: %{answer: [%{label: "layout", value: "two columns"}]}}] =
               Enum.filter(step_completed(), &(&1.payload.step_id == "layout"))
    end

    test "one refused twice fails the step to its on_fail, and the run ends", ctx do
      ctx = Map.put(ctx, :orchestrator, self())
      task = start_run(ctx, [], 6, runner: local_runner(), run_profile: code_review_profile())

      assert_receive {:turn, 3, 1, _second_layout}, 5_000
      assert :ok = Task.await(task, 10_000)

      assert [%{payload: code}, %{payload: layout}] = step_completed()
      assert %{step_id: "code", outcome: "passed"} = code
      assert %{step_id: "layout", outcome: "failed", returns_to: "code"} = layout
      assert layout.reason =~ "The Pick a layout step's answer was refused twice: no answer was written to "
      assert TicketEvents.query(@issue_id, types: ["note"]) == []
    end
  end

  # The ticket's events of `type` once there is one (`eventually/1`).
  defp recorded(type) do
    eventually(fn ->
      case RunStore.list_ticket_events(@issue_id, types: [type]) do
        [] -> nil
        events -> events
      end
    end)
  end

  defp code_review_profile do
    AgentRunner.run_profile(%Issue{id: @issue_id, identifier: "TP-900", title: "Walk the steps", state: "Code Review"}, Config.settings!())
  end

  # A command runner on this host for the answer file; the build answers from the test.
  defp local_runner do
    fn
      "cat " <> _path = command, _env, _timeout -> command |> String.to_charlist() |> :os.cmd() |> to_string() |> then(&{:ok, {&1, if(&1 =~ "No such file", do: 1, else: 0)}})
      "rm -f " <> _path = command, _env, _timeout -> command |> String.to_charlist() |> :os.cmd() |> then(fn _out -> {:ok, {"", 0}} end)
      "git merge-base" <> _rest = command, env, timeout -> step_runner([]).(command, env, timeout)
      command, env, timeout -> step_runner([{"make build", [{:ok, {"broken", 1}}, {:ok, {"built", 0}}]}]).(command, env, timeout)
    end
  end

  # Sets a step list in `symphony.yml`, replacing one set before.
  defp write_symphony_steps!(yaml) do
    path = Workflow.symphony_file_path()
    [base | _set_before] = String.split(File.read!(path), "\n# steps\n")
    tmp = "#{path}.tmp-#{System.unique_integer([:positive])}"
    File.write!(tmp, base <> "\n# steps\n" <> yaml)
    File.touch!(tmp, System.os_time(:second) + 2)
    File.rename!(tmp, path)
    Cache.clear()
    SymphonyElixir.TestSupport.settle_config_cache!([path])
  end

  defp step_completed, do: for(%{type: "step.completed"} = event <- step_events(), do: event)

  defp record_agent!(step_id, fields, opts) do
    payload = Map.merge(%{step_id: step_id, title: step_id, mode: "delegated"}, fields)
    run_id = Keyword.get(opts, :run_id)
    {:ok, _event} = TicketEvents.record("default", @issue_id, "step.completed", payload, actor: {:agent, run_id, "implementation"}, run_id: run_id)
    :ok
  end

  test "an answer taken back with none given yet pauses the step on its question as the turn ends; the new answer resumes it with what to redo", ctx do
    ctx = Map.put(ctx, :orchestrator, self())

    Application.put_env(:symphony_elixir, :walk_agent_script, fn
      1, _prompt, opts ->
        ask_through_tool(opts, layout_request())

      2, _prompt, _opts ->
        # The person takes the answer back while the resumed turn works, and gives none yet; the turn records nothing.
        [question] = Questions.answered(@ticket)
        {:ok, _reopened} = Questions.reopen(@ticket, question.id)
        {:ok, %{}}

      count, prompt, opts ->
        WalkAgent.record_step(count, prompt, opts)
    end)

    task = start_run(ctx, [], 8)
    assert_receive {:run_step, @issue_id, {:answer_wanted, runner, %{id: "code"}, question_id}}, 5_000
    {:ok, _answered} = Questions.answer(@ticket, question_id, "1")
    send(runner, {:run_step_turn, @issue_id})

    # The step waits on the reopened question again, with no session.
    assert_receive {:run_step, @issue_id, {:answer_wanted, runner, %{id: "code"}, ^question_id}}, 5_000
    assert %{payload: %{outcome: "paused", question_id: ^question_id}} = List.last(step_events())
    {:ok, _answered} = Questions.answer(@ticket, question_id, "2")
    send(runner, {:run_step_turn, @issue_id})

    # The new answer resumes it, opening with what to redo: the answer the run went on from was taken back.
    assert_receive {:turn, 3, _session, resumed}, 5_000
    assert resumed =~ "Redo what depended on the earlier answer"
    assert resumed =~ "Answer taken back: 1"
    assert resumed =~ "Picked: Two columns"

    assert [%{payload: %{delivery_id: corrected}}] = recorded("question.answer_corrected")
    assert corrected == "#{question_id}:1"
    Task.shutdown(task, :brutal_kill)
  end

  test "a question answered before the turn that asked it ended resumes the step at once on that answer", ctx do
    ctx = Map.put(ctx, :orchestrator, self())

    Application.put_env(:symphony_elixir, :walk_agent_script, fn
      1, _prompt, opts ->
        ask_through_tool(opts, layout_request())
        # The person answers while the agent is still ending its turn.
        [question] = Questions.open(@ticket)
        {:ok, _answered} = Questions.answer(@ticket, question.id, "2")

      count, prompt, opts ->
        WalkAgent.record_step(count, prompt, opts)
    end)

    task = start_run(ctx, [], 5)

    assert_receive {:turn, 2, 2, resumed}, 5_000
    refute_received {:run_step, @issue_id, {:answer_wanted, _runner, _step, _question_id}}
    assert resumed =~ "Picked: Two columns"
    assert [%{payload: %{outcome: "paused"}} | _rest] = step_events() |> Enum.filter(&(&1.type == "step.completed"))
    Task.shutdown(task, :brutal_kill)
  end

  # The agent asks through its question tool, as a coding agent's session on this Mac does: the
  # tool context names the issue and the run.
  defp ask_through_tool(opts, request) do
    linear = fn _query, _variables, _opts -> {:ok, %{"data" => %{"commentCreate" => %{"success" => true, "comment" => %{"id" => "comment-1"}}}}} end

    arguments = %{
      "title" => request.title,
      "why" => request.why,
      "if_unanswered" => request.if_unanswered,
      "decision" => %{
        "question" => request.question,
        "recommendation_reason" => request.recommendation_reason,
        "options" => Enum.map(request.options, &Map.new(&1, fn {key, value} -> {to_string(key), value} end))
      }
    }

    issue = %Issue{id: @issue_id, identifier: "TP-900", title: "Walk the steps", state: "In Progress"}
    {:ok, registry} = CommentRegistry.start_link()
    tool_opts = [issue: issue, run_id: Keyword.get(opts, :run_id), repo_key: "default", linear_client: linear, comment_registry: registry]
    %{"success" => true} = DynamicTool.execute("linear_request_human_action", arguments, tool_opts)
  end

  defp layout_request do
    %{
      title: "Pick the settings layout",
      question: "Which layout should the settings page use: one column or two?",
      why: "The ticket shows both layouts. Only you can say which one it wants.",
      if_unanswered: "The ticket stays paused on its code step.",
      recommendation_reason: "One column matches the rest of the app.",
      options: [
        %{label: "One column", effect: "The run builds the page in one column.", recommended: true},
        %{label: "Two columns", effect: "The run builds the page in two columns."}
      ]
    }
  end

  test "a run whose orchestrator is gone while it waits for a turn fails", ctx do
    {:ok, orchestrator} = Agent.start(fn -> nil end)
    ctx = Map.put(ctx, :orchestrator, orchestrator)
    task = start_run(ctx, [{"mix compile", [{:ok, {"error", 1}}]}], 3)

    assert_receive {:turn, 1, 1, _prompt}, 5_000
    assert_receive {:step_command, "mix compile --warnings-as-errors"}
    Agent.stop(orchestrator)

    assert {:raised, %RunFailedError{message: message}} = Task.await(task, 10_000)
    assert message =~ "orchestrator_down"
  end
end
