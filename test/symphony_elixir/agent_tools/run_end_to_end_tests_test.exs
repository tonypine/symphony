defmodule SymphonyElixir.AgentTools.RunEndToEndTestsTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.AgentTools.RunEndToEndTests
  alias SymphonyElixir.Codex.DynamicTool
  alias SymphonyElixir.Linear.Issue
  alias SymphonyElixir.RepoManifest
  alias SymphonyElixir.RepoManifest.{Scenario, Toolchain}
  alias SymphonyElixir.Runner.ReportBuffer

  @app %Scenario{id: "app-home", covers: ["app"], tool: "xcuitest", run: "xcodebuild test -project UITests/W.xcodeproj -scheme W", dir: "macos", needs: [:desktop]}
  @web %Scenario{id: "web-e2e", covers: ["web"], tool: "playwright", run: "npx playwright test", dir: "web"}
  @toolchain %Toolchain{host: :macos, prepare: [%{"run" => "make project"}]}
  @manifest %RepoManifest{version: 7, toolchains: [@toolchain], scenarios: [@app, @web]}

  @passed "Test Case '-[W.HomeTests testDrag]' passed (0.1 seconds).\n\t Executed 1 test, with 0 failures (0 unexpected) in 0.1 (0.1) seconds\n"
  @failed "/w/HomeTests.swift:44: error: -[W.HomeTests testDrag] : XCTAssertTrue failed\n" <>
            "Test Case '-[W.HomeTests testDrag]' failed (1.2 seconds).\n" <>
            "Test Case '-[W.HomeTests testFold]' passed (0.4 seconds).\n" <>
            "\t Executed 2 tests, with 1 failure (0 unexpected) in 1.6 (1.6) seconds\nFailing tests:\n\tHomeTests.testDrag()\n\n** TEST EXECUTE FAILED **\n"

  setup do
    unique = System.unique_integer([:positive])
    workspace = Path.join(System.tmp_dir!(), "run-e2e-tests-#{unique}")
    File.mkdir_p!(Path.join(workspace, "macos"))
    on_exit(fn -> File.rm_rf(workspace) end)

    buffer = :"run_e2e_buffer_#{unique}"
    start_supervised!({ReportBuffer, directory: Path.join(workspace, ".buffer"), name: buffer}, id: buffer)
    test = self()

    prepare = fn command, directory, _env, _timeout_ms ->
      send(test, {:prepared, command, directory})
      {:ok, {"made\n", 0}}
    end

    %{workspace: workspace, buffer: buffer, prepare: prepare}
  end

  # The host's desktop jobs, answering each job with the next of `answers`.
  defp jobs(answers) do
    test = self()
    {:ok, left} = Agent.start_link(fn -> answers end)

    fn context, scenarios, _deadline ->
      send(test, {:job, context.workspace, scenarios})
      left |> Agent.get_and_update(fn [answer | rest] -> {answer, rest} end) |> ran(scenarios)
    end
  end

  defp ran({status, printed}, scenarios) when is_integer(status), do: {:ok, Enum.map(scenarios, &{&1, status, printed}), printed}
  defp ran(other, _scenarios), do: other

  defp session(ctx, extra) do
    [
      issue: %Issue{id: "issue-e2e", identifier: "SY-46"},
      workspace: ctx.workspace,
      run_id: "run-1",
      run_kind: "implementation",
      manifest: @manifest,
      report_buffer: ctx.buffer,
      repo_key: "symphony",
      test_command_runner: ctx.prepare
    ]
    |> Keyword.merge(extra)
  end

  defp with_scenarios(ctx, desktop, scenarios), do: session(ctx, desktop_jobs: desktop, manifest: %{@manifest | scenarios: scenarios})

  defp call(args, opts) do
    response = DynamicTool.execute("run_e2e_tests", args, opts)
    {response["success"], Jason.decode!(response["output"])}
  end

  defp refused(args, opts) do
    assert {false, %{"error" => %{"reason" => reason, "message" => message}}} = call(args, opts)
    {reason, message}
  end

  defp args(tests), do: %{"scenario" => "app-home", "tests" => tests}

  test "a coding run has the tool; the reviewer and QA do not, and it takes a scenario and its tests" do
    assert %{"name" => "run_e2e_tests", "inputSchema" => %{"required" => ["scenario", "tests"]}} = RunEndToEndTests.tool_spec()
    assert "run_e2e_tests" in Enum.map(DynamicTool.tool_specs(), & &1["name"])
    refute "run_e2e_tests" in Enum.map(DynamicTool.tool_specs(:read_only), & &1["name"])
    refute "run_e2e_tests" in Enum.map(DynamicTool.tool_specs(:qa), & &1["name"])
    assert RunEndToEndTests.timeout_ms() == 30 * 60_000
  end

  test "the tests run as -only-testing of the suite's scheme after the prepare commands, and the result is recorded", ctx do
    opts = session(ctx, desktop_jobs: jobs([{65, @failed}]))

    assert {true, answer} = call(args(["HomeTests.testDrag()", " HomeTests ", "HomeTests/testDrag"]), opts)

    workspace = ctx.workspace
    assert_received {:prepared, "make project", ^workspace}
    assert_received {:job, ^workspace, [%Scenario{id: "app-home", dir: "macos", run: run}]}
    assert run == "xcodebuild test -project UITests/W.xcodeproj -scheme W -only-testing:W/HomeTests/testDrag -only-testing:W/HomeTests"

    assert %{
             "ran" => ["HomeTests/testDrag", "HomeTests"],
             "passed" => 1,
             "failed" => 1,
             "skipped" => 0,
             "failures" => [%{"test" => "HomeTests.testDrag()", "message" => "XCTAssertTrue failed (HomeTests.swift:44)"}],
             "failed_tests" => ["HomeTests/testDrag", "HomeTests"],
             "recorded" => "runner:run-1:1"
           } = answer

    assert [%{"type" => "tests.ran", "payload" => payload}] = ReportBuffer.journal(ctx.buffer)
    assert %{"passed" => 1, "failed" => 1, "scenario" => "app-home", "tests" => ["HomeTests/testDrag", "HomeTests"], "failed_tests" => ["HomeTests/testDrag", "HomeTests"]} = payload
    refute Map.has_key?(payload, "files")
  end

  test "a test that passed runs once per round; a failing one runs 3 more times, then is refused", ctx do
    opts = session(ctx, desktop_jobs: jobs([{0, @passed}, {65, @failed}, {65, @failed}, {65, @failed}, {65, @failed}]))

    assert {true, %{"failed_tests" => []}} = call(args(["HomeTests/testDrag"]), opts)
    assert {true, %{"ran" => false, "passed_before" => ["HomeTests/testDrag"]}} = call(args(["HomeTests/testDrag"]), opts)

    # A new round of the code step: the test may run again.
    ReportBuffer.append("step.started", %{step_id: "code", title: "Code", mode: "delegated"}, nil, server: ctx.buffer)

    for _run <- 1..4, do: assert({true, %{"failed_tests" => ["HomeTests/testDrag"]}} = call(args(["HomeTests/testDrag"]), opts))

    assert {"reruns_spent", message} = refused(args(["HomeTests/testDrag"]), opts)
    assert message =~ "ran 4 times"

    assert {true, %{"passed" => 1, "not_run" => %{"tests" => ["HomeTests/testDrag"]}}} =
             call(args(["HomeTests/testDrag", "HomeTests/testFold"]), session(ctx, desktop_jobs: jobs([{0, "Test Case '-[W.HomeTests testFold]' passed (0.1 seconds).\n"}])))
  end

  test "the limit holds whichever form names a test: a class run counts for its tests, and a test run for its class", ctx do
    opts = session(ctx, desktop_jobs: jobs(List.duplicate({65, @failed}, 4)))

    # Four failing runs, alternating the class, the test and the failure list's form of it.
    for tests <- [["HomeTests"], ["HomeTests/testDrag"], ["HomeTests.testDrag()"], ["HomeTests"]] do
      assert {true, %{"failed" => 1}} = call(args(tests), opts)
    end

    for tests <- [["HomeTests/testDrag"], ["HomeTests.testDrag()"], ["HomeTests"]] do
      assert {"reruns_spent", _message} = refused(args(tests), opts)
    end

    # A test of the class ran only in the two class runs, and another class is its own: both may run.
    assert {true, %{"ran" => ["HomeTests/testFold", "OtherTests"]}} =
             call(
               args(["HomeTests/testFold", "OtherTests"]),
               session(ctx, desktop_jobs: jobs([{0, String.replace(@passed, "testDrag", "testFold") <> "Test Case '-[W.OtherTests testA]' passed (0.1 seconds).\n"}]))
             )
  end

  test "a class passes only when the class ran whole and passed, not when one of its tests did", ctx do
    opts = session(ctx, desktop_jobs: jobs([{0, @passed}, {0, @passed}]))

    assert {true, %{"failed_tests" => []}} = call(args(["HomeTests/testDrag"]), opts)
    # The class has not run whole: it runs.
    assert {true, %{"failed_tests" => []}} = call(args(["HomeTests"]), opts)
    # Now the class and every test of it passed this round.
    assert {true, %{"ran" => false, "passed_before" => ["HomeTests", "HomeTests/testFold"]}} = call(args(["HomeTests", "HomeTests.testFold()"]), opts)
  end

  test "a suite that failed with no failing test named fails every test given, and more than 20 failures are counted", ctx do
    many = Enum.map_join(1..22, "", &"Test Case '-[W.HomeTests test#{&1}]' failed (0.1 seconds).\n")
    opts = session(ctx, desktop_jobs: jobs([{65, @passed}, {65, many}]))

    assert {true, %{"failed_tests" => ["HomeTests/testDrag"], "failed" => 1, "exit_status" => 65, "message" => message, "lines" => [_ | _]}} = call(args(["HomeTests/testDrag"]), opts)
    assert message =~ "none of them counts as passed"
    assert [%{"payload" => %{"failed" => 1, "failed_tests" => ["HomeTests/testDrag"]}}] = ReportBuffer.journal(ctx.buffer)
    assert {true, %{"failures" => failures, "more_failures" => "and 2 more", "failed_tests" => ["HomeTests"]}} = call(args(["HomeTests"]), opts)
    assert length(failures) == 20
  end

  defp recorded(ctx), do: for(%{"type" => "tests.ran", "payload" => payload} <- ReportBuffer.journal(ctx.buffer), do: payload)

  test "a call that reaches no result says why with the exit status, the first and last lines and the file of the whole output, and is recorded; no limit counts it", ctx do
    no_test = "\t Executed 0 tests, with 0 failures (0 unexpected) in 0.0 (0.0) seconds\n** TEST EXECUTE SUCCEEDED **\n"
    opts = session(ctx, desktop_jobs: jobs([{0, no_test}, {65, "error: build failed\n"}, {:timeout, "slow\n"}]))

    for {said, status, failed, last} <- [{"ran no test", 0, 1, "** TEST EXECUTE SUCCEEDED **"}, {"exit status 65", 65, 1, "error: build failed"}, {"no result within 30 minutes", nil, 0, "slow"}] do
      assert {true, %{"ran" => false, "message" => message, "no_result" => ["HomeTests/testNope"], "recorded" => "runner:run-1:" <> _seq} = answer} = call(args(["HomeTests/testNope"]), opts)
      assert message =~ said
      assert answer["exit_status"] == status
      assert List.last(answer["lines"]) == last
      assert "The whole output is in " <> named = answer["whole_output"]
      assert named |> String.trim_trailing(".") |> File.read!() =~ last

      assert %{"passed" => 0, "failed" => ^failed, "scenario" => "app-home", "tests" => tests, "tests_without_result" => tests, "failed_tests" => [], "command_errors" => errors} =
               List.last(recorded(ctx))

      assert tests == ["HomeTests/testNope"]
      assert hd(errors) =~ "app-home: " and hd(errors) =~ said
      assert List.last(errors) == last
    end

    for _call <- 1..3, do: assert_received({:job, _workspace, _scenarios})

    failing_prepare = fn _command, _directory, _env, _timeout_ms -> {:ok, {"xcodegen: not found\n", 127}} end
    opts = session(ctx, desktop_jobs: jobs([]), test_command_runner: failing_prepare)
    assert {true, %{"ran" => false, "message" => message}} = call(args(["HomeTests/testNope"]), opts)
    assert message =~ "prepare failed" and message =~ "exited 127"
    refute_received {:job, _workspace, _scenarios}
    assert %{"failed" => 1, "command_errors" => ["app-home: The manifest's prepare failed" <> _why | _lines]} = List.last(recorded(ctx))

    # Four calls without a result spent none of its runs.
    assert {true, %{"failed_tests" => ["HomeTests/testDrag"]}} = call(args(["HomeTests/testNope", "HomeTests/testDrag"]), session(ctx, desktop_jobs: jobs([{65, @failed}])))
  end

  test "a test the suite's output does not show is no pass beside one that failed or passed, and may run again", ctx do
    both = args(["HomeTests/testDrag", "OtherTests/testLate", "OtherTests"])
    crashed = @failed <> "Test Case '-[W.OtherTests testEarly]' passed (0.1 seconds).\n"
    assert {true, answer} = call(both, session(ctx, desktop_jobs: jobs([{137, crashed}])))
    assert %{"ran" => ["HomeTests/testDrag"], "no_result" => ["OtherTests/testLate", "OtherTests"], "exit_status" => 137, "message" => message, "lines" => [_ | _]} = answer
    assert message =~ "does not show a pass of OtherTests/testLate, OtherTests"
    assert [%{"failed" => 1, "failed_tests" => ["HomeTests/testDrag"], "tests_without_result" => ["OtherTests/testLate", "OtherTests"], "command_errors" => [_ | _]}] = recorded(ctx)

    skipped = "Test Case '-[W.OtherTests testLate]' skipped (0.1 seconds).\n"
    opts = session(ctx, desktop_jobs: jobs([{0, skipped}]))
    assert {true, %{"ran" => false, "message" => message, "no_result" => [_late]}} = call(args(["OtherTests/testLate"]), opts)
    assert message =~ "Every test was skipped"
    assert %{"failed" => 0, "passed" => 0, "tests_without_result" => ["OtherTests/testLate"]} = List.last(recorded(ctx))

    # A name no test has, beside one that passed; the suite's own end tells a class ran.
    late = "Test Case '-[W.OtherTests testLate]' passed (0.1 seconds).\n"
    assert {true, %{"no_result" => ["OtherTests/testNope"]}} = call(args(["OtherTests/testNope", "OtherTests/testLate"]), session(ctx, desktop_jobs: jobs([{0, late}])))
    assert {true, %{"passed_before" => ["OtherTests/testLate"], "ran" => ["OtherTests"]}} = call(args(["OtherTests/testLate", "OtherTests"]), session(ctx, desktop_jobs: jobs([{0, late}])))
  end

  test "a host that cannot run the job, or a prepare that cannot start, is refused with why, and on the ticket", ctx do
    assert {"could_not_run", message} = refused(args(["HomeTests"]), session(ctx, desktop_jobs: jobs([{:could_not_run, "the host refused it", ""}])))
    assert message =~ "the host refused it"
    assert [%{"failed" => 0, "tests_without_result" => ["HomeTests"], "command_errors" => [why]}] = recorded(ctx)
    assert why =~ "the host refused it"

    no_shell = fn _command, _directory, _env, _timeout_ms -> {:error, :enoent} end
    assert {"could_not_run", message} = refused(args(["HomeTests"]), session(ctx, desktop_jobs: jobs([]), test_command_runner: no_shell))
    assert message =~ "could not start"
    assert length(recorded(ctx)) == 2
  end

  test "without a command runner the prepare commands run in the workspace's shell", ctx do
    manifest = %{@manifest | toolchains: [%Toolchain{host: :macos, prepare: [%{"run" => "touch prepared"}]}]}
    opts = session(ctx, desktop_jobs: jobs([{0, @passed}]), manifest: manifest) |> Keyword.delete(:test_command_runner)

    assert {true, %{"passed" => 1}} = call(args(["HomeTests/testDrag"]), opts)
    assert File.exists?(Path.join(ctx.workspace, "prepared"))
  end

  test "it refuses what it cannot run, saying why", ctx do
    desktop = jobs([])
    opts = session(ctx, desktop_jobs: desktop)

    assert {"invalid_tests", _message} = refused(args([]), opts)
    assert {"invalid_tests", _message} = refused(args(Enum.map(1..11, &"C/t#{&1}")), opts)
    assert {"invalid_tests", message} = refused(args(["HomeTests/testDrag; rm -rf /"]), opts)
    assert message =~ "<Class>/<test>"
    assert {"invalid_tests", _message} = refused(args(["W/HomeTests/testDrag"]), opts)
    assert {"invalid_tests", _message} = refused(args([7]), opts)

    assert {"unknown_scenario", message} = refused(%{"scenario" => "nope", "tests" => ["A"]}, opts)
    assert message =~ "app-home, web-e2e"
    assert {"unknown_scenario", _message} = refused(%{"tests" => ["A"]}, opts)
    assert {"unknown_scenario", message} = refused(args(["A"]), with_scenarios(ctx, desktop, []))
    assert message =~ "The ones that do: none."
    assert {"no_manifest", _message} = refused(args(["A"]), session(ctx, desktop_jobs: desktop, manifest: nil))

    assert {"not_xcuitest", message} = refused(%{"scenario" => "web-e2e", "tests" => ["A"]}, opts)
    assert message =~ "playwright"
    no_desktop = %{@app | needs: []}
    assert {"not_xcuitest", _message} = refused(args(["A"]), with_scenarios(ctx, desktop, [no_desktop]))

    no_scheme = %{@app | run: "xcodebuild test -project W.xcodeproj"}
    assert {"no_test_target", _message} = refused(args(["A"]), with_scenarios(ctx, desktop, [no_scheme]))
    joined = %{@app | run: "xcodebuild test -scheme=J"}
    assert {true, _answer} = call(args(["A"]), with_scenarios(ctx, jobs([{0, @passed}]), [joined]))
    assert_received {:job, _workspace, [%Scenario{run: "xcodebuild test -scheme=J -only-testing:J/A"}]}

    assert {"no_host_desktop", message} = refused(args(["A"]), session(ctx, []))
    assert message =~ "macOS host"
    assert {"no_workspace", _message} = refused(args(["A"]), session(ctx, desktop_jobs: desktop, workspace: Path.join(ctx.workspace, "gone")))
    assert {"no_repo", _message} = refused(args(["A"]), session(ctx, desktop_jobs: desktop, repo_key: nil))
  end
end
