defmodule SymphonyElixir.PhaseStepsTest do
  use SymphonyElixir.TestSupport

  import ExUnit.CaptureLog

  alias SymphonyElixir.{Artifacts, DecisionRequest, PhaseSteps, Questions, TicketEvents, TicketState}
  alias SymphonyElixir.Codex.DynamicTool
  alias SymphonyElixir.Config.Schema.Phases
  alias SymphonyElixir.Config.Schema.Phases.Step
  alias SymphonyElixir.PhaseSteps.Findings
  alias SymphonyElixir.PlaywrightRun
  alias SymphonyElixir.RepoManifest
  alias SymphonyElixir.RepoManifest.Toolchain
  alias SymphonyElixir.StepList
  alias SymphonyElixir.StepList.Step, as: ListStep

  @repo_key "default"
  @issue_id "issue-steps"
  @changed %{changed: ["lib/symphony_elixir/foo.ex"], existing: ["lib/symphony_elixir/foo.ex"], tests: ["test/symphony_elixir/foo_test.exs"]}
  @unchanged %{changed: [], existing: [], tests: []}
  @clean Map.merge(@changed, %{head: "1111111122222222", clean: true})
  # A manifest whose one check applies to `@changed`: a Rework run's list with it.
  @format_only %RepoManifest{
    version: 6,
    toolchains: [%Toolchain{host: :linux, format: [%{"check" => "mix format --check-formatted", "files" => ["lib/**"], "cost" => "fast", "tool" => "mix-format", "source" => "s"}]}]
  }

  setup do
    :ok = RunStore.clear()
    workspace = Path.join(System.tmp_dir!(), "symphony-phase-steps-#{System.unique_integer([:positive])}")
    File.mkdir_p!(workspace)
    on_exit(fn -> File.rm_rf(workspace) end)
    %{workspace: workspace}
  end

  defp steps(list \\ default_list()) do
    %Phases.Phase{}
    |> Phases.Phase.changeset(%{"steps" => list})
    |> Ecto.Changeset.apply_action!(:validate)
    |> Map.fetch!(:steps)
  end

  defp default_list do
    [
      %{"id" => "code", "title" => "Write the code", "mode" => "delegated"},
      %{"id" => "build", "title" => "Build", "mode" => "machine", "command" => "make build", "on_fail" => "code", "timeout_ms" => 5_000},
      %{"id" => "tests", "title" => "Tests", "mode" => "machine", "command" => "make test", "on_fail" => "code", "timeout_ms" => 5_000},
      %{"id" => "handoff", "title" => "Hand off", "mode" => "delegated"}
    ]
  end

  defp step(steps, id), do: Enum.find(steps, &(&1.id == id))

  # A command runner that answers each command from `results` (a map of command to a list of
  # results, the last one repeating) and tells the test what it ran and with which environment.
  defp runner(results) do
    parent = self()

    fn command, env, timeout_ms ->
      send(parent, {:ran, command, env, timeout_ms})
      key = {:runs, command}
      count = Process.get(key, 0)
      Process.put(key, count + 1)
      answers = Map.fetch!(results, command)
      Enum.at(answers, count) || List.last(answers)
    end
  end

  defp context(ctx, results, extra \\ %{}) do
    parent = self()

    Map.merge(
      %{
        repo_key: @repo_key,
        issue_id: @issue_id,
        identifier: "TP-77",
        phase: "In Progress",
        run_id: "run-steps",
        harness_id: "codex",
        workspace: ctx.workspace,
        changes: @changed,
        host: :linux,
        sink: SymphonyElixir.PhaseSteps.LocalSink,
        command_runner: runner(results),
        on_step: &send(parent, {:notice, &1})
      },
      extra
    )
  end

  defp passing, do: %{"make build" => [{:ok, {"built\n", 0}}], "make test" => [{:ok, {"", 0}}]}

  # A walk of the default list from `build` by a run of its own, as a restarted run walks it.
  defp walk_again(ctx, changes, results \\ passing()) do
    steps = steps()
    PhaseSteps.run_machine_steps(steps, step(steps, "build"), context(ctx, results, %{run_id: "run-again-#{System.unique_integer([:positive])}", changes: changes}))
  end

  # The commands the runner ran so far, in order, each with its environment.
  defp ran_commands(ran) do
    receive do
      {:ran, command, env, _timeout} -> ran_commands([{command, env} | ran])
    after
      0 -> Enum.reverse(ran)
    end
  end

  defp events(type), do: @issue_id |> TicketEvents.query(types: [type], limit: 200) |> Enum.sort_by(& &1.seq)

  # A sink that keeps what the walker records in memory (`context.sink_store`, an Agent) and answers
  # its step events from it, as a remote runner's does with no ledger of its own.
  defmodule TestSink do
    @behaviour SymphonyElixir.PhaseSteps.StepSink

    @impl true
    def record_event(%{sink_store: store}, type, payload, opts) do
      Agent.update(store, fn state ->
        seq = length(state.events) + 1

        event = %{
          id: "event-#{seq}",
          seq: seq,
          at: DateTime.add(~U[2026-12-05 10:00:00.000000Z], seq, :second),
          type: type,
          payload: payload,
          run_id: "run-steps",
          actor: %{kind: :machine},
          artifacts: Keyword.fetch!(opts, :artifacts),
          head_sha: Keyword.get(opts, :head_sha)
        }

        %{state | events: state.events ++ [event]}
      end)
    end

    @impl true
    def keep_artifact(%{sink_store: store}, bytes, meta) do
      Agent.get_and_update(store, fn state ->
        id = "artifact-#{length(state.artifacts) + 1}"
        {[id], %{state | artifacts: state.artifacts ++ [{id, bytes, meta}]}}
      end)
    end

    @impl true
    def step_events(%{sink_store: store}), do: Agent.get(store, & &1.events)

    @impl true
    def read_ticket_events(context), do: {:ok, step_events(context)}

    @impl true
    def plan_version(_context), do: nil

    @impl true
    def unproved_checks(%{sink_store: store}), do: Agent.get(store, & &1.unproved)

    @impl true
    def proof_claims(_context), do: []

    @impl true
    def prove_searched(%{sink_store: store}, checks), do: Agent.update(store, &Map.put(&1, :searched, Enum.map(checks, fn check -> check.id end)))

    @impl true
    def refuse_checks(%{sink_store: store}, checks), do: Agent.get_and_update(store, &{:retry, %{&1 | refused: &1.refused ++ [checks]}})

    @impl true
    def waiver_requests(_context), do: []

    @impl true
    def await_waiver_answers(_context, _check_ids), do: {:ok, %{refused: [], unanswered: []}}

    @impl true
    def find_agent_completion(%{sink_store: store}, step_id, _since) do
      store |> Agent.get(& &1.events) |> Enum.filter(&(&1.actor.kind == :agent and &1.payload.step_id == step_id)) |> List.last()
    end

    @impl true
    def attach_artifacts(%{sink_store: store}, event, artifact_ids) do
      Agent.update(store, &%{&1 | attached: &1.attached ++ [{event.id, artifact_ids}]})
    end

    @impl true
    def find_interrupted_run(%{sink_store: store}, run_id), do: Agent.get(store, & &1.runs[run_id])

    @impl true
    def read_artifact(%{sink_store: store}, artifact_id) do
      case Agent.get(store, &List.keyfind(&1.artifacts, artifact_id, 0)) do
        {_id, bytes, _meta} -> {:ok, bytes}
        nil -> {:error, :enoent}
      end
    end
  end

  describe "a walk recorded through a sink" do
    setup do
      empty = %{events: [], artifacts: [], unproved: [], refused: [], attached: [], runs: %{}}
      %{store: start_supervised!({Agent, fn -> empty end})}
    end

    test "two machine steps record their start and end, and keep their output, through the sink alone", %{store: store} = ctx do
      context = context(ctx, passing(), %{sink: TestSink, sink_store: store})
      steps = steps()

      assert {:turn, %{id: "handoff"}, nil} = PhaseSteps.run_machine_steps(steps, step(steps, "build"), context)

      state = Agent.get(store, & &1)
      assert Enum.map(state.events, &{&1.type, &1.payload.step_id}) == [{"step.started", "build"}, {"step.completed", "build"}, {"step.started", "tests"}, {"step.completed", "tests"}]
      assert [%{artifacts: [first]}, %{artifacts: [second]}] = Enum.filter(state.events, &(&1.type == "step.completed"))
      assert [{^first, "$ make build\nbuilt\n", build_meta}, {^second, "$ make test\n", %{label: "Tests output"}}] = state.artifacts
      assert build_meta == %{kind: "step_output", label: "Build output", extension: ".log"}
      assert events("step.started") == []
    end

    test "a failed tier's failed files feed the next pass through the sink's events alone", %{store: store} = ctx do
      results = :counters.new(1, [])

      context =
        box_context(
          ctx,
          fn _command ->
            :counters.add(results, 1, 1)
            if :counters.get(results, 1) == 1, do: {:ok, {"boom\n", 2}}, else: {:ok, {"", 0}}
          end,
          %{sink: TestSink, sink_store: store}
        )

      assert run_box(context, "tests_last_failures") == :skipped
      assert {:failed, _output} = run_box(context, "tests_changed")
      assert Enum.any?(Agent.get(store, & &1.events), &match?(%{payload: %{step_id: "tests_changed", failed_files: ["test/a_test.exs"]}}, &1))
      assert run_box(context, "tests_last_failures") == :passed
      assert Enum.map(box_runs(), &elem(&1, 0)) == ["run-tests test/a_test.exs", "run-tests test/a_test.exs"]
      assert events("step.completed") == []
    end

    test "the agent's end of a step and its transcript are found and attached through the sink", %{store: store} = ctx do
      context = context(ctx, passing(), %{sink: TestSink, sink_store: store, transcript_lines: [%{"type" => "assistant"}]})
      steps = steps()
      since = DateTime.add(DateTime.utc_now(), -60, :second)

      assert PhaseSteps.agent_outcome(step(steps, "code"), context, since) == :none

      Agent.update(store, fn state ->
        payload = %{step_id: "code", outcome: "passed"}
        event = %{id: "agent-end", seq: 1, type: "step.completed", payload: payload, actor: %{kind: :agent}, artifacts: []}
        %{state | events: [event]}
      end)

      assert PhaseSteps.agent_outcome(step(steps, "code"), context, since) == {:passed, nil}
      assert PhaseSteps.keep_agent_transcript(step(steps, "code"), context, since) == :ok
      assert %{attached: [{"agent-end", [artifact]}], artifacts: [{artifact, _bytes, %{kind: "transcript"}}]} = Agent.get(store, & &1)
    end

    test "a step paused on an answered Question and a run a restart interrupted are read from the sink's events", %{store: store} = ctx do
      context = context(ctx, passing(), %{sink: TestSink, sink_store: store})
      steps = steps()

      assert PhaseSteps.resume_point(steps, context) == nil
      assert PhaseSteps.restart_point(steps, context) == nil

      TestSink.record_event(context, "step.started", %{step_id: "build", title: "Build", mode: "machine"}, artifacts: [])
      assert PhaseSteps.resume_point(steps, context) == nil
      assert PhaseSteps.restart_point(steps, context) == nil
    end
  end

  defp run_record(run_id, attrs) do
    Map.merge(
      %{
        run_id: run_id,
        repo_key: @repo_key,
        issue_id: @issue_id,
        issue_identifier: "TP-77",
        state: "In Progress",
        status: "running",
        session_id: "sess-gone"
      },
      attrs
    )
  end

  # The run `run_id`, as Symphony's start ends a run still running when it stopped.
  defp interrupted_run!(run_id, attrs \\ %{}) do
    :ok = RunStore.put_run(run_record(run_id, attrs))
    {:ok, _count} = RunStore.interrupt_running_runs(@repo_key, RunStore.restart_error())
    :ok
  end

  defp record_step!(context, type, payload) do
    {:ok, _event} = TicketEvents.record(@repo_key, @issue_id, type, payload, run_id: context.run_id)
    :ok
  end

  describe "one machine step at a time" do
    test "runs a walk's own command in this process, records the step and leaves the next step to the caller", ctx do
      [step] = steps([%{"id" => "launch", "mode" => "machine", "command" => "symphony:own_launch", "timeout_ms" => 5_000}])
      builtins = %{"symphony:own_launch" => fn %{issue_id: @issue_id} -> {:ok, {"launched 42", 0}} end}

      assert PhaseSteps.run_machine_step(step, context(ctx, %{}, %{builtins: builtins, steps: [step]})) == :passed
      refute_received {:ran, _command, _env, _timeout}
      assert [%{payload: %{step_id: "launch", outcome: "passed"}}] = events("step.completed")

      failing = %{"symphony:own_launch" => fn _context -> {:ok, {"not healthy", 1}} end}
      failing_context = context(ctx, %{}, %{builtins: failing, steps: [step]})
      assert {:failed, output} = PhaseSteps.run_machine_step(step, failing_context, 1)
      assert output =~ "not healthy"
    end

    test "an agent step's start carries what its turn runs with", ctx do
      [step] = steps([%{"id" => "look", "mode" => "orchestrated", "prompt" => "Look."}])
      :ok = PhaseSteps.record_turn_started(step, context(ctx, %{}), %{model: "claude-small", session: "fresh", prompt_ref: "phases.qa.playbooks.macos_app.steps.look"})
      assert [%{payload: %{step_id: "look", model: "claude-small", session: "fresh"}}] = events("step.started")
    end
  end

  describe "the step list" do
    test "a run walks its list only when a step of it is a machine step; a coding kind's list is the central one, not phases'" do
      assert PhaseSteps.steps(:implementation) == []
      assert PhaseSteps.steps(:code_review, {:error, {:missing_symphony_file, "symphony.yml", :enoent}}) == []
      assert PhaseSteps.steps(:code_review, {:error, :unreadable}) == []
      assert PhaseSteps.steps(:code_review) == []
      assert PhaseSteps.steps(:not_a_run_kind) == []
      assert PhaseSteps.walk?(StepList.steps(:implementation, @format_only))
      refute PhaseSteps.walk?(steps([%{"id" => "code", "mode" => "delegated"}]))
      refute PhaseSteps.machine?(:not_a_step)
    end

    test "a step that passed goes to the next one, a failed one to its on_fail, and the list ends" do
      steps = steps()

      assert {:ok, %Step{id: "build"}} = PhaseSteps.next(steps, step(steps, "code"), :passed)
      assert {:ok, %Step{id: "code"}} = PhaseSteps.next(steps, step(steps, "tests"), :failed)
      assert :end = PhaseSteps.next(steps, step(steps, "handoff"), :passed)
      assert :end = PhaseSteps.next(steps, step(steps, "handoff"), :failed)
    end
  end

  describe "the changed files" do
    test "a workspace's changes against its base branch, committed or not, and its test files, as a step's conditions and environment read them", ctx do
      git = &System.cmd("git", ["-C", ctx.workspace | &1], stderr_to_stdout: true)
      git.(["init", "-q", "-b", "main"])
      git.(["config", "user.email", "test@example.com"])
      git.(["config", "user.name", "Test"])

      for path <- ["lib/app/gone.ex", "lib/app/kept.ex", "test/app/kept_test.exs", "README.md"] do
        File.mkdir_p!(Path.join(ctx.workspace, Path.dirname(path)))
        File.write!(Path.join(ctx.workspace, path), "x")
      end

      git.(["add", "."])
      git.(["commit", "-q", "-m", "base"])
      File.rm!(Path.join(ctx.workspace, "lib/app/gone.ex"))
      File.write!(Path.join(ctx.workspace, "lib/app/kept.ex"), "changed")
      File.mkdir_p!(Path.join(ctx.workspace, "macos/Sources/DirectorApp"))
      File.write!(Path.join(ctx.workspace, "macos/Sources/DirectorApp/View.swift"), "new")

      changes = PhaseSteps.changes(%{workspace: ctx.workspace, base_branch: "main"})

      assert Enum.sort(changes.changed) == ["lib/app/gone.ex", "lib/app/kept.ex", "macos/Sources/DirectorApp/View.swift"]
      assert Enum.sort(changes.existing) == ["lib/app/kept.ex", "macos/Sources/DirectorApp/View.swift"]
      assert changes.tests == ["test/app/kept_test.exs"]
      assert {head, 0} = git.(["rev-parse", "HEAD"])
      assert changes.head == String.trim(head)
      refute changes.clean
      assert PhaseSteps.holds?("always", @unchanged)

      assert PhaseSteps.step_env(changes) == %{
               "SYMPHONY_CHANGED_ELIXIR_FILES" => "lib/app/kept.ex",
               "SYMPHONY_CHANGED_TEST_FILES" => "test/app/kept_test.exs",
               "SYMPHONY_CHANGED_SWIFT_TEST_FILTER" => "DirectorAppTests"
             }

      git.(["add", "."])
      git.(["commit", "-q", "-m", "work"])
      assert %{clean: true} = PhaseSteps.changes(%{workspace: ctx.workspace, base_branch: "main"})
    end

    test "a lock-file change gives credo no generated file" do
      changes = %{changed: ["mix.lock"], existing: ["mix.lock", "lib/a.ex"], tests: []}

      assert %{"SYMPHONY_CHANGED_ELIXIR_FILES" => "lib/a.ex"} = PhaseSteps.step_env(changes)
      assert %{"SYMPHONY_CHANGED_ELIXIR_FILES" => ""} = PhaseSteps.step_env(%{changes | existing: ["mix.lock"]})
    end

    test "the changes carry the workspace's workflow files as YAML reads them, and leave out one it can't", ctx do
      System.cmd("git", ["-C", ctx.workspace, "init", "-q", "-b", "main"], stderr_to_stdout: true)
      dir = Path.join(ctx.workspace, ".github/workflows")
      File.mkdir_p!(dir)
      File.write!(Path.join(dir, "gate.yml"), "jobs:\n  gate:\n    needs: [lint]\n    steps:\n      - run: echo done\n")
      File.write!(Path.join(dir, "list.yaml"), "- not a workflow\n")
      File.write!(Path.join(dir, "broken.yml"), "jobs: [unclosed\n")

      changes = PhaseSteps.changes(%{workspace: ctx.workspace, base_branch: "main"})

      assert changes.workflows == [%{"jobs" => %{"gate" => %{"needs" => ["lint"], "steps" => [%{"run" => "echo done"}]}}}]
      assert Enum.sort(changes.changed) == [".github/workflows/broken.yml", ".github/workflows/gate.yml", ".github/workflows/list.yaml"]

      runner = fn _command, _env, _ms -> {:ok, {"Y\t%%%\n", 0}} end
      refute Map.has_key?(PhaseSteps.changes(%{workspace: ctx.workspace, command_runner: runner}), :workflows)
    end

    test "the environment names the changed test files and Swift test targets, and every Swift test when none", _ctx do
      changes = %{
        changed: [],
        existing: ["test/a_test.exs", "lib/b.exs", "mix.exs", "macos/Tests/DirectorAppTests/X.swift", "macos/Package.swift"],
        tests: []
      }

      assert %{
               "SYMPHONY_CHANGED_ELIXIR_FILES" => "test/a_test.exs lib/b.exs mix.exs",
               "SYMPHONY_CHANGED_TEST_FILES" => "test/a_test.exs",
               "SYMPHONY_CHANGED_SWIFT_TEST_FILTER" => "DirectorAppTests"
             } = PhaseSteps.step_env(changes)

      assert %{"SYMPHONY_CHANGED_SWIFT_TEST_FILTER" => "."} = PhaseSteps.step_env(@unchanged)
    end

    test "a workspace git can't read changed nothing", ctx do
      log =
        capture_log(fn ->
          failing = fn _command, _env, _timeout -> {:ok, {"fatal", 128}} end
          assert PhaseSteps.changes(%{workspace: ctx.workspace, command_runner: failing}) == @unchanged
        end)

      assert log =~ "could not read the changed files"
    end
  end

  describe "the Format and lint step's commit, in a real repository" do
    # An accent and a space in the names; a fixer that writes `fixed` over `loose`, and touches no other file.
    @named_files ["lib/ação.ex", "lib/two words.ex"]

    setup ctx do
      git = fn args ->
        {output, 0} = System.cmd("git", ["-C", ctx.workspace, "-c", "core.quotePath=true" | args], stderr_to_stdout: true)
        output
      end

      git.(["init", "-q", "-b", "main"])
      for {key, value} <- [{"user.email", "test@example.com"}, {"user.name", "Test"}], do: git.(["config", key, value])
      git.(["commit", "-q", "--allow-empty", "-m", "base"])
      git.(["update-ref", "refs/remotes/origin/main", "HEAD"])
      for file <- @named_files, do: write_in!(ctx, file, "loose\n")
      git.(["add", "."])
      git.(["commit", "-q", "-m", "work"])

      check = ~S(perl -ne 'die "$ARGV:$.: not formatted\n" if /loose/' {files})
      format = [%{"name" => "fmt", "check" => check, "fix" => "perl -pi -e 's/loose/fixed/' {files}", "files" => ["lib/**"], "cost" => "fast", "tool" => "other", "source" => "s"}]
      manifest = %RepoManifest{version: 6, toolchains: [%Toolchain{host: :linux, format: format}]}
      steps = StepList.steps(:implementation, manifest)

      # A run of the step, with `runner` in place of the shell when given.
      run = fn extra ->
        context = ctx |> context(%{}, Map.merge(%{manifest: manifest, steps: steps}, extra)) |> Map.delete(:on_step)
        context = if is_map_key(extra, :command_runner), do: context, else: Map.delete(context, :command_runner)
        context = Map.put(context, :changes, PhaseSteps.changes(context))
        PhaseSteps.run_machine_step(step(steps, "fast_checks"), context)
      end

      committed = fn -> ["-c", "core.quotePath=false", "show", "--name-only", "--format=%s", "HEAD"] |> git.() |> String.split("\n", trim: true) end
      %{git: git, run: run, committed: committed}
    end

    defp write_in!(ctx, file, text) do
      path = Path.join(ctx.workspace, file)
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, text)
    end

    @fix_commit "style: apply the repository's format and lint fixes"

    test "files whose names git would escape are read, fixed and committed", ctx do
      assert Enum.sort(PhaseSteps.changes(%{workspace: ctx.workspace, base_branch: "main"}).existing) == Enum.sort(@named_files)
      assert ctx.run.(%{}) == :passed
      assert [@fix_commit | files] = ctx.committed.()
      assert Enum.sort(files) == Enum.sort(@named_files)
      assert [%{payload: %{signal_details: %{formatted_files: named}}}] = events("step.completed")
      assert Enum.sort(named) == Enum.sort(@named_files)
      assert ctx.git.(["status", "--porcelain"]) == ""
    end

    test "one with the agent's uncommitted changes is fixed and never committed, whichever its name", ctx do
      for {theirs, clean} <- [{"lib/ação.ex", "lib/two words.ex"}, {"lib/two words.ex", "lib/ação.ex"}] do
        for file <- @named_files, do: write_in!(ctx, file, "loose\n")
        ctx.git.(["commit", "-q", "--allow-empty", "-am", "unformatted again"])
        write_in!(ctx, theirs, "loose\nthe agent's\n")

        assert ctx.run.(%{run_id: "run-" <> theirs}) == :passed
        assert ctx.committed.() == [@fix_commit, clean]
        assert ctx.git.(["show", "HEAD:" <> theirs]) == "loose\n"
        assert File.read!(Path.join(ctx.workspace, theirs)) == "fixed\nthe agent's\n"
        ctx.git.(["commit", "-q", "-am", "the agent's"])
      end
    end

    # The shell until the commit, where the run is cut off.
    defp cut_off_before_commit(ctx) do
      runner = fn command, env, timeout_ms ->
        if command =~ " commit ", do: exit(:cut_off)
        Workspace.run_step_command(command, ctx.workspace, nil, env, timeout_ms)
      end

      assert catch_exit(ctx.run.(%{command_runner: runner})) == :cut_off
    end

    test "a run cut off between the fixes and their commit is resumed with one commit of exactly the fixed files", ctx do
      before = ctx.git.(["rev-parse", "HEAD"])
      cut_off_before_commit(ctx)
      assert ctx.git.(["rev-parse", "HEAD"]) == before
      assert [%{payload: %{signal: "fixes_written", text: text}}] = events("note")
      assert text =~ "Applied the repository's fixes to 2 files, which Symphony commits next: "
      write_in!(ctx, "lib/other.ex", "someone else's\n")

      assert ctx.run.(%{run_id: "run-next"}) == :passed
      assert [@fix_commit | files] = ctx.committed.()
      assert Enum.sort(files) == Enum.sort(@named_files)
      assert ctx.git.(["rev-parse", "HEAD~1"]) == before
      assert ctx.git.(["status", "--porcelain"]) == "?? lib/other.ex\n"
      assert %{payload: %{reason: "Applied the repository's fixes to 2 files and committed: " <> _names}} = List.last(events("step.completed"))

      # The step has ended since: what it wrote is nobody's to commit again.
      write_in!(ctx, "lib/ação.ex", "loose\n")
      ctx.git.(["commit", "-q", "-am", "loose again"])
      write_in!(ctx, "lib/ação.ex", "fixed\n")
      head = ctx.git.(["rev-parse", "HEAD"])
      assert ctx.run.(%{run_id: "run-later"}) == :passed
      assert ctx.git.(["rev-parse", "HEAD"]) == head
    end

    test "a file changed since the run was cut off is not swept into the commit", ctx do
      cut_off_before_commit(ctx)
      write_in!(ctx, "lib/ação.ex", "fixed\nthe agent's\n")

      assert ctx.run.(%{run_id: "run-next"}) == :passed
      assert ctx.committed.() == [@fix_commit, "lib/two words.ex"]
      assert ctx.git.(["show", "HEAD:lib/ação.ex"]) == "loose\n"
    end

    test "a file deleted since the run was cut off is neither committed nor an error", ctx do
      cut_off_before_commit(ctx)
      File.rm!(Path.join(ctx.workspace, "lib/ação.ex"))

      assert ctx.run.(%{run_id: "run-next"}) == :passed
      assert ctx.committed.() == [@fix_commit, "lib/two words.ex"]
      assert ctx.git.(["show", "HEAD:lib/ação.ex"]) == "loose\n"
      assert ctx.git.(["-c", "core.quotePath=false", "status", "--porcelain"]) == " D lib/ação.ex\n"
      assert %{payload: %{signal_details: %{formatted_files: ["lib/two words.ex"]}}} = List.last(events("step.completed"))
    end

    test "a resumed commit git does not take fails the step with what git said", ctx do
      cut_off_before_commit(ctx)
      File.write!(Path.join(ctx.workspace, ".git/index.lock"), "")
      assert {:failed, output} = ctx.run.(%{run_id: "run-next"})
      assert output =~ "Applied the repository's fixes to 2 files, and could not commit: "
      assert output =~ "index.lock"
    end
  end

  describe "a box step of the central list" do
    # Elixir checks at the root and Go checks in `tools/`, each with a changed file, a slow lint
    # check, an Elixir test runner and an install command; no generated check and no wider run.
    @box_manifest %RepoManifest{
      version: 6,
      toolchains: [
        %Toolchain{
          host: :linux,
          env: %{"MIX_ENV" => "test"},
          install: [%{"run" => "mise install", "source" => "s"}],
          format: [
            %{"name" => "mix format", "check" => "mix format --check-formatted", "files" => ["**/*.ex"], "cost" => "fast", "tool" => "mix-format", "source" => "s"},
            %{"name" => "gofmt", "check" => "gofmt -l {files}", "dir" => "tools", "files" => ["tools/**/*.go"], "cost" => "fast", "tool" => "other", "source" => "s"}
          ],
          lint: [
            %{"name" => "go vet", "check" => "go vet ./...", "dir" => "tools", "files" => ["tools/**/*.go"], "cost" => "fast", "tool" => "other", "source" => "s"},
            %{"name" => "credo", "check" => "mix credo --strict {files}", "files" => ["lib/**/*.ex"], "cost" => "slow", "tool" => "other", "source" => "s"}
          ],
          types: [
            %{"name" => "compile", "check" => "mix compile --warnings-as-errors", "files" => ["lib/**/*.ex"], "cost" => "fast", "tool" => "mix-compile", "source" => "s"},
            %{"name" => "dialyzer", "check" => "mix dialyzer", "files" => ["lib/**/*.ex"], "cost" => "slow", "tool" => "other", "source" => "s"}
          ],
          tests: [%{"name" => "unit", "test_files" => ["test/**/*_test.exs"], "run" => "run-tests {files}", "tool" => "other", "source" => "s"}]
        }
      ]
    }

    defp box_context(ctx, answer, extra \\ %{}) do
      parent = self()
      listing = "M\tlib/a.ex\nA\ttools/cmd/main.go\nD\tlib/gone.ex\nA\ttest/a_test.exs\n"

      runner = fn command, env, timeout_ms ->
        send(parent, {:ran, command, env, timeout_ms})
        if command =~ "merge-base", do: {:ok, {listing, 0}}, else: answer.(command)
      end

      for file <- ["test/a_test.exs", "test/old_test.exs"], do: write_file!(ctx, file)
      context = ctx |> context(%{}, Map.merge(%{command_runner: runner, manifest: @box_manifest, steps: box_steps()}, extra)) |> Map.delete(:on_step)
      Map.put(context, :changes, PhaseSteps.changes(context))
    end

    defp write_file!(ctx, file, text \\ "") do
      path = Path.join(ctx.workspace, file)
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, text)
      file
    end

    defp box_steps(manifest \\ @box_manifest), do: StepList.steps(:implementation, manifest)

    defp run_box(context, id), do: PhaseSteps.run_machine_step(step(context.steps, id), context)

    defp box_runs, do: Enum.reject(ran_commands([]), &(elem(&1, 0) =~ "merge-base"))

    test "a heavy step waits for its turn once it is under way, and its time starts with its turn; the others run beside them", ctx do
      test = self()

      heavy_steps = fn name, run ->
        send(test, {:heavy_step, name, length(events("step.started"))})
        Process.sleep(60)
        run.()
      end

      context = box_context(ctx, fn _command -> {:ok, {"", 0}} end, %{heavy_steps: heavy_steps})
      assert run_box(context, "fast_checks") == :passed
      refute_received {:heavy_step, _name, _started}
      assert run_box(context, "tests_changed") == :passed
      assert_received {:heavy_step, "tests", 2}

      assert %{payload: %{step_id: "tests_changed", duration_ms: duration_ms}} = List.last(events("step.completed"))
      assert duration_ms < 60
    end

    test "the fast format and lint checks pass when every one that applies passes, each run from its entry's directory; a slow one waits for the types step", ctx do
      context = box_context(ctx, fn _command -> {:ok, {"", 0}} end)

      assert run_box(context, "fast_checks") == :passed

      runs = box_runs()
      assert Enum.map(runs, &elem(&1, 0)) == ["mix format --check-formatted", "cd tools && gofmt -l cmd/main.go", "cd tools && go vet ./..."]
      assert Enum.all?(runs, fn {_command, env} -> env["MIX_ENV"] == "test" end)
      assert [%{payload: %{step_id: "fast_checks", outcome: "passed"}}] = events("step.completed")
      assert [%{payload: %{command: "mix format --check-formatted && gofmt -l {files} && go vet ./..."}}] = events("step.started")
    end

    test "the types step runs every types check that applies, fast or slow, and the slow format and lint checks", ctx do
      context = box_context(ctx, fn _command -> {:ok, {"", 0}} end)

      assert run_box(context, "types") == :passed
      assert Enum.map(box_runs(), &elem(&1, 0)) == ["mix compile --warnings-as-errors", "mix dialyzer", "mix credo --strict lib/a.ex"]
      assert %ListStep{title: "Types and slow checks"} = step(context.steps, "types")
    end

    test "a finding fails back to the code with the findings as its output, a check that did not run listed beside them", ctx do
      context =
        box_context(ctx, fn
          "mix format" <> _files -> {:ok, {"** (Mix) mix format failed due to --check-formatted.\nThe following files are not formatted:\n\nlib/a.ex\n", 1}}
          "cd tools && gofmt" <> _files -> {:ok, {"sh: gofmt: command not found\n", 127}}
          _command -> {:ok, {"", 0}}
        end)

      assert {:failed, output} = run_box(context, "fast_checks")

      assert output =~ "format: ran mix format, 1 finding, 1 not run\n"
      assert output =~ "  mix format: lib/a.ex: not formatted\n"
      assert output =~ "  gofmt: not run: not installed on this host (exit status 127)\n"
      assert output =~ "\n(exit status 1)\n"

      # Its reason is what the checks found, in a sentence; the report goes with it for the person who opens the step.
      assert [%{payload: %{outcome: "failed", returns_to: "code", reason: "1 file not formatted: lib/a.ex", reason_detail: detail}}] = events("step.completed")
      assert detail =~ "  mix format: lib/a.ex: not formatted\n"
    end

    # `lib/a.ex` unformatted until its declared fix runs, git's answers to the commit given.
    defp fixing_context(ctx, git \\ %{}) do
      write_file!(ctx, "lib/a.ex", "unformatted")
      [toolchain] = @box_manifest.toolchains
      format = [%{"name" => "fmt", "check" => "fmt", "fix" => "fmt --write", "files" => ["lib/**"], "cost" => "fast", "tool" => "other", "source" => "s"}]
      manifest = %{@box_manifest | toolchains: [%{toolchain | format: format}]}
      path = Path.join(ctx.workspace, "lib/a.ex")

      answer = fn command ->
        cond do
          command =~ "status --porcelain" -> Map.get(git, :status, {:ok, {"", 0}})
          command =~ " diff --name-only " -> Map.get(git, :diff, {:ok, {"lib/a.ex\0", 0}})
          command =~ " commit " -> Map.get(git, :commit, {:ok, {"", 0}})
          command == "fmt --write" -> {:ok, {to_string(File.write(path, "formatted") == :ok), 0}}
          command == "fmt" and File.read!(path) == "unformatted" -> {:ok, {"lib/a.ex:1: not formatted\n", 1}}
          command =~ "go vet" -> Map.get(git, :lint, {:ok, {"", 0}})
          true -> {:ok, {"", 0}}
        end
      end

      box_context(ctx, answer, %{manifest: manifest, steps: box_steps(manifest)})
    end

    test "a file the declared fix settles is fixed and committed by Symphony, and the step passes naming it", ctx do
      assert run_box(fixing_context(ctx), "fast_checks") == :passed

      commands = Enum.map(box_runs(), &elem(&1, 0))
      assert commit = Enum.find(commands, &(&1 =~ " commit "))
      assert commit =~ "--no-verify"
      assert commit =~ "lib/a.ex"
      assert [%{payload: passed}] = events("step.completed")
      assert %{outcome: "passed", reason: "Applied the repository's fixes to 1 file and committed: lib/a.ex", signal_details: %{formatted_files: ["lib/a.ex"]}} = passed
    end

    test "a finding left after the fixes goes back to the code with what was fixed, and a check that did not run gives no result", ctx do
      assert {:failed, output} = run_box(fixing_context(ctx, %{lint: {:ok, {"cmd/main.go:3: unused x\n", 1}}}), "fast_checks")
      assert output =~ "Applied the repository's fixes to 1 file and committed: lib/a.ex\n"
      assert output =~ "go vet: tools/cmd/main.go:3: unused x"
      assert [%{payload: %{outcome: "failed", reason: "1 go vet issue in tools/cmd/main.go", signal_details: %{formatted_files: ["lib/a.ex"]}}}] = events("step.completed")

      assert {:again, output} = run_box(fixing_context(ctx, %{lint: {:timeout, ""}}), "fast_checks")
      assert output =~ "committed: lib/a.ex"
    end

    test "a fixed file with uncommitted changes is left to commit, and one git does not track is no file of the branch", ctx do
      assert run_box(fixing_context(ctx, %{status: {:ok, {" M lib/a.ex\0", 0}}}), "fast_checks") == :passed
      refute Enum.any?(box_runs(), fn {command, _env} -> command =~ " commit " end)
      assert [%{payload: %{reason: "Applied the repository's fixes to 1 file not committed yet, left to commit: lib/a.ex"} = passed}] = events("step.completed")
      refute Map.has_key?(passed, :signal_details)

      assert run_box(fixing_context(ctx, %{diff: {:ok, {"", 0}}}), "fast_checks") == :passed
      refute Enum.any?(box_runs(), fn {command, _env} -> command =~ " commit " end)
    end

    test "a commit git does not take fails the step with what git said", ctx do
      for {answer, said} <- [{{:ok, {"fatal: index.lock exists\n", 128}}, "fatal: index.lock exists"}, {{:timeout, ""}, "git did not answer in time"}, {{:error, :enoent}, "no such file or directory"}] do
        assert {:failed, output} = run_box(fixing_context(ctx, %{commit: answer}), "fast_checks")
        assert output =~ "Applied the repository's fixes to 1 file, and could not commit: lib/a.ex. Commit them. What git said: #{said}"
      end

      assert %{payload: %{reason: "Applied the repository's fixes to 1 file, and could not commit: lib/a.ex"}} = List.last(events("step.completed"))
    end

    test "the agent a later step goes back to is told which files Symphony's fixes changed after its turn", ctx do
      context = fixing_context(ctx)

      failing = fn command, env, timeout_ms ->
        if command =~ "mix compile", do: {:ok, {"boom\n", 1}}, else: context.command_runner.(command, env, timeout_ms)
      end

      steps = Enum.filter(context.steps, &(&1.id in ["code", "fast_checks", "types"]))
      context = %{context | steps: steps, command_runner: failing} |> Map.put(:on_step, fn _event -> :ok end)

      assert {:turn, code, carry} = PhaseSteps.run_machine_steps(steps, step(steps, "fast_checks"), context)
      assert %{step: %{id: "types"}, fixed_files: ["lib/a.ex"]} = carry

      assert PhaseSteps.prompt_section(code, carry, %{}, nil) =~
               "Symphony applied the repository's format and lint fixes to lib/a.ex, and committed them. Read such a file again before you edit it."
    end

    test "a check that fails and prints nothing fails its step, and its reason says so", ctx do
      context = box_context(ctx, fn command -> {:ok, {"", if(command =~ "go vet", do: 3, else: 0)}} end)

      assert {:failed, output} = run_box(context, "fast_checks")
      assert output =~ "  go vet: `go vet` ended with status 3 and printed nothing\n"
      assert [%{payload: %{outcome: "failed", reason: "`go vet` ended with status 3 and printed nothing"}}] = events("step.completed")
    end

    test "with no finding, a check that did not run ends the step with no result, not a failure of the code", ctx do
      context = box_context(ctx, fn command -> if command =~ "go vet", do: {:timeout, "vetting"}, else: {:ok, {"", 0}} end)

      assert {:again, output} = run_box(context, "fast_checks")
      assert output =~ ~r/  go vet: not run: stopped: no result within \d+ s\n/
      assert output =~ "No findings. 1 check did not run.\n"
      refute output =~ "(exit status"
    end

    test "a tests tier runs the manifest's runners on the changed test files, and a failing one fails back to the code", ctx do
      context = box_context(ctx, fn _command -> {:ok, {"1 test, 0 failures\n", 0}} end)

      assert run_box(context, "tests_changed") == :passed
      assert ["run-tests test/a_test.exs"] = Enum.map(box_runs(), &elem(&1, 0))
      assert [%{payload: %{command: "run-tests {files}"}}] = events("step.started")
      assert [%{payload: %{outcome: "passed"}}] = events("step.completed")

      RunStore.clear()
      context = box_context(ctx, fn _command -> {:ok, {"boom\n", 2}} end)
      assert {:failed, output} = run_box(context, "tests_changed")
      assert output =~ "0 passed, 1 failed, 0 skipped\n"
      assert output =~ "boom"
      assert [%{payload: %{outcome: "failed", returns_to: "code"}}] = events("step.completed")
    end

    test "a test runner whose tool is missing or that timed out ends the step with no result; one that exited non-zero with no test read fails it", ctx do
      context = box_context(ctx, fn _command -> {:ok, {"sh: run-tests: command not found\n", 127}} end)
      assert {:again, output} = run_box(context, "tests_changed")
      assert output =~ "unit: not installed on this host (exit status 127)"

      RunStore.clear()
      context = box_context(ctx, fn _command -> {:timeout, "compiling"} end)
      assert {:again, output} = run_box(context, "tests_changed")
      assert output =~ ~r/unit: stopped after \d+ s with no result/
      assert [%{payload: %{outcome: "failed"} = payload}] = events("step.completed")
      refute Map.has_key?(payload, :failed_files)

      RunStore.clear()
      runner = %{"name" => "unit", "test_files" => ["test/**/*_test.exs"], "run" => "mix test {files}", "tool" => "exunit", "source" => "s"}
      manifest = %{@box_manifest | toolchains: [%{hd(@box_manifest.toolchains) | tests: [runner]}]}
      context = box_context(ctx, fn _command -> {:ok, {"** (CompileError) lib/a.ex:1\n", 1}} end, %{manifest: manifest})
      assert {:failed, output} = run_box(context, "tests_changed")
      assert output =~ "unit: the tests did not run (exit status 1)"
      # The next pass runs it first.
      assert [%{payload: %{outcome: "failed", failed_files: ["test/a_test.exs"], reason: reason}}] = events("step.completed")
      assert reason =~ "unit: the tests did not run"
    end

    test "a coverage gap of what changed fails back to the code, with the gap on the step's end and no failed file", ctx do
      runner = %{"name" => "unit", "test_files" => ["test/**/*_test.exs"], "run" => "mix cover.changed {files}", "coverage" => true, "tool" => "exunit", "source" => "s"}
      manifest = %{@box_manifest | toolchains: [%{hd(@box_manifest.toolchains) | tests: [runner]}]}
      gap = "cover.changed: App 50.00%, uncovered: lib/app.ex:3"
      context = box_context(ctx, fn _command -> {:ok, {"2 tests, 0 failures\n#{gap}\n", 1}} end, %{manifest: manifest})
      assert {:failed, _output} = run_box(context, "tests_changed")
      assert [%{payload: %{outcome: "failed", returns_to: "code", reason_detail: detail} = payload}] = events("step.completed")
      assert detail =~ gap
      refute Map.has_key?(payload, :failed_files)
    end

    test "a failed test step of a tool Symphony cannot read gives the agent where its output began and ended, and the whole of it in a file and on the ticket", ctx do
      noise = Enum.map_join(1..700, "\n", &"    at frame #{&1} of a long trace")
      printed = "Rule: color-contrast, 2 nodes\n" <> noise <> "\n1 failed\n"
      context = box_context(ctx, fn _command -> {:ok, {printed, 1}} end, %{answer_dir: Path.join(ctx.workspace, "run")})

      assert {:turn, %ListStep{id: "code"} = code, carry} = PhaseSteps.run_machine_steps(context.steps, step(context.steps, "tests_changed"), context)

      prompt = PhaseSteps.prompt_section(code, carry, %{}, nil)
      path = Path.join([ctx.workspace, "run", "symphony-step-output-tests_changed.log"])
      assert prompt =~ "Rule: color-contrast, 2 nodes"
      assert prompt =~ "at frame 700 of a long trace\n    1 failed"
      assert prompt =~ ~r/\[\.\.\. \d+ lines left out \.\.\.\]/
      assert prompt =~ "The whole output is in #{path}."
      assert byte_size(prompt) < 16_000

      whole = File.read!(path)
      assert String.starts_with?(whole, "$ run-tests {files}\n$ run-tests test/a_test.exs\n" <> printed)

      assert [%{payload: payload, artifacts: [artifact_id]}] = events("step.completed")
      assert payload.reason == "1 test failed: unit"
      assert payload.reason_detail =~ "Rule: color-contrast, 2 nodes" and payload.reason_detail =~ "1 failed"
      {:ok, kept} = Artifacts.path(artifact_id)
      assert File.read!(kept) == whole

      # The run that takes over after a restart has none of the first one's files: its own holds the ticket's.
      File.rm!(path)
      interrupted_run!("run-steps")
      assert %{step: %ListStep{id: "code"}, carry: %{output_path: ^path} = carry} = PhaseSteps.restart_point(context.steps, context)
      assert File.read!(path) == whole
      refute is_map_key(carry, :merged_base)

      # The base branch the first run merged in after the failure is told as the first run would have told it.
      files = for n <- 1..32, do: "lib/f#{n}.ex"
      merged = PhaseSteps.record_base_merged(carry.step, %{branch: "main", files: files, head_before: "abc123"}, "Merged.", context)
      assert %{carry: %{merged_base: ^merged} = carry} = PhaseSteps.restart_point(context.steps, context)
      assert PhaseSteps.prompt_section(code, carry, %{}, nil) =~ "lib/f30.ex and 2 more (`git diff --name-only abc123 HEAD` lists them)"
    end

    test "the last failures' tier runs the test files the last run failed", ctx do
      context = box_context(ctx, fn _command -> {:ok, {"", 0}} end, %{last_failures: ["test/old_test.exs"]})

      assert run_box(context, "tests_last_failures") == :passed
      assert ["run-tests test/old_test.exs"] = Enum.map(box_runs(), &elem(&1, 0))
    end

    test "the last failures' tier is skipped on the first pass and runs the files a failed tier failed on the next", ctx do
      results = :counters.new(1, [])
      # The changed tests fail once; every later run passes.
      context =
        box_context(ctx, fn _command ->
          :counters.add(results, 1, 1)
          if :counters.get(results, 1) == 1, do: {:ok, {"boom\n", 2}}, else: {:ok, {"", 0}}
        end)

      assert run_box(context, "tests_last_failures") == :skipped
      assert {:failed, _output} = run_box(context, "tests_changed")
      assert [%{payload: %{step_id: "tests_changed", failed_files: ["test/a_test.exs"], reason: "1 test failed: unit"} = failed} | _rest] = Enum.reverse(events("step.completed"))
      assert failed.reason_detail =~ "Failed tests, read from the command's output:\n- unit\n    boom\n"

      assert run_box(context, "tests_last_failures") == :passed
      assert Enum.map(box_runs(), &elem(&1, 0)) == ["run-tests test/a_test.exs", "run-tests test/a_test.exs"]

      # Once a tier passed after it, nothing failed last: the tier is skipped again.
      assert run_box(context, "tests_last_failures") == :skipped
    end

    test "a Playwright file's failed tests are named to the agent, and only they run first on the next pass", ctx do
      file = write_file!(ctx, "a11y/stories.spec.ts", PlaywrightRun.source())
      gallery = %{"name" => "gallery", "test_files" => ["a11y/**/*.spec.ts"], "run" => "pnpm exec playwright test {files}", "tool" => "playwright", "source" => "s"}
      manifest = %RepoManifest{version: 6, toolchains: [%Toolchain{host: :linux, tests: [gallery]}]}
      parent = self()

      box = fn mended ->
        runner = fn command, env, timeout_ms ->
          send(parent, {:ran, command, env, timeout_ms})
          if command =~ "merge-base", do: {:ok, {"A\t#{file}\n", 0}}, else: {:ok, PlaywrightRun.run(command, Path.expand(ctx.workspace), env, mended)}
        end

        box_context(ctx, nil, %{command_runner: runner, manifest: manifest, steps: box_steps(manifest)})
      end

      assert {:failed, output} = run_box(box.([]), "tests_changed")
      assert output =~ "18 passed, 6 failed, 2 skipped\n"
      assert output =~ "- [desktop] › a11y/stories.spec.ts › button--default in dark renders and passes axe (a11y/story.ts:3)\n    Error: button, desktop: axe violations\n"
      failed = List.last(events("step.completed")).payload
      assert failed.reason == "6 tests failed: [desktop] › a11y/stories.spec.ts › button--default in dark renders and passes axe and 5 more"
      assert failed.failed_files == [file]
      assert length(failed.signal_details.failed_tests) == 6

      # Those of the ones that still fail are the next pass's; the pass after runs those alone.
      assert {:failed, output} = run_box(box.(["button--default"]), "tests_last_failures")
      assert output =~ "2 passed, 4 failed, 0 skipped\n"
      assert [_whole, {alone, _env}] = box_runs()
      assert alone =~ "pnpm exec playwright test a11y/stories.spec.ts '--grep=/^(?: ?desktop "

      assert :passed = run_box(box.(["opens", "times out"]), "tests_last_failures")
      assert [{alone, _env}] = box_runs()
      refute alone =~ "button--default"
      assert run_box(box.([]), "tests_last_failures") == :skipped
    end

    test "prepare runs the manifest's install commands in the workspace", ctx do
      context = box_context(ctx, fn "mise install" -> {:ok, {"installed\n", 0}} end)

      assert run_box(context, "prepare") == :passed
      assert [{"mise install", _env}] = box_runs()
    end

    test "a wider run with a shell operator is not started: the step says why whole, however long the command, and goes back to the code", ctx do
      run = "pnpm --filter core build && pnpm --filter site exec vitest run " <> Enum.map_join(1..20, " ", &"test/page-#{&1}.test.ts")
      [toolchain] = @box_manifest.toolchains
      manifest = %{@box_manifest | toolchains: [%{toolchain | wider: [%{"run" => run, "when" => ["lib/**"], "source" => "s"}]}]}
      context = box_context(ctx, fn _command -> {:ok, {"", 0}} end, %{manifest: manifest, steps: box_steps(manifest)})
      sentence = "`&&` in this `run` would be passed to `pnpm` as an argument: Symphony runs it without a shell. Write one command per `run`; a command to run first goes in `before`."

      assert {:failed, output} = run_box(context, "tests_wider")
      assert output =~ sentence
      assert [%{payload: %{outcome: "failed", returns_to: "code", reason: reason}}] = events("step.completed")
      assert String.ends_with?(reason, "…: " <> sentence)
      assert box_runs() == []
    end

    test "a box the manifest leaves empty ends as empty, never passed or skipped; one with nothing for the changed files is skipped saying so", ctx do
      context = box_context(ctx, fn _command -> {:ok, {"", 0}} end)

      for id <- ["build", "tests_wider"], do: assert(run_box(context, id) == :skipped)

      assert [
               %{payload: %{step_id: "build", outcome: "empty", reason: "the repository's manifest has no generated check"}},
               %{payload: %{step_id: "tests_wider", outcome: "empty", reason: "the repository's manifest has no wider test run"}}
             ] = events("step.completed")

      RunStore.clear()
      readme = %{context | changes: %{changed: ["README.md"], existing: ["README.md"], tests: []}}
      assert run_box(readme, "fast_checks") == :skipped
      refute PhaseSteps.runs_anything?(readme.steps, step(readme.steps, "fast_checks"), readme)
      assert [%{payload: %{reason: "no fast check of the repository's manifest applies to the changed files"}}] = events("step.completed")
      assert box_runs() == []
    end

    test "with no manifest, a box step is skipped saying the run has none, and Symphony's own steps still run", ctx do
      context = box_context(ctx, fn _command -> {:ok, {"", 0}} end, %{manifest: nil})

      assert run_box(context, "fast_checks") == :skipped
      refute PhaseSteps.runs_anything?(context.steps, step(context.steps, "fast_checks"), context)
      assert [%{payload: %{reason: "the run has no repository manifest (.symphony/manifest.yml) to take the step's commands from"}}] = events("step.completed")

      assert run_box(context, "plan_checks") == :passed
      assert %ListStep{id: "plan_checks"} = step(context.steps, "plan_checks")
    end
  end

  describe "the tests a step picks, runs and proves" do
    @swift_tests %{
      "name" => "swift tests",
      "test_files" => ["macos/Tests/**/*.swift"],
      "run" => "swift test {test_names:--filter %}",
      "related" => "swift test",
      "dir" => "macos",
      "hosts" => ["macos"],
      "tool" => "swift",
      "source" => "s"
    }
    @exunit %{"name" => "exunit", "test_files" => ["test/**/*_test.exs"], "run" => "mix cover.changed {files}", "related" => "mix cover.changed", "tool" => "exunit", "source" => "s"}
    # Each holds a class other than the one its name says, which a filter made of its name leaves out.
    @several_classes %{
      "SymphonyBarCoreTests/ChildSupportTests" => ~w(ShellQuoteTests ChildLogTests ChildExitTests ProcessTreeTests SymphonyStateTests),
      "SymphonyBarCoreTests/EventStreamTests" => ~w(ServerSentEventParserTests),
      "SymphonyBarCoreTests/GitHubUpdatesSetupTests" => ~w(GitHubUpdatesWalkthroughTests),
      "SymphonyBarCoreTests/OverviewTests" => ~w(ReposEndpointResultTests),
      "SymphonyBarCoreTests/PullRequestScreenTests" => ~w(PullRequestPlaceTests PullRequestNavigationTests),
      "SymphonyBarCoreTests/QuitPlanTests" => ~w(ProcessExitWatchTests),
      "SymphonyBarCoreTests/TicketPageTests" => ~w(StopRunSheetTests NavigationHistoryTests TicketRowTests TicketPageFeedTests),
      "SymphonyBarUITests/RunBlockTests" => ~w(RunBlockTimelineTests)
    }

    # Runs the step `id` of a change to `files`, `answer` giving each command's output and status.
    defp run_tests_step(ctx, id, files, tests, answer, extra \\ %{}) do
      manifest = %RepoManifest{version: 6, toolchains: [%Toolchain{host: :linux, tests: tests}]}
      changes = %{changed: files, existing: files, tests: []}
      runner = fn command, env, ms -> send(self(), {:ran, command, env, ms}) && answer.(command) end
      steps = box_steps(manifest)
      PhaseSteps.run_machine_step(step(steps, id), context(ctx, %{}, Map.merge(%{command_runner: runner, manifest: manifest, steps: steps, changes: changes}, extra)))
    end

    # Ends as `swift test` does, its tests in the report it was told to write.
    defp swift_passes(command) do
      [_option, report] = Regex.run(~r/--xunit-output (\S+)/, command)

      File.write!(
        report,
        ~s(<testsuites><testsuite name="TestResults" errors="0" tests="1" failures="0" skipped="0" time="0.1"><testcase classname="A.B" name="testC" time="0.1"></testcase></testsuite></testsuites>)
      )

      {:ok, {"", 0}}
    end

    defp last_step, do: "step.completed" |> events() |> List.last() |> Map.fetch!(:payload)

    test "Symphony's own Swift files run every class they hold, whatever the files are named", _ctx do
      {:ok, manifest} = ".symphony/manifest.yml" |> File.read!() |> RepoManifest.parse()
      # Some hold a helper whose base another file declares: it is a filter too, never a run of every test.
      files = for {file, _classes} <- @several_classes, do: "macos/Tests/#{file}.swift"

      assert run_tests_step(%{workspace: File.cwd!()}, "tests_changed", files, hd(manifest.toolchains).tests, &swift_passes/1, %{host: :macos}) == :passed
      assert [command] = for({command, _env} <- ran_commands([]), command =~ "--filter", do: command)

      for {file, classes} <- @several_classes, own = Path.basename(file), class <- classes do
        assert command =~ "--filter '^\\w+\\.#{class}/'", class
        if class != own and File.read!("macos/Tests/#{file}.swift") =~ "class #{own}:", do: assert(command =~ "--filter '^\\w+\\.#{own}/'")
      end

      assert %{outcome: "passed"} = last_step()
    end

    test "this repository's manifest: a change to Symphony.app's window tests alone runs no related test, even in the first round", ctx do
      {:ok, manifest} = ".symphony/manifest.yml" |> File.read!() |> RepoManifest.parse()
      window_tests = ["macos/UITests/SymphonyE2ETests/HomeTests.swift"]
      steps = box_steps(manifest)
      related = step(steps, "tests_related")
      runner = fn command, env, ms -> send(self(), {:ran, command, env, ms}) && {:ok, {"", 0}} end
      changes = %{changed: window_tests, existing: window_tests, tests: []}
      extra = %{command_runner: runner, manifest: manifest, steps: steps, changes: changes, host: :macos, workspace: File.cwd!()}

      assert PhaseSteps.run_machine_step(related, context(ctx, %{}, extra)) == :skipped
      assert ran_commands([]) == []
      assert %{outcome: "skipped", reason: "no test of the repository's manifest runs in the related tests tier"} = last_step()

      # The suite's files are why: as sources they would run every runner's related command.
      opts = [host: :macos, workspace: File.cwd!()]
      assert StepList.command_lines(related, manifest, window_tests, opts) != []
      suite_files = StepList.e2e_test_files(manifest)
      assert StepList.command_lines(related, manifest, window_tests, [e2e_test_files: suite_files] ++ opts) == []
    end

    test "a change to a file of Swift helpers alone runs the related tests", ctx do
      helper = write_file!(ctx, "macos/Tests/Core/Doubles.swift", "struct FakeClock {}\n")
      mac = %{host: :macos}

      assert run_tests_step(ctx, "tests_changed", [helper], [@swift_tests], &swift_passes/1, mac) == :skipped
      assert ran_commands([]) == []
      assert run_tests_step(ctx, "tests_related", [helper], [@swift_tests], &swift_passes/1, mac) == :passed
      assert [{"cd macos && swift test --parallel --xunit-output" <> _report, _env}] = ran_commands([])
    end

    test "a change that deletes a test file runs the others, and alone it is skipped", ctx do
      write_file!(ctx, "test/a_test.exs")
      passes = fn _command -> {:ok, {"1 test, 0 failures\n", 0}} end

      assert run_tests_step(ctx, "tests_changed", ["test/a_test.exs", "test/gone_test.exs"], [@exunit], passes) == :passed
      assert [{"mix cover.changed test/a_test.exs", _env}] = ran_commands([])
      assert run_tests_step(ctx, "tests_changed", ["test/gone_test.exs"], [@exunit], passes) == :skipped
    end

    # The text `mix cover.changed` prints for a run whose parts printed `parts`.
    defp cover_changed_output(parts) do
      parent = self()

      deps = %{
        git: fn
          ["merge-base" | _] -> {:ok, "abc\n"}
          ["diff", _names, "--diff-filter=ACMR" | _] when parts != [] -> {:ok, "test/a_test.exs\n"}
          _none -> {:ok, ""}
        end,
        modules: fn -> [] end,
        test_files: fn -> ["test/a_test.exs"] end,
        read_file: fn _file -> "" end,
        weights: fn -> %{} end,
        failed_tests: fn -> [] end,
        save_failed: fn _failed -> :ok end,
        run_parts: fn
          [{"retry", _tests}], _modules -> [%{name: "retry", status: 0, output: "1 test, 0 failures\n"}]
          _parts, _modules -> parts
        end,
        coverage: fn _modules, _exports -> %{} end,
        info: &send(parent, {:info, "cover.changed: " <> &1})
      }

      :ok = SymphonyElixir.ChangedCoverage.run([], deps)
      Enum.map_join(infos(), "", &(&1 <> "\n"))
    end

    defp infos do
      receive do
        {:info, line} -> [line | infos()]
      after
        0 -> []
      end
    end

    test "a change to the Mac app alone passes the related step with no test to run, which its row on the ticket page says", ctx do
      output = cover_changed_output([])
      assert output == "cover.changed: no changed lib/ module to check\n0 tests, 0 failures\n"
      swift = write_file!(ctx, "macos/Sources/Core/App.swift")

      assert run_tests_step(ctx, "tests_related", [swift], [@exunit], fn _command -> {:ok, {output, 0}} end) == :passed
      assert %{outcome: "passed", reason: "Passed, no tests to run"} = passed = last_step()
      refute Map.has_key?(passed, :failed_files)

      :ok = RunStore.put_ticket_state(%{repo_key: @repo_key, issue_id: @issue_id, issue_identifier: "TP-77"})
      page = %{"repo_key" => @repo_key, "issue_identifier" => "TP-77", "types" => "step.completed"}
      %{"events" => rows} = Phoenix.ConnTest.build_conn() |> SymphonyElixirWeb.TicketEventsController.index(page) |> Phoenix.ConnTest.json_response(200)
      assert [%{"payload" => %{"outcome" => "passed", "reason" => "Passed, no tests to run"}}] = rows
    end

    test "an Elixir file wholly excluded by a tag passes, and the step says every test was skipped", ctx do
      file = write_file!(ctx, "test/a_test.exs")
      not_run = ["not run: test/a_test.exs", "not run: test/a_test.exs:3: needs Redis"]
      output = cover_changed_output([%{name: "part-1", status: 0, output: "0 failures (1 excluded)\n", not_run: not_run}])
      assert output =~ "not run: test/a_test.exs:3: needs Redis\n0 tests, 0 failures (1 excluded)\n"

      assert run_tests_step(ctx, "tests_changed", [file], [@exunit], fn _command -> {:ok, {output, 0}} end) == :passed

      assert %{reason: "Passed, every test was skipped"} = last_step()
    end

    test "a test that fails beside the others and passes alone passes the step", ctx do
      file = write_file!(ctx, "test/a_test.exs")
      failed = "  1) test adds (ATest)\n     test/a_test.exs:4\n     Assertion with == failed\n\n2 tests, 1 failure\n"
      output = cover_changed_output([%{name: "part-1", status: 2, output: failed}])
      assert output =~ ~r/^2 tests, 0 failures$/m

      assert run_tests_step(ctx, "tests_changed", [file], [@exunit], fn _command -> {:ok, {output, 0}} end) == :passed
      assert %{outcome: "passed"} = last_step()
    end

    test "a filter that matches no test of the picked file fails the step", ctx do
      file = write_file!(ctx, "macos/Tests/Core/ATests.swift", "class ATests: XCTestCase { func testA() {} }\n")
      empty = fn _command -> {:ok, {"warning: No matching test cases were run\n", 0}} end

      assert {:failed, output} = run_tests_step(ctx, "tests_changed", [file], [@swift_tests], empty, %{host: :macos})
      assert output =~ "ran no test of the test files it was given"
      assert %{outcome: "failed", returns_to: "code"} = last_step()
    end

    test "a file this host does not build is not run here: named on the step's line, no failure and no file that ran", ctx do
      built = write_file!(ctx, "macos/Tests/Core/ATests.swift", "class ATests: XCTestCase { func testA() {} }\n")
      other = write_file!(ctx, "macos/Tests/Core/BTests.swift", "#if os(Windows)\nclass BTests: XCTestCase { func testB() {} }\n#endif\n")
      mac = %{host: :macos}

      assert run_tests_step(ctx, "tests_changed", [built, other], [@swift_tests], &swift_passes/1, mac) == :passed
      assert %{reason: "Not run on this host: " <> ^other} = last_step()
      assert run_tests_step(ctx, "tests_changed", [other], [@swift_tests], &swift_passes/1, mac) == :skipped
      assert %{reason: reason} = last_step()
      assert reason =~ "not run on this host, which does not build them: #{other}"

      # However many they are, the step's line is one its event takes.
      others = for n <- 1..8, do: write_file!(ctx, "macos/Tests/Core/AnotherSystemsNumber#{n}Tests.swift", "#if os(Windows)\nlet a = 1\n#endif\n")
      assert run_tests_step(ctx, "tests_changed", others, [@swift_tests], &swift_passes/1, mac) == :skipped
      assert %{outcome: "skipped", reason: reason} = last_step()
      assert String.length(reason) == 300 and reason =~ hd(others)
    end

    # The real `go test`, in a module of one file.
    @tag skip: System.find_executable("go") == nil && "go is not installed"
    test "Go runs the tests picked of a file, and a file of benchmarks alone passes", ctx do
      write_file!(ctx, "tools/go.mod", "module example.test/tools\n\ngo 1.21\n")

      tests =
        write_file!(
          ctx,
          "tools/a_test.go",
          "package tools\n\nimport \"testing\"\n\n// func TestNone(t *testing.T) {}\nfunc TestA(t *testing.T) {}\nfunc FuzzB(f *testing.F) { f.Fuzz(func(t *testing.T, n int) {}) }\n"
        )

      benchmarks = write_file!(ctx, "tools/b_test.go", "package tools\n\nimport \"testing\"\n\nfunc BenchmarkC(b *testing.B) {}\n")
      go = %{"name" => "go tests", "test_files" => ["tools/**/*_test.go"], "run" => "go test -run ^({test_names/|})$ ./...", "dir" => "tools", "tool" => "go", "source" => "s"}
      real = fn command -> {:ok, System.cmd("sh", ["-c", command], cd: ctx.workspace, stderr_to_stdout: true)} end

      assert run_tests_step(ctx, "tests_changed", [tests], [go], real) == :passed
      assert %{outcome: "passed"} = last_step()

      # A build tag the command may set or not: its tests may not have run, which its step's line says.
      behind_a_tag = write_file!(ctx, "tools/c_test.go", "//go:build integration\n\npackage tools\n\nimport \"testing\"\n\nfunc TestInt(t *testing.T) {}\n")
      assert run_tests_step(ctx, "tests_changed", [tests, behind_a_tag], [go], real) == :passed
      assert %{reason: "Not counted as run, behind a build condition: " <> ^behind_a_tag} = last_step()

      File.rm!(Path.join(ctx.workspace, tests))
      assert run_tests_step(ctx, "tests_changed", [behind_a_tag], [go], real) == :passed
      assert %{outcome: "passed", reason: "No test results read. Not counted as run, behind a build condition: " <> ^behind_a_tag} = last_step()
      assert run_tests_step(ctx, "tests_changed", [benchmarks], [go], real) == :passed
      assert %{outcome: "passed"} = last_step()
    end
  end

  describe "the plan's checks step (symphony:checks)" do
    @guard [
      %{"id" => "code", "title" => "Write the code", "mode" => "delegated"},
      %{"id" => "plan_checks", "title" => "The plan's checks", "mode" => "machine", "command" => "symphony:checks", "on_fail" => "code", "timeout_ms" => 60_000},
      %{"id" => "handoff", "title" => "Hand off", "mode" => "delegated"}
    ]

    @guarded_plan %{
      reason: "Grooming",
      by: "grooming",
      shape: "single",
      layers: ["engine"],
      summary: "The guard holds the handoff.",
      text: "Refuse the handoff while a check is open.",
      checks: [
        %{id: "c1", kind: "outcome", statement: "The guard fails.", proof: "test"},
        %{id: "c2", kind: "qa", statement: "The page shows it.", proof: "qa", action: "Open it", expect: "It shows"},
        %{id: "c3", kind: "evidence", statement: "The design is attached.", proof: "test"}
      ],
      size: %{tokens: 100_000, runs: 1}
    }

    defp run_guard(ctx) do
      steps = steps(@guard)
      PhaseSteps.run_machine_steps(steps, step(steps, "plan_checks"), context(ctx, %{}))
    end

    test "passes at once for a ticket with no plan, without a shell or giving up the slot", ctx do
      steps = steps(@guard)
      assert PhaseSteps.checks_command() == "symphony:checks"

      assert {:turn, %Step{id: "handoff"}, nil} = run_guard(ctx)

      refute_received {:ran, _command, _env, _timeout}
      refute_received {:notice, _notice}
      refute PhaseSteps.runs_anything?(steps, step(steps, "plan_checks"), context(ctx, %{}))
      assert [%{payload: %{step_id: "plan_checks", outcome: "passed"} = passed}] = TicketEvents.query(@issue_id, types: ["step.completed"])
      refute Map.has_key?(passed, :plan_version)
    end

    test "fails back to the code step, naming the open checks a test or an attachment proves", ctx do
      {:ok, _plan} = SymphonyElixir.TicketPlan.write(@repo_key, @issue_id, @guarded_plan)

      assert {:turn, %Step{id: "code"}, %{step: %Step{id: "plan_checks"}, output: output}} = run_guard(ctx)

      assert output =~ "The plan has 2 open check(s) that the coding work proves, so the ticket is not handed off yet:"
      assert output =~ "- [c1] The guard fails. (test)"
      assert output =~ "- [c3] The design is attached. (test)"
      refute output =~ "[c2]"
      assert output =~ "ask the Conductor to waive it: record `check.waiver_requested` with `ticket_record`"
      assert output =~ "The plan's checks step then waits for the Conductor's answer."
      refute_received {:ran, _command, _env, _timeout}

      # The failure is a failed machine step of the run that goes back to the code, so the Conductor's
      # watch leaves the first one to the run and looks when the run meets it again.
      assert [%{run_id: "run-steps", payload: %{step_id: "plan_checks", outcome: "failed", returns_to: "code"}} = failed] = events("step.completed")
      watch = %SymphonyElixir.Config.Schema.Conductor.Watch{}
      run = %{run_id: "run-steps", total_tokens: 0, run_profile: %{kind: :implementation}}
      assert SymphonyElixir.Conductor.Watch.reasons([failed], run, watch, MapSet.new()) == []
      :ok = PhaseSteps.record_turn_passed(step(steps(@guard), "code"), context(ctx, %{}), 5)
      assert {:turn, %Step{id: "code"}, _again} = run_guard(ctx)
      assert SymphonyElixir.Conductor.Watch.reasons(events("step.completed"), run, watch, MapSet.new()) == [{"step_failed_twice", "plan_checks"}]
    end

    test "the refusal the next turn reads names each tool as the run's harness calls it", ctx do
      {:ok, _plan} = SymphonyElixir.TicketPlan.write(@repo_key, @issue_id, @guarded_plan)
      steps = steps(@guard)
      checks_step = step(steps, "plan_checks")
      refused = &PhaseSteps.run_machine_steps(steps, checks_step, context(ctx, %{}, %{harness_id: &1}))

      assert {:turn, %Step{id: "code"} = code, %{output: output} = carry} = refused.("claude")

      assert output =~
               "A `test` check: write the test in this PR, then record it (`mcp__symphony__linear_record_walkthrough_proofs` with the check's id as `step` and every test that proves it in `tests`, " <>
                 "by its `file` and its `name` as `mcp__symphony__list_tests` gives it); it counts while this checkout holds each of them"

      # The step's section of a Claude run's prompt, with the refusal in it, holds no name the agent cannot call.
      section = PhaseSteps.prompt_section(code, carry, %{}, "claude")
      assert section =~ "- The `plan_checks` step"
      assert section =~ "as `mcp__symphony__list_tests` gives it"
      assert SymphonyElixir.BareToolNames.in_text(section) == []

      assert {:turn, %Step{id: "code"}, %{output: for_codex}} = refused.("codex")
      assert for_codex =~ "as `list_tests` gives it"
      refute for_codex =~ "mcp__"

      # A context that does not say whose run it is has no name to give.
      assert_raise KeyError, fn -> PhaseSteps.run_machine_steps(steps, step(steps, "plan_checks"), Map.delete(context(ctx, %{}), :harness_id)) end
    end

    test "the second run in a row that meets open checks pauses on a question to the person", ctx do
      {:ok, _plan} = SymphonyElixir.TicketPlan.write(@repo_key, @issue_id, @guarded_plan)
      steps = steps(@guard)

      for run_id <- ["run-a", "run-b"] do
        {:ok, _started} = TicketEvents.record(@repo_key, @issue_id, "run.started", %{run_id: run_id, run_kind: "implementation"}, run_id: run_id)
      end

      first = context(ctx, %{}, %{run_id: "run-a"})
      assert {:turn, %Step{id: "code"}, _failed} = PhaseSteps.run_machine_steps(steps, step(steps, "plan_checks"), first)

      assert {:paused, %Step{id: "plan_checks"}, question_id} =
               PhaseSteps.run_machine_steps(steps, step(steps, "plan_checks"), context(ctx, %{}, %{run_id: "run-b"}))

      assert [%{id: ^question_id, title: "TP-77: checks of its plan are still not proved", options: options}] = Questions.open({:ticket, @repo_key, @issue_id})
      assert [%{label: "Send it back for the checks"}, %{label: "Waive them and pass it on", move: move}, _cancel] = options
      assert %{to: "Code Review", waive: [%{check_id: "c1"}, %{check_id: "c3"}]} = move

      # "Send it back for the checks" goes to the code step with the answer, not to the same step again.
      assert PhaseSteps.machine_resume(%{answer: %{option: 1}, options: options}) == :words
    end

    defp prove_guard!(proof), do: SymphonyElixir.TicketChecks.prove(@repo_key, @issue_id, proof, actor: {:agent, "run-steps", "implementation"}) |> elem(1)

    # A scenario only GitHub's checks run: no step of a run and no tool can run its file.
    @linux_host "scripts/ci/linux-host-e2e.sh"

    defp write_guard_file!(ctx, path, text) do
      if not File.exists?(Path.join(ctx.workspace, ".git")), do: {_out, 0} = System.cmd("git", ["init", "-q"], cd: ctx.workspace)
      File.mkdir_p!(Path.dirname(Path.join(ctx.workspace, path)))
      File.write!(Path.join(ctx.workspace, path), text)
    end

    defp guard_states, do: Map.new(SymphonyElixir.TicketChecks.list(@issue_id), &{&1.id, &1.state})

    test "passes once each of them is proved or waived, whatever QA still owes: the test is written, though nothing here runs it, and the attached file is on the branch", ctx do
      {:ok, _plan} = SymphonyElixir.TicketPlan.write(@repo_key, @issue_id, @guarded_plan)
      prove_guard!(%{check_id: "c1", by: "test", test: "#{@linux_host}: the guard fails"})
      write_guard_file!(ctx, "docs/design.md", "the design")
      prove_guard!(%{check_id: "c3", by: "attached", evidence: "docs/design.md"})

      # The proof names a test the checkout does not hold: the check is open again, and the code step gets it back.
      write_guard_file!(ctx, @linux_host, "#!/bin/sh\nstep \"another scenario\"\n")
      assert {:turn, %Step{id: "code"}, %{step: %Step{id: "plan_checks"}, output: output}} = run_guard(ctx)
      assert output =~ "- [c1] The guard fails. (test). Its proof does not hold: test not found: `the guard fails` is not in `#{@linux_host}`"
      assert [%{payload: %{check_id: "c1", reason: "test_not_found"}}] = events("check.reopened")
      assert %{"c1" => :open, "c3" => :proved} = guard_states()
      assert {:turn, %Step{id: "code"}, %{output: again}} = run_guard(ctx)
      assert again =~ "- [c1] The guard fails. (test). Its proof did not hold: test not found:"

      # Written and proved again, it holds: no run of it is asked for.
      write_guard_file!(ctx, @linux_host, "#!/bin/sh\nstep \"the guard fails\"\n")
      prove_guard!(%{check_id: "c1", by: "test", test: "#{@linux_host}: the guard fails"})
      assert {:turn, %Step{id: "handoff"}, nil} = run_guard(ctx)
      assert guard_states() == %{"c1" => :proved, "c2" => :open, "c3" => :proved}
      assert [_one] = events("check.reopened")
      assert events("tests.ran") == []
    end

    # MA-39 (2026-12-25): five checks each proved by several tests were taken, then refused here 19 minutes later.
    test "a check several tests prove, as the tool records them, passes here at the first try; one of them gone, the check says which", ctx do
      {:ok, _plan} = SymphonyElixir.TicketPlan.write(@repo_key, @issue_id, @guarded_plan)
      {:ok, _waived} = SymphonyElixir.TicketChecks.waive(@repo_key, @issue_id, "c3", "Nothing can be attached.")
      write_guard_file!(ctx, "api/test/gate.test.ts", ~s|it("answers `401`; and 503", () => {})\n|)
      write_guard_file!(ctx, "site/test/page.test.ts", ~s|it("is noindex", () => {})\n|)

      record = fn proof ->
        opts = [issue: %Issue{id: @issue_id}, repo_key: @repo_key, workspace: ctx.workspace, run_id: "run-steps", run_kind: "implementation"]
        "linear_record_walkthrough_proofs" |> DynamicTool.execute(%{"proofs" => [Map.put(proof, "step", "c1")]}, opts) |> Map.fetch!("output") |> Jason.decode!()
      end

      # What this step would refuse, the recording call refuses with the same words, and records nothing.
      joined = "api/test/gate.test.ts; site/test/page.test.ts"
      said = "test not found: the proof names no test file (`#{joined}`). Name each test in `tests`, by its `file` and its `name` as the file writes it."
      assert %{"error" => %{"reason" => "test_not_found", "message" => "check c1: " <> ^said}} = record.(%{"test" => joined})
      assert %{"c1" => :open} = guard_states()

      prove_guard!(%{check_id: "c1", by: "test", test: joined})
      assert {:turn, %Step{id: "code"}, %{output: output}} = run_guard(ctx)
      assert output =~ said

      tests = [%{"file" => "api/test/gate.test.ts", "name" => "answers `401`; and 503"}, %{"file" => "site/test/page.test.ts"}]
      assert %{"checks" => ["c1"]} = record.(%{"tests" => tests})
      assert {:turn, %Step{id: "handoff"}, nil} = run_guard(ctx)

      File.rm!(Path.join(ctx.workspace, "site/test/page.test.ts"))
      assert {:turn, %Step{id: "code"}, %{output: output}} = run_guard(ctx)
      assert output =~ "test not found: `site/test/page.test.ts` is not in the checkout."
    end

    test "a check an older Symphony reopened because its test never ran is proved by recording its proof again", ctx do
      {:ok, _plan} = SymphonyElixir.TicketPlan.write(@repo_key, @issue_id, @guarded_plan)
      {:ok, _waived} = SymphonyElixir.TicketChecks.waive(@repo_key, @issue_id, "c3", "Nothing can be attached.")
      write_guard_file!(ctx, @linux_host, "#!/bin/sh\nstep \"the guard fails\"\n")
      proof = %{check_id: "c1", by: "test", test: "#{@linux_host}: the guard fails"}
      prove_guard!(proof)

      for reason <- ~w(never_ran failed skipped) do
        {:ok, _reopened} = SymphonyElixir.TicketChecks.reopen(@repo_key, @issue_id, "c1", %{reason: reason, text: "#{reason}: no run of it."})
        assert {:turn, %Step{id: "code"}, _open} = run_guard(ctx)
        prove_guard!(proof)
        assert {:turn, %Step{id: "handoff"}, nil} = run_guard(ctx)
      end
    end

    test "an attachment Symphony keeps, as an evidence event of the ticket, proves its check whatever the branch holds", ctx do
      {:ok, _plan} = SymphonyElixir.TicketPlan.write(@repo_key, @issue_id, @guarded_plan)
      {:ok, _waived} = SymphonyElixir.TicketChecks.waive(@repo_key, @issue_id, "c1", "Nothing can test it.", by: :person)
      {:ok, evidence} = TicketEvents.record(@repo_key, @issue_id, "evidence", %{caption: "The design"}, actor: {:agent, "run-steps", "implementation"})
      prove_guard!(%{check_id: "c3", by: "attached", evidence: evidence.id})

      assert {:turn, %Step{id: "handoff"}, nil} = run_guard(ctx)
    end

    test "a check proved by an attached file that left the branch is not proved", ctx do
      {:ok, _plan} = SymphonyElixir.TicketPlan.write(@repo_key, @issue_id, @guarded_plan)
      {:ok, _waived} = SymphonyElixir.TicketChecks.waive(@repo_key, @issue_id, "c1", "Nothing can test it.", by: :person)
      File.mkdir_p!(Path.join(ctx.workspace, ".github/workflows"))
      File.write!(Path.join(ctx.workspace, ".github/workflows/ci.yml"), "name: ci")
      prove_guard!(%{check_id: "c3", by: "attached", evidence: ".github/workflows/ci.yml"})
      assert {:turn, %Step{id: "handoff"}, nil} = run_guard(ctx)

      File.rm!(Path.join(ctx.workspace, ".github/workflows/ci.yml"))
      assert {:turn, %Step{id: "code"}, %{output: output}} = run_guard(ctx)

      assert output =~ "- [c3] The design is attached. (test). Its proof does not hold: the attached file `.github/workflows/ci.yml` is not on the branch any more."
      assert [%{payload: %{check_id: "c3", reason: "attachment_removed"}}] = events("check.reopened")
      assert %{"c3" => :open} = guard_states()
    end
  end

  describe "a removed check at the plan's checks step" do
    @removed_plan %{
      reason: "Grooming",
      by: "grooming",
      shape: "single",
      layers: ["logic"],
      summary: "The workpad goes away.",
      text: "Delete the workpad.",
      checks: [%{id: "c1", kind: "outcome", statement: "The workpad is gone.", type: "removed", proof: "search", search: "workpad", path: "lib"}],
      size: %{tokens: 100_000, runs: 1}
    }

    defp run_search(ctx) do
      steps = steps(@guard)
      PhaseSteps.run_machine_steps(steps, step(steps, "plan_checks"), context(ctx, %{}))
    end

    defp removed_check, do: hd(SymphonyElixir.TicketChecks.list(@issue_id))

    test "Symphony searches the checkout itself: the step fails naming the files while the text is there, and proves the check once it is gone", ctx do
      {_out, 0} = System.cmd("git", ["init", "-q"], cd: ctx.workspace)
      File.mkdir_p!(Path.join(ctx.workspace, "lib"))
      File.write!(Path.join(ctx.workspace, "lib/pad.ex"), "the workpad path")
      File.write!(Path.join(ctx.workspace, "README.md"), "the workpad, outside the path searched")
      {:ok, _plan} = SymphonyElixir.TicketPlan.write(@repo_key, @issue_id, @removed_plan)

      assert {:turn, %Step{id: "code"}, %{step: %Step{id: "plan_checks"}, output: output}} = run_search(ctx)
      assert output =~ "- [c1] The workpad is gone. (removed). Not proved yet: the search for `workpad` still finds it in: lib/pad.ex."
      assert output =~ "A `removed` check: Symphony searches the checkout"
      refute output =~ "attached` check"
      assert %{state: :open} = removed_check()

      File.write!(Path.join(ctx.workspace, "lib/pad.ex"), "nothing of it")
      assert {:turn, %Step{id: "handoff"}, nil} = run_search(ctx)
      assert %{state: :proved, proved_by: %{by: "search", details: "Symphony searched lib for `workpad` and found nothing.", run_id: "run-steps"}} = removed_check()

      # The failed end names no plan version, the passed one the version whose checks it read.
      assert [%{payload: %{outcome: "failed"} = failed}, %{payload: %{outcome: "passed", plan_version: 1}}] = events("step.completed")
      refute Map.has_key?(failed, :plan_version)

      # The proof rests on the search: the text coming back opens the check again.
      File.write!(Path.join(ctx.workspace, "lib/again.ex"), "a workpad once more")
      assert {:turn, %Step{id: "code"}, %{output: again}} = run_search(ctx)
      assert again =~ "(removed). Its proof does not hold: the search for `workpad` still finds it in: lib/again.ex."
      assert [%{payload: %{check_id: "c1", reason: "found_again"}}] = events("check.reopened")
      assert %{state: :open} = removed_check()
    end

    test "a search that cannot run proves nothing, and says why", ctx do
      {:ok, _plan} = SymphonyElixir.TicketPlan.write(@repo_key, @issue_id, @removed_plan)

      assert {:turn, %Step{id: "code"}, %{output: output}} = run_search(ctx)
      assert output =~ "(removed). Not proved yet: the search could not run:"
      assert %{state: :open} = removed_check()
    end
  end

  describe "the findings step of a rework" do
    defp fail_qa!(run_id, class, description, extra \\ %{}, opts \\ []) do
      payload = Map.merge(%{class: class, severity: "major", description: description}, extra)
      {:ok, event} = TicketEvents.record(@repo_key, @issue_id, "finding.recorded", payload, [actor: {:agent, run_id, "qa"}, run_id: run_id] ++ opts)
      event
    end

    defp resolve!(finding) do
      payload = %{finding_id: finding.id, how: "Fixed it", head: "abc1234"}
      {:ok, event} = TicketEvents.record(@repo_key, @issue_id, "finding.resolved", payload, actor: {:agent, "rework-1", "rework"}, run_id: "rework-1")
      event
    end

    defp run_findings(ctx) do
      steps = StepList.steps(:rework, @format_only)
      PhaseSteps.run_machine_steps(steps, step(steps, "findings"), context(ctx, %{}))
    end

    defp read_findings do
      answered = Questions.answered({:ticket, @repo_key, @issue_id})
      @issue_id |> RunStore.list_ticket_events([]) |> Findings.read(answered)
    end

    test "with nothing repeated it passes on to the code step without a shell or giving up the slot", ctx do
      fail_qa!("qa-1", "clipped", "The table is clipped")
      steps = StepList.steps(:rework, @format_only)
      context = context(ctx, %{}, %{manifest: @format_only})

      assert {:turn, %ListStep{id: "code"}, nil} = run_findings(ctx)

      refute_received {:ran, _command, _env, _timeout}
      refute_received {:notice, _notice}
      refute PhaseSteps.runs_anything?(steps, step(steps, "findings"), context)
      assert PhaseSteps.runs_anything?(steps, step(steps, "fast_checks"), context)

      assert [%{payload: %{step_id: "findings", outcome: "passed"}, artifacts: [_output]}] = events("step.completed")
    end

    test "what Code Review asked for reaches the code step's prompt, also after a restart past it", ctx do
      finding = %{summary: "The error path is untested.", file: "lib/a.ex", line_range: %{start: 3, end: 4}, quoted_snippet: "x", suggested_fix: "Test it."}
      verdict = %{kind: "code_review", outcome: "request_changes", findings: [finding]}
      {:ok, %{seq: seq}} = TicketEvents.record(@repo_key, @issue_id, "verdict.recorded", verdict)
      asked = "- [r#{seq}f1] The error path is untested. (lib/a.ex:3-4) Suggested fix: Test it."

      assert {:turn, %ListStep{id: "code"} = code, %{output: ^asked} = carry} = run_findings(ctx)
      assert read_findings().output == "No open findings.\n\nCode Review asked for these changes:\n" <> asked <> "\n"

      prompt = PhaseSteps.prompt_section(code, carry, %{}, nil)
      assert prompt =~ "for it with `ticket_record` (payload"
      assert PhaseSteps.prompt_section(code, carry, %{}, "claude") =~ "for it with `mcp__symphony__ticket_record` (payload"
      refute PhaseSteps.prompt_section(code, carry, %{}, "codex") =~ "mcp__"
      assert prompt =~ "Code Review asked for these changes. Make each one; the next review checks them by id."
      assert prompt =~ asked
      refute prompt =~ "failed. Fix what"

      interrupted_run!("run-steps")
      steps = StepList.steps(:rework, @format_only)
      point = PhaseSteps.restart_point(steps, context(ctx, %{}, %{run_id: "run-steps"}))
      assert %{step: %ListStep{id: "code"}, carry: %{output: ^asked}} = point

      # An approval settles it.
      {:ok, _verdict} = TicketEvents.record(@repo_key, @issue_id, "verdict.recorded", %{kind: "code_review", outcome: "approve"})
      assert {:turn, %ListStep{id: "code"}, nil} = run_findings(ctx)
    end

    test "it writes the open findings by class, each with where it stands", _ctx do
      assert read_findings().output == "No open findings.\n"

      clipped = fail_qa!("qa-1", "clipped", "The table is clipped", %{viewport: "1440×900", step: "3"})
      fail_qa!("qa-1", "clipped", "The header is clipped")
      fail_qa!("qa-1", "state missing", "No empty state")
      resolve!(clipped)

      assert read_findings().output ==
               """
               Open findings by class (3):

               clipped (2):
               - resolved, awaiting QA, at 1440×900, step 3: The table is clipped
               - open: The header is clipped

               state missing (1):
               - open: No empty state
               """
    end

    test "the same class failed in two QA runs pauses on a Question with both findings, before any code", ctx do
      fail_qa!("qa-1", "clipped", "The table is clipped at the right edge.")
      fail_qa!("qa-2", "clipped", "The header is clipped at `lib/app.ex`")

      assert {:paused, %ListStep{id: "findings"}, question_id} = run_findings(ctx)

      refute_received {:ran, _command, _env, _timeout}
      assert [%{payload: %{outcome: "paused", question_id: ^question_id}, artifacts: [_output]}] = events("step.completed")

      assert [%{id: ^question_id, step: "findings", asked_by: %{kind: :symphony}} = question] = Questions.open({:ticket, @repo_key, @issue_id})
      assert question.title == "TP-77: QA failed twice on clipped"
      assert question.why =~ "QA found this first: The table is clipped at the right edge. Then it found this: The header is clipped at a file."
      assert [%{label: "Try another approach", recommended?: true}, %{label: "Keep this approach"}] = question.options
      assert [%{kind: :question}] = @issue_id |> RunStore.get_ticket_state() |> TicketState.pause_reasons() |> Enum.map(&Map.take(&1, [:kind]))
    end

    test "the Question meets the writing standard, and says every class that came back" do
      fail_qa!("qa-1", "clipped", "One")
      fail_qa!("qa-2", "clipped", "Two")
      fail_qa!("qa-1", "truncated", "Three")
      fail_qa!("qa-3", "truncated", "Four")

      assert %{repeats: [_clipped, _truncated] = repeats} = read_findings()
      request = Findings.question("TP-77", repeats)

      assert DecisionRequest.check(request) == :ok
      assert request.title == "TP-77: QA failed twice on clipped and truncated"
    end

    test "it only lists the last two failures of a class" do
      fail_qa!("qa-1", "clipped", "One")
      fail_qa!("qa-2", "clipped", "Two")
      fail_qa!("qa-3", "clipped", "Three")

      assert %{repeats: [%{label: "clipped", first: first, last: last}]} = read_findings()
      assert %{payload: %{description: "Two"}} = first
      assert %{payload: %{description: "Three"}} = last
    end

    test "two findings of one QA run, and two classes, are not the same failure twice" do
      fail_qa!("qa-1", "clipped", "One")
      fail_qa!("qa-1", "clipped", "Two")
      fail_qa!("qa-2", "truncated", "Three")

      assert read_findings().repeats == []
    end

    test "an unclassified finding repeats only on the same step and viewport" do
      fail_qa!("qa-1", "unclassified", "No step named")
      fail_qa!("qa-2", "unclassified", "No step named either")
      fail_qa!("qa-1", "unclassified", "One step", %{step: "3", viewport: "1440×900"})
      fail_qa!("qa-2", "unclassified", "Same step elsewhere", %{step: "3", viewport: "2560×1440"})
      assert read_findings().repeats == []

      fail_qa!("qa-3", "unclassified", "Same step again", %{step: " 3 ", viewport: "1440×900"})

      assert %{repeats: [repeat]} = read_findings()
      assert repeat.label == "step 3 at 1440×900"
      assert Findings.question("TP-77", [repeat]).title == "TP-77: QA failed twice on step 3 at 1440×900"
    end

    test "two unclassified failures that came back say which step each is" do
      fail_qa!("qa-1", "unclassified", "One", %{step: "3"})
      fail_qa!("qa-2", "unclassified", "Two", %{step: "3"})
      fail_qa!("qa-1", "unclassified", "Three", %{step: "5", viewport: "1440×900"})
      fail_qa!("qa-2", "unclassified", "Four", %{step: "5", viewport: "1440×900"})

      assert %{repeats: [_step_three, _step_five] = repeats} = read_findings()
      request = Findings.question("TP-77", repeats)

      assert DecisionRequest.check(request) == :ok
      assert request.title == "TP-77: QA failed twice on step 3 and step 5 at 1440×900"
      assert request.question =~ "twice on step 3 and step 5 at 1440×900."
      assert request.why =~ "On step 3, QA found this first: One. Then it found this: Two."
      assert request.why =~ "On step 5 at 1440×900, QA found this first: Three. Then it found this: Four."
    end

    test "two steps whose names read the same in plain words are said once" do
      fail_qa!("qa-1", "unclassified", "One", %{step: "lib/a.ex"})
      fail_qa!("qa-2", "unclassified", "Two", %{step: "lib/a.ex"})
      fail_qa!("qa-1", "unclassified", "Three", %{step: "lib/b.ex"})
      fail_qa!("qa-2", "unclassified", "Four", %{step: "lib/b.ex"})

      assert %{repeats: [_first, _second] = repeats} = read_findings()
      assert Findings.question("TP-77", repeats).title == "TP-77: QA failed twice on step a file"
    end

    test "a ledger it can't read fails the step and says so, rather than reporting no findings", ctx do
      steps = StepList.steps(:rework, @format_only)
      context = context(ctx, %{}, %{issue_id: :not_a_ticket})

      log =
        capture_log(fn ->
          assert {:turn, %ListStep{id: "code"}, %{step: %ListStep{id: "findings"}, output: output}} =
                   PhaseSteps.run_machine_steps(steps, step(steps, "findings"), context)

          assert output =~ "(could not run: invalid issue id)"
          refute output =~ "No open findings"
        end)

      assert log =~ "could not record step.completed"
      assert Questions.open({:ticket, @repo_key, @issue_id}) == []
    end

    test "a finding QA reopened counts as failing again", _ctx do
      finding = fail_qa!("qa-1", "unclassified", "The table is clipped", %{step: "3"})
      resolution = resolve!(finding)
      fail_qa!("qa-2", "unclassified", "The table is still clipped", %{step: "3"}, supersedes: resolution.id)

      assert %{repeats: [%{first: %{id: first}, last: %{payload: %{description: "The table is still clipped"}}}]} = read_findings()
      assert first == finding.id
      assert read_findings().output =~ "- reopened, step 3: The table is clipped"
    end

    test "a repeat whose last finding is fixed asks nothing", _ctx do
      fail_qa!("qa-1", "clipped", "One")
      last = fail_qa!("qa-2", "clipped", "Two")
      resolve!(last)

      assert read_findings().repeats == []
    end

    test "an answered Question is not asked again, until QA fails the class once more", ctx do
      ticket = {:ticket, @repo_key, @issue_id}
      fail_qa!("qa-1", "clipped", "One")
      fail_qa!("qa-2", "clipped", "Two")

      assert {:paused, _step, question_id} = run_findings(ctx)
      {:ok, _answered} = Questions.answer(ticket, question_id, "1")

      assert {:turn, %ListStep{id: "code"}, nil} = run_findings(ctx)

      fail_qa!("qa-3", "clipped", "Three")
      assert {:paused, _step, next_question} = run_findings(ctx)
      assert next_question != question_id
    end

    test "every answer goes to the agent step: an option or the person's own words" do
      options = [%{label: "Try another approach"}, %{label: "Keep this approach"}]

      assert PhaseSteps.machine_resume(%{answer: %{option: 1}, options: options}) == :words
      assert PhaseSteps.machine_resume(%{answer: %{option: 2}, options: options}) == :words
      assert PhaseSteps.machine_resume(%{answer: %{option: nil, text: "Use tabs"}, options: options}) == :words
    end
  end

  describe "a machine step that passed before" do
    test "is not run again on the same clean head: it is skipped naming the pass and the walk goes on", ctx do
      assert {:turn, %Step{id: "handoff"}, nil} = walk_again(ctx, @clean)
      assert [%{head_sha: "1111111122222222"}, %{head_sha: "1111111122222222"}] = events("step.completed")
      assert_received {:ran, "make build", _env, _timeout}
      assert_received {:ran, "make test", _env, _timeout}

      assert {:turn, %Step{id: "handoff"}, nil} = walk_again(ctx, @clean)
      refute_received {:ran, _command, _env, _timeout}

      # A skip records the clean head it was decided on, as a pass does: the push gate reads it.
      assert [_build, _tests, %{payload: build, head_sha: "1111111122222222"}, %{payload: tests, head_sha: "1111111122222222"}] = events("step.completed")
      assert %{step_id: "build", outcome: "skipped", reason: "passed on 11111111 at " <> _} = build
      assert build.reason =~ "UTC, with nothing changed since"
      assert %{step_id: "tests", outcome: "skipped"} = tests

      # A skip ran nothing, so the pass before it still stands for a third run.
      assert {:turn, %Step{id: "handoff"}, nil} = walk_again(ctx, @clean)
      refute_received {:ran, _command, _env, _timeout}
    end

    test "runs again on another head, with uncommitted changes, after a failure on that head, or with other commands", ctx do
      assert {:turn, _handoff, nil} = walk_again(ctx, @clean)
      assert_received {:ran, "make build", _env, _timeout}

      assert {:turn, _handoff, nil} = walk_again(ctx, %{@clean | head: "3333333344444444"})
      assert_received {:ran, "make build", _env, _timeout}

      # A pass from a dirty workspace carries no head, so nothing reuses it.
      assert {:turn, _handoff, nil} = walk_again(ctx, %{@clean | clean: false})
      assert_received {:ran, "make build", _env, _timeout}
      assert %{head_sha: nil} = "step.completed" |> events() |> Enum.filter(&(&1.payload.step_id == "build")) |> List.last()

      assert {:turn, %Step{id: "code"}, _carry} = walk_again(ctx, @clean, %{"make build" => [{:ok, {"boom\n", 1}}]})
      assert_received {:ran, "make build", _env, _timeout}
      assert {:turn, _handoff, nil} = walk_again(ctx, @clean)
      assert_received {:ran, "make build", _env, _timeout}

      other = steps([%{"id" => "code", "mode" => "delegated"}, %{"id" => "build", "title" => "Build", "mode" => "machine", "command" => "make all", "on_fail" => "code"}])
      context = context(ctx, %{"make all" => [{:ok, {"", 0}}]}, %{run_id: "run-other", changes: @clean})
      assert {:end, nil} = PhaseSteps.run_machine_steps(other, step(other, "build"), context)
      assert_received {:ran, "make all", _env, _timeout}
    end

    test "a step of the central list is not run again on a later head of its run that changed none of its inputs; an input, another run or an unread diff runs it", ctx do
      # A check given its files reads only those (a whole-project one reads its whole dir).
      [format] = hd(@format_only.toolchains).format
      manifest = put_in(@format_only.toolchains, [%Toolchain{host: :linux, format: [%{format | "check" => "mix format {files}"}]}])
      steps = StepList.steps(:rework, manifest)
      parent = self()

      # The files changed since the pass, as git answers them in the workspace; nil when git can't.
      inputs_run = fn run_id, head, changed_since ->
        runner = fn
          "git diff --name-only" <> _rest = command, env, _timeout ->
            send(parent, {:diff, command, env})
            if changed_since, do: {:ok, {Enum.join(changed_since, "\0") <> "\0", 0}}, else: {:ok, {"fatal: bad object\n", 128}}

          command, _env, _timeout ->
            send(parent, {:ran, command})
            {:ok, {"", 0}}
        end

        on_head = %{run_id: run_id, changes: %{@clean | head: head}, command_runner: runner}
        context = context(ctx, %{}, Map.merge(%{manifest: manifest, steps: steps}, on_head))
        PhaseSteps.run_machine_step(step(steps, "fast_checks"), context)
      end

      assert inputs_run.("run-1", "1111111122222222", []) == :passed
      assert_received {:ran, "mix format lib/symphony_elixir/foo.ex"}

      # Only a file no entry of the step reads changed since: the pass stands.
      assert inputs_run.("run-1", "3333333344444444", ["docs/notes.md"]) == :skipped
      refute_received {:ran, _command}
      assert_received {:diff, _script, %{"SYMPHONY_PASSED_HEAD" => "1111111122222222"}}
      assert %{payload: %{outcome: "skipped", reason: reason}} = List.last(events("step.completed"))
      assert reason =~ ~r/^passed on these inputs at 11111111 \(.* UTC\); nothing it reads changed since$/

      # The same question, of a step that failed at that head: never answered with files uncommitted now.
      diffed = fn changed, clean? ->
        runner = fn "git diff --name-only" <> _rest, _env, _timeout -> {:ok, {changed, 0}} end
        changes = %{@clean | clean: clean?}
        context(ctx, %{}, %{manifest: manifest, steps: steps, changes: changes, command_runner: runner})
      end

      assert PhaseSteps.reads_nothing_changed_since?(step(steps, "fast_checks"), "1111111122222222", diffed.("docs/notes.md\0", true))
      refute PhaseSteps.reads_nothing_changed_since?(step(steps, "fast_checks"), "1111111122222222", diffed.("mix.lock\0", true))
      refute PhaseSteps.reads_nothing_changed_since?(step(steps, "fast_checks"), "1111111122222222", diffed.("docs/notes.md\0", false))
      # What failed in CI is the run's own; what the ticket holds changes with no file changed.
      failed_check = %ListStep{id: "failed_check", title: "The failed check", mode: "machine"}
      assert PhaseSteps.rests_on_workspace?(failed_check, diffed.("", true))
      assert PhaseSteps.rests_on_workspace?(step(steps, "fast_checks"), diffed.("", true))
      refute PhaseSteps.rests_on_workspace?(step(steps, "plan_checks"), diffed.("", true))

      # Another run, a diff git can't read, a lockfile or one of the step's files: it runs again.
      assert inputs_run.("run-2", "5555555566666666", ["docs/notes.md"]) == :passed
      assert_received {:ran, "mix format lib/symphony_elixir/foo.ex"}
      assert inputs_run.("run-2", "7777777788888888", nil) == :passed
      assert_received {:ran, "mix format lib/symphony_elixir/foo.ex"}
      assert inputs_run.("run-2", "9999999900000000", ["mix.lock"]) == :passed
      assert_received {:ran, "mix format lib/symphony_elixir/foo.ex"}
      assert inputs_run.("run-2", "aaaaaaaabbbbbbbb", ["lib/symphony_elixir/foo.ex"]) == :passed
      assert_received {:ran, "mix format lib/symphony_elixir/foo.ex"}
    end

    test "the related tests that passed run again only for what changed since, in any run, until the base branch or an input of every step changed", ctx do
      exunit = %{"name" => "exunit", "test_files" => ["test/**/*_test.exs"], "run" => "mix test {files}", "related" => "mix related {sources}", "tool" => "exunit", "source" => "mix.exs"}
      manifest = %RepoManifest{version: 6, toolchains: [%Toolchain{host: :linux, tests: [exunit]}]}
      steps = StepList.steps(:implementation, manifest)
      for file <- ~w(lib/a.ex lib/b.ex lib/c.ex), do: write_file!(ctx, file)
      parent = self()

      # What git answers of the files changed since the pass: nil once the base branch was merged in.
      related = fn run_id, head, changed_since, exit_status ->
        runner = fn
          "base=$(git merge-base" <> _rest, env, _timeout ->
            send(parent, {:since, env})
            if changed_since, do: {:ok, {Enum.map_join(changed_since, &(&1 <> <<0>>)), 0}}, else: {:ok, {"", 1}}

          "git diff --name-only" <> _rest, _env, _timeout ->
            {:ok, {Enum.map_join(changed_since || [], &(&1 <> <<0>>)), 0}}

          command, _env, _timeout ->
            send(parent, {:ran, command})
            {:ok, {Enum.at(["1 test, 0 failures\n", "it broke\n"], exit_status), exit_status}}
        end

        files = ~w(lib/a.ex lib/b.ex)
        changes = %{changed: files, existing: files, tests: [], head: head, clean: true}
        on_branch = %{manifest: manifest, steps: steps, base_branch: "dev"}
        extra = Map.merge(on_branch, %{run_id: run_id, changes: changes, command_runner: runner})
        PhaseSteps.run_machine_step(step(steps, "tests_related"), context(ctx, %{}, extra))
      end

      assert related.("run-1", "1111111122222222", nil, 0) == :passed
      assert_received {:ran, "mix related lib/a.ex lib/b.ex" <> _report}
      refute_received {:since, _env}

      # The next round changed one file: only what relates to it runs, a failure too.
      assert {:failed, _output} = related.("run-1", "3333333344444444", ["lib/b.ex"], 1)
      assert_received {:ran, "mix related lib/b.ex" <> _report}
      assert_received {:since, %{"SYMPHONY_PASSED_HEAD" => "1111111122222222", "SYMPHONY_BASE_BRANCH" => "dev"}}

      # A later run of the ticket too, from the last pass, and it says so.
      assert related.("run-2", "5555555566666666", ["lib/b.ex", "lib/c.ex"], 0) == :passed
      assert_received {:ran, "mix related lib/b.ex lib/c.ex" <> _report}
      assert_received {:since, %{"SYMPHONY_PASSED_HEAD" => "1111111122222222"}}
      assert %{outcome: "passed", reason: "what changed since 11111111, where the rest passed"} = last_step()

      # Run again on that head, it passed there; with no source among the changes, there is nothing to run.
      assert related.("run-2", "5555555566666666", ["lib/b.ex", "lib/c.ex"], 0) == :skipped
      assert %{outcome: "skipped", reason: "passed on 55555555 at " <> _time} = last_step()
      assert related.("run-3", "7777777788888888", ["test/a_test.exs"], 0) == :skipped
      assert %{outcome: "skipped", reason: "passed on 55555555; no test relates to what changed since"} = last_step()
      refute_received {:ran, _command}

      # The base branch merged in, or a lockfile: every changed file's again.
      for changed_since <- [nil, ["lib/b.ex", "mix.lock"]] do
        assert related.("run-4", "9999999900000000", changed_since, 1) |> elem(0) == :failed
        assert_received {:ran, "mix related lib/a.ex lib/b.ex" <> _report}
      end
    end

    test "in a real repository, the related tests that passed run for the file committed since, and for every changed file once the base branch was merged in", ctx do
      git = fn args -> {_output, 0} = System.cmd("git", ["-C", ctx.workspace, "-c", "user.email=test@example.com", "-c", "user.name=Test" | args], stderr_to_stdout: true) end

      commit = fn file, text ->
        write_file!(ctx, file, text)
        git.(["add", "."])
        git.(["commit", "-q", "-m", file])
      end

      git.(["init", "-q", "-b", "main"])
      commit.("lib/a.ex", "base")
      git.(["update-ref", "refs/remotes/origin/main", "HEAD"])
      git.(["checkout", "-q", "-b", "work"])
      commit.("lib/a.ex", "changed")
      commit.("lib/b.ex", "new")

      # The command writes the sources it was given into the repository's own folder, which git does not track.
      ran = Path.join(ctx.workspace, ".git/ran")
      related = "sh -c 'echo \"$@\" >#{ran}; echo 1 test, 0 failures' sh {sources}"
      exunit = %{"name" => "exunit", "test_files" => ["test/**/*_test.exs"], "run" => "mix test {files}", "related" => related, "tool" => "exunit", "source" => "s"}
      manifest = %RepoManifest{version: 6, toolchains: [%Toolchain{host: :linux, tests: [exunit]}]}
      steps = StepList.steps(:implementation, manifest)

      sources = fn ->
        context = ctx |> context(%{}, %{manifest: manifest, steps: steps}) |> Map.drop([:on_step, :command_runner])
        context = Map.put(context, :changes, PhaseSteps.changes(context))
        assert PhaseSteps.run_machine_step(step(steps, "tests_related"), context) == :passed
        ran |> File.read!() |> String.split()
      end

      assert sources.() == ["lib/a.ex", "lib/b.ex"]
      commit.("lib/b.ex", "fixed")
      assert sources.() == ["lib/b.ex"]

      git.(["checkout", "-q", "-B", "moved", "origin/main"])
      commit.("lib/base.ex", "the base moved")
      git.(["update-ref", "refs/remotes/origin/main", "HEAD"])
      git.(["checkout", "-q", "work"])
      git.(["merge", "-q", "origin/main", "-m", "merge"])
      assert sources.() == ["lib/a.ex", "lib/b.ex"]
    end

    test "a step of phases is never reused on another head: what it reads is not stated", ctx do
      steps = steps()
      context = context(ctx, passing(), %{run_id: "run-same", changes: @clean})
      assert {:turn, _handoff, nil} = PhaseSteps.run_machine_steps(steps, step(steps, "build"), context)
      assert_received {:ran, "make build", _env, _timeout}
      later = %{context | changes: %{@clean | head: "3333333344444444"}}
      assert {:turn, _handoff, nil} = PhaseSteps.run_machine_steps(steps, step(steps, "build"), later)
      assert_received {:ran, "make build", _env, _timeout}
      refute_received {:ran, "git diff" <> _script, _env, _timeout}
    end

    test "Symphony's own commands always run: they read the ticket, not the head", ctx do
      [step] = steps([%{"id" => "launch", "mode" => "machine", "command" => "symphony:own_launch", "timeout_ms" => 5_000}])
      parent = self()

      builtins = %{
        "symphony:own_launch" => fn _context ->
          send(parent, :launched)
          {:ok, {"launched", 0}}
        end
      }

      context = context(ctx, %{}, %{builtins: builtins, steps: [step], changes: @clean})

      assert PhaseSteps.run_machine_step(step, context) == :passed
      assert PhaseSteps.run_machine_step(step, %{context | run_id: "run-later"}) == :passed
      assert_received :launched
      assert_received :launched
    end
  end

  describe "a machine step" do
    test "one that passes records its start and its end with the output kept, and the run goes on to the next agent step", ctx do
      steps = steps()

      assert {:turn, %Step{id: "handoff"}, nil} =
               PhaseSteps.run_machine_steps(
                 steps,
                 step(steps, "build"),
                 context(ctx, %{"make build" => [{:ok, {"built\n", 0}}], "make test" => [{:ok, {"", 0}}]})
               )

      assert_received {:ran, "make build", %{"SYMPHONY_CHANGED_ELIXIR_FILES" => "lib/symphony_elixir/foo.ex"} = env, timeout_ms}
      assert env["SYMPHONY_CHANGED_TEST_FILES"] == "test/symphony_elixir/foo_test.exs"
      assert timeout_ms <= 5_000
      assert_received {:notice, {:started, %Step{id: "build"}, %DateTime{}}}
      assert_received {:notice, {:finished, %Step{id: "build"}}}

      assert [%{payload: %{step_id: "build", mode: "machine", command: "make build"}}, %{payload: %{step_id: "tests"}}] = events("step.started")

      assert [build, tests] = events("step.completed")
      assert %{payload: %{step_id: "build", outcome: "passed", duration_ms: _}, artifacts: [artifact_id]} = build
      assert %{payload: %{step_id: "tests", outcome: "passed"}, artifacts: [_header_only]} = tests

      assert {:ok, %{kind: "step_output", label: "Build output"}} = Artifacts.get(artifact_id)
      assert {:ok, path} = Artifacts.path(artifact_id)
      assert File.read!(path) == "$ make build\nbuilt\n"
    end

    test "one that fails returns to the step its on_fail names with the output, which the next turn's prompt carries", ctx do
      steps = steps()

      assert {:turn, %Step{id: "code"} = code, %{step: %Step{id: "build"}, output: output} = carry} =
               PhaseSteps.run_machine_steps(steps, step(steps, "build"), context(ctx, %{"make build" => [{:ok, {"error: undefined function foo/0\n", 2}}]}))

      assert output =~ "error: undefined function foo/0"
      assert output =~ "(exit status 2)"
      refute_received {:ran, "make test", _env, _timeout}

      assert [%{payload: payload, summary: summary}] = events("step.completed")
      assert %{step_id: "build", outcome: "failed", returns_to: "code", returns_to_title: "Write the code"} = payload
      assert payload.reason == "`make build` exited 2: error: undefined function foo/0"
      assert summary.title =~ "Build failed"
      assert summary.title =~ "back to Write the code"

      prompt = PhaseSteps.prompt_section(code, carry, %{}, nil)
      assert prompt =~ "This turn is the `code` step (Write the code)"
      assert prompt =~ "The `build` step (Build) failed"
      assert prompt =~ "error: undefined function foo/0"
      assert prompt =~ "<step_output"
    end

    test "a failed command whose framework prints a failure as it happens names the failed tests last, whatever came after", ctx do
      steps = steps()
      failure = "/w/Tests/CoreTests/ATests.swift:3: error: -[CoreTests.ATests testOne] : XCTAssertTrue failed\nTest Case '-[CoreTests.ATests testOne]' failed (0.1 seconds).\n"
      passed = String.duplicate("Test Case '-[CoreTests.BTests testTwo]' passed (0.001 seconds).\n", 12_000)
      printed = failure <> passed <> "Note: Some test targets reported failures:\n  - CoreTests (XCTest)\n"

      context = context(ctx, %{"make build" => [{:ok, {printed, 1}}]}, %{answer_dir: ctx.workspace})

      assert {:turn, %Step{id: "code"} = code, %{output: output} = carry} =
               PhaseSteps.run_machine_steps(steps, step(steps, "build"), context)

      # More than the step keeps: the output is cut, and still starts at the command that failed.
      assert byte_size(printed) > 512 * 1024
      assert byte_size(output) <= 512 * 1024
      assert String.starts_with?(output, "$ make build\n")
      assert output =~ "Failed tests, read from the command's output:\n- CoreTests.ATests testOne (/w/Tests/CoreTests/ATests.swift:3)\n    XCTAssertTrue failed\n"

      assert [%{payload: payload}] = events("step.completed")
      assert payload.reason == "`make build` exited 1: 1 test(s) failed: CoreTests.ATests testOne"

      # The next turn's prompt carries both ends of the output, which hold the failure, and names the whole of it.
      prompt = PhaseSteps.prompt_section(code, carry, %{}, nil)
      assert prompt =~ "XCTAssertTrue failed"
      assert prompt =~ "lines left out"
      assert File.read!(carry.output_path) =~ printed
      assert prompt =~ "The whole output is in #{carry.output_path}."
    end

    test "a failure after which the base branch was merged in says so, with the files it brought in and what to run first" do
      steps = steps()
      failed = %{step: step(steps, "tests"), output: "boom"}
      merged = &Map.put(failed, :merged_base, %{branch: "main", files: &1, file_count: length(&1), head_before: "abc123"})
      prompt = &PhaseSteps.prompt_section(step(steps, "code"), merged.(&1), %{}, nil)

      few = prompt.(["lib/a.ex", "lib/b.ex"])
      assert few =~ "After that failure Symphony merged main into this branch"
      assert few =~ "The merge brought in lib/a.ex, lib/b.ex. Run the failed test first"
      refute prompt.([]) =~ "brought in"
    end

    test "a base branch the handoff could not merge in names the conflict, what the base branch changed and how to see it, and no failed step" do
      steps = steps()
      conflict = &%{step: step(steps, "tests"), output: "", base_conflict: %{branch: "main", files: ["README.md", "lib/a.ex"], base_files: &1}}
      prompt = &PhaseSteps.prompt_section(step(steps, "code"), conflict.(&1), %{}, nil)

      few = prompt.(["README.md", "lib/a.ex", "lib/b.ex"])
      assert few =~ "main moved while you worked, and the two conflict in README.md, lib/a.ex. Nothing is pushed yet. Run `git merge origin/main`"
      assert few =~ "- main changed README.md, lib/a.ex, lib/b.ex. `git diff HEAD...origin/main -- README.md lib/a.ex` shows its side"
      refute few =~ "step (Tests) failed"

      assert prompt.(for n <- 1..32, do: "f#{n}") =~ "f30 and 2 more (`git diff --name-only HEAD...origin/main` lists them)."
    end

    test "a step held for what the work has says it has not run, never that it failed" do
      steps = steps()
      held = %{step: step(steps, "tests"), output: "it adds a line that looks like a secret: a.ex line 3", held: true}
      prompt = PhaseSteps.prompt_section(step(steps, "code"), held, %{}, nil)
      assert prompt =~ "- The `tests` step (Tests) has not run on your work yet: fix what is below first. Symphony runs it after this turn."
      assert prompt =~ "a.ex line 3"
      refute prompt =~ "step (Tests) failed"
    end

    test "one that can't run fails like one that exits non-zero, and one with no on_fail ends the run", ctx do
      steps = steps([%{"id" => "code", "mode" => "delegated"}, %{"id" => "lint", "title" => "Lint", "mode" => "machine", "command" => "lint"}])

      assert {:end, %{step: %Step{id: "lint"}, output: output}} =
               PhaseSteps.run_machine_steps(steps, step(steps, "lint"), context(ctx, %{"lint" => [{:error, :enoent}]}))

      assert output =~ "could not run: no such file or directory"
      assert [%{payload: %{outcome: "failed", returns_to: "end", returns_to_title: "the end of the run"} = payload}] = events("step.completed")
      assert payload.reason == "`lint` could not run: no such file or directory"
      refute Map.has_key?(payload, :signal_details)
    end

    test "a failed step's reason names the command that ended it, how it ended and the last line it printed" do
      assert PhaseSteps.failure_reason("$ make a\nok\n$ make test\n\e[31m4 failures\e[0m\n\n(exit status 2)\n") == "`make test` exited 2: 4 failures"
      assert PhaseSteps.failure_reason("$ make test\nslow\n(stopped: no result before the step's timeout)\n") == "`make test` stopped: no result before the step's timeout: slow"
      assert PhaseSteps.failure_reason("$ make test\n(exit status 1)\n") == "`make test` exited 1"
      assert PhaseSteps.failure_reason("$ make test\nboom\n") == "`make test`: boom"
      assert PhaseSteps.failure_reason("qa_build_failed: no app\n") == "qa_build_failed: no app"
      assert PhaseSteps.failure_reason("(exit status 3)\n") == "exited 3"
      killed = "The system stopped a process of this command for memory: this run may use 3,345 MB."
      assert PhaseSteps.failure_reason("$ make app\n#{killed}\n1 test(s) failed: a\n(exit status 137)\n") == "`make app` exited 137: #{killed}"
      assert PhaseSteps.failure_reason("") == "none"
      assert String.length(PhaseSteps.failure_reason("$ " <> String.duplicate("x", 200) <> "\n" <> String.duplicate("y", 400))) == 300
    end

    test "the last step passing ends the list", ctx do
      steps = steps([%{"id" => "code", "mode" => "delegated"}, %{"id" => "lint", "title" => "Lint", "mode" => "machine", "command" => "lint"}])

      context = ctx |> context(%{"lint" => [{:ok, {"ok", 0}}]}) |> Map.delete(:on_step)

      assert {:end, nil} = PhaseSteps.run_machine_steps(steps, step(steps, "lint"), context)
    end

    test "one with no result runs again, and with none twice pauses the ticket on a Question in the Inbox with the output and the ways forward", ctx do
      steps = steps()
      hang = {:timeout, "running test/slow_test.exs\nstill waiting on `Port.open`\n"}

      assert {:paused, %Step{id: "tests"}, question_id} =
               PhaseSteps.run_machine_steps(steps, step(steps, "tests"), context(ctx, %{"make test" => [hang]}))

      assert_received {:ran, "make test", _env, _timeout}
      assert_received {:ran, "make test", _env, _timeout}
      refute_received {:ran, "make test", _env, _timeout}

      assert [first, second] = events("step.completed")
      assert %{outcome: "failed", returns_to: "tests", returns_to_title: "Tests"} = first.payload
      assert first.payload.reason == "`make test` stopped: no result before the step's timeout: still waiting on `Port.open`"
      assert %{outcome: "paused", question_id: ^question_id} = second.payload
      assert [_artifact] = second.artifacts

      assert [%{id: ^question_id, step: "tests", asked_in: "In Progress", asked_by: %{kind: :symphony, run_id: "run-steps"}} = question] =
               Questions.open({:ticket, @repo_key, @issue_id})

      assert question.title == "TP-77: Tests gave no result 2 times"
      assert question.why =~ "running a file; still waiting on a file"
      assert question.why =~ "a file"
      assert [%{label: "Go on past it", recommended?: true}, %{label: "Run it again"}] = question.options
      assert [%{kind: :question}] = @issue_id |> RunStore.get_ticket_state() |> TicketState.pause_reasons() |> Enum.map(&Map.take(&1, [:kind]))
    end

    test "the Question meets the writing standard, and says so when the output printed nothing", ctx do
      steps = steps()
      request = PhaseSteps.question(step(steps, "tests"), context(ctx, %{}), "")

      assert DecisionRequest.check(request) == :ok
      assert request.why =~ "The last lines it printed: nothing."
      assert PhaseSteps.question(step(steps, "tests"), %{}, "x").title =~ "this ticket"
    end

    test "a Question the store refuses fails the step to its on_fail, so it never runs a third time on its own", ctx do
      steps = steps()

      log =
        capture_log(fn ->
          assert {:turn, %Step{id: "code"}, %{step: %Step{id: "tests"}}} =
                   PhaseSteps.run_machine_steps(
                     steps,
                     step(steps, "tests"),
                     context(ctx, %{"make test" => [{:timeout, ""}]}, %{repo_key: nil})
                   )
        end)

      assert log =~ "could not ask about step tests of TP-77"
      assert log =~ "could not record step.completed"
    end

    test "an output the store refuses is not kept, and a long output keeps its end, from a whole character on", ctx do
      steps = steps([%{"id" => "code", "mode" => "delegated"}, %{"id" => "lint", "title" => "Lint", "mode" => "machine", "command" => "lint"}])
      # An odd number of bytes after the two-byte characters, so both tails start inside one.
      long = String.duplicate("é", 300_000) <> "the end!"

      log =
        capture_log(fn ->
          assert {:end, %{output: output}} =
                   PhaseSteps.run_machine_steps(
                     steps,
                     step(steps, "lint"),
                     context(ctx, %{"lint" => [{:ok, {long, 1}}]}, %{artifact_opts: [max_bytes: 10]})
                   )

          assert String.valid?(output)
          assert byte_size(output) <= 512 * 1024
          assert output =~ "the end"
          assert String.length(PhaseSteps.prompt_section(step(steps, "code"), %{step: step(steps, "lint"), output: output}, %{}, nil)) < 20_000
        end)

      assert log =~ "could not keep Lint output"
      assert [%{artifacts: []}] = events("step.completed")
    end

    test "it runs in the workspace with the agent's environment: Symphony's own secrets are removed", ctx do
      System.put_env("LINEAR_API_KEY", "secret-for-step-test")
      on_exit(fn -> System.delete_env("LINEAR_API_KEY") end)

      steps = steps([%{"id" => "code", "mode" => "delegated"}, %{"id" => "env", "mode" => "machine", "command" => "echo key=${LINEAR_API_KEY:-unset} files=$SYMPHONY_CHANGED_ELIXIR_FILES; pwd"}])
      context = context(ctx, %{}) |> Map.delete(:command_runner)

      assert {:end, nil} = PhaseSteps.run_machine_steps(steps, step(steps, "env"), context)
      assert [%{artifacts: [artifact_id]}] = events("step.completed")
      {:ok, path} = Artifacts.path(artifact_id)
      output = File.read!(path)
      assert output =~ "key=unset files=lib/symphony_elixir/foo.ex"
      assert output =~ Path.basename(ctx.workspace)
    end

    test "the workspace runner stops a command at its timeout", ctx do
      assert {:timeout, _output} = SymphonyElixir.Workspace.run_step_command("sleep 5", ctx.workspace, nil, %{}, 100)
    end
  end

  describe "an agent step" do
    test "Symphony records a delegated step's start and its end as its turn ends, and the turn's prompt names an orchestrated step's prompt", ctx do
      steps = steps([%{"id" => "code", "title" => "Write the code", "mode" => "delegated"}, %{"id" => "triage", "mode" => "orchestrated", "prompt" => "Sort the findings."}])
      context = context(ctx, %{})

      assert :ok = PhaseSteps.record_turn_started(step(steps, "code"), context)
      assert :ok = PhaseSteps.record_turn_passed(step(steps, "code"), context, 1_200)

      assert [%{payload: %{step_id: "code", mode: "delegated"}, actor: %{kind: :machine}}] = events("step.started")
      assert [%{payload: %{step_id: "code", outcome: "passed", duration_ms: 1_200}}] = events("step.completed")

      assert PhaseSteps.prompt_section(step(steps, "triage"), nil, %{}, nil) =~ "Sort the findings."
      refute PhaseSteps.prompt_section(step(steps, "code"), nil, %{}, nil) =~ "step (Build) failed"
    end

    test "a delegated step's prompt says how to end it, and a retry reminds the agent", _ctx do
      code = step(steps(), "code")
      section = PhaseSteps.prompt_section(code, nil, %{}, nil)

      assert section =~ "End this step by recording `step.completed` for it with `ticket_record` (payload `step_id: \"code\"`"
      assert section =~ "ask them with the question tool and end the turn"
      refute section =~ "Reminder"

      # The code step is told that the push and the pull request come later, a CI fix's that the push does.
      handed_off = "The run's `handoff` step pushes the branch and opens the pull request"
      assert section =~ handed_off
      refute PhaseSteps.prompt_section(%{code | id: "handoff"}, nil, %{}, nil) =~ "The run's `handoff` step"

      assert PhaseSteps.prompt_section(%{code | id: "fix"}, nil, %{}, nil) =~
               "The run's `handoff` step pushes the fix, after the checks: in this step, commit your work and end the step."

      assert PhaseSteps.prompt_section(code, nil, %{reminder: true}, nil) =~
               "Reminder: the last turn ended without recording `step.completed` for the `code` step."

      # An outage is not the agent's, also after a reminder.
      unreached = PhaseSteps.prompt_section(code, nil, %{reminder: true, unreached: true}, nil)
      assert unreached =~ "Symphony could not be reached in the last turn, and holds no record of how the `code` step ended."
      refute unreached =~ "Reminder:"
    end

    test "the agent's own end of a delegated step, read from the ledger for this run since the step started", ctx do
      code = step(steps(), "code")
      context = context(ctx, %{})
      since = DateTime.utc_now()

      assert PhaseSteps.agent_outcome(code, context, since) == :none

      # Symphony's records, another step's and another run's do not count.
      :ok = PhaseSteps.record_turn_passed(code, context, 10)
      record_agent!("handoff", %{outcome: "passed"})
      record_agent!("code", %{outcome: "passed"}, "run-other")
      assert PhaseSteps.agent_outcome(code, context, since) == :none

      record_agent!("code", %{outcome: "failed", returns_to: "code"})
      assert PhaseSteps.agent_outcome(code, context, since) == {:failed, "code"}

      record_agent!("code", %{outcome: "skipped", reason: "nothing to change"})
      assert PhaseSteps.agent_outcome(code, context, since) == {:skipped, "nothing to change"}

      record_agent!("code", %{outcome: "paused", question_id: "q-1"})
      assert PhaseSteps.agent_outcome(code, context, since) == {:paused, "q-1"}

      record_agent!("code", %{outcome: "passed"})
      assert PhaseSteps.agent_outcome(code, context, since) == {:passed, nil}

      # One recorded before the step started is an earlier attempt's.
      assert PhaseSteps.agent_outcome(code, context, DateTime.add(DateTime.utc_now(), 1, :second)) == :none
      assert PhaseSteps.agent_outcome(code, Map.delete(context, :run_id), since) == {:passed, nil}
    end

    test "the questions a run asked since the step started, oldest first, are the ones it pauses on", ctx do
      context = context(ctx, %{})
      since = DateTime.utc_now()
      ticket = {:ticket, @repo_key, @issue_id}

      {:ok, _symphony} = Questions.ask(ticket, request("Symphony's own"), asked_by: %{kind: :symphony, name: "Symphony"})
      {:ok, _earlier} = Questions.ask(ticket, request("An earlier one"), asked_by: %{kind: :run, name: "The run", run_id: context.run_id}, at: DateTime.add(since, -60, :second))
      assert PhaseSteps.asked_questions(context, since) == []

      this_run = %{kind: :run, name: "The run", run_id: context.run_id}
      {:ok, asked} = Questions.ask(ticket, request("Pick a layout"), asked_by: this_run)
      {:ok, _other} = Questions.ask(ticket, request("Another run's"), asked_by: %{kind: :run, name: "The run", run_id: "run-other"})
      {:ok, also} = Questions.ask(ticket, request("Pick a colour"), asked_by: this_run)
      # Only this run's: another run's question on the ticket is not one its step pauses on.
      assert PhaseSteps.asked_questions(context, since) == [asked.id, also.id]

      # One answered during the turn still counts: the step resumes on its answer at once.
      {:ok, _answered} = Questions.answer(ticket, asked.id, "1")
      assert PhaseSteps.asked_questions(context, since) == [asked.id, also.id]
    end

    test "a turn told an answer was taken back with none given yet stops what depends on it, and its step waits on the question", ctx do
      owed = [
        %{"question" => "Which layout?", "question_id" => "q-1", "delivery_id" => "q-1:1:back", "was" => "Use A", "taken_back" => true},
        %{question: "Which colour?", question_id: "q-2", delivery_id: "q-2:1", was: "Blue", text: "Green", label: "Green"}
      ]

      section = PhaseSteps.corrections_section(owed)
      assert section =~ "Redo what depended on the earlier answer"
      assert section =~ "Question: Which colour?\n\nAnswer: Green\n\nAnswer taken back: Blue"
      assert section =~ "The person took back an answer this run may have gone on from, and gave no new one yet"
      assert section =~ "Question: Which layout?\n\nAnswer taken back: Use A"
      assert PhaseSteps.taken_back_questions(owed) == ["q-1"]
      assert PhaseSteps.corrections_section([]) == ""

      # The run's own taken answers that were taken back since: the question it took, open again.
      context = context(ctx, %{})
      ticket = {:ticket, @repo_key, @issue_id}
      {:ok, question} = Questions.ask(ticket, request("Pick a layout"), asked_by: %{kind: :run, name: "The run", run_id: context.run_id})
      {:ok, _answered} = Questions.answer(ticket, question.id, "1")
      :ok = PhaseSteps.record_taken(context, "implementation", [{question.id, question.id}, {question.id, "#{question.id}:1:back"}])
      assert [%{payload: %{delivery_id: taken}}] = events("question.answer_delivered")
      assert taken == question.id
      assert PhaseSteps.taken_back_questions_of_run(context) == []
      {:ok, _reopened} = Questions.reopen(ticket, question.id)
      assert PhaseSteps.taken_back_questions_of_run(context) == [question.id]
      assert PhaseSteps.taken_back_questions_of_run(%{context | run_id: "run-other"}) == []
      assert PhaseSteps.taken_back_questions_of_run(%{context | run_id: nil}) == []
    end

    test "the step a run walks is the one its newest step event started, none once it ended" do
      assert PhaseSteps.walking_step(@issue_id, "run-1") == nil
      assert PhaseSteps.walking_step(@issue_id, nil) == nil

      {:ok, _started} = TicketEvents.record(@repo_key, @issue_id, "step.started", %{step_id: "code", title: "code", mode: "delegated"}, run_id: "run-1")
      assert PhaseSteps.walking_step(@issue_id, "run-1") == "code"
      assert PhaseSteps.walking_step(@issue_id, "run-2") == nil

      completed = %{step_id: "code", title: "code", mode: "delegated", outcome: "passed"}
      {:ok, _completed} = TicketEvents.record(@repo_key, @issue_id, "step.completed", completed, run_id: "run-1")
      assert PhaseSteps.walking_step(@issue_id, "run-1") == nil
    end

    test "a resumed step's prompt gives every question with the option picked and the person's words", ctx do
      ticket = {:ticket, @repo_key, @issue_id}
      code = Enum.find(steps(), &(&1.id == "code"))
      {:ok, layout} = Questions.ask(ticket, request("Pick a layout"), asked_by: %{kind: :run, name: "The run"})
      {:ok, colour} = Questions.ask(ticket, request("Pick a colour"), asked_by: %{kind: :run, name: "The run"})
      {:ok, layout} = Questions.answer(ticket, layout.id, "Keep the sidebar narrow.", option: "1")
      {:ok, colour} = Questions.answer(ticket, colour.id, "2")

      prompt = PhaseSteps.prompt_section(code, nil, %{resume: [layout, colour]}, nil)
      assert prompt =~ "paused this step on 2 questions, and the person answered them all"
      label = Enum.at(layout.options, 0).label
      assert prompt =~ "Question: #{layout.question}\n\nPicked: #{label}\n\nAnswer: Keep the sidebar narrow."
      assert prompt =~ "Picked: #{Enum.at(colour.options, 1).label}\n\nAnswer: 2"

      # A runner's answer names its label itself; words that are the label say it once.
      one = PhaseSteps.prompt_section(code, nil, %{resume: %{question: "Which?", answer: %{text: "A", label: "A"}}}, nil)
      assert one =~ "paused this step on a question, and the person answered it"
      assert one =~ "Question: Which?\n\nAnswer: A"
      refute one =~ "Picked:"
    end

    test "the step the next run resumes at: the last step paused on a Question that is answered now", ctx do
      steps = steps()
      context = context(ctx, %{})
      ticket = {:ticket, @repo_key, @issue_id}

      assert PhaseSteps.resume_point(steps, context) == nil

      {:ok, question} = Questions.ask(ticket, request("Pick a layout"), asked_by: %{kind: :run, name: "The run"})
      :ok = PhaseSteps.record_turn_started(step(steps, "code"), context)
      :ok = PhaseSteps.record_turn_completed(step(steps, "code"), context, %{outcome: "paused", question_id: question.id}, 5)

      # Open: nothing to resume yet.
      assert PhaseSteps.resume_point(steps, context) == nil

      {:ok, _answered} = Questions.answer(ticket, question.id, "1")
      assert {%Step{id: "code"}, [%{id: id, state: :answered}]} = PhaseSteps.resume_point(steps, context)
      assert id == question.id

      # A list without the step resumes nothing, and neither does a step event after the pause.
      assert PhaseSteps.resume_point(Enum.reject(steps, &(&1.id == "code")), context) == nil
      :ok = PhaseSteps.record_turn_started(step(steps, "code"), context)
      assert PhaseSteps.resume_point(steps, context) == nil
    end

    test "a step whose question was answered with the option that pauses the ticket resumes nowhere: the next run walks from the start", ctx do
      steps = steps()
      context = context(ctx, %{})
      ticket = {:ticket, @repo_key, @issue_id}
      paused = update_in(request("Pick a layout").options, fn [first, second] -> [first, Map.put(second, :pause, true)] end)

      {:ok, question} = Questions.ask(ticket, paused, asked_by: %{kind: :run, name: "The run"})
      :ok = PhaseSteps.record_turn_started(step(steps, "code"), context)
      :ok = PhaseSteps.record_turn_completed(step(steps, "code"), context, %{outcome: "paused", question_id: question.id}, 5)

      {:ok, _answered} = Questions.answer(ticket, question.id, "2")
      assert PhaseSteps.resume_point(steps, context) == nil
    end

    test "a step paused twice resumes on its last pause's questions only", ctx do
      steps = steps()
      context = context(ctx, %{})
      ticket = {:ticket, @repo_key, @issue_id}
      asked_by = %{kind: :run, name: "The run", run_id: "run-steps"}
      code = step(steps, "code")

      :ok = PhaseSteps.record_turn_started(code, context)
      {:ok, earlier} = Questions.ask(ticket, request("Pick a layout"), asked_by: asked_by, step: "code")
      :ok = PhaseSteps.record_turn_completed(code, context, %{outcome: "paused", question_id: earlier.id}, 5)
      {:ok, _answered} = Questions.answer(ticket, earlier.id, "1")
      Process.sleep(2)

      # It resumed on that answer and paused again on a new question.
      :ok = PhaseSteps.record_turn_started(code, context)
      Process.sleep(2)
      {:ok, later} = Questions.ask(ticket, request("Pick a colour"), asked_by: asked_by, step: "code")
      :ok = PhaseSteps.record_turn_completed(code, context, %{outcome: "paused", question_id: later.id}, 5)
      {:ok, _answered} = Questions.answer(ticket, later.id, "2")

      assert {%Step{id: "code"}, [%{id: id}]} = PhaseSteps.resume_point(steps, context)
      assert id == later.id
    end

    test "a run with no id is given no changed answer, and says so", ctx do
      context = Map.delete(context(ctx, %{}), :run_id)
      ticket = {:ticket, @repo_key, @issue_id}
      {:ok, question} = Questions.ask(ticket, request("Pick a layout"), asked_by: %{kind: :run, name: "The run", run_id: "run-gone"}, step: "code")
      {:ok, _answered} = Questions.answer(ticket, question.id, "1")
      taken = %{question_id: question.id, run_id: "run-gone", delivery_id: question.id}
      {:ok, _event} = SymphonyElixir.TicketEvents.record(@repo_key, @issue_id, "question.answer_delivered", taken, run_id: "run-gone")
      {:ok, _reopened} = Questions.reopen(ticket, question.id)
      {:ok, _answered} = Questions.answer(ticket, question.id, "2")

      assert [%{question_id: id}] = PhaseSteps.owed_corrections(Map.put(context, :run_id, "run-next"), nil)
      assert id == question.id
      log = ExUnit.CaptureLog.capture_log(fn -> assert PhaseSteps.owed_corrections(context, nil) == [] end)
      assert log =~ "Changed answers not given to a run with no id"
      assert PhaseSteps.owed_corrections(context, "code_review") == []
    end

    # c7 (TP-1590): a run Symphony's restart interrupted goes on from where it stopped, and no
    # step that ended runs again.
    test "after a restart mid-run, the next run goes on at the step that run stopped at", ctx do
      steps = steps()
      gone = context(ctx, %{}, %{run_id: "run-gone"})
      assert PhaseSteps.restart_point(steps, gone) == nil
      {:ok, _note} = TicketEvents.record(@repo_key, @issue_id, "note", %{text: "Not a step."})
      assert PhaseSteps.restart_point(steps, gone) == nil

      # Stopped mid-turn: the same step, in the interrupted turn's session.
      :ok = PhaseSteps.record_turn_started(step(steps, "code"), gone)
      assert PhaseSteps.restart_point(steps, gone) == nil, "the run is not known to be interrupted yet"
      interrupted_run!("run-gone")
      assert %{step: %Step{id: "code"}, carry: nil, session_id: "sess-gone", mid_step: true} = PhaseSteps.restart_point(steps, gone)

      # Between steps (the code passed, the run waited for the pause to lift): the next step, no session.
      :ok = PhaseSteps.record_turn_passed(step(steps, "code"), gone, 5)

      assert %{step: %Step{id: "build"}, carry: nil, session_id: nil, mid_step: false} =
               PhaseSteps.restart_point(steps, gone)

      # A machine step stopped mid-run runs again.
      record_step!(gone, "step.started", %{step_id: "tests", title: "Tests", mode: "machine", command: "make test"})
      assert %{step: %Step{id: "tests"}, session_id: nil, mid_step: true} = PhaseSteps.restart_point(steps, gone)

      record_step!(gone, "step.completed", %{step_id: "tests", title: "Tests", mode: "machine", outcome: "skipped", reason: "nothing changed"})
      assert %{step: %Step{id: "handoff"}} = PhaseSteps.restart_point(steps, gone)

      # Past the last step there is nothing to go on with, and a paused step is the answer's to resume.
      :ok = PhaseSteps.record_turn_passed(step(steps, "handoff"), gone, 5)
      assert PhaseSteps.restart_point(steps, gone) == nil
      :ok = PhaseSteps.record_turn_completed(step(steps, "handoff"), gone, %{outcome: "paused", question_id: "q-1"}, 5)
      assert PhaseSteps.restart_point(steps, gone) == nil
    end

    test "after a restart, a failed machine step's run goes on at the step it fails to, with its kept output", ctx do
      steps = steps()
      gone = context(ctx, %{"make build" => [{:ok, {"error: boom\n", 1}}]}, %{run_id: "run-gone"})
      interrupted_run!("run-gone")

      assert {:turn, %Step{id: "code"}, _carry} = PhaseSteps.run_machine_steps(steps, step(steps, "build"), gone)

      assert %{step: %Step{id: "code"}, carry: %{step: %Step{id: "build"}, output: output}, mid_step: false} =
               PhaseSteps.restart_point(steps, gone)

      assert output =~ "error: boom"

      # An output that is gone carries nothing, and a failed agent step goes on at the step it returns to.
      record_step!(gone, "step.completed", %{step_id: "tests", title: "Tests", mode: "machine", outcome: "failed", returns_to: "code"})
      assert %{step: %Step{id: "code"}, carry: %{step: %Step{id: "tests"}, output: ""}} = PhaseSteps.restart_point(steps, gone)
      :ok = PhaseSteps.record_turn_completed(step(steps, "handoff"), gone, %{outcome: "failed", returns_to: "code"}, 5)
      assert %{step: %Step{id: "code"}, carry: nil, session_id: nil} = PhaseSteps.restart_point(steps, gone)
      :ok = PhaseSteps.record_turn_completed(step(steps, "handoff"), gone, %{outcome: "failed", returns_to: "gone"}, 5)
      assert PhaseSteps.restart_point(steps, gone) == nil, "a step the list lacks"
    end

    test "after a restart, nothing is resumed from a run it didn't interrupt, another phase or before a move", ctx do
      steps = steps()
      gone = context(ctx, %{}, %{run_id: "run-gone"})
      :ok = PhaseSteps.record_turn_started(step(steps, "code"), gone)

      # A run that failed on its own starts over.
      :ok = RunStore.put_run(run_record("run-gone", %{status: "failure", error: "agent exited"}))
      assert PhaseSteps.restart_point(steps, gone) == nil

      # One the restart interrupted in another phase.
      interrupted_run!("run-gone", %{state: "Rework"})
      assert PhaseSteps.restart_point(steps, gone) == nil

      interrupted_run!("run-gone")
      assert %{step: %Step{id: "code"}} = PhaseSteps.restart_point(steps, gone)
      # A list without the step goes on nowhere.
      assert PhaseSteps.restart_point(Enum.reject(steps, &(&1.id == "code")), gone) == nil

      # A move of the ticket since the step: the new phase's run starts from its first step.
      {:ok, _moved} = TicketEvents.record(@repo_key, @issue_id, "phase.entered", %{to: "In Progress", from: "Rework"})
      assert PhaseSteps.restart_point(steps, gone) == nil
    end

    test "a restarted turn's prompt says the run was cut off and goes on" do
      [code | _rest] = steps()
      assert PhaseSteps.prompt_section(code, nil, %{restarted: :mid_step}, nil) =~ "while this step's turn was under way"
      assert PhaseSteps.prompt_section(code, nil, %{restarted: :between_steps}, nil) =~ "cut off between its steps"
      refute PhaseSteps.prompt_section(code, nil, %{}, nil) =~ "cut off"
    end

    test "a machine step's answer goes on past it, runs it again, or hands the person's words on" do
      options = [%{label: "Go on past it"}, %{label: "Run it again"}]

      assert PhaseSteps.machine_resume(%{answer: %{option: 1}, options: options}) == :go_on
      assert PhaseSteps.machine_resume(%{answer: %{option: 2}, options: options}) == :again
      assert PhaseSteps.machine_resume(%{answer: %{option: nil, text: "skip the Swift tests"}, options: options}) == :words
    end

    test "a resumed step's prompt carries the question and the answer verbatim, and earlier answers", _ctx do
      code = step(steps(), "code")
      question = %{question: "Which layout: one column or two?", answer: %{text: "Two columns, as in the mock."}}
      layout = %Step{id: "layout", title: "Pick a layout", mode: "orchestrated"}

      section = PhaseSteps.prompt_section(code, nil, %{resume: question, answers: [{layout, %{"columns" => 2}}]}, nil)

      assert section =~ "Symphony paused this step on a question, and the person answered it."
      assert section =~ "Question: Which layout: one column or two?"
      assert section =~ "Answer: Two columns, as in the mock."
      assert section =~ ~s|- Earlier steps of this run answered:\n  - `layout` (Pick a layout): {"columns":2}|
    end

    test "Symphony records a step's end it saw, filling the title of the step it returns to", ctx do
      steps = steps()
      context = Map.put(context(ctx, %{}), :steps, steps)

      :ok = PhaseSteps.record_turn_completed(step(steps, "handoff"), context, %{outcome: "failed", returns_to: "code"}, 7)
      :ok = PhaseSteps.record_turn_completed(step(steps, "handoff"), Map.delete(context, :steps), %{outcome: "failed", returns_to: "handoff"}, 7)

      assert [first, second] = events("step.completed")
      assert %{returns_to: "code", returns_to_title: "Write the code", duration_ms: 7} = first.payload
      assert %{returns_to_title: "handoff"} = second.payload
      assert events("note") == []
    end
  end

  describe "an agent step's transcript" do
    @lines [%{kind: "say", text: "Reading the module."}, %{kind: "tool", text: "Bash: cat lib/app.ex"}, %{kind: "result", text: "ok", duration_ms: 4}]

    defp transcript_of(artifact_id) do
      assert {:ok, %{kind: "transcript", label: "Write the code transcript"}} = Artifacts.get(artifact_id)
      {:ok, path} = Artifacts.path(artifact_id)
      path |> File.read!() |> String.split("\n", trim: true) |> Enum.map(&Jason.decode!(&1, keys: :atoms))
    end

    test "Symphony's record of a step's end carries the step's lines, and a turn that said nothing carries none", ctx do
      code = step(steps(), "code")
      :ok = PhaseSteps.record_turn_passed(code, context(ctx, %{}, %{transcript_lines: @lines}), 10)
      :ok = PhaseSteps.record_turn_passed(code, context(ctx, %{}, %{transcript_lines: []}), 10)

      assert [%{artifacts: [artifact_id]}, %{artifacts: []}] = events("step.completed")
      assert transcript_of(artifact_id) == @lines
    end

    test "the end the agent recorded mid-turn gets the lines once the turn is over", ctx do
      code = step(steps(), "code")
      since = DateTime.utc_now()
      context = context(ctx, %{}, %{transcript_lines: @lines})

      # No end recorded yet, or no lines: the ledger stays as it is.
      assert :ok = PhaseSteps.keep_agent_transcript(code, context, since)
      record_agent!("code", %{outcome: "passed"})
      assert :ok = PhaseSteps.keep_agent_transcript(code, Map.put(context, :transcript_lines, []), since)
      assert [%{artifacts: []}] = events("step.completed")

      assert :ok = PhaseSteps.keep_agent_transcript(code, context, since)
      assert [%{payload: %{step_id: "code", outcome: "passed"}, artifacts: [artifact_id]}] = events("step.completed")
      assert transcript_of(artifact_id) == @lines
    end
  end

  describe "an orchestrated step's answer" do
    defp layout_step do
      [
        %{"id" => "code", "mode" => "delegated"},
        %{"id" => "layout", "title" => "Pick a layout", "mode" => "orchestrated", "prompt" => "Pick one.", "answer" => %{"layout" => "string", "columns" => "number"}}
      ]
      |> steps()
      |> step("layout")
    end

    test "its prompt names the file and the fields, and a refused answer is said on the retry", ctx do
      context = context(ctx, %{}, %{answer_dir: ctx.workspace})
      path = PhaseSteps.answer_path(layout_step(), context)
      assert path == Path.join(ctx.workspace, "symphony-step-answer-layout.json")
      assert PhaseSteps.answer_path(layout_step(), Map.delete(context, :answer_dir)) == Path.join(System.tmp_dir!(), "symphony-step-answer-layout.json")

      section = PhaseSteps.prompt_section(layout_step(), nil, %{answer_path: path}, nil)
      assert section =~ "writing your answer as one JSON object to `#{path}`, with the fields `columns` (number), `layout` (string)"
      assert section =~ "Pick one."
      assert PhaseSteps.prompt_section(layout_step(), nil, %{}, nil) =~ "to `the answer file`"

      assert PhaseSteps.prompt_section(layout_step(), nil, %{answer_error: "the answer is not JSON"}, nil) =~
               "Your last answer was refused: the answer is not JSON. The file is as you left it: read it and correct it there, or write the whole answer again, before you end this turn;"

      # One with no answer says nothing of a file.
      refute PhaseSteps.prompt_section(%Step{id: "triage", title: "Triage", mode: "orchestrated", prompt: "Sort.", answer: %{}}, nil, %{}, nil) =~ "JSON"
    end

    test "is read from its file and checked against the step's answer", ctx do
      path = Path.join(ctx.workspace, "symphony-step-answer-layout.json")
      quoted = "'#{path}'"

      read = fn result ->
        context = context(ctx, %{"cat #{quoted}" => [result], "rm -f #{quoted}" => [{:ok, {"", 0}}]}, %{answer_dir: ctx.workspace})
        PhaseSteps.read_answer(layout_step(), context)
      end

      assert read.({:ok, {~s({"layout": "two columns", "columns": 2, "why": "the mock"}), 0}}) ==
               {:ok, %{"layout" => "two columns", "columns" => 2, "why" => "the mock"}}

      assert read.({:ok, {~s({"layout": 2}), 0}}) == {:error, "the answer lacks `columns` (number), `layout` (string)"}
      assert read.({:ok, {"[1, 2]", 0}}) == {:error, "the answer is not a JSON object"}
      assert read.({:ok, {"two columns", 0}}) == {:error, "the answer is not JSON"}
      assert read.({:ok, {"cat: no such file", 1}}) == {:error, "no answer was written to #{path}"}

      context = context(ctx, %{"rm -f #{quoted}" => [{:ok, {"", 0}}]}, %{answer_dir: ctx.workspace})
      assert PhaseSteps.clear_answer(layout_step(), context) == :ok
      assert_received {:ran, "rm -f " <> ^quoted, _env, _timeout}

      assert PhaseSteps.read_answer(%Step{id: "triage", mode: "orchestrated", answer: %{}}, context) == {:ok, %{}}
    end

    test "every type, and an answer over its size" do
      step = %Step{id: "x", mode: "orchestrated", answer: %{"a" => "string", "b" => "number", "c" => "boolean", "d" => "list", "e" => "object"}}

      assert {:ok, _answer} = PhaseSteps.check_answer(step, ~s({"a": "", "b": 1.5, "c": false, "d": [], "e": {}}))
      assert {:error, "the answer lacks `c` (boolean), `d` (list), `e` (object)"} = PhaseSteps.check_answer(step, ~s({"a": "", "b": 1, "c": 1, "d": {}, "e": []}))
      assert {:error, "the answer is over 64 KB"} = PhaseSteps.check_answer(step, String.duplicate(" ", 64 * 1024 + 1))
    end
  end

  defp record_agent!(step_id, fields, run_id \\ "run-steps") do
    payload = Map.merge(%{step_id: step_id, title: step_id, mode: "delegated"}, fields)
    {:ok, _event} = TicketEvents.record(@repo_key, @issue_id, "step.completed", payload, actor: {:agent, run_id, "implementation"}, run_id: run_id)
    :ok
  end

  defp request(title) do
    %{
      title: title,
      question: "#{title}: which of the two should the ticket use?",
      why: "The ticket names both. Only you can say which one it wants.",
      if_unanswered: "The ticket stays paused on this step.",
      recommendation_reason: "The first matches the mock.",
      options: [
        %{label: "The first", effect: "The run builds the first one.", recommended: true},
        %{label: "The second", effect: "The run builds the second one."}
      ]
    }
  end
end
