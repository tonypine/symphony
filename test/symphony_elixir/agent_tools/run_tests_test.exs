defmodule SymphonyElixir.AgentTools.RunTestsTest do
  use SymphonyElixir.TestSupport

  alias SymphonyElixir.AgentTools.RunTests
  alias SymphonyElixir.Codex.DynamicTool
  alias SymphonyElixir.RepoManifest
  alias SymphonyElixir.RepoManifest.{Scenario, Toolchain}
  alias SymphonyElixir.Runner.ReportBuffer
  alias SymphonyElixir.TicketEvents

  @repo_key "default"
  @issue_id "issue-run-tests"

  @exunit %{"name" => "exunit", "test_files" => ["test/**/*_test.exs"], "run" => "mix test {files}", "tool" => "exunit", "source" => "s"}
  @app_exunit %{"name" => "app tests", "test_files" => ["app/test/**/*_test.exs"], "run" => "mix test {files}", "dir" => "app", "when" => ["test/**"], "tool" => "exunit", "source" => "s"}
  @swift %{"name" => "swift tests", "test_files" => ["macos/Tests/**/*.swift"], "run" => "swift test", "hosts" => ["macos"], "tool" => "swift", "source" => "s"}
  @manifest %RepoManifest{version: 6, toolchains: [%Toolchain{host: :linux, tests: [@exunit, @app_exunit, @swift]}]}

  @failing """
    1) test adds (AppTest)
       test/a_test.exs:4
       Assertion with == failed
       left:  1
       right: 2

  Finished in 0.2 seconds
  3 tests, 1 failure, 1 skipped
  """

  setup do
    :ok = RunStore.clear()
    :ok = put_ticket_record(@issue_id, @repo_key)

    workspace = Path.join(System.tmp_dir!(), "run-tests-#{System.unique_integer([:positive])}")
    for path <- ["mix.exs", "test/a_test.exs", "test/b_test.exs", "lib/app.ex", "macos/Tests/AppTests.swift"], do: write!(workspace, path)
    on_exit(fn -> File.rm_rf(workspace) end)

    test_pid = self()

    runner = fn command, _dir, _env, _timeout_ms ->
      send(test_pid, {:ran, command})
      {:ok, {Process.get(:test_output, @failing), 2}}
    end

    %{workspace: workspace, runner: runner}
  end

  defp write!(workspace, path) do
    File.mkdir_p!(Path.dirname(Path.join(workspace, path)))
    File.write!(Path.join(workspace, path), "")
  end

  defp session(ctx, extra \\ []) do
    [issue: %Issue{id: @issue_id, identifier: "TP-1"}, workspace: ctx.workspace, run_id: "run-1", run_kind: "implementation", host: :linux, test_command_runner: ctx.runner, manifest: @manifest]
    |> Keyword.merge(extra)
  end

  defp call(args, opts) do
    response = DynamicTool.execute("run_tests", args, opts)
    {response["success"], Jason.decode!(response["output"])}
  end

  defp machine_event!(type, payload), do: {:ok, _event} = TicketEvents.record(@repo_key, @issue_id, type, payload, run_id: "run-1")

  test "the host end-to-end jobs' scripted agent calls it with a test file its fixture's manifest runs", ctx do
    for {script, fixture} <- [{"linux-run.json", "repo"}, {"macos-run.json", "mac_repo"}] do
      replies = Path.expand("../../../scripts/ci/host-e2e/" <> script, __DIR__) |> File.read!() |> Jason.decode!()
      [arguments] = for reply <- replies, %{"name" => "mcp__symphony__run_tests", "input" => input} <- reply, do: input
      workspace = Path.expand("../../fixtures/remote_run_e2e/" <> fixture, __DIR__)
      {:ok, manifest} = workspace |> Path.join(".symphony/manifest.yml") |> File.read!() |> RepoManifest.parse()
      Process.put(:test_output, "1 test, 0 failures")
      :ok = RunStore.clear()
      :ok = put_ticket_record(@issue_id, @repo_key)

      assert {true, %{"ran" => ran}} = call(arguments, session(%{ctx | workspace: workspace}, manifest: manifest)), script
      assert ran == arguments["files"]
    end
  end

  test "a coding run has the tool; the reviewer and QA do not" do
    assert "run_tests" in Enum.map(DynamicTool.tool_specs(), & &1["name"])
    refute "run_tests" in Enum.map(DynamicTool.tool_specs(:read_only), & &1["name"])
    refute "run_tests" in Enum.map(DynamicTool.tool_specs(:qa), & &1["name"])
    assert RunTests.tool_spec()["description"] =~ "once per round of the code step, unless its last run in the round failed"
    assert RunTests.tool_spec()["description"] =~ "up to 3 more times"
  end

  test "it runs the files, returns the failures only and records tests.ran with the files", ctx do
    assert {true, result} = call(%{"files" => ["test/a_test.exs", "test/a_test.exs"]}, session(ctx))
    assert_received {:ran, "mix test test/a_test.exs"}
    # The app's runner matched by `when` only, with none of its tests: it would run its whole suite, so it does not run.
    refute_received {:ran, _command}

    assert %{"passed" => 1, "failed" => 1, "skipped" => 1, "excluded" => 0, "duration_ms" => 200, "ran" => ["test/a_test.exs"], "recorded" => event_id} = result
    assert result["failures"] == [%{"test" => "test adds (AppTest)", "location" => "test/a_test.exs:4", "lines" => ["Assertion with == failed", "left:  1", "right: 2"]}]

    assert [%{id: ^event_id, run_id: "run-1", payload: payload}] = RunStore.list_ticket_events(@issue_id, types: ["tests.ran"])
    assert %{passed: 1, failed: 1, skipped: 1, duration_ms: 200, files: ["test/a_test.exs"], failed_files: ["test/a_test.exs"]} = payload
  end

  test "output that is not valid UTF-8 reaches the agent with its bad bytes replaced, not as a failed call", ctx do
    Process.put(:test_output, "  1) test bytes (AppTest)\n     test/a_test.exs:4\n     got <<0xFF>> " <> <<0xFF, 0xFE>> <> "\n\n3 tests, 1 failure\n")
    assert {true, %{"failures" => [%{"lines" => lines}]}} = call(%{"files" => ["test/a_test.exs"]}, session(ctx))
    assert Enum.any?(lines, &String.contains?(&1, "\uFFFD"))
  end

  describe "a file runs once per round of the code step, and again after a failure" do
    test "a file that passed is not run again but answered as passed; another run's round is its own; a new round resets", ctx do
      Process.put(:test_output, "3 tests, 0 failures\n")
      machine_event!("run.started", %{run_id: "run-1", run_kind: "implementation"})
      assert {true, %{"failed" => 0}} = call(%{"files" => ["test/a_test.exs"]}, session(ctx))

      assert {true, %{"ran" => ["test/b_test.exs"], "passed_before" => ["test/a_test.exs"]} = answer} =
               call(%{"files" => ["test/b_test.exs", "test/a_test.exs"]}, session(ctx))

      refute Map.has_key?(answer, "not_run")

      assert {true, %{"ran" => [], "passed_before" => ["test/a_test.exs"], "message" => message}} = call(%{"files" => ["test/a_test.exs"]}, session(ctx))
      assert message == "Nothing ran again: test/a_test.exs already passed in this round of the code step."
      assert length(RunStore.list_ticket_events(@issue_id, types: ["tests.ran"])) == 2

      assert {true, _result} = call(%{"files" => ["test/a_test.exs"]}, session(ctx, run_id: "run-2"))

      machine_event!("step.started", %{step_id: "code", title: "Code", mode: "delegated"})
      assert {true, _result} = call(%{"files" => ["test/a_test.exs"]}, session(ctx))
    end

    test "a file that failed runs again up to 3 more times, then the refusal says its reruns are spent", ctx do
      machine_event!("step.started", %{step_id: "code", title: "Code", mode: "delegated"})

      for _run <- 1..4, do: assert({true, %{"failed" => 1}} = call(%{"files" => ["test/a_test.exs"]}, session(ctx)))

      assert {false, %{"error" => %{"reason" => "reruns_spent", "message" => message}}} = call(%{"files" => ["test/a_test.exs"]}, session(ctx))
      assert message =~ "test/a_test.exs failed 4 times in this round of the code step"
      assert message =~ "Commit your work and end the turn"

      machine_event!("step.started", %{step_id: "code", title: "Code", mode: "delegated"})
      assert {true, _result} = call(%{"files" => ["test/a_test.exs"]}, session(ctx))
    end

    test "a failed file that then passes is refused a further run", ctx do
      assert {true, %{"failed" => 1}} = call(%{"files" => ["test/a_test.exs"]}, session(ctx))
      Process.put(:test_output, "3 tests, 0 failures\n")
      assert {true, %{"failed" => 0}} = call(%{"files" => ["test/a_test.exs"]}, session(ctx))
      assert {true, %{"ran" => [], "passed_before" => ["test/a_test.exs"]}} = call(%{"files" => ["test/a_test.exs"]}, session(ctx))
    end

    test "a call with files that passed and files whose reruns are spent runs neither and names each", ctx do
      for _run <- 1..4, do: assert({true, _result} = call(%{"files" => ["test/a_test.exs"]}, session(ctx)))
      Process.put(:test_output, "3 tests, 0 failures\n")
      assert {true, _result} = call(%{"files" => ["test/b_test.exs"]}, session(ctx))

      assert {true, %{"ran" => [], "passed_before" => ["test/b_test.exs"], "not_run" => %{"files" => ["test/a_test.exs"], "message" => message}}} =
               call(%{"files" => ["test/a_test.exs", "test/b_test.exs"]}, session(ctx))

      assert message =~ "test/a_test.exs failed 4 times"
    end

    test "a failure names its file by a path relative to its runner's directory or to the workspace; a failure naming none fails no file of a many-file call", ctx do
      write!(ctx.workspace, "app/test/c_test.exs")
      Process.put(:test_output, "  1) test x (CTest)\n     test/c_test.exs:4\n     boom\n\n  2) test y (Other)\n     nowhere\n\n3 tests, 2 failures\n")

      assert {true, %{"failed" => 4}} = call(%{"files" => ["app/test/c_test.exs", "test/b_test.exs"]}, session(ctx))

      assert [%{payload: %{files: ran, failed_files: ["app/test/c_test.exs"]}}] = RunStore.list_ticket_events(@issue_id, types: ["tests.ran"])
      assert Enum.sort(ran) == ["app/test/c_test.exs", "test/b_test.exs"]
    end
  end

  describe "SY-60: the code step ends passed only once the run's own last run of each file passed" do
    @covered %{@exunit | "run" => "mix cover.changed {files}"} |> Map.put("coverage", true)
    @gap_line "cover.changed: SymphonyElixir.Runner.QaSteps 57.14%, uncovered: lib/symphony_elixir/runner/qa_steps.ex:40"

    setup ctx do
      runner = fn _command, _dir, _env, _timeout_ms -> {:ok, Process.get(:covered_result, {"3 tests, 0 failures\n" <> @gap_line <> "\n", 1})} end
      manifest = %RepoManifest{version: 6, toolchains: [%Toolchain{host: :linux, tests: [@covered]}]}
      %{covered: session(ctx, test_command_runner: runner, manifest: manifest)}
    end

    defp end_code_step(session, outcome \\ "passed") do
      payload = %{"step_id" => "code", "title" => "Write the code", "mode" => "delegated", "outcome" => outcome}
      payload = if outcome == "skipped", do: Map.put(payload, "reason", "Nothing to change."), else: payload
      call_tool("ticket_record", %{"type" => "step.completed", "payload" => payload}, session)
    end

    defp call_tool(name, args, opts) do
      response = DynamicTool.execute(name, args, opts)
      {response["success"], Jason.decode!(response["output"])}
    end

    test "a coverage gap is recorded with the check's own lines, holds the step, and clears on a clean rerun", ctx do
      machine_event!("step.started", %{step_id: "code", title: "Write the code", mode: "delegated"})

      assert {true, %{"passed" => 3, "failed" => 0, "errors" => [%{"lines" => lines}]}} = call(%{"files" => ["test/a_test.exs"]}, ctx.covered)
      assert @gap_line in lines
      assert [%{payload: %{coverage_gap: gap, failed_files: []}}] = RunStore.list_ticket_events(@issue_id, types: ["tests.ran"])
      assert @gap_line in gap

      assert {false, %{"error" => %{"reason" => "tests_not_passed", "message" => message}}} = end_code_step(ctx.covered)
      assert message =~ "the last run_tests of test/a_test.exs in this round did not pass"
      # Ended skipped, which the walk goes on from as passed, it is held the same way.
      assert {false, %{"error" => %{"reason" => "tests_not_passed"}}} = end_code_step(ctx.covered, "skipped")
      assert message =~ @gap_line
      assert RunStore.list_ticket_events(@issue_id, types: ["step.completed"]) == []

      # A gap counts as a failure of the files it ran: they may run again once it is closed.
      Process.put(:covered_result, {"3 tests, 0 failures\n", 0})
      assert {true, %{"failed" => 0, "ran" => ["test/a_test.exs"]}} = call(%{"files" => ["test/a_test.exs"]}, ctx.covered)
      assert {true, %{"event" => %{"type" => "step.completed"}}} = end_code_step(ctx.covered)
    end

    test "a failing test holds the step until it passes or its reruns are spent; another file passing does not clear it", ctx do
      machine_event!("step.started", %{step_id: "code", title: "Write the code", mode: "delegated"})
      assert {true, %{"failed" => 1}} = call(%{"files" => ["test/a_test.exs"]}, session(ctx))
      Process.put(:test_output, "3 tests, 0 failures\n")
      runner = fn _command, _dir, _env, _timeout_ms -> {:ok, {"3 tests, 0 failures\n", 0}} end
      assert {true, %{"failed" => 0}} = call(%{"files" => ["test/b_test.exs"]}, session(ctx, test_command_runner: runner))

      assert {false, %{"error" => %{"reason" => "tests_not_passed", "message" => message}}} = end_code_step(session(ctx))
      assert message =~ "Tests failed in test/a_test.exs"
      refute message =~ "test/b_test.exs"

      # Its reruns spent, the file no longer holds the step: the step list runs it again.
      Process.delete(:test_output)
      for _rerun <- 1..3, do: assert({true, %{"failed" => 1}} = call(%{"files" => ["test/a_test.exs"]}, session(ctx)))
      assert {true, _event} = end_code_step(session(ctx))
    end

    test "a step that is not the code step, a failed end, and a run with no tests are not held", ctx do
      machine_event!("step.started", %{step_id: "code", title: "Write the code", mode: "delegated"})
      assert {true, %{"failed" => 1}} = call(%{"files" => ["test/a_test.exs"]}, session(ctx))

      failed = %{"step_id" => "code", "title" => "Write the code", "mode" => "delegated", "outcome" => "failed", "returns_to" => "code", "reason" => "it broke"}
      assert {true, _event} = call_tool("ticket_record", %{"type" => "step.completed", "payload" => failed}, session(ctx))
      handoff = %{"step_id" => "handoff", "title" => "Hand off", "mode" => "delegated", "outcome" => "passed"}
      assert {true, _event} = call_tool("ticket_record", %{"type" => "step.completed", "payload" => handoff}, session(ctx))
      assert {true, _event} = end_code_step(session(ctx, run_id: "run-2"))
    end
  end

  describe "repeat proves a flaky test fixed" do
    # A runner whose runs end as `results` say, one each: `:passed`, `:failed` or what it returns. Past them it passes.
    defp repeating(ctx, results) do
      test = self()
      {:ok, left} = Agent.start_link(fn -> results end)

      runner = fn _command, _dir, _env, timeout_ms ->
        send(test, {:repeat, timeout_ms})
        left |> Agent.get_and_update(&{List.first(&1, :passed), Enum.drop(&1, 1)}) |> run_result()
      end

      session(ctx, test_command_runner: runner)
    end

    defp run_result(:passed), do: {:ok, {"Finished in 0.1 seconds\n3 tests, 0 failures\n", 0}}
    defp run_result(:failed), do: {:ok, {@failing, 2}}
    defp run_result(result), do: result

    defp repeats_run(count \\ 0) do
      receive do
        {:repeat, _timeout_ms} -> repeats_run(count + 1)
      after
        0 -> count
      end
    end

    defp recorded, do: for(%{payload: payload} <- RunStore.list_ticket_events(@issue_id, types: ["tests.ran"]), do: payload)

    test "a file runs as many times as asked, also one that passed before, and is recorded once", ctx do
      session = repeating(ctx, [])
      assert {true, %{"failed" => 0} = once} = call(%{"files" => ["test/a_test.exs"]}, session)
      refute Map.has_key?(once, "repeat")
      assert repeats_run() == 1

      assert {true, %{"repeat" => 5, "repeats_passed" => 5, "passed" => 3, "duration_ms" => 500} = result} = call(%{"files" => ["test/a_test.exs"], "repeat" => 5}, session)
      refute Map.has_key?(result, "failed_repeat")
      refute Map.has_key?(result, "repeats_message")
      assert repeats_run() == 5
      assert [_once, %{repeat: 5, repeats_passed: 5, files: ["test/a_test.exs"], failed_files: [], duration_ms: 500}] = recorded()

      # As many again prove nothing more; more of them do.
      assert {true, %{"ran" => [], "passed_before" => ["test/a_test.exs"]}} = call(%{"files" => ["test/a_test.exs"], "repeat" => 5}, session)
      assert repeats_run() == 0
      assert {true, %{"repeats_passed" => 6}} = call(%{"files" => ["test/a_test.exs"], "repeat" => 6}, session)
    end

    test "it stops at the first repeat that fails and names it; the failure holds the code step and may be repeated 3 more times", ctx do
      session = repeating(ctx, [:passed, :passed, :failed])

      assert {true, %{"repeat" => 10, "repeats_passed" => 2, "failed_repeat" => 3, "failed" => 1, "failures" => [%{"location" => "test/a_test.exs:4"}]}} =
               call(%{"files" => ["test/a_test.exs"], "repeat" => 10}, session)

      assert repeats_run() == 3
      assert [%{repeat: 10, repeats_passed: 2, failed_repeat: 3, failed_files: ["test/a_test.exs"]}] = recorded()
      assert {:refused, message} = RunTests.handoff_refusal(Map.new(session), %{issue_id: @issue_id, repo_key: @repo_key})
      assert message =~ "test/a_test.exs"

      failing = repeating(ctx, List.duplicate(:failed, 4))
      for _rerun <- 1..3, do: assert({true, %{"failed_repeat" => 1}} = call(%{"files" => ["test/a_test.exs"], "repeat" => 10}, failing))
      assert {false, %{"error" => %{"reason" => "reruns_spent"}}} = call(%{"files" => ["test/a_test.exs"], "repeat" => 10}, failing)
    end

    test "a failure the runner's own second try got past fails the repeat", ctx do
      session = repeating(ctx, [:passed, {:ok, {@failing, 0}}])
      assert {true, %{"failed_repeat" => 2}} = call(%{"files" => ["test/a_test.exs"], "repeat" => 3}, session)
    end

    test "a repeat that crashes with no result fails, with the counts of the one before", ctx do
      session = repeating(ctx, [:passed, {:ok, {"** (EXIT) killed\n", 1}}])

      assert {true, %{"failed_repeat" => 2, "repeats_passed" => 1, "passed" => 3, "errors" => [%{"lines" => ["** (EXIT) killed"]}]}} =
               call(%{"files" => ["test/a_test.exs"], "repeat" => 3}, session)

      assert [%{failed_repeat: 2, failed_files: ["test/a_test.exs"], passed: 3, failed: 0}] = recorded()
    end

    test "a repeat that runs out of time ends the call as no failure, and says how far it came", ctx do
      session = repeating(ctx, [:passed, {:timeout, ""}])
      assert {true, %{"repeats_passed" => 1, "repeats_message" => message} = result} = call(%{"files" => ["test/a_test.exs"], "repeat" => 3}, session)
      assert message =~ "Repeat 2 of 3 reached no result"
      refute Map.has_key?(result, "failed_repeat")
      assert [%{repeat: 3, repeats_passed: 1, failed_files: []}] = recorded()
      # It proved less than was asked: it may run again.
      assert {true, %{"repeats_passed" => 3}} = call(%{"files" => ["test/a_test.exs"], "repeat" => 3}, session)

      assert {true, %{"recorded" => nil, "repeats_passed" => 0}} = call(%{"files" => ["test/b_test.exs"], "repeat" => 3}, repeating(ctx, [{:timeout, ""}]))
    end

    test "all repeats share the time of one call", ctx do
      assert {true, _result} = call(%{"files" => ["test/a_test.exs"], "repeat" => 2}, repeating(ctx, []))
      assert_received {:repeat, first}
      assert_received {:repeat, second}
      assert second <= first and first <= SymphonyElixir.TestRunner.timeout_ms()
    end

    test "a coverage gap is the same in every repeat and stops none; it is still told", ctx do
      covered = @exunit |> Map.put("run", "mix cover.changed {files}") |> Map.put("coverage", true)
      manifest = %RepoManifest{version: 6, toolchains: [%Toolchain{host: :linux, tests: [covered]}]}
      gap = {:ok, {"3 tests, 0 failures\ncover.changed: App 50.00%\n", 1}}
      session = ctx |> repeating([gap, gap]) |> Keyword.put(:manifest, manifest)
      assert {true, %{"repeats_passed" => 2, "errors" => [_gap]}} = call(%{"files" => ["test/a_test.exs"], "repeat" => 2}, session)
      assert [%{repeats_passed: 2, coverage_gap: [_ | _]}] = recorded()
    end

    test "it is a whole number from 2 to 50", ctx do
      for repeat <- [0, 1, 51, "5", 2.5] do
        assert {false, %{"error" => %{"reason" => "invalid_repeat", "message" => message}}} = call(%{"files" => ["test/a_test.exs"], "repeat" => repeat}, repeating(ctx, []))
        assert message == "`repeat` must be a whole number from 2 to 50."
      end

      assert {false, %{"error" => %{"reason" => "invalid_files"}}} = call(%{"files" => ["lib/app.ex"], "repeat" => 2}, repeating(ctx, []))
      assert repeats_run() == 0
      assert %{"minimum" => 2, "maximum" => 50} = RunTests.tool_spec()["inputSchema"]["properties"]["repeat"]
    end
  end

  test "a runner that reaches no results is reported with its lines and recorded nowhere", ctx do
    Process.put(:test_output, "== Compilation error in file lib/app.ex ==\n** (CompileError) lib/app.ex:3: undefined function x/0\n")

    assert {true, %{"ran" => false, "recorded" => nil, "errors" => [%{"runner" => "exunit", "lines" => [_header, "** (CompileError) lib/app.ex:3: undefined function x/0"]}]}} =
             call(%{"files" => ["test/a_test.exs"]}, session(ctx))

    assert RunStore.list_ticket_events(@issue_id, types: ["tests.ran"]) == []
    assert {true, _result} = call(%{"files" => ["test/a_test.exs"]}, session(ctx))
  end

  test "it shows at most 20 failures", ctx do
    blocks = for n <- 1..22, do: "  #{n}) test t#{n} (AppTest)\n     test/a_test.exs:#{n}\n     boom\n"
    Process.put(:test_output, Enum.join(blocks, "\n") <> "\n22 tests, 22 failures\n")

    assert {true, %{"failures" => failures, "more_failures" => "and 2 more"}} = call(%{"files" => ["test/a_test.exs"]}, session(ctx))
    assert length(failures) == 20
  end

  test "a result the record refuses is still returned, with nothing recorded", ctx do
    long = "test/" <> String.duplicate("d", 200) <> "/" <> String.duplicate("e", 200) <> "/" <> String.duplicate("f", 100) <> "_test.exs"
    write!(ctx.workspace, long)

    log = capture_log(fn -> assert {true, %{"failed" => 1, "recorded" => nil}} = call(%{"files" => [long]}, session(ctx)) end)
    assert log =~ "tests.ran could not be recorded"
  end

  test "a file of helpers runs the related tests, and one no test is found for says so", ctx do
    swift = %{@swift | "run" => "swift test {test_names:--filter %}", "hosts" => ["linux"]} |> Map.put("dir", "macos")
    manifest = fn runner -> %RepoManifest{version: 6, toolchains: [%Toolchain{host: :linux, tests: [runner]}]} end
    write!(ctx.workspace, "macos/Tests/Core/Doubles.swift")
    File.write!(Path.join(ctx.workspace, "macos/Tests/Core/Doubles.swift"), "struct FakeClock {}\n")
    runner = fn command, _dir, _env, _timeout -> send(self(), {:ran, command}) && {:ok, {"", 0}} end
    session = &session(ctx, manifest: manifest.(&1), test_command_runner: runner)
    helper = %{"files" => ["macos/Tests/Core/Doubles.swift"]}

    assert {true, %{"ran" => false, "recorded" => nil, "message" => "There was no test to run, so nothing was recorded."}} = call(helper, session.(Map.put(swift, "related", "swift test --related")))
    assert_received {:ran, "swift test --related" <> _flags}
  end

  test "a file this machine does not build is refused as not run on it, and named when others ran", ctx do
    go = %{"name" => "go tests", "test_files" => ["tools/*_test.go"], "run" => "go test ./...", "dir" => "tools", "tool" => "go", "source" => "s"}
    manifest = %RepoManifest{version: 6, toolchains: [%Toolchain{host: :linux, tests: [go]}]}
    for path <- ["tools/a_test.go", "tools/a_plan9_test.go"], do: write!(ctx.workspace, path)
    passes = fn _command, _dir, _env, _timeout -> {:ok, {~s({"Action":"pass","Package":"a","Test":"TestA"}\n{"Action":"skip","Package":"a","Test":"TestB"}), 0}} end
    session = session(ctx, manifest: manifest, test_command_runner: passes)

    assert {false, %{"error" => %{"reason" => "not_run_on_this_host", "message" => message}}} = call(%{"files" => ["tools/a_plan9_test.go"]}, session)
    assert message =~ "this host does not build tools/a_plan9_test.go"
    assert {true, %{"passed" => 1, "ran" => ["tools/a_test.go"], "not_run_on_this_host" => ["tools/a_plan9_test.go"]}} = call(%{"files" => ["tools/a_test.go", "tools/a_plan9_test.go"]}, session)

    # One behind a build tag, which may not have run.
    write!(ctx.workspace, "tools/c_test.go")
    write!(ctx.workspace, "tools/int_test.go")
    File.write!(Path.join(ctx.workspace, "tools/int_test.go"), "//go:build integration\n\npackage a\n")
    assert {true, %{"ran" => ["tools/c_test.go"], "not_counted_as_run" => ["tools/int_test.go"]}} = call(%{"files" => ["tools/c_test.go", "tools/int_test.go"]}, session)
  end

  test "the tests a run skipped are on its tests.ran when its runner names them", ctx do
    runner = fn _command, _dir, _env, _timeout -> {:ok, {"not run: test/a_test.exs:3: adds\n2 tests, 0 failures, 1 skipped\n", 0}} end
    assert {true, %{"passed" => 1, "skipped" => 1}} = call(%{"files" => ["test/a_test.exs"]}, session(ctx, test_command_runner: runner))
    not_run = [%{file: "test/a_test.exs", line: 3, name: "adds"}]
    assert [%{payload: %{tests_not_run: ^not_run}}] = RunStore.list_ticket_events(@issue_id, types: ["tests.ran"])
  end

  test "it refuses what it cannot run, naming why", ctx do
    refused = fn args, opts ->
      assert {false, %{"error" => %{"reason" => reason, "message" => message}}} = call(args, opts)
      {reason, message}
    end

    assert {"invalid_files", _message} = refused.(%{"files" => []}, session(ctx))
    assert {:error, {:run_tests, %{"reason" => "invalid_files"}}} = RunTests.run(%{}, %{})
    assert {"invalid_files", "1 is not a file path."} = refused.(%{"files" => [1]}, session(ctx))
    assert {"invalid_files", message} = refused.(%{"files" => ["../a_test.exs"]}, session(ctx))
    assert message =~ "is not a file in the workspace"
    assert {"invalid_files", _message} = refused.(%{"files" => ["test"]}, session(ctx))
    assert {"invalid_files", _message} = refused.(%{"files" => ["test/a_test.exs:4"]}, session(ctx))
    assert {"invalid_files", message} = refused.(%{"files" => ["lib/app.ex"]}, session(ctx))
    assert message =~ ~s("lib/app.ex" is not a test file of any test runner in the repository's manifest.)
    assert message =~ "a `toolchain.tests` entry whose `test_files` globs match the file"

    assert message =~
             "The manifest's runners: exunit takes test/**/*_test.exs; app tests takes app/test/**/*_test.exs, dir app; swift tests takes macos/Tests/**/*.swift, hosts macos."

    assert message =~ "Call manifest_check"

    no_runners = %RepoManifest{version: 6, toolchains: [%Toolchain{host: :linux}]}
    assert {"invalid_files", message} = refused.(%{"files" => ["test/a_test.exs"]}, session(ctx, manifest: no_runners))
    assert message =~ "The manifest's runners: none (`toolchain.tests` is empty)."

    # A file of an end-to-end suite is the suite's to run, never a runner's.
    suite = %Scenario{id: "app-home", covers: ["app"], tool: "xcuitest", run: "xcodebuild test", dir: "app", test_files: ["app/UITests/**"]}
    File.mkdir_p!(Path.join(ctx.workspace, "app/UITests"))
    File.write!(Path.join(ctx.workspace, "app/UITests/HomeTests.swift"), "final class HomeTests {}\n")
    assert {"invalid_files", message} = refused.(%{"files" => ["app/UITests/HomeTests.swift"]}, session(ctx, manifest: %{@manifest | scenarios: [suite]}))
    assert message =~ ~s("app/UITests/HomeTests.swift" is a file of an end-to-end suite)
    assert message =~ "run_e2e_tests"

    assert {"no_test_runner", message} = refused.(%{"files" => ["macos/Tests/AppTests.swift"]}, session(ctx))
    assert message =~ "No test runner of the repository's manifest runs macos/Tests/AppTests.swift on this host."
    assert message =~ "runs on a linux host (`hosts`)"
    assert message =~ "swift tests takes macos/Tests/**/*.swift, hosts macos"
    assert {"no_manifest", message} = refused.(%{"files" => ["test/a_test.exs"]}, session(ctx, manifest: nil))
    assert message =~ "Call manifest_check"

    assert {"unsupported_for_ssh_worker", _message} = refused.(%{"files" => ["test/a_test.exs"]}, session(ctx, command_security: %{worker_host: "w1"}))
    assert {"no_workspace", _message} = refused.(%{"files" => ["test/a_test.exs"]}, session(ctx, workspace: nil))

    capture_log(fn ->
      assert {"no_repo", _message} = refused.(%{"files" => ["test/a_test.exs"]}, session(ctx, issue: %Issue{id: "no-record"}))
    end)

    assert {false, %{"error" => %{"code" => "tool_scope_rejected"}}} = call(%{"files" => ["test/a_test.exs"]}, session(ctx, tool_scope: :read_only))
  end

  describe "in a remote run's runner" do
    setup ctx do
      buffer = :"run_tests_buffer_#{System.unique_integer([:positive])}"
      start_supervised!({ReportBuffer, directory: Path.join(ctx.workspace, ".buffer"), name: buffer}, id: buffer)
      test_pid = self()

      runner = fn command, _dir, env, _timeout_ms ->
        send(test_pid, {:ran, command, env})
        {:ok, {"3 tests, 0 failures\n", 0}}
      end

      # The runner's ticket has no record in Symphony's stores: it is the spec's.
      remote = [issue: %Issue{id: "issue-remote", identifier: "SY-9"}, report_buffer: buffer, repo_key: "remote-repo", test_command_runner: runner]
      %{buffer: buffer, remote: remote}
    end

    test "it records tests.ran as a report of the run, and counts its round from the run's own reports", ctx do
      assert {true, %{"recorded" => "runner:run-1:1"}} = call(%{"files" => ["test/a_test.exs"]}, session(ctx, ctx.remote))
      assert [%{"type" => "tests.ran", "payload" => %{"passed" => 3, "files" => ["test/a_test.exs"]}}] = ReportBuffer.journal(ctx.buffer)
      assert RunStore.list_ticket_events("issue-remote", types: ["tests.ran"]) == []

      assert {true, %{"ran" => [], "passed_before" => ["test/a_test.exs"]}} = call(%{"files" => ["test/a_test.exs"]}, session(ctx, ctx.remote))

      ReportBuffer.append("step.started", %{step_id: "code", title: "Code", mode: "delegated"}, nil, server: ctx.buffer)
      assert {true, _result} = call(%{"files" => ["test/a_test.exs"]}, session(ctx, ctx.remote))
    end

    test "the code step's end is held on the run's own reports, a coverage gap included", ctx do
      gap = %{passed: 3, failed: 0, files: ["test/a_test.exs"], failed_files: [], coverage_gap: ["cover.changed: App 50.00%, uncovered: lib/app.ex:2"]}
      ReportBuffer.append("tests.ran", gap, nil, server: ctx.buffer)
      assert {:refused, message} = RunTests.handoff_refusal(%{report_buffer: ctx.buffer}, nil)
      assert message =~ "cover.changed: App 50.00%"

      ReportBuffer.append("tests.ran", %{gap | coverage_gap: []}, nil, server: ctx.buffer)
      assert :ok = RunTests.handoff_refusal(%{report_buffer: ctx.buffer}, nil)
    end

    test "the secrets its runner names are read with the session's reader", ctx do
      with_secret = Map.put(@exunit, "secrets", ["API_KEY"])
      manifest = %RepoManifest{version: 6, toolchains: [%Toolchain{host: :linux, tests: [with_secret]}]}
      secrets = fn name -> if name == "API_KEY", do: "api-value" end

      assert {true, _result} = call(%{"files" => ["test/a_test.exs"]}, session(ctx, ctx.remote ++ [manifest: manifest, secrets: secrets]))
      assert_received {:ran, "mix test test/a_test.exs" <> _flags, %{"API_KEY" => "api-value"}}

      assert {true, %{"errors" => [%{"reason" => "the secret API_KEY the manifest names has no value in this run"}]}} =
               call(%{"files" => ["test/b_test.exs"]}, session(ctx, ctx.remote ++ [manifest: manifest, secrets: fn _name -> nil end]))
    end
  end
end
