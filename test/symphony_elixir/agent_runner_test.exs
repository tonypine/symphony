defmodule SymphonyElixir.AgentRunnerTest do
  use SymphonyElixir.TestSupport

  alias SymphonyElixir.{Artifacts, Pauses, Questions, TicketEvents}
  alias SymphonyElixir.Config.Cache
  alias SymphonyElixir.PhaseSteps.Transcript

  @issue_id "issue-walk"
  @run_id "run-walk"
  @ticket {:ticket, "default", "issue-walk"}

  # The repository's manifest a coding run takes its commands from: a types check and a test runner
  # for the Elixir files, so the central list's types step compiles a change to `lib/` and its related
  # tests run `mix cover.changed`; no other box has an entry.
  @manifest """
  version: 5
  status: mapped
  facts_hash: "0000000000000000"
  products: []
  toolchain:
    host: linux
    types:
      - name: compile
        check: mix compile --warnings-as-errors
        files: ["lib/**/*.ex"]
        cost: fast
        tool: mix-compile
        source: the walk tests
    tests:
      - name: unit
        test_files: ["test/**/*_test.exs"]
        run: mix test {files}
        related: mix cover.changed
        tool: other
        source: the walk tests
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
    put_manifest!(workspace)
    write_workflow_file!(Workflow.workflow_file_path(), workspace_root: test_root, max_turns: 6)
    Application.put_env(:symphony_elixir, :walk_agent_recipient, self())

    on_exit(fn ->
      keys = [:walk_agent_recipient, :walk_agent_sessions, :walk_agent_turns, :walk_agent_script, :walk_agent_writes]
      for key <- keys ++ [:walk_active_turns, :walk_agent_turns_base], do: Application.delete_env(:symphony_elixir, key)

      File.rm_rf(test_root)
    end)

    %{workspace: workspace}
  end

  # A git workspace whose base branch, `origin/main`, holds the project and the repository's manifest,
  # as a clone does.
  defp put_manifest!(workspace) do
    File.mkdir_p!(Path.join(workspace, ".symphony"))
    File.write!(Path.join(workspace, ".symphony/manifest.yml"), @manifest)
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
            run_id: @run_id
          ] ++ Keyword.delete(extra, :runner)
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

    # The manifest has no install command, no format, lint or generated check and no wider run:
    # those steps are empty. No test file changed and no test failed: those tiers are skipped.
    assert completed == [
             {"prepare", "empty", nil},
             {"code", "passed", nil},
             {"fast_checks", "empty", nil},
             {"types", "failed", "code"},
             {"code", "passed", nil},
             {"fast_checks", "empty", nil},
             {"types", "passed", nil},
             {"build", "empty", nil},
             {"tests_last_failures", "skipped", nil},
             {"tests_changed", "skipped", nil},
             {"tests_related", "passed", nil},
             {"tests_wider", "empty", nil},
             {"plan_checks", "passed", nil},
             {"handoff", "passed", nil}
           ]
  end

  test "machine steps with nothing to run leave the session open and the slot held", ctx do
    ctx = Map.put(ctx, :orchestrator, self())
    issue = %Issue{id: @issue_id, identifier: "TP-900", title: "Walk the steps", description: "Walk", state: "In Progress"}
    nothing_changed = fn _command, _env, _timeout -> {:ok, {"", 0}} end
    keep_in_progress(1)

    task =
      Task.async(fn ->
        AgentRunner.run(on_ticket_record(issue), self_or(ctx),
          workspace_path: ctx.workspace,
          agent_module: WalkAgent,
          step_command_runner: nothing_changed,
          run_id: @run_id
        )
      end)

    assert_receive {:turn, 1, 1, _prompt}, 5_000
    assert_receive {:turn, 2, 1, handoff_prompt}
    assert handoff_prompt =~ "This turn is the `handoff` step"
    assert :ok = Task.await(task, 10_000)
    refute_received {:run_step, @issue_id, _notice}
    assert_received {:session_started, 1}
    refute_received {:session_started, 2}

    ended =
      for %{type: "step.completed", payload: %{outcome: outcome, step_id: step_id}} <- step_events(),
          outcome in ["skipped", "empty"],
          do: {step_id, outcome}

    assert ended == [
             {"prepare", "empty"},
             {"fast_checks", "empty"},
             {"types", "skipped"},
             {"build", "empty"},
             {"tests_last_failures", "skipped"},
             {"tests_changed", "skipped"},
             {"tests_related", "skipped"},
             {"tests_wider", "empty"}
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
        AgentRunner.run(on_ticket_record(issue), nil, workspace_path: ctx.workspace, agent_module: WalkAgent, step_command_runner: nothing_changed, run_id: @run_id)
      end)

    assert_receive {:turn, 1, 1, first_prompt}, 5_000
    assert first_prompt =~ "Ticket description: <linear_issue_body>\nFrom the record\n</linear_issue_body>"
    assert :ok = Task.await(task, 10_000)

    # The run-start enrichment is gone from the tracker and the Linear client alike.
    refute function_exported?(SymphonyElixir.Tracker, :enrich_issue, 1)
    refute function_exported?(SymphonyElixir.Linear.Client, :fetch_issue_enrichment, 1)
  end

  describe "work the agent committed" do
    test "runs the machine steps when the repository names no base branch: they compare with main", ctx do
      commit_on_a_branch!(ctx.workspace, "main")

      assert_machine_steps_run(ctx)
    end

    test "runs the machine steps against the base branch the repository names", ctx do
      write_workflow_file!(Workflow.workflow_file_path(),
        workspace_root: Path.dirname(ctx.workspace),
        max_turns: 6,
        repos: [
          %{
            "name" => "default",
            "path" => Path.dirname(Workflow.workflow_file_path()),
            "workflow" => Path.basename(Workflow.workflow_file_path()),
            "team" => "Test",
            "base_branch" => "develop"
          }
        ]
      )

      commit_on_a_branch!(ctx.workspace, "develop")

      assert_machine_steps_run(ctx)
    end
  end

  # The workspace's `origin/<base>`, holding the manifest, and a branch off it that committed
  # `lib/a.ex`, leaving nothing uncommitted: only the comparison with the base branch can find the change.
  defp commit_on_a_branch!(workspace, base) do
    git = &git!(workspace, &1)

    git.(["checkout", "-q", "-B", base])
    File.write!(Path.join(workspace, "README.md"), "base")
    git.(["add", "."])
    git.(["commit", "-q", "-m", "base"])
    git.(["update-ref", "refs/remotes/origin/#{base}", "HEAD"])
    git.(["checkout", "-q", "-b", "auto/TP-900"])
    File.mkdir_p!(Path.join(workspace, "lib"))
    File.write!(Path.join(workspace, "lib/a.ex"), "changed")
    git.(["add", "."])
    git.(["commit", "-q", "-m", "work"])
  end

  # The run's own changed-files script runs for real, in the workspace and through the workspace's
  # command runner with its environment; every other command passes and is told to the test. The
  # agent's turn changes nothing more.
  defp assert_machine_steps_run(ctx) do
    parent = self()
    Application.put_env(:symphony_elixir, :walk_agent_writes, false)

    runner = fn command, env, timeout_ms ->
      if command =~ "git merge-base" do
        Workspace.run_step_command(command, ctx.workspace, nil, env, timeout_ms)
      else
        send(parent, {:step_command, command, env})
        {:ok, {"", 0}}
      end
    end

    task = start_run(ctx, [], 1, runner: runner)
    assert :ok = Task.await(task, 10_000)

    assert_received {:step_command, "mix compile --warnings-as-errors", %{"SYMPHONY_CHANGED_ELIXIR_FILES" => "lib/a.ex"}}
    assert_received {:step_command, "mix cover.changed", _env}

    ran =
      for %{type: "step.completed", payload: %{outcome: outcome, step_id: step_id}} <- step_events(),
          outcome not in ["skipped", "empty"],
          do: {step_id, outcome}

    assert ran == [{"code", "passed"}, {"types", "passed"}, {"tests_related", "passed"}, {"plan_checks", "passed"}, {"handoff", "passed"}]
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
    Task.shutdown(task, :brutal_kill)
  end

  test "an agent that asks a person pauses its step with no session; the answer resumes the same step in the same run, with the question and the answer", ctx do
    ctx = Map.put(ctx, :orchestrator, self())

    Application.put_env(:symphony_elixir, :walk_agent_script, fn
      1, _prompt, _opts -> {:ok, _question} = Questions.ask(@ticket, layout_request(), asked_by: %{kind: :run, name: "The run"}, request: true)
      count, prompt, opts -> WalkAgent.record_step(count, prompt, opts)
    end)

    task = start_run(ctx, [], 5)

    assert_receive {:turn, 1, 1, _prompt}, 5_000
    assert_receive {:run_step, @issue_id, {:answer_wanted, runner, %{id: "code", mode: "delegated"}, question_id}}, 5_000
    assert_received {:session_stopped, 1}
    assert %{payload: %{step_id: "code", outcome: "paused", question_id: ^question_id}, run_id: @run_id} = List.last(step_events())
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
      1, _prompt, _opts -> {:ok, _question} = Questions.ask(@ticket, request, asked_by: %{kind: :run, name: "The run"}, request: true)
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
      {:ok, _question} = Questions.ask(@ticket, %{layout_request() | title: "Pick the settings layout #{count}"}, asked_by: %{kind: :run, name: "The run"}, request: true)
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
      {:ok, _question} = Questions.ask(@ticket, %{layout_request() | title: "Pick the settings layout #{count}"}, asked_by: %{kind: :run, name: "The run"}, request: true)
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

  describe "a rework run" do
    defp rework_profile do
      AgentRunner.run_profile(%Issue{id: @issue_id, identifier: "TP-900", title: "Walk the steps", state: "Rework"}, Config.settings!())
    end

    defp fail_qa!(run_id, description) do
      payload = %{class: "clipped", severity: "major", description: description}
      {:ok, _event} = TicketEvents.record("default", @issue_id, "finding.recorded", payload, actor: {:agent, run_id, "qa"}, run_id: run_id)
    end

    test "whose QA failed twice on one class pauses before any agent turn, and the answer reaches the code step", ctx do
      ctx = Map.put(ctx, :orchestrator, self())
      fail_qa!("qa-1", "The table is clipped")
      fail_qa!("qa-2", "The header is clipped")

      task = start_run(ctx, [], 5, run_profile: rework_profile())

      assert_receive {:run_step, @issue_id, {:answer_wanted, runner, %{id: "findings"}, question_id}}, 5_000
      refute_received {:session_started, _count}
      refute_received {:turn, _count, _session, _prompt}
      refute_received {:run_step, @issue_id, {:machine, _step}}

      {:ok, _answered} = Questions.answer(@ticket, question_id, "1")
      send(runner, {:run_step_turn, @issue_id})

      assert_receive {:turn, 1, 1, prompt}, 5_000
      assert prompt =~ "This turn is the `code` step"
      assert prompt =~ "Question: QA failed TP-900 twice on clipped."
      Task.shutdown(task, :brutal_kill)
    end

    test "with nothing repeated starts on the code step in its slot", ctx do
      ctx = Map.put(ctx, :orchestrator, self())
      fail_qa!("qa-1", "The table is clipped")

      task = start_run(ctx, [], 5, run_profile: rework_profile())

      assert_receive {:turn, 1, 1, prompt}, 5_000
      assert prompt =~ "This turn is the `code` step"
      refute_received {:run_step, @issue_id, {:machine, %{id: "findings"}}}
      refute_received {:run_step, @issue_id, {:turn_wanted, _runner, %{id: "code"}}}
      Task.shutdown(task, :brutal_kill)
    end
  end

  test "a run that is gone by the answer leaves the next run to resume the step on it", ctx do
    ctx = Map.put(ctx, :orchestrator, self())
    {:ok, question} = Questions.ask(@ticket, layout_request(), asked_by: %{kind: :run, name: "The run"}, request: true)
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
    assert resumed =~ "Symphony restarted (to install an update) while this step's turn was under way"
    assert_receive {:turn_resumes, 1, "sess-gone"}

    assert_receive {:run_step, @issue_id, {:turn_wanted, runner, %{id: "handoff"}}}, 5_000
    send(runner, {:run_step_turn, @issue_id})
    assert_receive {:turn_resumes, 2, nil}
    assert :ok = Task.await(task, 10_000)

    assert [{"code", "passed"}, {"fast_checks", "empty"}, {"types", "passed"} | _rest] =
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
    assert prompt =~ "Symphony restarted (to install an update) between this run's steps"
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
        assert fresh =~ "Symphony restarted"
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
    assert [%{payload: %{step_id: "prepare", outcome: "empty"}}, %{payload: failed, actor: %{kind: :machine}}] = step_completed()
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

  test "an agent step may fail back to an earlier step, or to one the list lacks, which ends the walk", ctx do
    ctx = Map.put(ctx, :orchestrator, self())

    Application.put_env(:symphony_elixir, :walk_agent_script, fn
      count, prompt, opts when count in [1, 3] -> WalkAgent.record_step(count, prompt, opts)
      2, _prompt, opts -> record_agent!("handoff", %{outcome: "failed", returns_to: "code"}, opts)
      _count, _prompt, opts -> record_agent!("handoff", %{outcome: "failed", returns_to: "nowhere"}, opts)
    end)

    task = start_run(ctx, [], 5, runner: fn _command, _env, _timeout -> {:ok, {"", 0}} end)

    assert_receive {:turn, 2, 1, handoff}, 5_000
    assert handoff =~ "This turn is the `handoff` step"
    assert_receive {:turn, 3, 1, code}
    assert code =~ "This turn is the `code` step"
    assert_receive {:turn, 4, 1, handoff_again}
    assert handoff_again =~ "This turn is the `handoff` step"
    assert_receive {:turn, 5, 1, plain}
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
      # The agent writes its answer in the run's own temp folder, where the prompt says.
      answer = fn opts, text -> opts |> Keyword.fetch!(:agent_tmp_dir) |> Path.join("symphony-step-answer-layout.json") |> File.write!(text) end

      Application.put_env(:symphony_elixir, :walk_agent_script, fn
        2, _prompt, opts -> answer.(opts, ~s({"columns": 2}))
        3, _prompt, opts -> answer.(opts, ~s({"layout": "two columns"}))
        count, prompt, opts -> WalkAgent.record_step(count, prompt, opts)
      end)

      task = start_run(ctx, [], 6, runner: local_runner(), run_profile: code_review_profile())

      assert_receive {:turn, 2, 1, first}, 5_000
      assert first =~ "Pick the layout the ticket wants."
      assert first =~ ~r"writing your answer as one JSON object to `/\S+/symphony-step-answer-layout.json`, with the fields `layout` \(string\)"
      assert_receive {:turn, 3, 1, retry}
      assert retry =~ "Your last answer was refused: the answer lacks `layout` (string)."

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

    assert {:raised, %RuntimeError{message: message}} = Task.await(task, 10_000)
    assert message =~ "orchestrator_down"
  end
end
