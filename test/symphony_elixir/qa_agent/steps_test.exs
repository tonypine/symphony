defmodule SymphonyElixir.QaAgent.StepsTest do
  # A stepped QA pass (`SymphonyElixir.QaAgent.Steps`): the walk of a QA playbook's step list.
  use SymphonyElixir.TestSupport

  import ExUnit.CaptureLog

  alias SymphonyElixir.Codex.DynamicTool
  alias SymphonyElixir.Conductor.Steer
  alias SymphonyElixir.Config.Runs.Run
  alias SymphonyElixir.Config.Schema.Phases
  alias SymphonyElixir.Config.Schema.Phases.Step
  alias SymphonyElixir.{PngFixture, QaPages, StorePassServices, TicketEvents}
  alias SymphonyElixir.QaAgent.{PlanCheck, StepPrompts, Steps}
  alias SymphonyElixir.RepoManifest.Places
  alias SymphonyElixir.Runner.{QaEvidence, UiTools}
  alias SymphonyElixir.ToolNames

  @issue_id "issue-qa-steps"
  @answers :qa_steps_test_answers
  @recipient :qa_steps_test_recipient
  @tools :qa_steps_test_tools

  # Answers each turn from `:qa_steps_test_answers`: per step id (or the id before its `_<n>…`), a
  # list of what the turn does, the last one repeating: `{:write, map}` writes the answer file,
  # `{:verdict, map}` calls `qa_verdict`, `{:raw, text}` writes text, `:nothing`, `{:error, reason}`
  # fails the turn, `{:messages, list}` sends those messages first, `{:send_message, text, then}` has the person
  # write to the ticket during the turn, `{:record, outcome}` records the step's end as the agent.
  defmodule FakeAgent do
    alias SymphonyElixir.Codex.DynamicTool

    def start_session(worktree, opts) do
      send(recipient(), {:session_started, worktree, opts})
      {:ok, %{opts: opts}}
    end

    def run_turn(session, prompt, _issue, opts) do
      [_, id] = Regex.run(~r/This turn is the `([a-z0-9_]+)` step/, prompt)
      send(recipient(), {:turn, id, prompt, session.opts, opts})
      act(next_action(id), id, session.opts, opts)
    end

    def stop_session(_session), do: :ok

    defp act({:write, answer}, id, session_opts, _opts), do: act({:raw, Jason.encode!(answer)}, id, session_opts, nil)

    defp act({:raw, text}, id, session_opts, _opts) do
      File.write!(Path.join(session_opts[:agent_tmp_dir], "symphony-step-answer-#{id}.json"), text)
      {:ok, %{session_id: "session-#{id}"}}
    end

    defp act({:verdict, verdict}, _id, session_opts, _opts) do
      response = DynamicTool.execute("qa_verdict", verdict, Keyword.take(session_opts, [:tool_scope, :qa_verdict_sink]))
      send(recipient(), {:verdict_response, response})
      {:ok, %{session_id: "session-review"}}
    end

    defp act({:messages, messages, then}, id, session_opts, opts) do
      Enum.each(messages, opts[:on_message])
      act(then, id, session_opts, opts)
    end

    defp act({:send_message, text, then}, id, session_opts, opts) do
      {:ok, _message} = SymphonyElixir.Messages.send_message("default", "issue-qa-steps", text)
      act(then, id, session_opts, opts)
    end

    defp act({:then_messages, first, messages}, id, session_opts, opts) do
      result = act(first, id, session_opts, opts)
      Enum.each(messages, opts[:on_message])
      result
    end

    defp act({:record, outcome}, id, session_opts, _opts) do
      {:ok, _event} =
        SymphonyElixir.TicketEvents.record(
          "default",
          "issue-qa-steps",
          "step.completed",
          Map.merge(%{step_id: id, title: id, mode: "delegated", outcome: outcome}, if(outcome == "failed", do: %{returns_to: id}, else: %{})),
          actor: {:agent, session_opts[:run_id], "qa"}
        )

      {:ok, %{session_id: nil}}
    end

    # A file the agent writes in the pass's evidence folder before it answers.
    defp act({:writes, file, then}, id, session_opts, opts) do
      File.write!(Path.join(Application.fetch_env!(:symphony_elixir, :qa_steps_test_evidence), file), "png")
      act(then, id, session_opts, opts)
    end

    # The agent reads its answer file back before it answers, as one that corrects a refused answer does.
    defp act({:reads_back, then}, id, session_opts, opts) do
      send(recipient(), {:read_back, id, File.read(Path.join(session_opts[:agent_tmp_dir], "symphony-step-answer-#{id}.json"))})
      act(then, id, session_opts, opts)
    end

    defp act(:nothing, _id, _session_opts, _opts), do: {:ok, %{}}
    defp act({:error, reason}, _id, _session_opts, _opts), do: {:error, reason}

    defp next_action(id) do
      answers = Application.get_env(:symphony_elixir, :qa_steps_test_answers, %{})
      key = Enum.find([id, String.replace(id, ~r/(_\d+)+(_fresh)?$/, ""), String.replace(id, ~r/^recheck_\d+_\d+$/, "recheck")], &Map.has_key?(answers, &1))

      case Map.get(answers, key, [{:write, pass_answer()}]) do
        [action | [_ | _] = rest] ->
          Application.put_env(:symphony_elixir, :qa_steps_test_answers, Map.put(answers, key, rest))
          action

        [action] ->
          action
      end
    end

    def pass_answer, do: %{status: "pass", expected: "It shows", actual: "It shows", details: "fixture: running", evidence: ["step.png"]}

    defp recipient, do: Application.fetch_env!(:symphony_elixir, :qa_steps_test_recipient)
  end

  # The QA driver's calls, answered from `:qa_steps_test_tools` (a tool name to its result, or
  # `{:seq, results}`: one per call, the last one repeating). The apps running are
  # `:qa_steps_test_running` (default PID 4242).
  defmodule FakeDriver do
    def call_tool(driver, tool, args) do
      send(Application.fetch_env!(:symphony_elixir, :qa_steps_test_recipient), {:tool, driver, tool, args})
      tools = Application.get_env(:symphony_elixir, :qa_steps_test_tools, %{})

      case Map.get(tools, tool, {:ok, default(tool)}) do
        {:seq, [result | [_ | _] = rest]} ->
          Application.put_env(:symphony_elixir, :qa_steps_test_tools, Map.put(tools, tool, {:seq, rest}))
          result

        {:seq, [result]} ->
          result

        result ->
          result
      end
    end

    # The places the change reaches, opened with no agent: none.
    defp default("qa_check_places"), do: %{"checked" => []}
    defp default("qa_reached_places"), do: %{"places" => []}
    defp default(_tool), do: %{}

    def launched_pids(_driver), do: [4242]
    # Keeps on the ticket what is in the pass's evidence folder, and refuses what is not. A file named
    # `kept-...` is there already, kept from elsewhere or gone since.
    def keep_files(_driver, files) do
      folder = Application.fetch_env!(:symphony_elixir, :qa_steps_test_evidence)
      {kept, gone} = Enum.split_with(files, &(File.regular?(Path.join(folder, &1)) or String.starts_with?(Path.basename(&1), "kept-")))
      send(Application.fetch_env!(:symphony_elixir, :qa_steps_test_recipient), {:kept, kept})
      %{kept: kept, refused: for(file <- gone, not String.starts_with?(file, "http"), do: {file, "no such file or directory"})}
    end

    # The evidence entries that name no file: the ones of `:qa_steps_test_unnamed` (default none).
    def entries_without_file(_driver, entries), do: Enum.filter(entries, &(&1 in Application.get_env(:symphony_elixir, :qa_steps_test_unnamed, [])))

    def running_pids(_driver), do: Application.get_env(:symphony_elixir, :qa_steps_test_running, [4242])

    # The Gallery step's comparison, from `:qa_steps_test_gallery` (default: one picture changed).
    def gallery_changes(driver) do
      send(Application.fetch_env!(:symphony_elixir, :qa_steps_test_recipient), {:gallery_changes, driver})
      changes = Application.get_env(:symphony_elixir, :qa_steps_test_gallery, {:ok, gallery_changed()})
      with {:ok, %{"files" => files}} <- changes, do: files |> Enum.reject(&(&1 =~ "gone")) |> Enum.each(&draw/1)
      changes
    end

    defp draw(file) do
      path = Path.join(Application.fetch_env!(:symphony_elixir, :qa_steps_test_evidence), file)
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, PngFixture.encode(1, 1, <<0, 0, 0, 255>>, 2))
    end

    def gallery_changed(extra \\ %{}) do
      Map.merge(
        %{
          "base" => "base1234567890",
          "appearances" => ["dark"],
          "sizes" => [%{"name" => nil, "width" => 2560}],
          "changed" => ["button-1-dark.png"],
          "new" => [],
          "removed" => [],
          "same" => ["home-1-dark.png"],
          "files" => ["gallery/button-1-dark.png"],
          "change_seconds" => 130,
          "base_pictures" => %{"read" => %{"pictures" => 1, "seconds" => 3}}
        },
        extra
      )
    end
  end

  setup do
    :ok = RunStore.clear()
    Application.put_env(:symphony_elixir, @recipient, self())
    root = Path.join(System.tmp_dir!(), "qa-steps-#{System.unique_integer([:positive])}")
    worktree = Path.join(root, "worktree")
    tmp_dir = Path.join(root, "tmp")
    evidence = Path.join(root, "evidence")
    File.mkdir_p!(worktree)
    Application.put_env(:symphony_elixir, :qa_steps_test_evidence, evidence)
    File.mkdir_p!(tmp_dir)

    Application.put_env(:symphony_elixir, @tools, %{
      "qa_build" => {:ok, %{"exit_status" => 0, "output" => "Symphony built this commit's app."}},
      "qa_launch_app" => {:ok, %{"pid" => 4242, "root" => 1, "environment" => "fixture"}},
      "qa_check_app" => {:ok, %{"healthy" => true}},
      "qa_quit_app" => {:ok, %{"quit" => true, "output" => "bye"}}
    })

    on_exit(fn ->
      Enum.each([@answers, @recipient, @tools, :qa_steps_test_running, :qa_steps_test_gallery, :qa_steps_test_evidence, :qa_steps_test_unnamed], &Application.delete_env(:symphony_elixir, &1))
      File.rm_rf(root)
    end)

    %{worktree: worktree, tmp_dir: tmp_dir, evidence: evidence}
  end

  defp walkthrough(numbers), do: for(number <- numbers, do: %{number: number, text: "Step #{number}: open page #{number}.", proof: %{by: :qa}})

  # The app the pass drives, as the runner reads it from the manifest, with the Mac app's launch settings.
  defp app(attrs \\ %{}) do
    Map.merge(
      %{
        product: "mac-app",
        platform: :macos,
        adapter: "macos-appium",
        places: %{},
        catalog?: true,
        window_sizes: "a size it declares, `minimum` (1440×900 px), or its `width` and `height`",
        launch_settings: launch_settings("api_fixtures", "macos/Tests/Fixtures/director-app")
      },
      attrs
    )
  end

  defp launch_settings(fixtures_setting, directory, others \\ ~w(environment appearance page ticket)) do
    closed = %{description: "A choice", values: %{}, pattern: nil, directory: nil, effect: nil}
    Map.put(Map.new(others, &{&1, closed}), fixtures_setting, %{description: "The data", values: nil, pattern: nil, directory: directory, effect: nil})
  end

  defp job(attrs \\ %{}) do
    Map.merge(
      %{
        app: app(),
        issue: %Issue{id: @issue_id, identifier: "TP-77", title: "A new page", description: "## User walkthrough\n1. Open it.", state: "QA"},
        sha: "abc123",
        repo_key: "default",
        run_id: "qa-steps-run",
        playbooks: [%{kind: "macos_app", prompt: "Intro.\nServers the app talks to: stand-ins.\nScreen rules here.\nQA does three things.\nSteps."}],
        journey: %{source: "the ticket", text: "1. Open it.", steps: walkthrough([1, 2])},
        proofs: [],
        token_limit: nil,
        run_profile: %Run{kind: :qa, harness: "claude", command: "claude", provider: "anthropic", model: "claude-big", effort: "medium", small_model: "claude-small"}
      },
      attrs
    )
  end

  defp run(ctx, attrs \\ %{}, opts \\ [], steps \\ Phases.default_qa_steps("macos_app")) do
    opts =
      Keyword.merge(
        [
          qa_tmp_dir: ctx.tmp_dir,
          qa_evidence_folder: ctx.evidence,
          qa_driver: self(),
          qa_driver_module: FakeDriver,
          qa_tools: UiTools.tool_names(),
          qa_pass_services: StorePassServices,
          qa_step_runner: fn _command, _env, _timeout -> {:ok, {"", 0}} end,
          qa_launch_settle_ms: 0,
          qa_parent: nil
        ],
        opts
      )

    steps = Enum.map(steps, &step/1)
    {result, _log} = with_log(fn -> Steps.run(FakeAgent, job(attrs), ctx.worktree, Config.settings!(), steps, opts) end)
    result
  end

  defp answers(map), do: Application.put_env(:symphony_elixir, @answers, map)

  defp plan(numbers, extra \\ %{}) do
    Map.merge(
      %{
        needs_app: true,
        walk: for(number <- numbers, do: %{step: number, where: "Page #{number}", do: "Open it", expect: "It shows", screenshots: ["page-#{number}"]}),
        screens: [%{screen: "Home", where: "the main window", why: "the ticket's new page"}]
      },
      extra
    )
  end

  @pass %{"verdict" => "pass", "summary" => "Every step behaved.", "steps" => [%{"name" => "Step 1", "status" => "pass", "details" => "shown"}]}
  @fail %{"verdict" => "fail", "summary" => "It broke.", "findings" => ["The app crashed at launch."]}

  defp turns do
    receive_turns([])
  end

  defp receive_turns(acc) do
    receive do
      {:turn, id, prompt, session_opts, turn_opts} ->
        receive_turns([%{id: id, prompt: prompt, session: session_opts, turn: turn_opts} | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  defp events(type), do: @issue_id |> TicketEvents.query(types: [type], limit: 500) |> Enum.sort_by(& &1.seq)

  describe "list/2" do
    test "walks a list only when the switch is on and the pass runs one playbook that has one, beside the command line's" do
      steps = Phases.default_qa_steps("macos_app")
      phases = fn qa -> {:ok, %{phases: struct(Phases, qa: qa)}} end
      on = phases.(%Phases.QaPhase{stepped: true})

      assert Steps.list(job(), qa_system: on) == steps
      assert Steps.list(job(), qa_system: phases.(%Phases.QaPhase{stepped: false})) == []
      assert Steps.list(job(), qa_system: {:ok, %{phases: %Phases{}}}) == []
      assert Steps.list(job(%{playbooks: [%{kind: "cli"}]}), qa_system: on) == []
      assert Steps.list(job(%{playbooks: [%{kind: "cli"}, %{kind: "macos_app"}]}), qa_system: on) == steps
      assert Steps.list(job(%{playbooks: [%{kind: "macos_app"}, %{kind: "web"}]}), qa_system: on) == []
      # A web pass walks the same steps as a macOS one, each worded for its own tools; an Android pass stays
      # one session until the file gives it a list.
      web_steps = Steps.list(job(%{playbooks: [%{kind: "cli"}, %{kind: "web"}]}), qa_system: on)
      assert Enum.map(web_steps, & &1.id) == Enum.map(steps, & &1.id)
      refute Enum.find(web_steps, &(&1.id == "walk")).prompt == Enum.find(steps, &(&1.id == "walk")).prompt
      assert Steps.list(job(%{playbooks: [%{kind: "cli"}, %{kind: "android_app"}]}), qa_system: on) == []
      own = phases.(%Phases.QaPhase{stepped: true, playbooks: %{"web" => [:own]}})
      assert Steps.list(job(%{playbooks: [%{kind: "web"}]}), qa_system: own) == [:own]
      assert Steps.list(job(%{playbooks: [%{kind: "theirs"}]}), qa_system: on) == []
      assert Steps.list(job(%{playbooks: [%{}]}), qa_system: on) == []
      assert Steps.list(job(%{epic_review: true}), qa_system: on) == []
      assert Steps.list(job(), qa_system: {:error, :missing}) == []
      assert Steps.list(job(), qa_step_list: [:given]) == [:given]
      assert is_list(Steps.list(job(%{playbooks: []}), []))
    end
  end

  describe "the design check and the plan's design checks (TP-1679)" do
    setup do
      checks = [
        %{id: "c1", kind: "outcome", statement: "It works.", proof: "test"},
        %{id: "c2", kind: "qa", statement: "The new components\nmatch the design.", proof: "design", action: "Open the gallery", expect: "They match"}
      ]

      plan = %{
        reason: "Grooming",
        by: "grooming",
        shape: "single",
        layers: ["gallery"],
        summary: "s",
        text: "t",
        checks: checks,
        size: %{tokens: 1, runs: 1}
      }

      {:ok, _plan} = SymphonyElixir.TicketPlan.write("default", @issue_id, plan)
      :ok
    end

    test "is given the plan's design checks by id, and the result carries the ones it judged", ctx do
      judged = Map.put(FakeAgent.pass_answer(), :checks, [" c2 ", 3])
      answers(%{"plan" => [{:write, plan([1, 2])}], "design_check" => [{:write, judged}], "review" => [{:verdict, @pass}]})

      assert {:ok, %{result: %{verdict: :pass, design: design}}} = run(ctx)
      assert design == %{status: "pass", checks: ["c2"], details: "fixture: running"}

      design_turn = Enum.find(turns(), &(&1.id == "design_check"))
      assert design_turn.prompt =~ "The plan's design checks, which you judge with the design:"
      assert design_turn.prompt =~ "- c2: The new components match the design."
      assert design_turn.prompt =~ "Add `checks` to your answer"
    end

    test "a design check that gave no answer Symphony takes carries nothing", ctx do
      answers(%{"plan" => [{:write, plan([1, 2])}], "design_check" => [{:write, %{}}, {:write, %{}}], "review" => [{:verdict, @pass}]})
      assert {:ok, %{result: result}} = run(ctx)
      refute Map.has_key?(result, :design)
    end
  end

  describe "the default macos_app list" do
    test "walks every step in order, recording each on the ticket under the pass's run, and gives the review's verdict", ctx do
      answers(%{"plan" => [{:write, plan([1, 2])}], "review" => [{:verdict, @pass}]})

      messages = [%{event: :token_count, payload: %{method: "token_count", usage: %{"input_tokens" => 10, "output_tokens" => 5, "total_tokens" => 15}}}]
      answers(%{"plan" => [{:messages, messages, {:write, plan([1, 2])}}], "review" => [{:verdict, @pass}]})

      assert {:ok, %{result: %{verdict: :pass, summary: "Every step behaved."}, tokens: tokens, session_id: "session-review"}} = run(ctx)
      assert tokens.total_tokens == 15

      turns = turns()
      assert Enum.map(turns, & &1.id) == ["plan", "walk_1", "walk_2", "design_check", "review"]

      completed = events("step.completed")

      assert Enum.map(completed, &{&1.payload.step_id, &1.payload.outcome}) == [
               {"pre_checks", "passed"},
               {"build", "passed"},
               {"places", "passed"},
               {"plan", "passed"},
               {"launch", "passed"},
               {"walk_1", "passed"},
               {"walk_2", "passed"},
               {"gallery", "passed"},
               {"design_check", "passed"},
               {"quit", "passed"},
               {"attach", "passed"},
               {"review", "passed"}
             ]

      assert Enum.all?(completed, &(&1.run_id == "qa-steps-run"))

      started = Map.new(events("step.started"), &{&1.payload.step_id, &1.payload})
      assert %{model: "claude-big", effort: "high", session: "lead"} = started["plan"]
      assert %{model: "claude-small", effort: "medium", session: "fresh"} = started["walk_1"]

      # The answers ride on their steps' own `step.completed`; no note is written.
      assert events("note") == []
      by_step = Map.new(completed, &{&1.payload.step_id, &1.payload})

      assert %{
               checks: [%{title: "Step 1: Page 1", expect: "It shows"}, %{title: "Step 2: Page 2"}, %{title: "Design: Home", expect: "the ticket's new page"}],
               skips: [],
               summary: "QA plan. Needs the app: yes." <> _
             } = by_step["plan"].plan

      assert by_step["walk_1"].result == %{status: "pass", expected: "It shows", actual: "It shows"}
      assert %{result: %{status: "pass"}} = by_step["design_check"]
      assert by_step["review"].verdict_summary == "Every step behaved."
      refute Map.has_key?(by_step["build"], :result)

      [plan_turn, walk_1, _walk_2, design, review] = turns
      assert plan_turn.prompt =~ "You plan this QA pass"
      assert plan_turn.prompt =~ "Screen rules here."
      assert plan_turn.prompt =~ "- Step 2: Step 2: open page 2."
      assert plan_turn.prompt =~ "Name no gallery entry in `screens`."
      refute_received {:tool, _driver, "qa_gallery", %{"entry" => _entry}}
      refute walk_1.prompt =~ "Screen rules here."
      assert walk_1.prompt =~ "Step 1: open page 1."
      assert walk_1.prompt =~ ~s("where": "Page 1")
      assert walk_1.prompt =~ "Symphony started it for this session with `mcp__symphony__ui_start_app` (start 4242)"
      assert design.prompt =~ ~s("screen": "Home")
      assert design.prompt =~ "judge each of these files, and no other entry:\n- gallery/button-1-dark.png"
      assert design.prompt =~ "(1 changed, 0 new, 1 the same)"
      assert review.prompt =~ "Earlier steps of this run answered"
      assert review.prompt =~ "- `build` (Build the app): passed"
      assert walk_1.session[:run_profile].model == "claude-small"
      assert walk_1.session[:qa_verdict_sink] == nil
      assert review.session[:qa_verdict_sink] == self()
      assert review.turn[:resume_session_id] == "session-plan"
      refute Keyword.has_key?(walk_1.turn, :resume_session_id)

      # Launched in the QA target's appearance (the driver's default) and sized to its window.
      assert_received {:tool, _driver, "qa_launch_app", %{}}
      assert_received {:tool, _driver, "qa_check_app", %{"pid" => 4242, "page" => "launch"}}
      assert_received {:tool, _driver, "qa_quit_app", %{"pid" => 4242}}
    end

    test "asks the plan again when it drops a walkthrough step, and walks each step's text with its brief", ctx do
      answers(%{"plan" => [{:write, plan([1])}, {:write, plan([1, 2])}], "review" => [{:verdict, @pass}]})

      assert {:ok, %{result: %{verdict: :pass}}} = run(ctx)
      [first, second | _rest] = turns()
      assert {first.id, second.id} == {"plan", "plan"}
      assert second.prompt =~ "Your last answer was refused: the plan's `walk` has no brief for walkthrough step 2, which QA walks"
      assert second.turn[:resume_session_id] == "session-plan"
    end

    test "a macos_app playbook without a prompt gives the plan no screen rules", ctx do
      answers(%{"plan" => [{:write, plan([], %{needs_app: false, screens: []})}], "review" => [{:verdict, @pass}]})

      assert {:ok, _result} = run(ctx, %{journey: %{steps: []}, playbooks: [%{kind: "macos_app"}]}, [], [plan_step(), review()])
      [plan_turn, _review] = turns()
      assert plan_turn.prompt =~ "You plan this QA pass"
      refute plan_turn.prompt =~ "The playbook's rules for screens"
    end

    test "with nothing on screen to judge still launches and checks the app, skips the design check, and passes with scope none",
         ctx do
      answers(%{"plan" => [{:write, plan([], %{needs_app: false, screens: []})}], "review" => [{:verdict, @pass}]})

      assert {:ok, %{result: %{verdict: :pass, scope: :none} = result}} = run(ctx, %{journey: %{steps: []}})
      assert result.app_check == %{built: true, launched: true, checked: true}
      assert Enum.map(turns(), & &1.id) == ["plan", "review"]
      assert_received {:tool, _driver, "qa_launch_app", %{}}
      assert_received {:tool, _driver, "qa_check_app", %{"pid" => 4242, "page" => "launch"}}

      outcomes = Map.new(events("step.completed"), &{&1.payload.step_id, &1.payload})
      assert %{outcome: "passed"} = outcomes["launch"]
      assert outcomes["design_check"].reason =~ "the plan found nothing on screen to judge"

      # A fail stays a fail, with no scope.
      answers(%{"plan" => [{:write, plan([], %{needs_app: false, screens: []})}], "review" => [{:verdict, @fail}]})
      :ok = RunStore.clear()
      assert {:ok, %{result: %{verdict: :fail} = failed}} = run(ctx, %{journey: %{steps: []}})
      refute Map.has_key?(failed, :scope)
    end

    test "a recheck the review asks for runs even when the plan found nothing on screen", ctx do
      answers(%{
        "plan" => [{:write, plan([], %{needs_app: false, screens: []})}],
        "review" => [{:write, %{recheck: [%{where: "The menu"}]}}, {:verdict, @pass}]
      })

      assert {:ok, %{result: %{verdict: :pass}}} = run(ctx, %{journey: %{steps: []}})
      assert Enum.map(turns(), & &1.id) == ["plan", "review", "recheck_1_1", "review"]
    end

    test "a build that failed goes to the quit, and the review sees it", ctx do
      tools = Application.get_env(:symphony_elixir, @tools)
      Application.put_env(:symphony_elixir, @tools, Map.put(tools, "qa_build", {:ok, %{"exit_status" => 2, "output" => "error: no such module"}}))
      answers(%{"review" => [{:verdict, @pass}]})

      assert {:ok, %{result: %{verdict: :pass, app_check: %{built: false, launched: false, checked: false}}}} = run(ctx)
      [review] = turns()
      assert review.prompt =~ "- `build` (Build the app): failed: $ symphony:qa_build\nerror: no such module"
      assert review.prompt =~ "(exit status 2)"
    end

    test "an app that is not healthy after its launch fails the launch, and the steps that drive it are skipped", ctx do
      tools = Application.get_env(:symphony_elixir, @tools)
      Application.put_env(:symphony_elixir, @tools, Map.put(tools, "qa_check_app", {:ok, %{"healthy" => false, "problems" => ["exited"]}}))
      answers(%{"plan" => [{:write, plan([1, 2])}], "review" => [{:verdict, @pass}]})

      assert {:ok, %{result: %{verdict: :pass, app_check: %{built: true, launched: true, checked: false}}}} = run(ctx)
      assert Enum.map(turns(), & &1.id) == ["plan", "review"]
    end

    test "a driver error is the machine step's output", ctx do
      Application.put_env(:symphony_elixir, @tools, %{
        "qa_build" => {:error, {:qa_tool, "qa_build_unavailable", "no build"}},
        "qa_launch_app" => {:error, :down},
        "qa_quit_app" => {:error, {:qa_tool, "qa_no_app", "gone"}}
      })

      answers(%{"review" => [{:verdict, @pass}]})
      assert {:ok, %{result: %{verdict: :pass}}} = run(ctx)
      [review] = turns()
      assert review.prompt =~ "qa_build_unavailable: no build"

      assert {:ok, %{result: %{verdict: :pass, app_check: %{launched: false, checked: false}}}} =
               run(ctx, %{}, [], [
                 machine("launch", "symphony:qa_launch", %{"on_fail" => "quit"}),
                 machine("quit", "symphony:qa_quit"),
                 review()
               ])

      [review] = turns()
      assert review.prompt =~ "\ndown\n"
      assert review.prompt =~ "Quit 4242: qa_no_app: gone"
    end

    test "the plan is given each walked step's setting from its plan check as facts, and told to use them", ctx do
      live = %{source: "live", page: "Home", window: %{width: 1440, height: 900}, appearance: "light"}
      fixture = %{source: "fixture", fixture: "macos/Tests/Fixtures/director-app", page: %{ticket: "SHOP-410"}, window: %{width: 2560, height: 1440}, appearance: "dark"}
      [one, two, three] = walkthrough([1, 2, 3])
      steps = [Map.merge(one, %{check_id: "c2", setting: live}), Map.merge(two, %{check_id: "c3", setting: fixture}), three]
      answers(%{"plan" => [{:write, plan([1, 2, 3])}], "review" => [{:verdict, @pass}]})
      # A pass that runs the live server, in a worktree that holds the fixture: nothing is marked.
      File.mkdir_p!(Path.join(ctx.worktree, "macos/Tests/Fixtures/director-app"))
      live_pass = [%{kind: "macos_app", live: true, prompt: "Intro."}]

      journey = %{source: "the plan", text: "", steps: steps}
      assert {:ok, _result} = run(ctx, %{journey: journey, playbooks: live_pass}, [], [plan_step(), review()])
      [plan_turn, _review] = turns()
      refute plan_turn.prompt =~ "Steps Symphony marked `unprovable` before this session"
      assert plan_turn.prompt =~ "- The live server: this pass runs it."

      assert plan_turn.prompt =~
               "- Step 1: Step 1: open page 1.\n  Setting (from the plan; use it as given): source: live (the live server, `environment: live`); " <>
                 "page: Home; window: 1440×900 px; appearance: light"

      assert plan_turn.prompt =~
               "- Step 2: Step 2: open page 2.\n  Setting (from the plan; use it as given): source: fixture `macos/Tests/Fixtures/director-app` " <>
                 "(`environment: fixture`, `api_fixtures: macos/Tests/Fixtures/director-app`); page: SHOP-410's page; window: 2560×1440 px; appearance: dark"

      assert plan_turn.prompt =~ "- Step 3: Step 3: open page 3.\n  Setting: none in the plan; work out where and how to launch, on fixtures."
      # The plan's own prompt tells it to use the facts and never work them out.
      assert plan_turn.prompt =~ "Use that\n  setting as given and never work it out"
    end

    test "the plan is told Symphony finds the Gallery pictures, and asks the gallery only for its list", ctx do
      answers(%{"plan" => [{:write, plan([1, 2])}], "review" => [{:verdict, @pass}]})

      assert {:ok, _result} = run(ctx, %{}, [], [plan_step(), review()])
      [plan_turn, _review] = turns()
      assert plan_turn.prompt =~ "Symphony draws the Gallery from the change's app and from its base's, and hands the design check the pictures"
      refute plan_turn.prompt =~ "affected"
      assert_received {:tool, _driver, "qa_gallery", args}
      assert args == %{}
      refute_received {:tool, _driver, "qa_gallery", _args}
      refute_received {:gallery_changes, _driver}
    end
  end

  describe "the Gallery step (TP-1667)" do
    defp gallery(result), do: Application.put_env(:symphony_elixir, :qa_steps_test_gallery, result)

    test "draws and compares by a machine step, puts the pictures on the ticket's history and names them to the design check", ctx do
      gallery({:ok, FakeDriver.gallery_changed(%{"new" => ["badge-1-dark.png"], "removed" => ["old-1-dark.png"], "files" => ["gallery/button-1-dark.png", "gallery/badge-1-dark.png"]})})
      answers(%{"plan" => [{:write, plan([1, 2])}], "review" => [{:verdict, @pass}]})

      assert {:ok, %{result: %{verdict: :pass}}} = run(ctx)

      # One machine step, no session and no `qa_gallery` call per entry.
      assert_received {:gallery_changes, driver}
      assert driver == self()
      refute_received {:gallery_changes, _driver}
      refute_received {:tool, _driver, "qa_gallery", %{"entry" => _entry}}
      turns = turns()
      assert Enum.map(turns, & &1.id) == ["plan", "walk_1", "walk_2", "design_check", "review"]

      started = Enum.find(events("step.started"), &(&1.payload.step_id == "gallery"))
      assert %{mode: "machine", command: "symphony:qa_gallery"} = started.payload
      assert started.actor.kind == :machine

      # The pictures to judge are kept on the ticket.
      assert_received {:kept, ["gallery/button-1-dark.png", "gallery/badge-1-dark.png"]}

      design = Enum.find(turns, &(&1.id == "design_check"))
      assert design.prompt =~ "judge each of these files, and no other entry:\n- gallery/button-1-dark.png\n- gallery/badge-1-dark.png"
      assert design.prompt =~ "Removed by the change, not judged: old-1-dark.png"
      refute design.prompt =~ "montage"

      review = List.last(turns)
      assert review.prompt =~ "- `gallery` (Draw the Gallery and compare it with the base's): passed: Compared the Component Gallery of this change with its base's (commit base12345678)"
      assert review.prompt =~ "drawn at the QA target, in dark, 2560 px wide: 1 changed, 1 new, 1 removed, 1 the same."
    end

    test "the step says where the base's pictures came from, what each side took and what was kept, on its end in one line", ctx do
      said = fn base_pictures, more ->
        gallery({:ok, FakeDriver.gallery_changed(Map.merge(%{"change_seconds" => 240, "base_pictures" => base_pictures, "removed" => ["old-1-dark.png"]}, more))})
        answers(%{"plan" => [{:write, plan([1, 2])}], "review" => [{:verdict, @pass}]})
        assert {:ok, %{result: %{verdict: :pass}}} = run(ctx)
        completed = "step.completed" |> events() |> Enum.filter(&(&1.payload.step_id == "gallery")) |> List.last()
        {List.last(turns()).prompt, completed.payload.reason}
      end

      # Entries drawn from the same on both sides are drawn on neither, and told as such.
      {output, on_end} = said.(%{"read" => %{"pictures" => 3, "seconds" => 3}}, %{"left_out" => 40})
      assert output =~ "1 the same, 40 left out, drawn from the same as the base's."
      assert on_end =~ "pictures drawn in 240 s, 40 left out, drawn from the same as the base's. Base: 3 read"

      read = %{"pictures" => 3, "seconds" => 3}
      {output, on_end} = said.(%{"read" => read}, %{})
      kept = "The change's pictures were drawn in 240 s and kept for the passes after it is merged."
      assert output =~ kept <> " The base's pictures came from Symphony's store in 3 s: an earlier QA pass drew the same.\n"
      assert on_end == "Change: 2 pictures drawn in 240 s. Base: 3 read from Symphony's store in 3 s. 1 changed, 0 new, 1 removed."

      missed = "base a7a8474b9200 at 390 px wide: none are kept drawn the same way today"
      drawn = %{"pictures" => 3, "seconds" => 260, "missed" => missed}
      {output, on_end} = said.(%{"drawn" => drawn}, %{"change_not_kept" => "too large"})
      assert output =~ "The change's pictures were drawn in 240 s and not kept for the passes after it is merged: too large."
      assert output =~ "The base's pictures were drawn in 260 s (Symphony's store was asked for #{missed}) and kept for the next pass."
      assert on_end == "Change: 2 pictures drawn in 240 s. Base: 3 drawn in 260 s. 1 changed, 0 new, 1 removed. Symphony's store was asked for #{missed}."

      {output, on_end} = said.(%{"read" => %{read | "pictures" => 2}, "drawn" => %{drawn | "pictures" => 1}}, %{})
      assert output =~ kept <> " 2 of the base's pictures came from Symphony's store in 3 s: an earlier QA pass drew the same. 1 of the base's pictures were drawn in 260 s (Symphony's"
      assert on_end =~ "Base: 2 read from Symphony's store in 3 s, 1 drawn in 260 s. 1 changed, 0 new, 1 removed. Symphony's store was asked for #{missed}."

      # With no key, nothing was asked for.
      {output, on_end} = said.(%{"drawn" => %{"pictures" => 3, "seconds" => 260, "not_kept" => "no version"}}, %{})
      assert output =~ "The base's pictures were drawn in 260 s and not kept for the next pass: no version."
      assert on_end =~ ~r/1 removed\.\z/
    end

    test "drawn at several sizes, the step and the design check name each, and the pictures say which they are of", ctx do
      sizes = [%{"name" => "desktop", "width" => 1440}, %{"name" => "phone", "width" => 390}]
      gallery({:ok, FakeDriver.gallery_changed(%{"sizes" => sizes, "changed" => ["button-phone-1.png"], "files" => ["gallery/button-phone-1.png"]})})
      answers(%{"plan" => [{:write, plan([1, 2])}], "review" => [{:verdict, @pass}]})

      assert {:ok, %{result: %{verdict: :pass}}} = run(ctx)
      turns = turns()
      drawn_at = "at each size the app declares, `desktop` (1440 px wide) and `phone` (390 px wide), named in each picture's file name, in dark"
      assert List.last(turns).prompt =~ "drawn #{drawn_at}: 1 changed"
      design = Enum.find(turns, &(&1.id == "design_check"))
      assert design.prompt =~ "drawn by Symphony #{drawn_at}"
      assert design.prompt =~ "- gallery/button-phone-1.png"
    end

    test "with no picture changed and no screen of the app to judge, starts no design check session and does not block", ctx do
      gallery({:ok, FakeDriver.gallery_changed(%{"changed" => [], "files" => []})})
      answers(%{"plan" => [{:write, plan([1, 2], %{screens: []})}], "review" => [{:verdict, @pass}]})

      assert {:ok, %{result: %{verdict: :pass} = result}} = run(ctx)
      refute Map.has_key?(result, :scope)
      assert Enum.map(turns(), & &1.id) == ["plan", "walk_1", "walk_2", "review"]

      outcomes = Map.new(events("step.completed"), &{&1.payload.step_id, &1.payload})
      assert %{outcome: "passed"} = outcomes["gallery"]
      assert outcomes["design_check"].outcome == "skipped"
      assert outcomes["design_check"].reason == "no Component Gallery picture changed and the plan names none of the app's screens to judge"
      refute_received {:kept, ["gallery/" <> _picture]}
    end

    test "with no picture changed, still judges the app's screens the plan names", ctx do
      gallery({:ok, FakeDriver.gallery_changed(%{"changed" => [], "files" => [], "same" => ["a.png", "b.png"], "left_out" => 816})})
      answers(%{"plan" => [{:write, plan([1, 2])}], "review" => [{:verdict, @pass}]})

      assert {:ok, %{result: %{verdict: :pass}}} = run(ctx)
      design = Enum.find(turns(), &(&1.id == "design_check"))
      assert design.prompt =~ "no picture changed (818 the same): there is no Gallery picture to judge."
      assert design.prompt =~ ~s("screen": "Home")
    end

    test "a pass in the run image, which has the tools, is told to look at many pictures on sheets; one on a Mac is not", ctx do
      for {host, told?} <- [linux: true, macos: false] do
        answers(%{"plan" => [{:write, plan([1, 2])}], "review" => [{:verdict, @pass}]})
        assert {:ok, %{result: %{verdict: :pass}}} = run(ctx, %{run_id: "sheets-#{host}"}, qa_host: host)
        design = Enum.find(turns(), &(&1.id == "design_check"))
        assert design.prompt =~ "- gallery/button-1-dark.png\nTo look at many pictures at once, put them on labelled sheets with `montage` or Pillow" == told?
      end
    end

    test "with no base to compare with, every picture is judged, and the step, the plan and the design check say so", ctx do
      why = "it has no .symphony/manifest.yml"
      gallery({:ok, FakeDriver.gallery_changed(%{"changed" => [], "new" => ["button-1-dark.png"], "same" => [], "no_base" => why})})
      listed = {:ok, %{"entries" => [%{"id" => "Button"}], "no_base" => why}}
      Application.put_env(:symphony_elixir, @tools, Map.put(Application.get_env(:symphony_elixir, @tools), "qa_gallery", listed))
      answers(%{"plan" => [{:write, plan([1, 2], %{screens: []})}], "review" => [{:verdict, @pass}]})

      assert {:ok, %{result: %{verdict: :pass}}} = run(ctx)
      turns = turns()
      assert hd(turns).prompt =~ "hands the design check every picture: there is no base to compare with (the base cannot be drawn: #{why})"
      design = Enum.find(turns, &(&1.id == "design_check"))
      assert design.prompt =~ "There was no base to compare with (the base cannot be drawn: #{why})"
      assert design.prompt =~ "- gallery/button-1-dark.png"
      assert List.last(turns).prompt =~ "There was no base to compare with: the base (commit base12345678) cannot be drawn: #{why}."
      completed = Enum.find(events("step.completed"), &(&1.payload.step_id == "gallery"))
      assert completed.payload.reason == "Change: 1 pictures drawn in 130 s. Base: none to compare with. 0 changed, 1 new, 0 removed."
    end

    test "a comparison that failed fails the step with its reason, and never hands the design check every entry", ctx do
      gallery({:error, {:qa_tool, "qa_gallery_no_base", "The base's app (commit base123) has no build to draw its Component Gallery with: it failed to build (exit 2)."}})
      answers(%{"plan" => [{:write, plan([1, 2])}], "review" => [{:verdict, @pass}]})

      assert {:ok, %{result: %{verdict: :pass}}} = run(ctx)
      turns = turns()
      assert Enum.map(turns, & &1.id) == ["plan", "walk_1", "walk_2", "review"]
      outcomes = Map.new(events("step.completed"), &{&1.payload.step_id, &1.payload.outcome})
      assert outcomes["gallery"] == "failed"
      refute Map.has_key?(outcomes, "design_check")
      assert List.last(turns).prompt =~ "qa_gallery_no_base: The base's app (commit base123) has no build"
      refute_received {:tool, _driver, "qa_gallery", %{"entry" => _entry}}
    end

    test "a picture that cannot be kept on the ticket's history stays in the evidence, and the step says so", ctx do
      gallery({:ok, FakeDriver.gallery_changed(%{"files" => ["gallery/button-1-dark.png", "gallery/gone-1-dark.png"]})})
      answers(%{"plan" => [{:write, plan([1, 2])}], "review" => [{:verdict, @pass}]})

      assert {:ok, %{result: %{verdict: :pass}}} = run(ctx)
      assert_received {:kept, ["gallery/button-1-dark.png"]}
      told = "1 of the pictures could not be kept on the ticket's history; they are in #{ctx.evidence}/:\n- gallery/gone-1-dark.png: no such file or directory"
      assert List.last(turns()).prompt =~ told
    end

    test "draws nothing for a pass with nothing on screen to judge", ctx do
      answers(%{"plan" => [{:write, plan([], %{needs_app: false, screens: []})}], "review" => [{:verdict, @pass}]})

      assert {:ok, %{result: %{verdict: :pass, scope: :none}}} = run(ctx, %{journey: %{steps: []}})
      refute_received {:gallery_changes, _driver}
      outcomes = Map.new(events("step.completed"), &{&1.payload.step_id, &1.payload})
      assert %{outcome: "skipped", reason: "the plan found nothing on screen to judge" <> _} = outcomes["gallery"]
    end

    test "a list without the Gallery step tells the design check it has no Gallery pictures, and never skips it for that", ctx do
      steps = Enum.reject(Phases.default_qa_steps("macos_app"), &(&1.id == "gallery"))
      answers(%{"plan" => [{:write, plan([1, 2], %{screens: []})}], "review" => [{:verdict, @pass}]})

      assert {:ok, %{result: %{verdict: :pass}}} = run(ctx, %{}, [], steps)
      design = Enum.find(turns(), &(&1.id == "design_check"))
      assert design.prompt =~ "this pass's list draws no Gallery pictures for you"
      refute_received {:gallery_changes, _driver}
    end
  end

  describe "a pass that also runs the cli playbook" do
    @both [%{kind: "cli", prompt: "CLI rules: throwaway locations."}, %{kind: "macos_app", prompt: "Screen rules."}]

    defp plan_with_cli do
      plan([1], %{walk: [%{step: 1, surface: "app", where: "Page 1"}, %{step: 2, surface: "cli", do: ["bin/symphony check"], expect: "exit 0"}]})
    end

    test "the plan is told how to brief a command-line step, and that step's turn reads the cli rules, not the app's", ctx do
      answers(%{"plan" => [{:write, plan_with_cli()}], "review" => [{:verdict, @pass}]})

      assert {:ok, %{result: %{verdict: :pass}}} = run(ctx, %{playbooks: @both})
      turns = Map.new(turns(), &{&1.id, &1.prompt})

      assert turns["plan"] =~ "This pass also runs the `cli` playbook"
      assert turns["walk_1"] =~ "in the app, as a person"
      assert turns["walk_1"] =~ "Symphony started it for this session with `mcp__symphony__ui_start_app` (start 4242)"
      refute turns["walk_1"] =~ "CLI rules"
      assert turns["walk_2"] =~ "on the command line"
      assert turns["walk_2"] =~ "The playbook's rules for the command line:\n\nCLI rules: throwaway locations."
      assert turns["walk_2"] =~ "bin/symphony check"
      refute turns["walk_2"] =~ "Symphony launched it"
      refute turns["walk_2"] =~ "in the app, as a person"

      # A ticket's first pass is told of no earlier one.
      for {_id, prompt} <- turns, do: refute(prompt =~ "had QA passes before")
      for {_id, prompt} <- turns, do: refute(prompt =~ "recorded for this QA pass")
    end

    test "on a ticket QA judged before, each session is given what the earlier passes decided or its brief's share, app and command line", ctx do
      ruled = "Links 24px apart, the prototype has 22.4px: a remark."
      [app, cli] = plan_with_cli().walk
      walk = [Map.put(app, :earlier, ruled), cli]
      recheck = %{recheck: [Map.put(cli, :earlier, "The exit status was 0.")]}
      answers(%{"plan" => [{:write, %{plan_with_cli() | walk: walk}}], "review" => [{:write, recheck}, {:verdict, @pass}]})

      job = %{playbooks: @both, earlier_passes: "The last verdict: fail, on head abc.", open_items: ["i4", "i5"]}
      assert {:ok, %{result: %{verdict: :pass}}} = run(ctx, job)
      turns = Map.new(turns(), &{&1.id, &1.prompt})

      # The points an earlier run recorded for the pass: read before the plan, answered before the verdict.
      assert turns["plan"] =~ "An earlier run recorded points for this QA pass to settle (i4, i5). Read them now with `mcp__symphony__ticket_items`, before you plan"
      assert turns["review"] =~ "The points recorded for this QA pass (i4, i5): answer each one still open with `mcp__symphony__ticket_record` `item.answered`"
      for {id, prompt} <- turns, id not in ["plan", "review"], do: refute(prompt =~ "recorded for this QA pass")

      assert turns["plan"] =~ "Give the brief of each step they ruled on or a rework changed an `earlier`"

      for id <- ["plan", "design_check", "review"] do
        assert turns[id] =~ "<earlier_qa_passes>\nThe last verdict: fail, on head abc.\n</earlier_qa_passes>"
      end

      assert turns["review"] =~ "An earlier ruling stands unless this pass measured something different, or the files changed since touch it."
      assert turns["review"] =~ "nothing changed since is a remark in"
      assert turns["walk_1"] =~ ruled
      assert turns["recheck_1_1"] =~ "The exit status was 0."

      for id <- ["walk_1", "walk_2", "recheck_1_1"] do
        assert turns[id] =~ "Your brief's `earlier`, when it has one, says what they ruled on the step"
        assert turns[id] =~ "Recheck first each finding a rework answered."
        refute turns[id] =~ "<earlier_qa_passes>"
      end
    end

    test "a command-line step runs even when the app did not launch", ctx do
      tools = Application.get_env(:symphony_elixir, @tools)
      Application.put_env(:symphony_elixir, @tools, Map.put(tools, "qa_check_app", {:ok, %{"healthy" => false}}))
      answers(%{"plan" => [{:write, plan_with_cli()}], "review" => [{:verdict, @pass}]})

      walk = Enum.find(Phases.default_qa_steps("macos_app"), &(&1.id == "walk"))
      steps = [plan_step(), machine("launch", "symphony:qa_launch", %{"on_fail" => "walk_1"}), walk, machine("quit", "symphony:qa_quit"), review()]

      assert {:ok, _result} = run(ctx, %{playbooks: @both}, [], steps)
      assert Enum.map(turns(), & &1.id) == ["plan", "walk_2", "review"]
      assert [%{payload: %{reason: "the app did not launch"}}] = Enum.filter(events("step.completed"), &(&1.payload.step_id == "walk_1"))
    end

    test "a recheck brief for the command line is walked there, and a cli playbook with no text gives no rules", ctx do
      recheck = %{recheck: [%{step: 2, surface: "cli", do: ["bin/symphony check --again"], expect: "exit 0"}]}
      answers(%{"plan" => [{:write, plan_with_cli()}], "review" => [{:write, recheck}, {:verdict, @pass}]})

      assert {:ok, %{result: %{verdict: :pass}}} = run(ctx, %{playbooks: [%{kind: "cli"}, %{kind: "macos_app", prompt: "Screen rules."}]})
      again = Enum.find(turns(), &(&1.id == "recheck_1_1"))
      assert again.prompt =~ "on the command line"
      assert again.prompt =~ "bin/symphony check --again"
      refute again.prompt =~ "The playbook's rules for the command line"

      # The app's playbook is the one whose steps run, whichever is named first.
      assert Enum.find(events("step.started"), &(&1.payload.step_id == "plan")).payload.prompt_ref == "phases.qa.playbooks.macos_app.steps.plan"
    end

    test "a brief that names the command line on a pass without the cli playbook is walked in the app", ctx do
      answers(%{"plan" => [{:write, plan_with_cli()}], "review" => [{:verdict, @pass}]})

      assert {:ok, _result} = run(ctx)
      turns = Map.new(turns(), &{&1.id, &1.prompt})
      refute turns["plan"] =~ "This pass also runs the `cli` playbook"
      assert turns["walk_2"] =~ "in the app, as a person"
    end
  end

  describe "the plan's facts of the app" do
    # TP-1687: the plan is handed the fixtures, pages, Gallery entries and element names, read from their sources.
    test "the plan's prompt lists the worktree's fixtures, the pages, the Gallery's entries and the element names, to use as given", ctx do
      fixtures = Path.join(ctx.worktree, "macos/Tests/Fixtures")

      for file <- ["director-app/home/api/v1/home.json", "director-app/home/api/v1/state.json", "facts-rail/blockers.json"] do
        File.mkdir_p!(Path.dirname(Path.join(fixtures, file)))
        File.write!(Path.join(fixtures, file), "{}")
      end

      listing = %{"entries" => [%{"id" => "button", "kind" => "component", "variations" => ["button-primary"]}]}
      Application.put_env(:symphony_elixir, @tools, Map.put(Application.fetch_env!(:symphony_elixir, @tools), "qa_gallery", {:ok, listing}))
      playbook = "Intro.\nQA names: the names.\n- `queue-row-<ticket>`: a row.\nServers the app talks to: stand-ins.\nQA does three things.\nSteps."
      answers(%{"plan" => [{:write, plan([1, 2])}], "review" => [{:verdict, @pass}]})

      assert {:ok, _run} = run(ctx, %{playbooks: [%{kind: "macos_app", prompt: playbook}]})
      plan_turn = Enum.find(turns(), &(&1.id == "plan"))

      assert plan_turn.prompt =~ "  - macos/Tests/Fixtures/director-app/home: api/v1/: home.json, state.json"
      refute plan_turn.prompt =~ "facts-rail"
      assert plan_turn.prompt =~ QaPages.listing()
      assert plan_turn.prompt =~ "gallery lists them:\n  - button (component): button-primary"
      assert plan_turn.prompt =~ "QA names: the names.\n- `queue-row-<ticket>`: a row."
      # The plan is told to use them as given, and never sent to the code or the playbook for them.
      assert plan_turn.prompt =~ "Use them as given"
      refute plan_turn.prompt =~ "searching the code"
      refute plan_turn.prompt =~ ~s(the playbook's "QA names")
      refute plan_turn.prompt =~ "the screen rules name"
    end
  end

  describe "an app with no catalog, on any platform" do
    test "is walked as any other, on its own server, and its Gallery step and an empty design check are skipped", ctx do
      app = web_app(%{launch_settings: %{}, window_sizes: nil})
      live = %{source: "live", window: %{width: 1280, height: 800}}
      journey = %{source: "the plan", text: "", steps: [%{number: 1, text: "Open it.", proof: %{by: :qa}, check_id: "c1", setting: live}]}
      answers(%{"plan" => [{:write, plan([1], %{screens: []})}], "review" => [{:verdict, @pass}]})

      playbooks = [%{kind: "web", prompt: "Read the console."}]
      assert {:ok, %{result: %{verdict: :pass}}} = run(ctx, %{app: app, journey: journey, playbooks: playbooks})
      turns = turns()
      assert Enum.map(turns, & &1.id) == ["plan", "walk_1", "review"]
      [plan, walk, _review] = Enum.map(turns, & &1.prompt)
      refute plan =~ "The live server"
      refute plan =~ "- Fixtures"
      refute plan =~ "- The Component Gallery"
      refute plan =~ "Symphony draws the Gallery from the change's app"
      assert plan =~ "Read the console."
      assert walk =~ "You drive site on web"
      refute_received {:tool, _driver, "qa_gallery", _arguments}
      outcomes = Map.new(events("step.completed"), &{&1.payload.step_id, &1.payload})
      assert %{outcome: "skipped", reason: "the app has no Component Gallery to draw"} = outcomes["gallery"]
      assert %{outcome: "skipped", reason: "no Component Gallery picture changed" <> _} = outcomes["design_check"]
    end

    defp web_app(attrs) do
      Map.merge(%{product: "site", platform: :web, adapter: "web-playwright", places: %{}, catalog?: false}, attrs)
    end

    # Every prompt of a pass whose plan has one step with a setting and one without, which is judged by sight
    # and walked again: an app opened in what its manifest declares.
    defp prompts_of_app(ctx, attrs, setting) do
      app = web_app(Map.put(attrs, :window_sizes, "`desktop` (1440×900 px), `phone` (390×844 px)"))
      [one, two] = walkthrough([1, 2])
      journey = %{source: "the plan", text: "", steps: [Map.merge(one, %{check_id: "c1", setting: setting}), two]}
      recheck = %{"recheck" => [%{"step" => 2, "do" => "Look again"}]}
      answers(%{"plan" => [{:write, plan([1, 2])}], "review" => [{:write, recheck}, {:verdict, @pass}]})
      target = %{window: setting.window, appearance: setting[:appearance]}
      playbooks = [%{kind: "web", prompt: "Read the console."}]
      assert {:ok, _result} = run(ctx, %{app: app, journey: journey, qa_target: target, playbooks: playbooks})
      prompts = Map.new(turns(), &{&1.id, &1.prompt})
      assert Enum.all?(~w(plan walk_1 walk_2 design_check review), &is_map_key(prompts, &1))
      prompts
    end

    test "is opened by its window's size alone when it declares no launch settings, and no prompt names one", ctx do
      setting = %{source: "live", window: %{name: "desktop", width: 1440, height: 900}}
      prompts = prompts_of_app(ctx, %{launch_settings: %{}}, setting)

      for id <- ~w(plan walk_1 walk_2 recheck_1_1 design_check) do
        refute prompts[id] =~ ~r/fixture|live server|`environment|with `appearance`|in its appearance|(light|dark) appearance/i, id
        assert prompts[id] =~ "- Launch settings: the app declares none. Start it without `settings`; a brief's `launch` names none.", id
        assert prompts[id] =~ "- Its window: `desktop` (1440×900 px), `phone` (390×844 px)", id
      end

      assert prompts["plan"] =~ "Setting (from the plan; use it as given): page: none named"
      assert prompts["plan"] =~ "Setting: none in the plan; work out where it starts and how to launch the app for it."
      assert prompts["walk_1"] =~ "in this step's setting, on its first page: the setting names no page"
      assert prompts["design_check"] =~ "- The QA target, for every start no check names it for: 1440×900 px (`desktop`).\n"
      assert prompts["review"] =~ "Each step of the verdict names its `environment`: `host`, the app this pass started in its sandbox."
    end

    test "is told each launch setting it declares, with its description and values, and the data it can be started on", ctx do
      settings = %{
        "environment" => %{description: "The data it opens on", values: %{"fixture" => [], "live" => []}, pattern: nil, directory: nil, effect: nil},
        "appearance" => %{description: "Light or dark", values: %{"dark" => [], "light" => []}, pattern: nil, directory: nil, effect: nil}
      }

      setting = %{source: "live", window: %{name: "desktop", width: 1440, height: 900}, appearance: "light"}
      prompts = prompts_of_app(ctx, %{launch_settings: settings}, setting)

      for id <- ~w(plan walk_1 walk_2 recheck_1_1 design_check) do
        assert prompts[id] =~
                 "the only ones `mcp__symphony__ui_start_app` takes in its `settings` and a brief's `launch` names:\n" <>
                   "  - `appearance`: Light or dark (one of `dark`, `light`)\n  - `environment`: The data it opens on (one of `fixture`, `live`)",
               id
      end

      assert prompts["plan"] =~ "- The live server: this pass runs it."
      assert prompts["plan"] =~ ~s({"kind": "server"})
      assert prompts["plan"] =~ "source: live (the live server, `environment: live`)"
      assert prompts["walk_1"] =~ "in this step's setting: on the live server"
      assert prompts["design_check"] =~ "- The QA target, for every start no check names them for: 1440×900 px (`desktop`), in light appearance.\n"
      assert prompts["review"] =~ "`live` when it ran on the live server"
    end
  end

  describe "a gallery served as a page of its own" do
    setup do
      home = Places.from_document("home", %{"description" => "The first page", "open" => %{"request" => %{}}, "proof" => %{"test_id" => "home"}})
      settings = launch_settings("fixtures", "fixtures", ~w(appearance page))
      web = %{platform: :web, adapter: "web-playwright"}
      site = Map.merge(web, %{product: "site", places: %{"home" => home}, catalog?: true, launch_settings: settings, window_sizes: nil})
      gallery = Map.merge(web, %{product: "gallery", places: %{}, catalog?: false, launch_settings: %{}, window_sizes: nil})
      setting = %{source: "live", window: %{width: 1440, height: 900}, appearance: "dark", place: %{name: "home"}}
      tools = Application.get_env(:symphony_elixir, @tools)
      Application.put_env(:symphony_elixir, @tools, Map.put(tools, "qa_open_place", {:ok, %{"opened" => %{"place" => "home"}}}))
      steps = for number <- 1..3, do: %{number: number, text: "Look at #{number}.", proof: %{by: :qa}, check_id: "c#{number}", setting: setting}
      journey = %{source: "the plan", text: "", steps: steps}
      %{attrs: %{app: site, catalog_apps: [gallery], journey: journey, playbooks: [%{kind: "web", prompt: "Read the console."}]}}
    end

    defp launches do
      receive do
        {:tool, _driver, "qa_launch_app", arguments} -> [arguments | launches()]
        {:tool, _driver, _tool, _arguments} -> launches()
      after
        0 -> []
      end
    end

    test "is started for the steps whose brief names it, in what it declares of their setting, and the site for the others", ctx do
      walk = [%{step: 1, group: "g"}, %{step: 2, group: "g", product: "gallery"}, %{step: 3, product: " gallery "}]
      recheck = %{"recheck" => [%{"step" => 2, "product" => "gallery", "do" => "Look again"}]}
      answers(%{"plan" => [{:write, plan([], %{walk: walk, screens: []})}], "review" => [{:write, recheck}, {:verdict, @pass}]})

      assert {:ok, %{result: %{verdict: :pass}}} = run(ctx, ctx.attrs)
      turns = turns()
      # Steps in two apps are never one session, whatever their group.
      assert ["walk_1", "walk_2", "walk_3"] = for(%{id: "walk_" <> _ = id} <- turns, do: id)
      launches = launches()
      in_gallery = %{"product" => "gallery", "window" => %{"width" => 1440, "height" => 900}}
      assert Enum.count(launches, &(&1 == in_gallery)) == 3
      assert Enum.all?(launches -- List.duplicate(in_gallery, 3), &(not is_map_key(&1, "product")))
      assert Enum.any?(launches, &(&1["appearance"] == "dark"))

      prompts = Map.new(turns, &{&1.id, &1.prompt})
      assert prompts["walk_1"] =~ "You drive site on web"
      assert prompts["walk_2"] =~ "You drive gallery on web"
      assert prompts["plan"] =~ "Beside site, this pass opens `gallery`"
      assert Enum.find(turns, &(&1.id == "review")).prompt =~ "Beside site, this pass opens `gallery`"
    end

    test "a brief that names an app the pass does not open is refused, naming the ones it does", ctx do
      unknown = plan([], %{walk: [%{step: 1, product: "storybook"}, %{step: 2, product: 7}, %{step: 3}]})
      recheck = %{"recheck" => [%{"step" => 2, "product" => "storybook"}]}
      answers(%{"plan" => [{:write, unknown}, {:write, plan([1, 2, 3])}], "review" => [{:write, recheck}, {:verdict, @pass}]})
      assert {:ok, %{result: %{verdict: :pass}}} = run(ctx, ctx.attrs)
      turns = turns()
      assert [_first, asked_again] = for(%{id: "plan", prompt: prompt} <- turns, do: prompt)
      assert asked_again =~ "one of site, gallery, and storybook, 7 is none of them"
      assert Enum.any?(turns, &(&1.id == "review" and &1.prompt =~ "one of site, gallery, and storybook is none of them"))
    end
  end

  test "a machine step whose error has several lines says what failed and the end of what its command printed", ctx do
    log = "the base's catalog could not be drawn (code: exit 1\nat server.js:3\n)."
    Application.put_env(:symphony_elixir, :qa_steps_test_gallery, {:error, {:qa_tool, "qa_gallery_failed", log}})
    answers(%{"plan" => [{:write, plan([1, 2])}], "review" => [{:verdict, @pass}]})
    assert {:ok, _result} = run(ctx)
    gallery = Enum.find(events("step.completed"), &(&1.payload.step_id == "gallery")).payload
    assert gallery.outcome == "failed"
    assert gallery.reason == "qa_gallery_failed: the base's catalog could not be drawn (code: exit 1 at server.js:3 )."
    assert gallery.reason_detail == "qa_gallery_failed: the base's catalog could not be drawn (code: exit 1\nat server.js:3\n)."

    tools = Application.get_env(:symphony_elixir, @tools)
    Application.put_env(:symphony_elixir, @tools, %{tools | "qa_build" => {:ok, %{"exit_status" => 1, "output" => "the build failed: exit 65\n}\n"}}})
    :ok = RunStore.clear()
    _ended = run(ctx)
    assert Enum.any?(events("step.completed"), &(&1.payload.step_id == "build" and &1.payload[:reason] =~ "the build failed: exit 65"))
  end

  describe "the Conductor's steer" do
    test "a steer waiting for the pass opens its next step's prompt, recorded as delivered there", ctx do
      path = Workflow.symphony_file_path()
      File.write!(path, File.read!(path) <> "conductor:\n  enabled: true\n  watch:\n    enabled: true\n")
      Cache.clear()
      Steer.create_table()

      Steer.queue("qa-steps-run", %{
        text: "The plan missed step 2; walk it.",
        when: "next_turn",
        trigger: "qa_step_answer",
        repo_key: "default",
        issue_id: @issue_id
      })

      answers(%{"plan" => [{:write, plan([1, 2])}], "review" => [{:verdict, @pass}]})
      assert {:ok, _run} = run(ctx)

      [first | rest] = turns()
      assert first.prompt =~ ~r/\AGuidance from the Conductor/
      assert first.prompt =~ "The plan missed step 2; walk it."
      refute Enum.any?(rest, &(&1.prompt =~ "Guidance from the Conductor"))
      assert [%{run_id: "qa-steps-run", payload: %{delivered: %{how: "next_turn"}}}] = events("conductor.steer")
    end

    # TP-1550, TP-1687: a pass the Conductor sent back to QA reads what it must do differently in the
    # plan, the design check and the review; a walk reads no Conductor instructions.
    test "the plan, design check and review read the instructions written for this pass, and a walk none", ctx do
      path = Workflow.symphony_file_path()
      File.write!(path, File.read!(path) <> "conductor:\n  enabled: true\n")
      Cache.clear()
      record_run_started("qa", "earlier-qa-run")
      instructions = %{junction: "after_qa_blocked", text: "Point the app at the stand-in server before step 2.", route: "rerun"}
      {:ok, _event} = TicketEvents.record("default", @issue_id, "conductor.instructions", instructions)
      record_run_started("qa", "qa-steps-run")

      answers(%{
        "plan" => [
          {:write,
           plan([1, 2, 3], %{
             walk: [
               %{step: 1, where: "Home", group: "home"},
               %{step: 2, where: "Home", group: "home"},
               %{step: 3, where: "Page 3"}
             ]
           })}
        ],
        "review" => [{:verdict, @pass}]
      })

      assert {:ok, _run} = run(ctx, %{journey: %{source: "the ticket", text: "", steps: walkthrough([1, 2, 3])}})

      prompts = Map.new(turns(), &{&1.id, &1.prompt})
      assert Enum.sort(Map.keys(prompts)) == ["design_check", "plan", "review", "walk_1_2", "walk_3"]

      # Every session reads each tool as its harness spells it: no marker reaches it.
      for {id, prompt} <- prompts do
        refute prompt =~ ~r/\{\{tool(_family)?:/, id
        assert prompt =~ "mcp__symphony__", id
      end

      for id <- ["plan", "design_check", "review"] do
        assert prompts[id] =~ "Advice from the Conductor", id
        assert prompts[id] =~ "Point the app at the stand-in server before step 2.", id
      end

      # A walk, alone or a group, holds its step, its brief, the launched app and the walk rules,
      # and no Conductor block.
      for id <- ["walk_1_2", "walk_3"] do
        refute prompts[id] =~ "Advice from the Conductor", id
        refute prompts[id] =~ "Point the app at the stand-in server", id
        assert prompts[id] =~ "Symphony started it for this session with `mcp__symphony__ui_start_app` (start 4242)", id
        assert prompts[id] =~ StepPrompts.prompt("macos_app", "walk") |> QaEvidence.fill_prompt(ctx.evidence) |> ToolNames.fill_markers!("claude"), id
      end

      assert prompts["walk_1_2"] =~ "Step 1: open page 1."
      assert prompts["walk_1_2"] =~ "Step 2: open page 2."
      assert prompts["walk_1_2"] =~ ~s("group": "home")
      assert prompts["walk_3"] =~ "Step 3: open page 3."
      assert prompts["walk_3"] =~ ~s("where": "Page 3")
    end

    test "instructions written for another run, or before an earlier pass, reach no step of a later pass", ctx do
      path = Workflow.symphony_file_path()
      File.write!(path, File.read!(path) <> "conductor:\n  enabled: true\n")
      Cache.clear()
      record_run_started("implementation", "coding-run")
      {:ok, _event} = TicketEvents.record("default", @issue_id, "conductor.instructions", %{junction: "after_coding", text: "Judge the diff for Code Review."})
      record_run_started("code_review", "review-run")
      record_run_started("qa", "earlier-qa-run")
      {:ok, _event} = TicketEvents.record("default", @issue_id, "conductor.instructions", %{junction: "after_qa_fail", text: "Known trap: retry the fix."})
      record_run_started("rework", "rework-run")
      record_run_started("qa", "qa-steps-run")

      answers(%{"plan" => [{:write, plan([1, 2])}], "review" => [{:verdict, @pass}]})
      assert {:ok, _run} = run(ctx)

      prompts = turns()
      assert Enum.map(prompts, & &1.id) == ["plan", "walk_1", "walk_2", "design_check", "review"]

      for %{id: id, prompt: prompt} <- prompts do
        refute prompt =~ "Advice from the Conductor", id
        refute prompt =~ "Judge the diff for Code Review.", id
        refute prompt =~ "Known trap", id
      end
    end
  end

  defp record_run_started(kind, run_id) do
    {:ok, _event} = TicketEvents.record("default", @issue_id, "run.started", %{run_id: run_id, run_kind: kind}, run_id: run_id)
  end

  describe "the messages written to the ticket" do
    # TP-1502: a stepped QA pass is a run like any other, so the person's messages open its prompts.
    test "each step's prompt opens with the messages no run read yet, and they are marked read by the pass", ctx do
      {:ok, first} = SymphonyElixir.Messages.send_message("default", @issue_id, "Walk the empty state first.")
      {:ok, second} = SymphonyElixir.Messages.send_message("default", @issue_id, "Then the export.")

      answers(%{"plan" => [{:write, plan([1, 2])}], "review" => [{:verdict, @pass}]})
      assert {:ok, _run} = run(ctx)

      [first_turn | _rest] = turns()
      assert first_turn.prompt =~ ~r/\A## Messages from the person.*Walk the empty state first\..*Then the export\./s

      reads = Enum.map(events("message.read"), &{&1.payload.message_id, &1.payload.run_id})
      assert Enum.sort(reads) == Enum.sort([{first.id, "qa-steps-run"}, {second.id, "qa-steps-run"}])
    end

    # A message written while the pass works is not injected into its later steps or retries.
    test "a message written during a step waits for the next run", ctx do
      started = DateTime.add(DateTime.utc_now(), -60)
      run_started = %{run_id: "qa-steps-run", run_kind: "qa", run_number: 1, state: "QA"}
      {:ok, _event} = SymphonyElixir.TicketEvents.record("default", @issue_id, "run.started", run_started, run_id: "qa-steps-run", at: started)

      answers(%{"plan" => [{:send_message, "Also check the footer.", {:write, plan([1, 2])}}], "review" => [{:verdict, @pass}]})
      assert {:ok, _run} = run(ctx)

      assert [_first, _second | _rest] = turns()
      refute Enum.any?(turns(), &(&1.prompt =~ "Also check the footer."))
      assert events("message.read") == []
      assert [%{type: "message.sent"}] = events("message.sent")
    end
  end

  describe "a groomed ticket" do
    test "a walk turn is given the check it walks, by its id", ctx do
      checks = for {number, id} <- [{1, "c1"}, {2, "c4"}], do: %{number: number, text: "[#{id}] Page #{number} opens.", proof: %{by: :qa}, check_id: id}
      answers(%{"plan" => [{:write, plan([1, 2])}], "review" => [{:verdict, @pass}]})

      assert {:ok, _run} = run(ctx, %{journey: %{source: "the QA checks of the ticket's plan", text: "1. [c1]", steps: checks, groomed: true}})

      walk_2 = Enum.find(turns(), &(&1.id == "walk_2"))
      assert walk_2.prompt =~ "The check you walk (check c4 of the ticket's plan):"
      assert walk_2.prompt =~ "[c4] Page 2 opens."
      refute walk_2.prompt =~ "`## User walkthrough`"
    end
  end

  describe "grouped walks" do
    defp group_plan(groups) do
      walk =
        for {number, group} <- groups do
          Map.merge(%{step: number, where: "Settings", do: "Look at row #{number}", expect: "Row #{number} shows", screenshots: ["row-#{number}"]}, if(group, do: %{group: group}, else: %{}))
        end

      plan([], %{walk: walk})
    end

    defp result(step, status, extra \\ %{}) do
      why = if status == "pass", do: %{}, else: %{why: "Row #{step} is missing"}

      %{step: step, status: status, expected: "Row #{step} shows", actual: "Row #{step} #{status}", details: "fixture: settings", evidence: ["row-#{step}.png"]}
      |> Map.merge(why)
      |> Map.merge(extra)
    end

    defp walk_ids, do: for(%{id: "walk_" <> _ = id} <- turns(), do: id)

    defp journey(numbers), do: %{journey: %{source: "the ticket", text: "1.", steps: walkthrough(numbers)}}

    test "walks the checks the plan groups in one session, and a check outside any group in its own, each with its own result", ctx do
      # Three briefs that each carry what earlier passes ruled reach the session whole.
      briefs = update_in(group_plan([{1, "settings"}, {2, "settings"}, {3, "settings"}, {4, nil}]), [:walk, Access.all()], &Map.put(&1, :earlier, String.duplicate("Ruled. ", 600)))

      answers(%{
        "plan" => [{:write, briefs}],
        "walk_1_2_3" => [{:writes, "row-1.png", {:write, %{results: [result(1, "pass"), result(2, "fail"), result(3, "pass")]}}}],
        "walk_4" => [{:write, FakeAgent.pass_answer()}],
        "review" => [{:verdict, @pass}]
      })

      assert {:ok, %{result: %{verdict: :pass}}} = run(ctx, Map.put(journey([1, 2, 3, 4]), :earlier_passes, "The last verdict: fail."))
      turns = turns()
      assert Enum.map(turns, & &1.id) == ["plan", "walk_1_2_3", "walk_4", "design_check", "review"]

      group = Enum.find(turns, &(&1.id == "walk_1_2_3"))
      assert group.prompt =~ "You walk 3 walkthrough steps in this one session (steps 1, 2, 3)"
      for number <- 1..3, do: assert(group.prompt =~ "Step #{number}: open page #{number}.")
      refute group.prompt =~ "Step 4: open page 4."
      assert group.prompt =~ ~s("expect": "Row 3 shows")
      assert group.prompt =~ "Your brief's `earlier`, when it has one"
      assert group.prompt =~ "Answer with `results`: one object per step above"
      assert group.prompt =~ "`results` (list)"
      assert group.session[:run_profile].model == "claude-small"
      refute Keyword.has_key?(group.turn, :resume_session_id)

      single = Enum.find(turns, &(&1.id == "walk_4"))
      assert single.prompt =~ "Step 4: open page 4."
      refute single.prompt =~ "in this one session"

      completed = Map.new(events("step.completed"), &{&1.payload.step_id, &1.payload})

      assert completed["walk_1_2_3"].results == [
               %{step: 1, status: "pass", expected: "Row 1 shows", actual: "Row 1 pass"},
               %{step: 2, status: "fail", expected: "Row 2 shows", actual: "Row 2 fail", why: "Row 2 is missing"},
               %{step: 3, status: "pass", expected: "Row 3 shows", actual: "Row 3 pass"}
             ]

      refute Map.has_key?(completed["walk_1_2_3"], :result)
      assert completed["walk_4"].result.status == "pass"
      assert Map.new(events("step.started"), &{&1.payload.step_id, &1.payload.title})["walk_1_2_3"] == "Walk a step 1, 2, 3"

      # The review reads one answer per check, the failed one apart from the two that passed.
      review = List.last(turns)
      assert review.prompt =~ "`walk_1_2_3` (walkthrough step 1): {"
      assert review.prompt =~ "`walk_1_2_3` (walkthrough step 3): {"
      assert review.prompt =~ ~s("actual":"Row 2 fail")
      assert review.prompt =~ "- `walk_1_2_3` (Walk a step 1, 2, 3): passed: walkthrough step 1: pass; walkthrough step 2: fail; walkthrough step 3: pass"

      # The evidence step reads each check's evidence.
      assert review.prompt =~ "(Attach the evidence): passed: Named as evidence but not written:\n- row-2.png\n- row-3.png\n"
    end

    test "the review reads what is missing first, no picture drawn only to compare, and how much of a long list is left out", ctx do
      drawn = for number <- 1..60, do: "catalog-button-#{number}-dark.png"
      looks = for number <- 1..99, do: "look-of-the-queue-#{number}.png"
      written = {:write, %{results: [result(1, "pass", %{evidence: ["gone.png", "catalog-button-7-dark.png"]}), result(2, "pass")]}}

      answers(%{
        "plan" => [{:write, group_plan([{1, "a"}, {2, "a"}])}],
        "walk_1_2" => [Enum.reduce(drawn ++ looks, written, &{:writes, &1, &2})],
        "review" => [{:verdict, @pass}]
      })

      assert {:ok, _result} = run(ctx, journey([1, 2]))
      [_before, told] = String.split(List.last(turns()).prompt, "(Attach the evidence): passed: ")

      assert told =~
               ~r/\ANamed as evidence but not written:\n- gone.png\n(- [a-z]+(-\d)?.png\n)*Evidence under [^\n]* \(101 files, and 59 of the Gallery's drawn only to compare\):\n- catalog-button-7-dark.png\n/

      refute told =~ "catalog-button-8-dark.png"
      assert told =~ ~r/\n… \d+ characters left out …\n/
      assert told =~ "- look-of-the-queue-99.png\n"
    end

    test "a file the ticket has is never told as not written, wherever it was kept from", ctx do
      answers(%{
        "plan" => [{:write, group_plan([{1, "a"}, {2, "a"}])}],
        "walk_1_2" => [{:write, %{results: [result(1, "pass", %{evidence: ["/tmp/kept-notes.md", "kept-app.log"]}), result(2, "pass", %{evidence: ["gone.png"]})]}}],
        "review" => [{:verdict, @pass}]
      })

      assert {:ok, _result} = run(ctx, journey([1, 2]))
      prompt = List.last(turns()).prompt
      [_before, told] = String.split(prompt, "Named as evidence but not written:\n")
      assert String.starts_with?(told, "- gone.png\n")
      refute prompt =~ "- /tmp/kept-notes.md" or prompt =~ "- kept-app.log"
    end

    test "a group walks where its first step falls, and a cli brief is never walked with an app brief", ctx do
      answers(%{
        "plan" => [{:write, group_plan([{1, "a"}, {2, nil}, {3, "a"}])}],
        "walk_1_3" => [{:write, %{results: [result(1, "pass"), result(3, "pass")]}}],
        "review" => [{:verdict, @pass}]
      })

      assert {:ok, _result} = run(ctx, journey([1, 2, 3]))
      assert walk_ids() == ["walk_1_3", "walk_2"]

      both = [%{kind: "cli", prompt: "CLI rules."}, %{kind: "macos_app", prompt: "Screen rules."}]

      walk = [
        %{step: 1, surface: "app", group: 7},
        %{step: 2, surface: "cli", group: "7", do: ["bin/symphony check"]},
        %{step: 3, surface: "cli", group: " 7 "}
      ]

      answers(%{
        "plan" => [{:write, plan([], %{walk: walk})}],
        "walk_2_3" => [{:write, %{results: [result(2, "pass"), result(3, "pass")]}}],
        "review" => [{:verdict, @pass}]
      })

      assert {:ok, _result} = run(ctx, Map.put(journey([1, 2, 3]), :playbooks, both))
      walks = for %{id: "walk_" <> _} = turn <- turns(), into: %{}, do: {turn.id, turn.prompt}
      assert Map.keys(walks) |> Enum.sort() == ["walk_1", "walk_2_3"]
      assert walks["walk_2_3"] =~ "on the command line"
      assert walks["walk_2_3"] =~ "CLI rules."

      # A blank group is no group.
      blank = plan([], %{walk: [%{step: 1, group: " "}, %{step: 2, group: " "}]})
      answers(%{"plan" => [{:write, blank}], "review" => [{:verdict, @pass}]})
      assert {:ok, _result} = run(ctx)
      assert walk_ids() == ["walk_1", "walk_2"]
    end

    test "a check the group's answer misses is asked once more, then counts as not judged, never as passed", ctx do
      partial = %{results: [result(1, "pass"), result(2, "great"), result(1, "fail"), %{status: "pass"}, "not a result"]}

      answers(%{
        "plan" => [{:write, group_plan([{1, "g"}, {2, "g"}, {3, "g"}])}],
        "walk_1_2_3" => [{:write, partial}],
        "review" => [{:verdict, @pass}]
      })

      assert {:ok, _result} = run(ctx, journey([1, 2, 3]))
      turns = turns()
      [first, second] = Enum.filter(turns, &(&1.id == "walk_1_2_3"))
      refute first.prompt =~ "Your last answer was refused"
      assert second.prompt =~ "Your last answer was refused: `results` has no result with a `status` of pass, fail, blocked, unprovable, plan_mismatch for walkthrough step 2, 3"

      completed = Enum.find(events("step.completed"), &(&1.payload.step_id == "walk_1_2_3")).payload
      assert completed.outcome == "passed"

      assert [%{step: 1, status: "pass"}, %{step: 2, status: "blocked", actual: not_judged}, %{step: 3, status: "blocked"}] =
               completed.results

      assert not_judged =~ "not judged"

      review = List.last(turns)
      assert review.prompt =~ "walkthrough step 1: pass; walkthrough step 2: blocked; walkthrough step 3: blocked"

      # An answer with no results list is refused twice and fails the step: none of its checks passed.
      answers(%{
        "plan" => [{:write, group_plan([{1, "g"}, {2, "g"}])}],
        "walk_1_2" => [{:write, FakeAgent.pass_answer()}],
        "review" => [{:verdict, @pass}]
      })

      :ok = RunStore.clear()
      assert {:ok, _result} = run(ctx)
      assert [%{payload: %{outcome: "failed", reason: reason}}] = Enum.filter(events("step.completed"), &(&1.payload.step_id == "walk_1_2"))
      assert reason =~ "`results` (list)"
    end

    test "an evidence entry that names no file is told to the agent in its session, with what else its answer misses, then taken as it is", ctx do
      captioned = "row-1.png (c1 the first row)"
      object = %{"path" => "row-2.png"}
      Application.put_env(:symphony_elixir, :qa_steps_test_unnamed, [captioned, object])
      asked = "each `evidence` entry is one path of a file in #{ctx.evidence}/, nothing after it; what a picture shows goes in `details`"
      wrong = %{results: [result(1, "pass", %{evidence: [captioned, "https://ci/7"]}), result(2, "fail", %{why: nil, evidence: [object]})]}

      answers(%{
        "plan" => [{:write, group_plan([{1, "g"}, {2, "g"}])}],
        "walk_1_2" => [{:write, wrong}, {:write, %{results: [result(1, "pass"), result(2, "fail")]}}],
        "review" => [{:verdict, @pass}]
      })

      assert {:ok, _result} = run(ctx, journey([1, 2]))
      [_first, second] = Enum.filter(turns(), &(&1.id == "walk_1_2"))
      assert second.prompt =~ "has no `why`: "
      assert second.prompt =~ ~s(; and `#{captioned}`, `{"path":"row-2.png"}` in `evidence` names no file: #{asked}. The file is as you left it)
      assert Keyword.has_key?(second.turn, :resume_session_id)

      # A step walked alone, whose second answer names none either: its status is the judgement, and the result is kept.
      answers(%{
        "plan" => [{:write, group_plan([{1, nil}])}],
        "walk_1" => [{:write, %{FakeAgent.pass_answer() | evidence: [captioned]}}],
        "review" => [{:verdict, @pass}]
      })

      :ok = RunStore.clear()
      assert {:ok, _result} = run(ctx, journey([1]))
      assert [_first, second] = Enum.filter(turns(), &(&1.id == "walk_1"))
      assert second.prompt =~ "Your last answer was refused: `#{captioned}` in `evidence` names no file: #{asked}."
      assert Enum.find(events("step.completed"), &(&1.payload.step_id == "walk_1")).payload.result.status == "pass"
    end

    test "a result that is not a pass and does not say why is asked once more, then taken as it is", ctx do
      unexplained = %{results: [result(1, "pass"), result(2, "fail", %{why: " "}), result(3, "blocked") |> Map.delete(:why)]}
      explained = %{results: [result(1, "pass"), result(2, "fail"), result(3, "blocked")]}

      answers(%{
        "plan" => [{:write, group_plan([{1, "g"}, {2, "g"}, {3, "g"}])}],
        "walk_1_2_3" => [{:write, unexplained}, {:write, explained}],
        "review" => [{:verdict, @pass}]
      })

      assert {:ok, _result} = run(ctx, journey([1, 2, 3]))
      [_first, second] = Enum.filter(turns(), &(&1.id == "walk_1_2_3"))
      assert second.prompt =~ "Your last answer was refused: the result of walkthrough step 2, 3 is not a pass and has no `why`"

      completed = Enum.find(events("step.completed"), &(&1.payload.step_id == "walk_1_2_3")).payload
      assert [%{step: 1, status: "pass"} = passed, %{step: 2, status: "fail", why: "Row 2 is missing"}, %{step: 3, why: "Row 3 is missing"}] = completed.results
      refute Map.has_key?(passed, :why)

      # Still without it the second time: the status is the judgement, and the result is kept.
      answers(%{
        "plan" => [{:write, group_plan([{1, "g"}, {2, "g"}])}],
        "walk_1_2" => [{:write, %{results: [result(1, "pass"), result(2, "fail", %{why: nil})]}}],
        "review" => [{:verdict, @pass}]
      })

      :ok = RunStore.clear()
      assert {:ok, _result} = run(ctx)
      assert [_first, _second] = Enum.filter(turns(), &(&1.id == "walk_1_2"))
      completed = Enum.find(events("step.completed"), &(&1.payload.step_id == "walk_1_2")).payload
      assert [%{status: "pass"}, %{step: 2, status: "fail", actual: "Row 2 fail"} = kept] = completed.results
      refute Map.has_key?(kept, :why)
    end

    test "a pass shaped like TP-1575 (10 walked steps, most on one Settings page) starts fewer walk sessions with grouping than without", ctx do
      steps = walkthrough(Enum.to_list(1..10))
      journey = %{source: "the ticket", text: "1.", steps: steps}

      # Before: every walked step is a fresh session.
      answers(%{"plan" => [{:write, group_plan(for n <- 1..10, do: {n, nil})}], "review" => [{:verdict, @pass}]})
      assert {:ok, _result} = run(ctx, %{journey: journey})
      before = walk_ids()
      assert length(before) == 10

      # After: the seven checks on the Settings page in one state, the two that need the small window,
      # and the one that needs a fresh app start on its own.
      groups = for(n <- 1..7, do: {n, "settings"}) ++ [{8, nil}, {9, "small-window"}, {10, "small-window"}]

      answers(%{
        "plan" => [{:write, group_plan(groups)}],
        "walk_1_2_3_4_5_6_7" => [{:write, %{results: for(n <- 1..7, do: result(n, "pass"))}}],
        "walk_9_10" => [{:write, %{results: [result(9, "pass"), result(10, "pass")]}}],
        "review" => [{:verdict, @pass}]
      })

      :ok = RunStore.clear()
      assert {:ok, _result} = run(ctx, %{journey: journey})
      grouped = walk_ids()
      assert grouped == ["walk_1_2_3_4_5_6_7", "walk_8", "walk_9_10"]
      assert {length(before), length(grouped)} == {10, 3}

      # Every check keeps its own result.
      judged = for %{payload: %{step_id: "walk_" <> _} = payload} <- events("step.completed"), result <- Map.get(payload, :results, [Map.get(payload, :result)]), do: result.status
      assert length(judged) == 10
    end

    test "the review's rechecks that share a group run in one session, each with its own result; one alone runs in its own", ctx do
      recheck = %{
        recheck: [
          %{step: 1, where: "Settings", group: "s"},
          %{step: 2, where: "Settings", group: "s"},
          %{step: 3, where: "The menu"},
          %{step: 9, where: "Not walked", group: "s"}
        ]
      }

      answers(%{
        "plan" => [{:write, plan([1, 2, 3])}],
        "review" => [{:write, recheck}, {:verdict, @pass}],
        "recheck_1_1" => [{:write, %{results: [result(1, "pass"), result(2, "fail")]}}]
      })

      assert {:ok, %{result: %{verdict: :pass}}} = run(ctx, journey([1, 2, 3]))
      rechecks = for %{id: "recheck_" <> _} = turn <- turns(), do: turn
      assert Enum.map(rechecks, & &1.id) == ["recheck_1_1", "recheck_1_2", "recheck_1_3"]
      [together, alone, not_walked] = rechecks
      assert together.prompt =~ "You walk 2 walkthrough steps in this one session (steps 1, 2)"
      refute alone.prompt =~ "in this one session"
      assert alone.prompt =~ "The menu"
      assert not_walked.prompt =~ "Not walked"

      completed = Map.new(events("step.completed"), &{&1.payload.step_id, &1.payload})
      assert [%{step: 1, status: "pass"}, %{step: 2, status: "fail"}] = completed["recheck_1_1"].results
      assert completed["recheck_1_2"].result.status == "pass"
    end

    test "a recheck counts its sessions: four groups are refused, four briefs in two sessions are taken", ctx do
      four = %{recheck: for(n <- 1..4, do: %{step: n, group: "g#{n}"})}
      two = %{recheck: [%{step: 1, group: "a"}, %{step: 2, group: "a"}, %{step: 3, group: "a"}, %{step: 4}]}

      answers(%{
        "plan" => [{:write, plan([1, 2, 3, 4])}],
        "review" => [{:write, four}, {:write, two}, {:verdict, @pass}],
        "recheck_1_1" => [{:write, %{results: [result(1, "pass"), result(2, "pass"), result(3, "pass")]}}]
      })

      assert {:ok, %{result: %{verdict: :pass}}} = run(ctx, journey([1, 2, 3, 4]))
      ids = Enum.map(turns(), & &1.id)
      assert Enum.at(ids, Enum.find_index(ids, &(&1 == "review")) + 1) == "review"
      assert Enum.filter(ids, &String.starts_with?(&1, "recheck_")) == ["recheck_1_1", "recheck_1_2"]
    end

    test "the plan is told to group the checks that share a screen or app state, and to keep apart those that need another", ctx do
      prompt = StepPrompts.prompt("macos_app", "plan")
      assert prompt =~ "Give the same `group` to the briefs that sit on the same screen or need the same app state"
      assert prompt =~ "Keep in its own step (no `group`) any brief that needs a different state, a different window\n  size or a fresh app start"
      refute prompt =~ "separate agent turn"

      answers(%{"plan" => [{:write, plan([1, 2])}], "review" => [{:verdict, @pass}]})
      assert {:ok, _result} = run(ctx)
      assert hd(turns()).prompt =~ "Give the same `group` to the briefs"
    end
  end

  describe "the review" do
    test "may ask for a recheck: the launch again, a fresh walk per brief, the quit and evidence, then the review again", ctx do
      recheck = %{recheck: [%{step: 2, where: "Page 2, scrolled", do: "Scroll", expect: "Row 9 shows"}]}
      answers(%{"plan" => [{:write, plan([1, 2])}], "review" => [{:write, recheck}, {:verdict, @pass}]})

      assert {:ok, %{result: %{verdict: :pass}}} = run(ctx)
      ids = Enum.map(turns(), & &1.id)
      assert Enum.take(ids, -3) == ["review", "recheck_1_1", "review"]

      completed = Enum.map(events("step.completed"), & &1.payload.step_id)
      assert Enum.take(completed, -6) == ["review", "launch", "recheck_1_1", "quit", "attach", "review"]
      assert events("note") == []

      assert [%{payload: %{recheck: [%{title: "Step 2: Page 2, scrolled", do: ["Scroll"], expect: "Row 9 shows"}]}}] =
               Enum.filter(events("step.completed"), &Map.has_key?(&1.payload, :recheck))

      assert %{result: %{status: "pass"}} = events("step.completed") |> Enum.find(&(&1.payload.step_id == "recheck_1_1")) |> Map.fetch!(:payload)
    end

    test "a recheck turn walks its own brief and the walkthrough step it names", ctx do
      recheck = %{recheck: [%{step: "2", where: "Page 2, scrolled"}, %{where: "The menu"}]}
      answers(%{"plan" => [{:write, plan([1, 2])}], "review" => [{:write, recheck}, {:verdict, @pass}]})

      assert {:ok, _result} = run(ctx)
      [first, second] = Enum.filter(turns(), &String.starts_with?(&1.id, "recheck_"))
      assert first.prompt =~ "Page 2, scrolled"
      assert first.prompt =~ "Step 2: open page 2."
      assert second.prompt =~ "The menu"
      refute second.prompt =~ "The walkthrough step you walk"
    end

    test "is inconclusive past two rounds of recheck", ctx do
      answers(%{"plan" => [{:write, plan([1, 2])}], "review" => [{:write, %{recheck: [%{step: 1}]}}]})

      assert {:ok, %{result: %{verdict: :inconclusive, reason: reason}}} = run(ctx)
      assert reason =~ "after its 2 rounds of recheck"
      assert Enum.count(turns(), &(&1.id == "review")) == 3
    end

    test "a recheck the list cannot run, or a malformed one, is refused and asked again", ctx do
      answers(%{"review" => [{:write, %{recheck: [%{step: 1}]}}, {:verdict, @pass}]})
      assert {:ok, %{result: %{verdict: :pass}}} = run(ctx, %{}, [], [review()])
      [_first, second] = turns()
      assert second.prompt =~ "has no `repeat: walkthrough` step to recheck with"

      answers(%{"plan" => [{:write, plan([1, 2])}], "review" => [{:write, %{recheck: [1, 2, 3, 4]}}, {:verdict, @pass}]})
      assert {:ok, %{result: %{verdict: :pass}}} = run(ctx)
      assert List.last(turns()).prompt =~ "`recheck` must be a list of one to 12 briefs, each an object, in at most 3 sessions"
    end

    test "takes a verdict written to the answer file, and refuses one that does not read", ctx do
      answers(%{"review" => [{:raw, "not json"}, {:write, %{verdict: "maybe"}}]})
      assert {:error, {:malformed_qa_response, :no_verdict_object}, _tokens} = run(ctx, %{}, [], [review()])
      [first, second] = turns()
      assert first.prompt =~ "Write a recheck, or the verdict when `mcp__symphony__qa_verdict` is not available, to `"
      assert second.prompt =~ "the answer file does not hold a JSON object"

      answers(%{"review" => [{:write, %{verdict: "maybe"}}, {:write, @pass}]})
      assert {:ok, %{result: %{verdict: :pass}}} = run(ctx, %{}, [], [review()])
      assert List.last(turns()).prompt =~ "the verdict in the answer file was refused: `verdict` must be one of pass, fail or blocked."

      answers(%{"review" => [:nothing]})
      assert {:error, {:malformed_qa_response, :no_verdict_object}, _tokens} = run(ctx, %{}, [], [review()])
      assert List.last(turns()).prompt =~ "no verdict was recorded with the verdict tool, and no answer was written to"
    end
  end

  describe "agent steps" do
    test "a judged answer with an unknown status is refused, and a step that answers nothing twice fails on to the next", ctx do
      answers(%{
        "look" => [{:write, %{FakeAgent.pass_answer() | status: "great"}}, :nothing],
        "review" => [{:verdict, @pass}]
      })

      steps = [orchestrated("look", %{"answer" => %{"status" => "string"}}), review()]
      assert {:ok, %{result: %{verdict: :pass}}} = run(ctx, %{}, [], steps)

      [first, second, review_turn] = turns()
      assert {first.id, second.id} == {"look", "look"}
      assert second.prompt =~ "`status` must be one of pass, fail, blocked, unprovable, plan_mismatch"
      assert review_turn.prompt =~ "- `look` (look): failed: `status` must be one of pass"

      assert [%{payload: %{outcome: "failed", returns_to: "review", reason: reason}}, _review] = events("step.completed")
      assert reason =~ "gave no answer Symphony takes: `status` must be one of pass"
      assert events("note") == []
    end

    test "a refused answer is still in its file for the agent to correct, and one it leaves as it is stays its answer", ctx do
      captioned = "row-1.png (c1 the first row)"
      Application.put_env(:symphony_elixir, :qa_steps_test_unnamed, [captioned])
      refused = %{FakeAgent.pass_answer() | evidence: [captioned]}
      steps = [orchestrated("look", %{"answer" => %{"status" => "string"}}), review()]

      answers(%{"look" => [{:write, refused}, {:reads_back, {:write, FakeAgent.pass_answer()}}], "review" => [{:verdict, @pass}]})
      assert {:ok, _result} = run(ctx, %{}, [], steps)
      assert_received {:read_back, "look", {:ok, text}}
      assert text == Jason.encode!(refused)

      # A second turn that writes nothing leaves the first's answer, which is taken as it is and not lost.
      :ok = RunStore.clear()
      answers(%{"look" => [{:write, refused}, :nothing], "review" => [{:verdict, @pass}]})
      assert {:ok, _result} = run(ctx, %{}, [], steps)
      assert [%{payload: %{step_id: "look", outcome: "passed", result: %{status: "pass"}}}, _review] = events("step.completed")
    end

    test "an answer an earlier start of the step left is not taken for this one's", ctx do
      File.write!(Path.join(ctx.tmp_dir, "symphony-step-answer-look.json"), Jason.encode!(FakeAgent.pass_answer()))
      answers(%{"look" => [{:reads_back, :nothing}], "review" => [{:verdict, @pass}]})
      steps = [orchestrated("look", %{"answer" => %{"status" => "string"}}), review()]
      assert {:ok, _result} = run(ctx, %{}, [], steps)
      assert_received {:read_back, "look", {:error, :enoent}}
      assert [%{payload: %{step_id: "look", outcome: "failed", reason: reason}}, _review] = events("step.completed")
      assert reason =~ "no answer was written to"
    end

    test "a verdict with no summary puts none on the review's step", ctx do
      answers(%{"review" => [{:verdict, Map.delete(@pass, "summary")}]})
      assert {:ok, %{result: %{verdict: :pass}}} = run(ctx, %{}, [], [review()])
      assert [%{payload: payload}] = events("step.completed")
      refute Map.has_key?(payload, :verdict_summary)
    end

    test "a step that could not judge answers blocked: the pass goes on and the review sees it, never as a pass", ctx do
      blocked = %{status: "blocked", expected: "Rows show", actual: "The page showed only its empty state; nothing was judged", why: "The page was empty"}
      answers(%{"look" => [{:write, blocked}], "review" => [{:verdict, @pass}]})

      steps = [orchestrated("look", %{"answer" => %{"status" => "string"}}), review()]
      assert {:ok, %{result: %{verdict: :pass}}} = run(ctx, %{}, [], steps)

      [look, review_turn] = turns()
      assert look.prompt =~ "`pass` only when every check in its brief was actually seen and judged"
      assert review_turn.prompt =~ "- `look` (look): passed"
      assert review_turn.prompt =~ "empty state; nothing was judged"
      assert review_turn.prompt =~ ~s("status":"blocked")

      assert [%{payload: %{outcome: "passed", result: %{status: "blocked", actual: "The page showed only" <> _}}}, _review] = events("step.completed")
    end

    test "a failed agent step with an on_fail goes there", ctx do
      answers(%{"look" => [:nothing], "review" => [{:verdict, @pass}]})
      steps = [orchestrated("look", %{"answer" => %{"x" => "string"}, "on_fail" => "review"}), orchestrated("skipped_over"), review()]

      assert {:ok, %{result: %{verdict: :pass}}} = run(ctx, %{}, [], steps)
      assert Enum.map(turns(), & &1.id) == ["look", "look", "review"]
    end

    test "a delegated step ends with the step's end its agent records", ctx do
      answers(%{"work" => [:nothing, {:record, "passed"}], "review" => [{:verdict, @pass}]})
      steps = [%{"id" => "work", "mode" => "delegated"}, review()]

      assert {:ok, %{result: %{verdict: :pass}}} = run(ctx, %{}, [], steps)
      [_first, second, _review] = turns()
      assert second.prompt =~ "Reminder: the last turn ended without recording `step.completed`"

      answers(%{"work" => [{:record, "failed"}], "review" => [{:verdict, @pass}]})
      :ok = RunStore.clear()
      assert {:ok, _result} = run(ctx, %{}, [], steps)
    end

    test "steps of one session continue it, a fresh one starts its own, and steps with none share the pass's", ctx do
      answers(%{"review" => [{:verdict, @pass}]})

      steps = [
        orchestrated("one"),
        orchestrated("two"),
        orchestrated("alone", %{"session" => "fresh"}),
        orchestrated("named", %{"session" => "lead"}),
        review()
      ]

      answers(%{
        "one" => [{:raw, "{}"}],
        "two" => [{:raw, "{}"}],
        "alone" => [{:raw, "{}"}],
        "named" => [{:raw, "{}"}],
        "review" => [{:verdict, @pass}]
      })

      assert {:ok, _result} = run(ctx, %{}, [], steps)
      resumes = Map.new(turns(), &{&1.id, &1.turn[:resume_session_id]})
      assert resumes["one"] == nil
      assert resumes["two"] == "session-one"
      assert resumes["alone"] == nil
      assert resumes["named"] == nil
      assert resumes["review"] == "session-two"
    end

    test "a run on a fallback provider keeps its model, and says so on the step's start", ctx do
      answers(%{"look" => [{:raw, "{}"}], "review" => [{:verdict, @pass}]})
      profile = %Run{kind: :qa, harness: "claude", command: "claude", provider: "openrouter", model: "fallback-model", fallback: 0}

      assert {:ok, _result} = run(ctx, %{run_profile: profile}, [], [orchestrated("look", %{"model" => "claude-big", "effort" => "low"}), review()])
      [look | _rest] = turns()
      assert look.session[:run_profile].model == "fallback-model"
      assert look.session[:run_profile].effort == "low"

      assert [%{payload: %{model: "fallback-model", model_ignored: "claude-big", model_ignored_reason: "the run started on a fallback provider"}}, _review] =
               events("step.started")
    end

    test "a step that names its own model runs on it", ctx do
      answers(%{"look" => [{:raw, "{}"}], "review" => [{:verdict, @pass}]})
      profile = %Run{kind: :qa, harness: "claude", command: "claude", provider: "anthropic", model: "claude-big"}

      assert {:ok, _result} = run(ctx, %{run_profile: profile}, [], [orchestrated("look", %{"model" => "claude-other"}), review()])
      [look | _rest] = turns()
      assert look.session[:run_profile].model == "claude-other"
    end

    test "a pass with no run profile runs on the settings' own", ctx do
      answers(%{"review" => [{:verdict, @pass}]})
      assert {:ok, _result} = run(ctx, %{run_profile: nil}, [], [orchestrated("look", %{"model" => "x"}), review()])
    end

    test "a turn that fails ends the pass with the error, and one that cannot start too", ctx do
      answers(%{"look" => [{:error, :port_exit}]})
      assert {:error, {:qa_agent_failed, :port_exit}, _tokens} = run(ctx, %{}, [], [orchestrated("look"), review()])
      assert [%{payload: %{outcome: "failed", returns_to: "end"}}] = events("step.completed")

      defmodule NoStart do
        def start_session(_worktree, _opts), do: {:error, :no_cli}
      end

      {result, _log} =
        with_log(fn ->
          Steps.run(NoStart, job(), ctx.worktree, Config.settings!(), [review()],
            qa_tmp_dir: ctx.tmp_dir,
            qa_evidence_folder: ctx.evidence,
            qa_driver_module: FakeDriver,
            qa_tools: UiTools.tool_names(),
            qa_pass_services: StorePassServices,
            qa_step_runner: fn _command, _env, _timeout -> {:ok, {"", 0}} end
          )
        end)

      assert {:error, {:qa_agent_failed, :no_cli}, _tokens} = result
    end

    test "the token limit stops the pass, and a verdict given before it stands", ctx do
      usage = %{event: :token_count, payload: %{method: "token_count", usage: %{"input_tokens" => 900, "output_tokens" => 200, "total_tokens" => 1_100}}}
      answers(%{"look" => [{:messages, [usage], {:raw, "{}"}}]})

      limited = run(ctx, %{token_limit: 1_000}, [], [orchestrated("look"), review()])
      assert {:error, {:qa_token_limit, 1_100, 1_000}, %{total_tokens: 1_100}} = limited

      answers(%{"review" => [{:then_messages, {:verdict, @pass}, [usage]}]})
      given = run(ctx, %{token_limit: 1_000}, [], [review()])
      assert {:ok, %{result: %{verdict: :pass}, tokens: %{total_tokens: 1_100}}} = given

      answers(%{"review" => [{:messages, [usage], {:verdict, @pass}}]})
      forwarded = self()

      assert {:ok, %{result: %{verdict: :pass}}} =
               run(ctx, %{token_limit: 2_000}, [on_message: &send(forwarded, {:forwarded, &1})], [review()])

      assert_received {:forwarded, _message}
    end
  end

  describe "the walk" do
    test "stops at the verdict, and reads a brief's step number however it is written", ctx do
      plan = plan([1, 2], %{walk: [%{step: "1"}, %{step: 2}, %{step: "two"}, "not a brief"]})
      answers(%{"plan" => [{:write, plan}], "review" => [{:verdict, @pass}]})

      assert {:ok, %{result: %{verdict: :pass}}} = run(ctx, %{}, [], [plan_step(), review(), orchestrated("after")])
      assert Enum.map(turns(), & &1.id) == ["plan", "review"]
    end

    test "a turn that fails before its on_fail step ends the pass there", ctx do
      answers(%{"look" => [{:error, :port_exit}]})
      steps = [orchestrated("look", %{"on_fail" => "review"}), review()]
      assert {:error, {:qa_agent_failed, :port_exit}, _tokens} = run(ctx, %{}, [], steps)
      assert Enum.map(turns(), & &1.id) == ["look"]
    end

    test "a launch that failed into a step that drives the app skips it", ctx do
      tools = Application.get_env(:symphony_elixir, @tools)
      Application.put_env(:symphony_elixir, @tools, Map.put(tools, "qa_check_app", {:ok, %{"healthy" => false}}))
      answers(%{"review" => [{:verdict, @pass}]})

      steps = [machine("launch", "symphony:qa_launch", %{"on_fail" => "look"}), orchestrated("look"), machine("quit", "symphony:qa_quit"), review()]
      assert {:ok, _result} = run(ctx, %{}, [], steps)
      assert Enum.map(turns(), & &1.id) == ["review"]
      assert [%{payload: %{reason: "the app did not launch"}}] = Enum.filter(events("step.completed"), &(&1.payload.step_id == "look"))
    end

    test "a walk with no plan walks its step's text, and a session's id comes from its messages", ctx do
      started = {:session_started, "session-from-stream"}
      answers(%{"walk" => [{:messages, [started], {:write, FakeAgent.pass_answer()}}], "review" => [{:verdict, @pass}]})
      walk = Enum.find(Phases.default_qa_steps("macos_app"), &(&1.id == "walk"))

      assert {:ok, _result} = run(ctx, %{journey: %{steps: walkthrough([1])}}, [], [walk, review()])
      [walk_turn, _review] = turns()
      assert walk_turn.prompt =~ "The plan gave no brief for this step"
    end

    test "a pass whose settings resolve no run profile runs without one", ctx do
      answers(%{"look" => [{:raw, "{}"}], "review" => [{:verdict, @pass}]})
      settings = Config.settings!()
      settings = %{settings | execution: %{settings.execution | run: nil}}

      {result, _log} =
        with_log(fn ->
          Steps.run(FakeAgent, job(%{run_profile: nil}), ctx.worktree, settings, [orchestrated("look", %{"model" => "x"}), review()],
            qa_tmp_dir: ctx.tmp_dir,
            qa_evidence_folder: ctx.evidence,
            qa_driver_module: FakeDriver,
            qa_tools: UiTools.tool_names(),
            qa_pass_services: StorePassServices,
            qa_step_runner: fn _command, _env, _timeout -> {:ok, {"", 0}} end
          )
        end)

      assert {:ok, _result} = result
      assert [%{session: session_opts} | _rest] = turns()
      assert session_opts[:run_profile] == nil
    end

    test "cuts a long output and a long fact to size", ctx do
      tools = Application.get_env(:symphony_elixir, @tools)
      long = String.duplicate("x", 30_000)

      Application.put_env(
        :symphony_elixir,
        @tools,
        Map.merge(tools, %{"qa_build" => {:ok, %{"exit_status" => 1, "output" => long}}})
      )

      answers(%{"plan" => [{:write, plan([1, 2], %{screens: [long]})}], "review" => [{:verdict, @pass}]})
      steps = [machine("build", "symphony:qa_build", %{"on_fail" => "plan"}), plan_step(), orchestrated("design_check"), review()]
      assert {:ok, _result} = run(ctx, %{}, [], steps)
      [_plan_turn, design_turn, review_turn] = turns()
      assert design_turn.prompt =~ "\n…"
      assert review_turn.prompt =~ "failed: …x"
    end
  end

  describe "machine steps" do
    test "a failed machine step with no on_fail ends the pass blocked with its output", ctx do
      runner = fn
        "make check", _env, _timeout -> {:ok, {"3 failures", 1}}
        _command, _env, _timeout -> {:ok, {"", 0}}
      end

      ended = run(ctx, %{}, [qa_step_runner: runner], [machine("check", "make check"), review()])
      assert {:ok, %{result: %{verdict: :blocked, reason: reason}}} = ended
      assert reason =~ "the check step failed"
      assert reason =~ "3 failures"
    end

    test "a step with no result is run again, then ends the pass on the person's question", ctx do
      runner = fn
        "make slow", _env, _timeout -> {:timeout, "still going"}
        _command, _env, _timeout -> {:ok, {"", 0}}
      end

      assert {:ok, %{result: %{verdict: :blocked, reason: reason}}} =
               run(ctx, %{}, [qa_step_runner: runner], [machine("slow", "make slow", %{"timeout_ms" => 1_000}), review()])

      assert reason =~ "the slow step gave no result 2 times, so Symphony asked a person about it"
    end

    test "a skipped step, the pre-checks' results and the evidence the steps wrote", ctx do
      answers(%{
        "look" => [{:writes, "page-1.png", {:write, %{FakeAgent.pass_answer() | evidence: [Path.join(ctx.evidence, "page-1.png"), "gone.png", "https://x"]}}}],
        "review" => [{:verdict, @pass}]
      })

      proofs = [%{number: 3, text: "Saved", proof: %{by: :test, test: "saves"}}]

      steps = [
        machine("e2e_tests", "symphony:e2e_tests"),
        machine("pre_checks", "symphony:qa_pre_checks"),
        orchestrated("look", %{"answer" => %{"status" => "string"}}),
        machine("attach", "symphony:qa_attach"),
        review()
      ]

      assert {:ok, _result} = run(ctx, %{proofs: proofs}, [], steps)
      review_turn = List.last(turns())
      assert review_turn.prompt =~ "- `e2e_tests` (e2e_tests): skipped"
      assert review_turn.prompt =~ "- `pre_checks` (pre_checks): passed"

      outputs = for %{payload: %{step_id: id}, artifacts: [artifact | _]} <- events("step.completed"), into: %{}, do: {id, artifact}
      assert Map.has_key?(outputs, "attach")
      assert Map.has_key?(outputs, "pre_checks")

      assert {:ok, _result} = run(ctx, %{}, [], [machine("pre_checks", "symphony:qa_pre_checks"), review()])
    end

    test "the pass's commands with no build to report a status, and a quit with nothing running", ctx do
      Application.put_env(:symphony_elixir, @tools, %{"qa_build" => {:ok, %{"prebuilt" => true}}})

      defmodule NothingLaunched do
        defdelegate call_tool(driver, tool, args), to: SymphonyElixir.QaAgent.StepsTest.FakeDriver
        def launched_pids(_driver), do: []
      end

      answers(%{"review" => [{:verdict, @pass}]})

      assert {:ok, _result} =
               run(ctx, %{}, [qa_driver_module: NothingLaunched], [machine("build", "symphony:qa_build"), machine("quit", "symphony:qa_quit"), review()])

      review_turn = List.last(turns())
      assert review_turn.prompt =~ "- `build` (build): passed"
    end
  end

  describe "a pass Symphony's restart stopped (TP-1590)" do
    # Symphony's start ends the run its restart stopped with the restart's error.
    defp restart_stopped(run_id) do
      :ok =
        RunStore.put_run(%{
          run_id: run_id,
          repo_key: "default",
          issue_id: @issue_id,
          issue_identifier: "TP-77",
          state: "QA",
          status: "running"
        })

      {:ok, _count} = RunStore.interrupt_running_runs("default", RunStore.restart_error())
    end

    test "a pass the restart stopped mid-step goes on at that step with the finished steps' results, and walks none of them again", ctx do
      answers(%{
        "plan" => [{:write, plan([1, 2])}],
        "walk" => [{:writes, "walk-1.png", {:write, Map.put(FakeAgent.pass_answer(), :actual, "Page shows its title")}}],
        "design_check" => [{:messages, [:update_now_anyway], {:write, FakeAgent.pass_answer()}}, {:write, FakeAgent.pass_answer()}],
        "review" => [{:verdict, @pass}]
      })

      # Update Now Anyway stops Symphony while the design check's turn is under way.
      stop = fn
        :update_now_anyway -> throw(:symphony_stopped)
        _message -> :ok
      end

      assert catch_throw(run(ctx, %{}, on_message: stop)) == :symphony_stopped
      assert Enum.map(turns(), & &1.id) == ["plan", "walk_1", "walk_2", "design_check"]
      flush_tools()

      # The restart: the run is ended with the restart's error.
      restart_stopped("qa-steps-run")

      assert {:ok, %{result: %{verdict: :pass}}} = run(ctx, %{run_id: "qa-steps-run-2"})

      # Only the step the restart stopped runs again; no finished step is walked again.
      turns = turns()
      assert Enum.map(turns, & &1.id) == ["design_check", "review"]

      # The app is built and launched again on the new QA session: that walks no step.
      assert_received {:tool, _driver, "qa_build", _args}
      assert_received {:tool, _driver, "qa_launch_app", %{}}

      resumed = events("step.completed") |> Enum.filter(&(&1.run_id == "qa-steps-run-2")) |> Enum.map(& &1.payload.step_id)
      assert resumed == ["build", "launch", "design_check", "quit", "attach", "review"]

      # The steps after it are given what they would have had: the plan, the walk results and the evidence.
      [design, review] = turns
      assert design.prompt =~ "- gallery/button-1-dark.png"
      assert design.prompt =~ ~s("screen": "Home")
      assert design.prompt =~ "Symphony started it for this session with `mcp__symphony__ui_start_app` (start 4242)"
      assert review.prompt =~ "Page shows its title"
      assert review.prompt =~ "- `walk_1` (Walk a step 1): passed"
      assert review.turn[:resume_session_id] == "session-plan"
      assert File.read!(Path.join(ctx.evidence, "walk-1.png")) == "png"
      assert RunStore.get_qa_pass("default", @issue_id) == nil
    end

    test "a pass that can't keep where it stands still walks its list", ctx do
      answers(%{"plan" => [{:write, plan([1])}], "review" => [{:verdict, @pass}]})

      log =
        capture_log(fn ->
          assert {:ok, %{result: %{verdict: :pass}}} =
                   Steps.run(FakeAgent, job(%{repo_key: " "}), ctx.worktree, Config.settings!(), Enum.map(Phases.default_qa_steps("macos_app"), &step/1),
                     qa_tmp_dir: ctx.tmp_dir,
                     qa_evidence_folder: ctx.evidence,
                     qa_driver: self(),
                     qa_driver_module: FakeDriver,
                     qa_tools: UiTools.tool_names(),
                     qa_pass_services: StorePassServices,
                     qa_step_runner: fn _command, _env, _timeout -> {:ok, {"", 0}} end,
                     qa_launch_settle_ms: 0
                   )
        end)

      assert log =~ "could not keep where it stands"
    end
  end

  describe "StepPrompts" do
    test "has a prompt for each agent step of the default list" do
      for %Step{mode: "orchestrated", id: id} <- Phases.default_qa_steps("macos_app"), do: assert(is_binary(StepPrompts.prompt("macos_app", id)))
      assert StepPrompts.prompt("cli", "plan") =~ "`surface`"
      assert StepPrompts.prompt("cli", "plan") =~ "never walks a `\"cli\"` brief and an `\"app\"` brief in one session"
      assert StepPrompts.prompt("macos_app", "walk") =~ "When you walk several steps in one session"
      assert StepPrompts.prompt("cli", "walk") =~ "When you walk several steps in one session"
      assert StepPrompts.prompt("macos_app", "review") =~ "they are rechecked together in"
      assert StepPrompts.prompt("cli", "walk") =~ "on the command line"
      for kind <- StepPrompts.app_kinds(), do: assert(StepPrompts.prompt(kind, "plan") == StepPrompts.prompt("macos_app", "plan"))
      assert StepPrompts.prompt("theirs", "plan") == nil
    end

    test "gives the plan the playbook's screen rules, and a playbook without them whole" do
      playbook = File.read!("priv/qa_playbooks/macos_app.md")
      rules = StepPrompts.screen_rules(playbook)

      assert rules =~ "Servers the app talks to"
      assert rules =~ "QA names: the stable names the app gives the elements QA walks"
      assert rules =~ "Home's two lists (TP-1499)"
      assert rules =~ "After an update: the signed release pair."
      refute rules =~ "QA does three things"
      refute rules =~ "`qa_ax_tree`: the app's accessibility tree"

      assert StepPrompts.screen_rules("Servers the app talks to: a\nQA does three things") == "Servers the app talks to: a"
      assert StepPrompts.screen_rules("Intro.\nQA names: b\nServers the app talks to: a\nQA does three things") == "QA names: b\nServers the app talks to: a"
      assert StepPrompts.screen_rules("Just my playbook.") == "Just my playbook."
    end
  end

  defp machine(id, command, extra \\ %{}), do: step(Map.merge(%{"id" => id, "mode" => "machine", "command" => command}, extra))
  defp orchestrated(id, extra \\ %{}), do: step(Map.merge(%{"id" => id, "mode" => "orchestrated", "prompt" => "Do #{id}."}, extra))
  defp plan_step, do: Enum.find(Phases.default_qa_steps("macos_app"), &(&1.id == "plan"))
  defp review, do: step(%{"id" => "review", "mode" => "orchestrated", "prompt" => "Give the verdict."})

  defp step(%Step{} = step), do: step
  defp step(attrs), do: attrs |> then(&Step.changeset(%Step{}, &1)) |> Ecto.Changeset.apply_action!(:validate)

  describe "each session's app (TP-1664)" do
    defp tool_calls do
      receive_tool_calls([])
    end

    defp receive_tool_calls(acc) do
      receive do
        {:tool, _driver, tool, args} -> receive_tool_calls([{tool, args} | acc])
      after
        0 -> Enum.reverse(acc)
      end
    end

    # The calls Symphony made between two quits of the launch step's app: a session's own launch.
    defp session_launches(calls) do
      for {"qa_launch_app", args} <- calls, do: args
    end

    test "c1: launches each walk session in its step's setting: source, page, appearance and window size", ctx do
      # Where the walk starts is data (TP-1695): a page of the window, or a ticket's page over a page.
      live = %{source: "live", fixture: nil, page: %{view: "tickets"}, window: %{width: 1440, height: 900}, appearance: "light"}

      fixture = %{
        source: "fixture",
        fixture: "macos/Tests/Fixtures/director-app/running",
        page: %{ticket: "SHOP-410", view: "tickets"},
        window: %{width: 2000, height: 1200},
        appearance: "dark"
      }

      [one, two, three] = walkthrough([1, 2, 3])
      steps = [Map.merge(one, %{check_id: "c1", setting: live}), Map.merge(two, %{check_id: "c2", setting: fixture}), three]
      File.mkdir_p!(Path.join(ctx.worktree, "macos/Tests/Fixtures/director-app/running"))
      answers(%{"plan" => [{:write, plan([1, 2, 3])}], "review" => [{:verdict, @pass}]})

      playbooks = [%{kind: "macos_app", live: true, prompt: "Intro."}]
      assert {:ok, _result} = run(ctx, %{journey: %{source: "the plan", text: "", steps: steps}, playbooks: playbooks})
      calls = tool_calls()

      # The launch step's health check, then one launch per session: walk 1, walk 2, walk 3, the design check.
      assert session_launches(calls) == [
               %{"fresh" => true},
               %{"environment" => "live", "appearance" => "light", "page" => "tickets", "window" => %{"width" => 1440, "height" => 900}},
               %{
                 "environment" => "fixture",
                 "api_fixtures" => "macos/Tests/Fixtures/director-app/running",
                 "appearance" => "dark",
                 "ticket" => "SHOP-410",
                 "page" => "tickets",
                 "window" => %{"width" => 2000, "height" => 1200}
               },
               %{},
               %{}
             ]

      # The app stays open between the sessions: only the pass's own quit step quits it.
      launches_and_quits = for {tool, _args} <- calls, tool in ["qa_launch_app", "qa_quit_app"], do: tool
      assert launches_and_quits == List.duplicate("qa_launch_app", 5) ++ ["qa_quit_app"]

      turns = Map.new(turns(), &{&1.id, &1.prompt})

      assert turns["walk_1"] =~
               "Symphony started it for this session with `mcp__symphony__ui_start_app` (start 4242), running now, in this step's setting: on the live server " <>
                 "(`environment: live`), open on its Tickets page, light appearance, its window at 1440×900 px."

      assert turns["walk_2"] =~ "on the fixture `macos/Tests/Fixtures/director-app/running`, open on SHOP-410's page over Tickets, dark appearance, its window at 2000×1200 px."
      assert turns["walk_3"] =~ "The plan gives this step no setting, so Symphony opened it at the pass's target"
      assert turns["design_check"] =~ "Symphony started it for this session with `mcp__symphony__ui_start_app` (start 4242)"

      # A session in a setting uses the app as it is; one with no setting relaunches from its brief, as before.
      assert turns["walk_1"] =~ "Use it as it is: do not stop and restart it to reach this setting."

      for id <- ["walk_3", "design_check"] do
        assert turns[id] =~ "When your brief's `launch` (in the design check, the briefs') names another state"
        assert turns[id] =~ "stop it with `mcp__symphony__ui_stop_app` and call `mcp__symphony__ui_start_app` with that window size (`window`) and those launch settings (`settings`)"
        refute turns[id] =~ "do not stop and restart it to reach this setting"
      end
    end

    test "c5: a walk session is told its step's setting's window size and no other; a session with no setting, the QA target's (TP-1686)", ctx do
      live = %{source: "live", fixture: nil, page: "Tickets", window: %{width: 1440, height: 900}, appearance: "light"}
      [one, two] = walkthrough([1, 2])
      answers(%{"plan" => [{:write, plan([1, 2])}], "review" => [{:verdict, @pass}]})

      playbooks = [%{kind: "macos_app", live: true, prompt: "Intro."}]
      target = %{window: %{name: "minimum", width: 1440, height: 900}, appearance: "light"}
      steps = [Map.merge(one, %{check_id: "c1", setting: live}), two]
      journey = %{source: "the plan", text: "", steps: steps}
      assert {:ok, _result} = run(ctx, %{journey: journey, playbooks: playbooks, qa_target: target})

      turns = Map.new(turns(), &{&1.id, &1.prompt})
      sizes = fn id -> ~r/\d+×\d+/u |> Regex.scan(turns[id]) |> List.flatten() |> Enum.uniq() end

      assert sizes.("walk_1") == ["1440×900"]
      refute turns["walk_1"] =~ "The QA target, for every start"
      assert turns["walk_1"] =~ "call `mcp__symphony__ui_app_status`: it says"
      assert turns["walk_2"] =~ "on the default fixtures, at the QA target, light appearance, its window at 1440×900 px (`minimum`). The plan gives this step no setting"
      assert turns["design_check"] =~ "The QA target, for every start no check names them for: 1440×900 px (`minimum`), in light appearance."
    end

    test "a group of steps is launched once, in its first step's setting, and a page Symphony cannot open is said", ctx do
      setting = %{source: "fixture", fixture: "running", page: "The board of cards", window: %{width: 1440, height: 900}, appearance: "dark"}
      [one, two] = walkthrough([1, 2])
      steps = [Map.merge(one, %{check_id: "c1", setting: setting}), Map.merge(two, %{check_id: "c2", setting: setting})]
      File.mkdir_p!(Path.join(ctx.worktree, "macos/Tests/Fixtures/director-app/running"))
      grouped = plan([1, 2]) |> Map.update!(:walk, fn walk -> Enum.map(walk, &Map.put(&1, :group, "board")) end)
      group_answer = %{results: [Map.put(FakeAgent.pass_answer(), :step, 1), Map.put(FakeAgent.pass_answer(), :step, 2)]}
      answers(%{"plan" => [{:write, grouped}], "walk" => [{:write, group_answer}], "review" => [{:verdict, @pass}]})

      assert {:ok, _result} = run(ctx, %{journey: %{source: "the plan", text: "", steps: steps}})

      assert session_launches(tool_calls()) == [
               %{"fresh" => true},
               %{"environment" => "fixture", "api_fixtures" => "running", "appearance" => "dark", "window" => %{"width" => 1440, "height" => 900}},
               %{}
             ]

      turns = Map.new(turns(), &{&1.id, &1.prompt})
      assert turns["walk_1_2"] =~ ~s[on its first page: the setting's page ("The board of cards") is not one Symphony can open at launch, so navigate there yourself]
      assert turns["walk_1_2"] =~ "Use it as it is: do not stop and restart it to reach this setting."
    end

    test "a stored plan's free-text page opens the ticket it names, and a setting with no page opens the first page (TP-1695)", ctx do
      old = %{source: "fixture", fixture: "running", page: "SHOP-410's page", window: %{width: 1440, height: 900}, appearance: "dark"}
      # A phone's check, with no window to size and no appearance its app declares.
      bare = Map.drop(old, [:page, :window, :appearance])
      [one, two] = walkthrough([1, 2])
      steps = [Map.merge(one, %{check_id: "c1", setting: old}), Map.merge(two, %{check_id: "c2", setting: bare})]
      File.mkdir_p!(Path.join(ctx.worktree, "macos/Tests/Fixtures/director-app/running"))
      answers(%{"plan" => [{:write, plan([1, 2])}], "review" => [{:verdict, @pass}]})

      assert {:ok, _result} = run(ctx, %{journey: %{source: "the plan", text: "", steps: steps}})

      assert session_launches(tool_calls()) == [
               %{"fresh" => true},
               %{"environment" => "fixture", "api_fixtures" => "running", "appearance" => "dark", "ticket" => "SHOP-410", "window" => %{"width" => 1440, "height" => 900}},
               %{"environment" => "fixture", "api_fixtures" => "running"},
               %{}
             ]

      turns = Map.new(turns(), &{&1.id, &1.prompt})
      assert turns["plan"] =~ "page: SHOP-410's page; window"
      assert turns["plan"] =~ ~r/page: none named$/m
      assert turns["walk_1"] =~ "open on SHOP-410's page, dark appearance"
      assert turns["walk_2"] =~ "on its first page: the setting names no page to open at launch, so navigate there yourself"
    end

    test "a stored plan's page that names nowhere opens the first page, and the plan and the walk are told its text (TP-1695)", ctx do
      setting = %{source: "fixture", fixture: "running", page: "Ticket page", window: %{width: 1440, height: 900}, appearance: "dark"}
      check = %{id: "c1", kind: "qa", statement: "The ticket's steps read as a conversation.", proof: "qa", action: "Open it", expect: "It reads", setting: setting}
      plan = %{reason: "Grooming", by: "grooming", shape: "single", layers: ["screen"], summary: "s", text: "t"}
      {:ok, _plan} = SymphonyElixir.TicketPlan.write("default", @issue_id, Map.merge(plan, %{checks: [check], size: %{tokens: 1, runs: 1}}))
      File.mkdir_p!(Path.join(ctx.worktree, "macos/Tests/Fixtures/director-app/running"))

      # The steps as QA reads them from the stored plan, not built by hand.
      assert [%{check_id: "c1", setting: %{page: "Ticket page"}}] = steps = SymphonyElixir.TicketJourney.steps(@issue_id)
      answers(%{"plan" => [{:write, plan([1])}], "review" => [{:verdict, @pass}]})

      assert {:ok, _result} = run(ctx, %{journey: %{source: "the plan", text: "", steps: steps}})

      # Neither a page nor a ticket is opened at launch.
      window = %{"width" => 1440, "height" => 900}
      in_setting = %{"environment" => "fixture", "api_fixtures" => "running", "appearance" => "dark", "window" => window}
      assert session_launches(tool_calls()) == [%{"fresh" => true}, in_setting, %{}]

      turns = Map.new(turns(), &{&1.id, &1.prompt})
      assert turns["plan"] =~ "page: Ticket page; window"
      assert turns["walk_1"] =~ ~s[on its first page: the setting's page ("Ticket page") is not one Symphony can open at launch, so navigate there yourself]
    end

    test "c2: a session is handed only a PID that is running; after an app quit, the next gets a new one or none", ctx do
      tools = Application.get_env(:symphony_elixir, @tools)

      launches =
        {:seq,
         [
           {:ok, %{"pid" => 4242, "root" => 1}},
           {:ok, %{"pid" => 5001, "root" => 1}},
           {:error, {:qa_tool, "qa_launch_failed", "The app could not start: :enoent"}},
           {:ok, %{"pid" => 5003, "root" => 2}}
         ]}

      Application.put_env(:symphony_elixir, @tools, Map.put(tools, "qa_launch_app", launches))
      # Only the first session's app and the launch step's are running; 5003 exited at once.
      Application.put_env(:symphony_elixir, :qa_steps_test_running, [4242, 5001])
      answers(%{"plan" => [{:write, plan([1, 2])}], "review" => [{:verdict, @pass}]})

      assert {:ok, _result} = run(ctx)
      turns = Map.new(turns(), &{&1.id, &1.prompt})

      assert turns["walk_1"] =~ "started it for this session with `mcp__symphony__ui_start_app` (start 5001), running now"

      assert turns["walk_2"] =~
               "The app: Symphony could not start it for this session (qa_launch_failed: The app could not start: :enoent), so no app is running for you."

      refute turns["walk_2"] =~ "PID 5001"
      refute turns["walk_2"] =~ "PID 4242"

      assert turns["design_check"] =~ "could not start it for this session (qa_app_not_running: the app it launched (PID 5003) is not running)"
      refute turns["design_check"] =~ "PID 5001 "
    end

    # Where one step of a pass starts, as its plan's check names it; the app declares the places it names.
    defp placed_pass(ctx, opened, numbers \\ [1], placed \\ 1, of_setting \\ %{}) do
      tools = Application.get_env(:symphony_elixir, @tools)
      Application.put_env(:symphony_elixir, @tools, Map.put(tools, "qa_open_place", opened))
      File.mkdir_p!(Path.join(ctx.worktree, "macos/Tests/Fixtures/director-app"))

      setting = %{
        source: "fixture",
        fixture: "macos/Tests/Fixtures/director-app",
        place: %{name: "ticket", params: %{"id" => "SHOP-410"}},
        window: %{width: 1440, height: 900},
        appearance: "dark"
      }

      setting = Map.merge(setting, of_setting)

      document = %{
        "description" => "A ticket",
        "params" => %{"id" => %{"pattern" => ".+", "example" => "SHOP-1"}},
        "launch_settings" => %{"environment" => "fixture", "page" => "tickets"},
        "open" => %{"request" => %{}},
        "proof" => %{"test_id" => "t"}
      }

      place = Places.from_document("ticket", document)
      steps = for step <- walkthrough(numbers), do: if(step.number == placed, do: Map.merge(step, %{check_id: "c1", setting: setting}), else: step)
      app = app(%{places: %{"ticket" => place}})
      playbooks = [%{kind: "macos_app", live: true, prompt: "Intro."}]
      run(ctx, %{journey: %{source: "the plan", text: "", steps: steps}, app: app, playbooks: playbooks})
    end

    @not_shown %{"failed" => %{"code" => "place_not_shown", "detail" => "The app is on `home`.", "picture" => "look-9.png"}}

    test "a step that starts from a place has its app put there before its session, which is told so, and what it drives", ctx do
      answers(%{"plan" => [{:write, plan([1])}], "review" => [{:verdict, @pass}]})
      assert {:ok, %{result: %{verdict: :pass}}} = placed_pass(ctx, {:ok, %{"opened" => %{"place" => "ticket"}}})

      calls = tool_calls()
      assert {"qa_open_place", %{"place" => "ticket", "params" => %{"id" => "SHOP-410"}}} in calls
      # The app starts in what the place needs, so opening it starts nothing again.
      assert %{"page" => "tickets", "environment" => "fixture", "appearance" => "dark"} = calls |> session_launches() |> Enum.at(1)

      prompts = Map.new(turns(), &{&1.id, &1.prompt})
      assert prompts["walk_1"] =~ "Symphony put it on the place your step starts from (start 4242), running now, on `ticket`"
      assert prompts["walk_1"] =~ ~s(on `ticket` {"id":"SHOP-410"}, in this step's setting)
      assert prompts["walk_1"] =~ "You drive mac-app on macos, through the `mcp__symphony__ui_*` tools, which its macos-appium adapter answers."
      assert prompts["walk_1"] =~ "- `ticket`: A ticket (params `id`: such as `SHOP-1`)"
      assert prompts["design_check"] =~ "You drive mac-app on macos"
      assert prompts["plan"] =~ "The app's places, which a brief's `where` names as `mcp__symphony__ui_open` opens them:\n  - `ticket`: A ticket"
      assert prompts["plan"] =~ ~s(place: `ticket` {"id":"SHOP-410"} \(Symphony opens it before the session\))
    end

    test "an app another session drove that does not get to the place is started anew once, and walked when it does", ctx do
      tools = Application.get_env(:symphony_elixir, @tools)
      launched = {:ok, %{"pid" => 4242, "root" => 1}}
      reused = {:ok, %{"pid" => 4242, "root" => 1, "reused" => true}}
      Application.put_env(:symphony_elixir, @tools, Map.put(tools, "qa_launch_app", {:seq, [launched, reused, launched]}))
      answers(%{"plan" => [{:write, plan([1])}], "review" => [{:verdict, @pass}]})
      assert {:ok, %{result: %{verdict: :pass}}} = placed_pass(ctx, {:seq, [{:ok, @not_shown}, {:ok, %{"opened" => %{}}}]})
      assert "walk_1" in Enum.map(turns(), & &1.id)
      assert [%{"fresh" => true}, first, again | _design] = session_launches(tool_calls())
      assert again == Map.put(first, "fresh", true)
    end

    test "a step whose place does not show starts no session, and is an environment fault with its picture, never a finding", ctx do
      answers(%{"plan" => [{:write, plan([1, 2])}], "review" => [{:verdict, @pass}]})
      assert {:ok, %{result: result}} = placed_pass(ctx, {:ok, @not_shown}, [1, 2])
      turns = turns()
      refute "walk_1" in Enum.map(turns, & &1.id)
      assert "walk_2" in Enum.map(turns, & &1.id)

      assert %{verdict: :blocked, reason: "environment fault: place_not_shown The app is on `home`."} = result
      assert %{status: "blocked", details: details, evidence: ["look-9.png"]} = Enum.find(result.steps, &(&1.name =~ "c1" or &1.name =~ "Step 1"))
      assert details =~ "environment fault: place_not_shown"
      assert [%{outcome: "failed", reason: reason}] = for(%{payload: %{step_id: "walk_1"} = payload} <- events("step.completed"), do: payload)
      assert reason =~ "environment fault"
      review = Enum.find(turns, &(&1.id == "review")).prompt
      assert review =~ "Symphony to put the app on the place"
      assert review =~ "look-9.png"
    end

    test "a fail with a finding stays a fail beside a step that was not put on its place; a finding about that step alone is none", ctx do
      fail = fn step -> %{"verdict" => "fail", "summary" => "Broken.", "findings" => [%{"summary" => "The row is cut", "step" => step}], "steps" => [%{"name" => "Step 2", "status" => "pass"}]} end
      answers(%{"plan" => [{:write, plan([1, 2])}], "review" => [{:verdict, fail.("Step 2")}]})
      assert {:ok, %{result: %{verdict: :fail} = result}} = placed_pass(ctx, {:ok, @not_shown}, [1, 2])
      assert %{findings: [finding], steps: steps} = result
      assert finding =~ "The row is cut"
      assert Enum.any?(steps, &(&1.status == "blocked" and &1.details =~ "environment fault"))

      # Nothing the review wrote of it is lost: it is with the fault.
      tools = Application.get_env(:symphony_elixir, @tools)
      unread = {:error, {:qa_tool, "qa_places_failed", "no merge-base"}}

      for {reached, why} <- [{{:ok, %{"places" => ["home"]}}, "The change does not reach this place."}, {unread, "could not be read (qa_places_failed: no merge-base)"}] do
        :ok = RunStore.clear()
        Application.put_env(:symphony_elixir, @tools, Map.put(tools, "qa_reached_places", reached))
        answers(%{"plan" => [{:write, plan([1, 2])}], "review" => [{:verdict, fail.("Step 1")}]})
        assert {:ok, %{result: result}} = placed_pass(ctx, {:ok, @not_shown}, [1, 2])
        assert %{verdict: :blocked, findings: [], finding_details: [], steps: steps} = result
        assert [%{details: details}] = Enum.filter(steps, &(&1.status == "blocked"))
        assert details =~ "environment fault: place_not_shown"
        assert details =~ "The review raised this on it, which is not counted as a finding:"
        assert details =~ why
        assert details =~ "The row is cut"
      end
    end

    test "what the review raises on a place the change reaches stays a finding and fails the pass, with the fault beside it", ctx do
      tools = Application.get_env(:symphony_elixir, @tools)
      Application.put_env(:symphony_elixir, @tools, Map.put(tools, "qa_reached_places", {:ok, %{"places" => ["ticket"]}}))
      steps = [%{"name" => "Step 1", "status" => "fail", "details" => "The page is blank"}, %{"name" => "Step 2", "status" => "pass"}]
      found = %{"verdict" => "fail", "summary" => "Broken.", "findings" => [%{"summary" => "The ticket page never opens", "step" => "Step 1"}], "steps" => steps}
      answers(%{"plan" => [{:write, plan([1, 2])}], "review" => [{:verdict, found}]})
      assert {:ok, %{result: result}} = placed_pass(ctx, {:ok, @not_shown}, [1, 2])
      assert %{verdict: :fail, findings: [finding], steps: [broken, %{status: "pass"}]} = result
      assert %{status: "fail", details: details, evidence: ["look-9.png"]} = broken
      assert finding =~ "The ticket page never opens"
      assert details == "The page is blank\nenvironment fault: place_not_shown The app is on `home`."
      review = Enum.find(turns(), &(&1.id == "review")).prompt
      assert review =~ "No session walked it. The change reaches this place."

      # The review that raised nothing on it has judged nothing: it is blocked.
      :ok = RunStore.clear()
      answers(%{"plan" => [{:write, plan([1, 2])}], "review" => [{:verdict, @pass}]})
      assert {:ok, %{result: %{verdict: :blocked}}} = placed_pass(ctx, {:ok, @not_shown}, [1, 2])
    end

    test "a step the review wrote no entry for keeps Symphony's own, with the fault and its picture, beside the finding on it", ctx do
      tools = Application.get_env(:symphony_elixir, @tools)
      Application.put_env(:symphony_elixir, @tools, Map.put(tools, "qa_reached_places", {:ok, %{"places" => ["ticket"]}}))
      found = %{"verdict" => "fail", "summary" => "Broken.", "findings" => [%{"summary" => "The ticket page never opens", "step" => "Step 1"}], "steps" => [%{"name" => "Step 2", "status" => "pass"}]}
      answers(%{"plan" => [{:write, plan([1, 2])}], "review" => [{:verdict, found}]})
      assert {:ok, %{result: result}} = placed_pass(ctx, {:ok, @not_shown}, [1, 2])
      assert %{verdict: :fail, findings: [finding], steps: [%{name: "Step 2"}, own]} = result
      assert finding =~ "The ticket page never opens"
      assert %{status: "fail", details: "environment fault: place_not_shown The app is on `home`.", evidence: ["look-9.png"]} = own
    end

    test "an app that crashed, hung or said no on its way to a place the change reaches is the change's as one that did not show it", ctx do
      tools = Application.get_env(:symphony_elixir, @tools)
      Application.put_env(:symphony_elixir, @tools, Map.put(tools, "qa_reached_places", {:ok, %{"places" => ["ticket"]}}))
      found = %{"verdict" => "fail", "summary" => "Broken.", "findings" => [%{"summary" => "The app quits", "step" => "Step 1"}], "steps" => []}
      hung = %{"code" => "timeout", "opening" => true, "detail" => "No answer."}

      for failed <- [%{"code" => "app_crashed", "detail" => "Gone."}, %{"code" => "not_shown", "detail" => "The window closed."}, hung] do
        :ok = RunStore.clear()
        answers(%{"plan" => [{:write, plan([1])}], "review" => [{:verdict, found}]})
        assert {:ok, %{result: result}} = placed_pass(ctx, {:ok, %{"failed" => failed}})
        assert %{verdict: :fail, findings: [_quits], steps: [%{status: "fail", details: "environment fault: " <> _}]} = result
        assert Enum.find(turns(), &(&1.id == "review")).prompt =~ "No session walked it. The change reaches this place."
      end
    end

    test "what the change reaches is asked only of a place whose opening the app failed", ctx do
      tools = Application.get_env(:symphony_elixir, @tools)
      Application.put_env(:symphony_elixir, @tools, Map.put(tools, "qa_reached_places", {:ok, %{"places" => ["ticket"]}}))
      found = %{"verdict" => "fail", "summary" => "Broken.", "findings" => [%{"summary" => "The ticket page never opens", "step" => "Step 1"}], "steps" => [%{"name" => "Step 2", "status" => "pass"}]}

      of_host = %{"failed" => %{"code" => "environment_fault", "detail" => "The adapter ended."}}
      of_plan = %{source: "live"}
      # Before the place was opened: the app was being made ready.
      of_start = %{"failed" => %{"code" => "timeout", "detail" => "No answer."}}

      of_call = {:error, {:qa_tool, "timeout", "No answer."}}

      causes = [{{:ok, of_host}, %{}}, {{:ok, of_start}, %{}}, {of_call, %{}}, {{:ok, @not_shown}, of_plan}]

      for {opened, of_setting} <- causes do
        :ok = RunStore.clear()
        answers(%{"plan" => [{:write, plan([1, 2])}], "review" => [{:verdict, found}]})
        assert {:ok, %{result: result}} = placed_pass(ctx, opened, [1, 2], 1, of_setting)
        assert %{verdict: :blocked, findings: [], steps: [_step_2, %{status: "blocked", details: details}]} = result
        assert details =~ "The ticket page never opens"
        refute details =~ "reach"
        refute List.keymember?(tool_calls(), "qa_reached_places", 0)
        review = Enum.find(turns(), &(&1.id == "review")).prompt
        assert review =~ "No session walked it."
        refute review =~ "The change reaches this place"
      end
    end

    test "a pass that drives no app of the manifest has no settings to start one in: it starts as it is, on the data its server holds", ctx do
      setting = %{source: "fixture", fixture: "fixtures/shop"}
      File.mkdir_p!(Path.join(ctx.worktree, "fixtures/shop"))
      [one] = walkthrough([1])
      answers(%{"plan" => [{:write, plan([1])}], "review" => [{:verdict, @pass}]})
      journey = %{source: "the plan", text: "", steps: [Map.merge(one, %{check_id: "c1", setting: setting})]}
      assert {:ok, %{result: %{verdict: :pass}}} = run(ctx, %{app: nil, journey: journey})
      prompts = Map.new(turns(), &{&1.id, &1.prompt})
      # Nothing puts the fixture on it, and no session is told it is on one.
      none = "The check names the fixture `fixtures/shop`; this app takes none at launch, so none was applied."
      assert prompts["plan"] =~ "Setting (from the plan; use it as given): page: none named. " <> none
      assert prompts["walk_1"] =~ "in this step's setting, on its first page: the setting names no page to open at launch, so navigate there yourself. " <> none
      refute Enum.any?(Map.values(prompts), &(&1 =~ "on the fixture `fixtures/shop`" or &1 =~ "source: fixture"))
      refute prompts["design_check"] =~ "adapter answers"
    end

    test "the design check is told every appearance its app's playbook asks for, and the target's alone when it asks for none", ctx do
      site = app(%{product: "site", platform: :web, adapter: "web-playwright", catalog?: false, launch_settings: %{}})

      told = fn attrs ->
        :ok = RunStore.clear()
        answers(%{"plan" => [{:write, plan([1, 2])}], "review" => [{:verdict, @pass}]})
        assert {:ok, _result} = run(ctx, Map.put(attrs, :qa_target, %{window: nil, appearance: attrs[:target]}))
        Enum.find(turns(), &(&1.id == "design_check")).prompt
      end

      both = "Judge every screen in light and in dark, whatever appearance these instructions name."
      light_alone = "When nothing changes in dark, judge light alone and say so."

      for kind <- ["web", "android_app"], target <- [nil, "light"] do
        prompt = told.(%{app: site, playbooks: [%{kind: kind, prompt: "Intro."}], target: target})
        assert prompt =~ both <> " " <> light_alone
      end

      declared = told.(%{app: %{site | launch_settings: launch_settings("data", "fixtures")}, playbooks: [%{kind: "web", prompt: "Intro."}]})
      assert declared =~ both
      refute declared =~ light_alone
      refute told.(%{target: "dark"}) =~ "Judge every screen in"
    end

    test "a fixture goes to the app in the setting it declares for it, and one no setting holds is an environment fault, never another start", ctx do
      of_site = launch_settings("data", "fixtures", ["page"])
      site = app(%{product: "site", platform: :web, adapter: "web-playwright", catalog?: false, launch_settings: of_site})

      pass = fn fixture ->
        File.mkdir_p!(Path.join(ctx.worktree, fixture))
        setting = %{source: "fixture", fixture: fixture, page: %{ticket: "SHOP-410"}}
        [one, two] = walkthrough([1, 2])
        answers(%{"plan" => [{:write, plan([1, 2])}], "review" => [{:verdict, @pass}]})
        run(ctx, %{app: site, journey: %{source: "the plan", text: "", steps: [Map.merge(one, %{check_id: "c1", setting: setting}), two]}, playbooks: [%{kind: "web", prompt: "Intro."}]})
      end

      assert {:ok, %{result: %{verdict: :pass}}} = pass.("fixtures/shop")
      # Its page is one the site has no setting for, so nothing says it was opened.
      assert [_launch, %{"data" => "fixtures/shop"} = args | _design] = session_launches(tool_calls())
      assert Map.keys(args) == ["data"]
      prompts = Map.new(turns(), &{&1.id, &1.prompt})
      assert prompts["plan"] =~ "Setting (from the plan; use it as given): source: fixture `fixtures/shop` (`data: fixtures/shop`); page: none named"
      for id <- ["plan", "walk_1"], do: assert(prompts[id] =~ "  - `data`: The data (the name of a folder under `fixtures`)")
      refute Enum.any?(Map.values(prompts), &(&1 =~ "api_fixtures"))
      assert prompts["walk_1"] =~ "in this step's setting: on the fixture `fixtures/shop`, on its first page"
      refute Enum.any?(Map.values(prompts), &(&1 =~ "so none was applied"))

      :ok = RunStore.clear()
      assert {:ok, %{result: %{verdict: :blocked, reason: reason}}} = pass.("seed/shop")
      assert reason =~ "environment fault: invalid_params no one launch setting of the app holds the fixture `seed/shop`: `data` takes a folder of `fixtures`"
      # The launch step, walk 2 and the design check: never the first step's on another data.
      refute Enum.any?(session_launches(tool_calls()), &is_map_key(&1, "data"))
      turns = turns()
      refute "walk_1" in Enum.map(turns, & &1.id)
      assert Enum.find(turns, &(&1.id == "review")).prompt =~ "Symphony to start the app in the step's setting"

      # One the app itself refuses is the same fault: no session is left to start it in another.
      :ok = RunStore.clear()
      tools = Application.get_env(:symphony_elixir, @tools)
      refused = {:error, {:qa_tool, "setting_not_declared", "the app declares no launch setting `data`"}}
      Application.put_env(:symphony_elixir, @tools, Map.put(tools, "qa_launch_app", {:seq, [{:ok, %{"pid" => 4242, "root" => 1}}, refused]}))
      assert {:ok, %{result: %{verdict: :blocked, reason: "environment fault: setting_not_declared" <> _}}} = pass.("fixtures/shop")
    end

    test "a placed step is told of an app found unhealthy, and of one the step before used", ctx do
      tools = Application.get_env(:symphony_elixir, @tools)
      check = {:seq, [{:ok, %{"healthy" => true}}, {:ok, %{"healthy" => false, "problems" => ["not responding"]}}]}
      launched = {:ok, %{"pid" => 4242, "root" => 1}}
      reused = {:ok, %{"pid" => 5001, "root" => 1, "reused" => true}}
      Application.put_env(:symphony_elixir, :qa_steps_test_running, [4242, 5001])
      Application.put_env(:symphony_elixir, @tools, Map.merge(tools, %{"qa_check_app" => check, "qa_launch_app" => {:seq, [launched, reused]}}))
      answers(%{"plan" => [{:write, plan([1])}], "review" => [{:verdict, @pass}]})
      assert {:ok, _result} = placed_pass(ctx, {:ok, %{"opened" => %{}}})
      walk = Enum.find(turns(), &(&1.id == "walk_1")).prompt
      assert walk =~ "Symphony put it on the place"
      assert walk =~ ~s|found it unhealthy at start: {"healthy":false,"problems":["not responding"]}|
      assert walk =~ "It stayed open from the step before: what that step saved, sent or deleted stays so."
      assert walk =~ "Use it as it is: do not stop and restart it to reach this setting."
    end

    test "a check set on other data than its place opens in is not started on either", ctx do
      answers(%{"plan" => [{:write, plan([1, 2])}], "review" => [{:verdict, @pass}]})
      live = %{source: "live", fixture: nil, page: %{view: "home"}}
      opened = {:ok, %{"opened" => %{}}}
      assert {:ok, %{result: %{verdict: :blocked, reason: reason}}} = placed_pass(ctx, opened, [1, 2], 1, live)
      assert reason =~ "`ticket` opens only in environment fixture and page tickets, and the check is set on live and "
      refute Enum.any?(tool_calls(), &match?({"qa_open_place", _arguments}, &1))
    end

    test "a step not put on its place that its recheck is not either is in the verdict once", ctx do
      [brief] = plan([1]).walk
      recheck = {:write, %{recheck: [brief]}}
      answers(%{"plan" => [{:write, plan([1, 2])}], "review" => [recheck, {:verdict, @pass}]})
      assert {:ok, %{result: %{verdict: :blocked, steps: steps}}} = placed_pass(ctx, {:ok, @not_shown}, [1, 2])
      assert [_once] = Enum.filter(steps, &(&1.status == "blocked"))
    end

    test "a step run once more on a fresh launch that does not get to its place then is an environment fault too", ctx do
      hand_on_the_app()
      failed = Map.merge(FakeAgent.pass_answer(), %{status: "fail", actual: "A sheet covers the page", why: "A sheet covers the page"})
      answers(%{"plan" => [{:write, plan([1, 2])}], "walk_2" => [{:write, failed}], "review" => [{:verdict, @pass}]})
      opened = {:seq, [{:ok, %{"opened" => %{}}}, {:ok, @not_shown}]}
      assert {:ok, %{result: %{verdict: :blocked, reason: reason}}} = placed_pass(ctx, opened, [1, 2], 2)
      assert reason =~ "place_not_shown"
      ids = Enum.map(turns(), & &1.id)
      assert "walk_2" in ids
      refute "walk_2_fresh" in ids
    end

    test "a launch that fails in a place's setting, or a place tool that does, is the same fault; a defect found elsewhere stays the verdict", ctx do
      found = %{"verdict" => "fail", "summary" => "It broke.", "findings" => ["x"], "steps" => [%{"name" => "Step 2", "status" => "fail", "details" => "broken"}]}
      answers(%{"plan" => [{:write, plan([1, 2])}], "review" => [{:verdict, found}]})
      assert {:ok, %{result: %{verdict: :fail, steps: steps}}} = placed_pass(ctx, {:error, :gone}, [1, 2])
      assert Enum.any?(steps, &(&1.status == "blocked"))

      tools = Application.get_env(:symphony_elixir, @tools)
      Application.put_env(:symphony_elixir, @tools, Map.put(tools, "qa_launch_app", {:seq, [{:ok, %{"pid" => 4242, "root" => 1}}, {:error, {:qa_tool, "app_crashed", "exit 9"}}]}))
      :ok = RunStore.clear()
      answers(%{"plan" => [{:write, plan([1])}], "review" => [{:verdict, @pass}]})
      assert {:ok, %{result: %{verdict: :blocked, reason: reason}}} = placed_pass(ctx, {:ok, %{"opened" => %{}}})
      assert reason =~ "app_crashed"
    end

    test "the places the change reaches are opened with no agent, and the step names each that failed and why", ctx do
      tools = Application.get_env(:symphony_elixir, @tools)

      for {answer, outcome, output} <- [
            {{:ok, %{"checked" => []}}, "passed", nil},
            {{:ok, %{"checked" => [%{"place" => "home"}, %{"place" => "ticket", "problem" => "place_not_shown: x"}]}}, "failed", "- `ticket` failed: place_not_shown: x"},
            {{:error, {:qa_tool, "qa_places_failed", "no base"}}, "failed", "no base"}
          ] do
        :ok = RunStore.clear()
        Application.put_env(:symphony_elixir, @tools, Map.put(tools, "qa_check_places", answer))
        answers(%{"plan" => [{:write, plan([1, 2])}], "review" => [{:verdict, @pass}]})
        assert {:ok, _result} = run(ctx)
        assert [%{outcome: ^outcome}] = for(%{payload: %{step_id: "places"} = payload} <- events("step.completed"), do: payload)
        # The pass goes on: the review judges it.
        review = Enum.find(turns(), &(&1.id == "review")).prompt
        if output, do: assert(review =~ output)
      end
    end

    test "an app that runs but checked unhealthy is handed with what the check found", ctx do
      tools = Application.get_env(:symphony_elixir, @tools)
      check = {:seq, [{:ok, %{"healthy" => true}}, {:ok, %{"healthy" => false, "problems" => ["not responding"]}}]}
      Application.put_env(:symphony_elixir, @tools, Map.put(tools, "qa_check_app", check))
      answers(%{"plan" => [{:write, plan([1])}], "review" => [{:verdict, @pass}]})

      assert {:ok, _result} = run(ctx, %{journey: %{source: "the ticket", text: "1. Open it.", steps: walkthrough([1])}})
      turns = Map.new(turns(), &{&1.id, &1.prompt})
      assert turns["walk_1"] =~ ~s|`mcp__symphony__ui_app_status` found it unhealthy at start: {"healthy":false,"problems":["not responding"]}.|

      # Not running and checked unhealthy: the check's problems say why.
      Application.put_env(:symphony_elixir, @tools, Map.put(tools, "qa_check_app", check))
      Application.put_env(:symphony_elixir, :qa_steps_test_running, [])
      answers(%{"plan" => [{:write, plan([1])}], "review" => [{:verdict, @pass}]})
      :ok = RunStore.clear()
      assert {:ok, _result} = run(ctx, %{journey: %{source: "the ticket", text: "1. Open it.", steps: walkthrough([1])}})
      turns = Map.new(turns(), &{&1.id, &1.prompt})
      assert turns["walk_1"] =~ "(qa_app_not_running: the app it launched (PID 4242) is not running: not responding)"
    end

    # Each session but the launch step's is handed the app that runs.
    defp hand_on_the_app do
      tools = Application.get_env(:symphony_elixir, @tools)
      launched = {:ok, %{"pid" => 4242, "root" => 1}}
      reused = {:ok, %{"pid" => 4242, "root" => 1, "reused" => true}}
      Application.put_env(:symphony_elixir, @tools, Map.put(tools, "qa_launch_app", {:seq, [launched, reused]}))
    end

    test "a step that does not pass on an app another session drove runs once more on a fresh launch, which counts, and both are told", ctx do
      hand_on_the_app()
      failed = %{status: "fail", actual: "A sheet covers the page", why: "A sheet covers the page", details: "The save sheet stayed up", evidence: ["sheet.png"]}
      failed = Map.merge(FakeAgent.pass_answer(), failed)
      walks = %{"walk_1" => [{:write, FakeAgent.pass_answer()}], "walk_2" => [{:write, failed}]}
      answers(Map.merge(walks, %{"plan" => [{:write, plan([1, 2])}], "review" => [{:verdict, @pass}]}))

      assert {:ok, %{result: %{verdict: :pass}}} = run(ctx)
      turns = turns()
      assert Enum.map(turns, & &1.id) == ["plan", "walk_1", "walk_2", "walk_2_fresh", "design_check", "review"]
      prompts = Map.new(turns, &{&1.id, &1.prompt})

      # The launch step's app no session drove yet: where its launch put it.
      assert prompts["walk_1"] =~ "Symphony started it for this session"
      assert prompts["walk_2"] =~ "it stayed open from the step before (start 4242), running now, on the default fixtures"
      assert prompts["walk_2"] =~ "not where a launch puts it: go to the place your step starts at first."
      assert prompts["walk_2_fresh"] =~ "This is the step's second run."
      assert prompts["walk_2_fresh"] =~ "Step 2: open page 2."

      # Only the second run's launch is asked for anew.
      assert session_launches(tool_calls()) == [%{"fresh" => true}, %{}, %{}, %{"fresh" => true}, %{}]

      completed = for %{payload: %{step_id: "walk_2" <> _} = payload} <- events("step.completed"), do: payload

      assert [
               %{step_id: "walk_2", result: %{status: "fail", actual: "A sheet covers the page"}, reason: "It did not pass on an app that stayed open from the step before" <> _},
               %{step_id: "walk_2_fresh", result: %{status: "pass"}} = second
             ] = completed

      assert hd(completed).reason =~ "runs once more on a fresh launch, and the review judges both runs"
      assert second.title =~ "again on a fresh launch"
      refute Map.has_key?(second, :reason)

      # The review reads both answers whole, the first named as such, and how each step ended.
      assert prompts["review"] =~ "): passed: fail: A sheet covers the page. It did not pass on an app that stayed open"
      [answers, ended] = String.split(prompts["review"], "Symphony's own steps of this pass")
      [first, second_answer] = answers |> String.split("walk_2_fresh", parts: 2)
      assert first =~ "first run, on an app that stayed open"
      assert prompts["review"] =~ ~r/A step that answered `?fail`? on an app that stayed open and then passed on a fresh launch/
      for told <- ["A sheet covers the page", "The save sheet stayed up", "sheet.png"], do: assert(first =~ told)
      assert second_answer =~ "again on a fresh launch"
      assert ended =~ "`walk_2_fresh`"
    end

    test "a step that ran while a person held the VM's desktop runs once more on a fresh launch, and that run counts", ctx do
      tools = Application.get_env(:symphony_elixir, @tools)
      # walk_1, walk_2, walk_2_fresh (the person still holds it), design_check.
      held = {:seq, [{:ok, %{"controlled" => false}}, {:ok, %{"controlled" => true}}, {:ok, %{"controlled" => true}}, {:ok, %{"controlled" => false}}]}
      Application.put_env(:symphony_elixir, @tools, Map.put(tools, "qa_desktop_controlled", held))
      walks = %{"walk_1" => [{:write, FakeAgent.pass_answer()}], "walk_2" => [{:write, FakeAgent.pass_answer()}]}
      answers(Map.merge(walks, %{"plan" => [{:write, plan([1, 2])}], "review" => [{:verdict, @pass}]}))

      assert {:ok, %{result: %{verdict: :pass}}} = run(ctx)
      turns = turns()
      assert Enum.map(turns, & &1.id) == ["plan", "walk_1", "walk_2", "walk_2_fresh", "design_check", "review"]
      prompts = Map.new(turns, &{&1.id, &1.prompt})
      assert prompts["walk_2_fresh"] =~ "A person took control of the desktop while the first ran"
      refute prompts["walk_2_fresh"] =~ "stayed open from the step before it and did not pass"

      # Asked from each app step's start; a second run held too says so and is not run again.
      asked = for {"qa_desktop_controlled", args} <- tool_calls(), do: args["since"]
      assert length(asked) == 4
      assert Enum.all?(asked, &match?({:ok, _at, 0}, DateTime.from_iso8601(&1)))

      completed = for %{payload: %{step_id: "walk_2" <> _} = payload} <- events("step.completed"), do: payload
      assert [%{step_id: "walk_2", reason: reason}, %{step_id: "walk_2_fresh", result: %{status: "pass"}, reason: again}] = completed
      assert reason == "A person took control of the VM's desktop while it ran: it runs once more on a fresh launch, and that run counts"
      assert again == "A person held the VM's desktop during this run too: what it saw may be theirs"
      assert prompts["review"] =~ "first run, while a person held the desktop"
    end

    test "a step whose desktop the host agent could not read runs once, and its result says why", ctx do
      tools = Application.get_env(:symphony_elixir, @tools)
      unreadable = {:error, {:qa_tool, "desktop_unreadable", "the host agent answered 500: boom"}}
      Application.put_env(:symphony_elixir, @tools, Map.put(tools, "qa_desktop_controlled", {:seq, [{:ok, %{"controlled" => false}}, unreadable, {:ok, %{}}]}))
      walks = %{"walk_1" => [{:write, FakeAgent.pass_answer()}], "walk_2" => [{:write, FakeAgent.pass_answer()}]}
      answers(Map.merge(walks, %{"plan" => [{:write, plan([1, 2])}], "review" => [{:verdict, @pass}]}))

      assert {:ok, %{result: %{verdict: :pass}}} = run(ctx)
      assert Enum.map(turns(), & &1.id) == ["plan", "walk_1", "walk_2", "design_check", "review"]
      completed = for %{payload: %{step_id: "walk_2"} = payload} <- events("step.completed"), do: payload

      assert [%{reason: "Symphony could not tell whether a person held the VM's desktop during this run (desktop_unreadable: the host agent answered 500: boom)"}] =
               completed
    end

    test "an app a session started itself, Symphony's launch having failed, stayed open for the next step", ctx do
      tools = Application.get_env(:symphony_elixir, @tools)
      launched = {:ok, %{"pid" => 4242, "root" => 1}}
      failed_launch = {:error, {:qa_tool, "app_not_started", "port taken"}}
      # The driver counts the start the agent made when it hands that app on.
      agents = {:ok, %{"pid" => 4242, "root" => 1, "reused" => true}}
      Application.put_env(:symphony_elixir, @tools, Map.put(tools, "qa_launch_app", {:seq, [launched, failed_launch, agents, launched]}))
      failed = Map.merge(FakeAgent.pass_answer(), %{status: "fail", actual: "A sheet covers the page", why: "A sheet covers the page"})
      passed = [{:write, FakeAgent.pass_answer()}]
      walks = %{"walk_1" => passed, "walk_2" => [{:write, failed}], "walk_2_fresh" => passed}
      answers(Map.merge(walks, %{"plan" => [{:write, plan([1, 2])}], "review" => [{:verdict, @pass}]}))

      assert {:ok, _result} = run(ctx)
      turns = turns()
      assert Enum.map(turns, & &1.id) == ["plan", "walk_1", "walk_2", "walk_2_fresh", "design_check", "review"]
      prompts = Map.new(turns, &{&1.id, &1.prompt})
      assert prompts["walk_1"] =~ "Symphony could not start it for this session"
      assert prompts["walk_2"] =~ "it stayed open from the step before"
    end

    test "a step that fails on its own launch, or passes or lacks something on any, runs once", ctx do
      failed = Map.merge(FakeAgent.pass_answer(), %{status: "fail", why: "It broke"})
      answers(%{"plan" => [{:write, plan([1, 2])}], "walk" => [{:write, failed}], "review" => [{:verdict, @fail}]})
      assert {:ok, _result} = run(ctx)
      assert Enum.map(turns(), & &1.id) == ["plan", "walk_1", "walk_2", "design_check", "review"]

      hand_on_the_app()
      :ok = RunStore.clear()
      lacking = Map.merge(FakeAgent.pass_answer(), %{status: "unprovable", why: "Needs the live server"})
      answers(%{"plan" => [{:write, plan([1, 2])}], "walk" => [{:write, lacking}], "review" => [{:verdict, @fail}]})
      assert {:ok, _result} = run(ctx)
      assert Enum.map(turns(), & &1.id) == ["plan", "walk_1", "walk_2", "design_check", "review"]
    end

    test "of a group, only the steps that did not pass run again; a second run with no answer leaves the first's", ctx do
      hand_on_the_app()
      walk = for %{step: number} = brief <- plan([1, 2, 3]).walk, do: if(number == 1, do: brief, else: Map.put(brief, :group, "board"))
      pass = FakeAgent.pass_answer()
      group = %{results: [Map.put(pass, :step, 2), Map.merge(pass, %{step: 3, status: "blocked", actual: "No card is left", why: "No card is left"})]}

      settled = fn second ->
        :ok = RunStore.clear()
        walks = %{"walk_2_3" => [{:write, group}], "walk_2_3_fresh" => [second]}
        answers(Map.merge(walks, %{"plan" => [{:write, plan([1], %{walk: walk})}], "review" => [{:verdict, @pass}]}))
        assert {:ok, _result} = run(ctx, %{journey: %{source: "the ticket", text: "", steps: walkthrough([1, 2, 3])}})
        Map.new(turns(), &{&1.id, &1.prompt})
      end

      prompts = settled.({:write, pass})
      assert prompts["walk_2_3_fresh"] =~ "Step 3: open page 3."
      refute prompts["walk_2_3_fresh"] =~ "Step 2: open page 2."
      [answers, ended] = String.split(prompts["review"], "Symphony's own steps of this pass")
      assert answers =~ "walkthrough step 2"
      assert answers =~ ~r/walkthrough step 3, first run, on an app that stayed open.*No card is left/s
      refute answers =~ "walkthrough step 2, first run"
      assert ended =~ "blocked: No card is left. It did not pass on an app that stayed open from the step before (walkthrough step 3): it runs once more on a fresh launch, and that run counts"

      hand_on_the_app()
      prompts = settled.(:nothing)
      [answers, ended] = String.split(prompts["review"], "Symphony's own steps of this pass")
      assert answers =~ "No card is left"
      assert ended =~ ~r/`walk_2_3_fresh` .*: failed: no answer was written/
    end

    test "a step that gives no answer, and a design check that fails, run again too, and the second design check is the pass's", ctx do
      hand_on_the_app()
      # A host's answer folder may be deep: what matters after its path is told all the same.
      ctx = %{ctx | tmp_dir: Path.join([ctx.tmp_dir, String.duplicate("a", 200), String.duplicate("b", 200)])}
      File.mkdir_p!(ctx.tmp_dir)
      judged = %{expected: "the design", actual: "seen", why: "The row is taller", details: "", evidence: [], checks: ["d1"]}
      seen = fn status -> Map.put(judged, :status, status) end

      answers(%{
        "plan" => [{:write, plan([1, 2])}],
        "walk_2" => [:nothing],
        "walk_2_fresh" => [{:write, FakeAgent.pass_answer()}],
        "design_check" => [{:write, seen.("fail")}],
        "design_check_fresh" => [{:write, seen.("pass")}],
        "review" => [{:verdict, @pass}]
      })

      assert {:ok, %{result: %{design: %{status: "pass", checks: ["d1"]}}}} = run(ctx)
      turns = turns()
      assert Enum.map(turns, & &1.id) == ["plan", "walk_1", "walk_2", "walk_2", "walk_2_fresh", "design_check", "design_check_fresh", "review"]
      assert Enum.find(turns, &(&1.id == "design_check_fresh")).prompt =~ "judge each of these files, and no other entry"
      failed = Enum.find(events("step.completed"), &(&1.payload.step_id == "walk_2")).payload
      assert %{outcome: "failed", reason: "gave no answer Symphony takes: no answer was written to " <> _path, reason_detail: why} = failed
      assert why =~ ctx.tmp_dir
      assert why =~ "runs once more on a fresh launch, and that run counts"
    end

    test "a step handed the app in its setting is told the setting, and not that its page is open", ctx do
      hand_on_the_app()
      setting = %{source: "fixture", fixture: "running", page: %{view: "tickets"}, window: %{width: 1440, height: 900}, appearance: "dark"}
      steps = for step <- walkthrough([1, 2]), do: Map.merge(step, %{check_id: "c#{step.number}", setting: setting})
      File.mkdir_p!(Path.join(ctx.worktree, "macos/Tests/Fixtures/director-app/running"))
      answers(%{"plan" => [{:write, plan([1, 2])}], "review" => [{:verdict, @pass}]})
      assert {:ok, _result} = run(ctx, %{journey: %{source: "the plan", text: "", steps: steps}})
      prompts = Map.new(turns(), &{&1.id, &1.prompt})
      assert prompts["walk_1"] =~ "open on its Tickets page"
      assert prompts["walk_2"] =~ "running now, in this step's setting: on the fixture `running`, dark appearance, its window at 1440×900 px. Its page,"
      refute prompts["walk_2"] =~ "open on its Tickets page"
    end

    test "an app that could not be handed on is told with why on the step that started it again", ctx do
      tools = Application.get_env(:symphony_elixir, @tools)
      why = "timeout: no answer"
      Application.put_env(:symphony_elixir, @tools, Map.put(tools, "qa_launch_app", {:ok, %{"pid" => 4242, "root" => 1, "not_reused" => why}}))
      answers(%{"plan" => [{:write, plan([1, 2])}], "review" => [{:verdict, @pass}]})
      assert {:ok, _result} = run(ctx)
      walk = Enum.find(events("step.completed"), &(&1.payload.step_id == "walk_2"))
      assert walk.payload.reason == "The app that ran could not be handed on, and was started again: #{why}"
      assert List.last(turns()).prompt =~ why
    end

    test "an app that did not draw the appearance it was switched to as it ran is a failed answer of the review's, though its fresh launch passes", ctx do
      tools = Application.get_env(:symphony_elixir, @tools)
      launched = {:ok, %{"pid" => 4242, "root" => 1}}
      failure = {:ok, %{"pid" => 4242, "root" => 1, "app_failure" => "its window looks as it did in light"}}
      Application.put_env(:symphony_elixir, @tools, Map.put(tools, "qa_launch_app", {:seq, [launched, launched, failure, launched]}))
      answers(%{"plan" => [{:write, plan([1, 2])}], "review" => [{:verdict, @pass}]})
      assert {:ok, _result} = run(ctx)
      walk = Enum.find(events("step.completed"), &(&1.payload.step_id == "walk_2"))
      assert walk.payload.reason == "The app failed before this step, and was started again for it: its window looks as it did in light"
      [answers, _ended] = String.split(List.last(turns()).prompt, "Symphony's own steps of this pass")
      assert answers =~ "The running app, switched to another appearance"
      assert answers =~ ~r/"status": ?"fail"/
      assert answers =~ "its window looks as it did in light"
    end

    test "c3: a walk session's instructions say the app is already in its setting, and never to relaunch to reach it" do
      walk = StepPrompts.prompt("macos_app", "walk")
      assert walk =~ "in your step's setting: in the launch\n  settings it names, when it names any, with its window at its size."
      assert walk =~ "When the setting names a\n  place, Symphony has put the app on it and checked that it shows: start your step there."
      assert walk =~ "may not be on the page its launch opened: go to the page your step starts\n  from. Do not quit and relaunch it to reach that setting."
      assert walk =~ "`{{tool:ui_appearance}}` (it answers once the app has redrawn), never a relaunch"
      refute walk =~ "on the default fixtures, at the QA target: in its"
      refute walk =~ "After each launch you make, call `qa_resize_window`"
      refute walk =~ "When the brief's `launch` asks\n  for something else"

      # A step with no setting still reaches its brief's state by a relaunch.
      assert walk =~
               "A step with no setting in the plan gets\n  the app at the QA target (below), as it starts by itself: when its brief's `launch` names a launch\n  setting or another window size, relaunch it"
    end
  end

  describe "a pass after one that approved some steps" do
    defp approved_before(numbers, design \\ nil), do: %{approved: %{walk: %{head: "feedbeef000011112222", numbers: numbers}, design: design}}
    defp stands(entries), do: %{stands: for({number, why} <- entries, do: %{step: number, why: why})}
    defp steps_named(result, number), do: Enum.filter(result.steps, &PlanCheck.names_step?(&1.name, %{number: number}))

    test "a step the plan leaves standing gets no session and is in the verdict as passed, once", ctx do
      answers(%{"plan" => [{:write, plan([2], stands([{1, "Only the form's CSS changed."}]))}], "review" => [{:verdict, @pass}]})
      assert {:ok, %{result: %{verdict: :pass} = result}} = run(ctx, approved_before([1]))

      turns = turns()
      assert Enum.map(turns, & &1.id) == ["plan", "walk_2", "design_check", "review"]
      assert hd(turns).prompt =~ "Steps the QA pass on feedbeef0000 approved: step 1. Read what changed since (`git diff feedbeef0000 HEAD`)"
      assert List.last(turns).prompt =~ "- Walkthrough step 1: Not walked again: the QA pass on feedbeef0000 approved it, and nothing changed it since. Only the form's CSS changed."

      assert [%{name: "Walkthrough step 1", status: "pass", details: "Not walked again: " <> _why}] = steps_named(result, 1)
      planned = Enum.find(events("step.completed"), &(&1.payload.step_id == "plan"))
      assert [%{title: "Walkthrough step 1", why: "Not walked again: " <> _said}] = planned.payload.plan.skips
    end

    test "a failure the review saw on a step that stands is kept", ctx do
      failed = Map.put(@fail, "steps", [%{"name" => "Step 1", "status" => "fail", "details" => "It crashed."}])
      answers(%{"plan" => [{:write, plan([2], stands([{1, "Untouched."}]))}], "review" => [{:verdict, failed}]})
      assert {:ok, %{result: %{verdict: :fail} = result}} = run(ctx, approved_before([1]))
      assert [%{status: "fail", details: "It crashed."}] = steps_named(result, 1)
    end

    test "a plan that leaves standing what no pass approved, or without a why, is asked again; a briefed step is walked", ctx do
      wrong = {:write, plan([1], stands([{2, "Untouched."}]))}
      right = {:write, plan([1, 2], stands([{1, "Untouched."}]))}
      answers(%{"plan" => [wrong, right], "review" => [{:verdict, @pass}]})
      assert {:ok, _result} = run(ctx, approved_before([1]))
      assert [_first, again, %{id: "walk_1"}, %{id: "walk_2"} | _rest] = turns()
      assert again.prompt =~ "`stands` names walkthrough step 2, which the last QA verdict did not pass: brief it in `walk`"

      answers(%{"plan" => [{:write, plan([2], stands([{1, " "}]))}, {:write, plan([1, 2])}], "review" => [{:verdict, @pass}]})
      assert {:ok, _result} = run(ctx, approved_before([1]))
      assert Enum.at(turns(), 1).prompt =~ "`stands` says no `why` for walkthrough step 1"
    end

    test "a first pass is told of no approved step, and `stands` is refused there", ctx do
      answers(%{"plan" => [{:write, plan([2], stands([{1, "Untouched."}]))}, {:write, plan([1, 2])}], "review" => [{:verdict, @pass}]})
      assert {:ok, _result} = run(ctx)
      [first, again | _rest] = turns()
      refute first.prompt =~ "approved: step"
      assert again.prompt =~ "`stands` names walkthrough step 1"
    end

    test "the design check is given the pictures that differ from those judged, and names the rest", ctx do
      judged = %{"head" => "feedbeef000011112222", "files" => ["gallery/card-1-dark.png"]}

      for {files, more} <- [{["gallery/button-1-dark.png"], %{}}, {[], %{}}, {["gallery/button-1-dark.png"], %{"no_base" => "it has no gallery"}}] do
        Application.put_env(:symphony_elixir, :qa_steps_test_gallery, {:ok, FakeDriver.gallery_changed(Map.merge(%{"files" => files, "judged" => judged}, more))})
        answers(%{"plan" => [{:write, plan([1, 2])}], "review" => [{:verdict, @pass}]})
        assert {:ok, _result} = run(ctx)
        turns = turns()
        design = Enum.find(turns, &(&1.id == "design_check"))
        assert design.prompt =~ "The same as the design check on feedbeef0000 judged, so not judged again. Open one only when an open finding is on it:\n- gallery/card-1-dark.png"
        assert List.last(turns).prompt =~ "1 of them the same as the pass on feedbeef0000 judged, not judged again."
      end
    end

    test "says when the pictures judged before could not be read, and every one is judged", ctx do
      unread = %{"judged" => %{"head" => "feedbeef000011112222", "why" => "none are kept"}}
      Application.put_env(:symphony_elixir, :qa_steps_test_gallery, {:ok, FakeDriver.gallery_changed(unread)})
      answers(%{"plan" => [{:write, plan([1, 2])}], "review" => [{:verdict, @pass}]})
      assert {:ok, _result} = run(ctx)
      assert List.last(turns()).prompt =~ "All to judge: those the pass on feedbeef0000 judged could not be read (none are kept)."
    end

    test "with nothing new to judge the design check is skipped after one that passed, and runs after one that failed", ctx do
      Application.put_env(:symphony_elixir, :qa_steps_test_gallery, {:ok, FakeDriver.gallery_changed(%{"files" => []})})

      for {status, design_check?} <- [{"pass", false}, {"fail", true}] do
        answers(%{"plan" => [{:write, plan([1, 2], %{screens: []})}], "review" => [{:verdict, @pass}]})
        assert {:ok, _result} = run(ctx, approved_before([], %{head: "feedbeef0000", status: status}))
        assert Enum.any?(turns(), &(&1.id == "design_check")) == design_check?
      end
    end
  end

  describe "Symphony's check of the plan before any session (TP-1672)" do
    defp live_setting, do: %{source: "live", fixture: nil, page: "Home", window: %{width: 1440, height: 900}, appearance: "dark"}

    defp set_live(targets, numbers), do: for(t <- targets, do: if(t.number in numbers, do: Map.merge(t, %{check_id: "c#{t.number}", setting: live_setting()}), else: t))

    defp needs_plan(briefs), do: plan([], %{walk: for({number, extra} <- briefs, do: Map.merge(%{step: number, where: "Board", do: "Drag a card", expect: "It moves"}, extra))})

    defp walks(turns), do: for(%{id: "walk_" <> _ = id} <- turns, do: id)

    defp marked_step(result, name), do: Enum.find(result.steps, &(&1.name == name))

    test "a step set to the live server on a pass without one is marked from its setting before the plan session, and no session walks it", ctx do
      answers(%{"plan" => [{:write, plan([2])}], "review" => [{:verdict, @pass}]})

      steps = set_live(walkthrough([1, 2]), [1])
      assert {:ok, %{result: result}} = run(ctx, %{journey: %{source: "the plan", text: "", steps: steps}})
      turns = turns()
      assert Enum.map(turns, & &1.id) == ["plan", "walk_2", "design_check", "review"]

      [plan_turn | _rest] = turns
      needed = "Walkthrough step 1 (check c1): Symphony marked it before any session: it needs the live server, which this pass does not run."
      assert plan_turn.prompt =~ "Steps Symphony marked `unprovable` before this session, from their setting (no brief, no walk):\n- " <> needed
      assert plan_turn.prompt =~ "- The live server: this pass does not run it."
      refute plan_turn.prompt =~ "- Step 1: Step 1: open page 1."

      review_turn = List.last(turns)
      assert review_turn.prompt =~ "Steps Symphony marked `unprovable` before any walk session"
      assert review_turn.prompt =~ needed

      assert %{status: "unprovable", needs: ["the live server, which this pass does not run"], details: details} = marked_step(result, "Walkthrough step 1 (check c1)")
      assert details =~ "it needs the live server"
      # The review's own "Step 1" names the marked walkthrough step, so only Symphony's entry stays.
      refute marked_step(result, "Step 1")
      assert [%{status: "unprovable"}] = Enum.filter(result.steps, &PlanCheck.names_step?(&1.name, %{number: 1, check_id: "c1"}))
    end

    test "a review's recheck of a step Symphony marked is refused and asked again, and no session walks it", ctx do
      recheck = %{recheck: [%{step: "1", where: "Home"}, %{step: 2, where: "Page 2"}]}

      answers(%{
        "plan" => [{:write, plan([2])}],
        "review" => [{:write, recheck}, {:write, %{recheck: [%{step: 2, where: "Page 2"}]}}, {:verdict, @pass}]
      })

      steps = set_live(walkthrough([1, 2]), [1])
      assert {:ok, %{result: result}} = run(ctx, %{journey: %{source: "the plan", text: "", steps: steps}})
      turns = turns()
      assert Enum.map(turns, & &1.id) == ["plan", "walk_2", "design_check", "review", "review", "recheck_1_1", "review"]

      refused = Enum.at(turns, 4)
      assert refused.prompt =~ "`recheck` names steps Symphony marked `unprovable` before any walk session, which get no session: Walkthrough step 1 (check c1)"
      assert Enum.at(turns, 3).prompt =~ "and ask no recheck of one:"
      assert Enum.at(turns, 5).prompt =~ "Page 2"
      refute Enum.at(turns, 5).prompt =~ "Step 1: open page 1."
      assert marked_step(result, "Walkthrough step 1 (check c1)").status == "unprovable"
    end

    test "a pass whose walked steps the setting marks every one walks none, and is no pass with nothing on screen", ctx do
      answers(%{"plan" => [{:write, plan([], %{needs_app: false, screens: []})}], "review" => [{:verdict, @pass}]})

      steps = set_live(walkthrough([1, 2]), [1, 2])
      assert {:ok, %{result: result}} = run(ctx, %{journey: %{source: "the plan", text: "", steps: steps}})
      assert Enum.map(turns(), & &1.id) == ["plan", "design_check", "review"]
      refute Map.has_key?(result, :scope)
      assert ["unprovable", "unprovable"] == for(name <- ["Walkthrough step 1 (check c1)", "Walkthrough step 2 (check c2)"], do: marked_step(result, name).status)
    end

    test "a step whose brief needs a tool the driver lacks is marked before the first walk, and a group that loses every step starts no session", ctx do
      drag = %{needs: [%{kind: "tool", name: "ui_pinch"}]}

      answers(%{
        "plan" => [
          {:write, needs_plan([{1, Map.put(drag, :group, "board")}, {2, Map.put(drag, :group, "board")}, {3, %{group: "list"}}, {4, %{group: "list", needs: [%{kind: "tool", name: "ui_click"}]}}])}
        ],
        "walk_3_4" => [{:write, %{results: [result(3, "pass"), result(4, "pass")]}}],
        "review" => [{:verdict, @pass}]
      })

      assert {:ok, %{result: result}} = run(ctx, %{journey: %{source: "the ticket", text: "1.", steps: walkthrough([1, 2, 3, 4])}})
      assert walks(turns()) == ["walk_3_4"]

      for number <- [1, 2] do
        assert %{status: "unprovable", needs: ["the QA tool `ui_pinch`, which the runner does not have"]} = marked_step(result, "Walkthrough step #{number}")
      end

      # The plan's answer is recorded as it came.
      assert [%{payload: %{outcome: "passed"}}] = Enum.filter(events("step.completed"), &(&1.payload.step_id == "plan"))
    end

    test "a pass whose plan says none of its walked steps can be done starts no walk session", ctx do
      answers(%{
        "plan" => [
          {:write,
           needs_plan([
             {1, %{needs: [%{kind: "server"}]}},
             {2, %{needs: [%{kind: "fixture_page", fixture: "macos/Tests/Fixtures/absent", page: "Queue"}]}}
           ])}
        ],
        "review" => [{:verdict, %{"verdict" => "pass", "summary" => "Nothing was walked."}}]
      })

      assert {:ok, %{result: result}} = run(ctx, %{journey: %{source: "the ticket", text: "1.", steps: walkthrough([1, 2])}})
      assert walks(turns()) == []
      assert marked_step(result, "Walkthrough step 1").needs == ["the live server, which this pass does not run"]
      assert marked_step(result, "Walkthrough step 2").needs == ["the fixture `macos/Tests/Fixtures/absent` (page Queue), which this pass's worktree does not hold"]
    end

    test "a brief's needs in another shape is refused and asked again", ctx do
      answers(%{
        "plan" => [{:write, needs_plan([{1, %{needs: "a drag tool"}}])}, {:write, needs_plan([{1, %{}}])}],
        "review" => [{:verdict, @pass}]
      })

      assert {:ok, _result} = run(ctx, %{journey: %{source: "the ticket", text: "1.", steps: walkthrough([1])}})
      [first, second | _rest] = turns = turns()
      assert {first.id, second.id} == {"plan", "plan"}
      assert second.prompt =~ "Your last answer was refused: each brief's `needs` must be a list of objects"
      assert "walk_1" in walks(turns)
    end

    test "the verdict carries a marked step as Symphony marked it, whatever the review wrote for it", ctx do
      verdict = %{"verdict" => "pass", "summary" => "Fine.", "steps" => [%{"name" => "walkthrough step 1", "status" => "pass"}, %{"name" => "Step 2", "status" => "pass"}]}
      answers(%{"plan" => [{:write, needs_plan([{1, %{needs: [%{kind: "server"}]}}, {2, %{}}])}], "review" => [{:verdict, verdict}]})

      assert {:ok, %{result: result}} = run(ctx, %{journey: %{source: "the ticket", text: "1.", steps: walkthrough([1, 2])}})
      assert Enum.map(result.steps, &{&1.name, &1.status}) == [{"Step 2", "pass"}, {"Walkthrough step 1", "unprovable"}]
    end

    test "a walk that finds mid-walk that it lacks what the step needs answers unprovable, and it is taken", ctx do
      unprovable = %{status: "unprovable", expected: "A card moves", actual: "needs the QA tool qa_drag", why: "Needs the QA tool qa_drag", details: "fixture: board", evidence: []}
      answers(%{"plan" => [{:write, plan([1])}], "walk" => [{:write, unprovable}], "review" => [{:verdict, @pass}]})

      assert {:ok, _result} = run(ctx, %{journey: %{source: "the ticket", text: "1.", steps: walkthrough([1])}})
      assert walks(turns()) == ["walk_1"]
      assert [%{payload: %{result: %{status: "unprovable"}}}] = Enum.filter(events("step.completed"), &(&1.payload.step_id == "walk_1"))
    end
  end

  defp flush_tools do
    receive do
      {:tool, _driver, _tool, _args} -> flush_tools()
      {:session_started, _worktree, _opts} -> flush_tools()
    after
      0 -> :ok
    end
  end
end
