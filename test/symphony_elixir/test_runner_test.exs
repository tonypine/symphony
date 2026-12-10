defmodule SymphonyElixir.TestRunnerTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.RepoManifest.Toolchain
  alias SymphonyElixir.TestRunner

  @ex_unit_output """
    1) test fails (AppTest)
       test/app_test.exs:3
       Assertion with == failed

  Finished in 0.5 seconds
  2 tests, 1 failure
  """

  @exunit %{"name" => "exunit", "test_files" => ["test/**/*_test.exs"], "run" => "mix test {files}", "related" => "mix test --stale {sources}", "tool" => "exunit", "source" => "s"}
  @swift %{
    "name" => "swift tests",
    "test_files" => ["macos/Tests/**/*.swift"],
    "run" => "swift test {test_names:--filter %}",
    "dir" => "macos",
    "when" => ["macos/Sources/**"],
    "hosts" => ["macos"],
    "before" => [%{"run" => "make fixtures", "env" => %{"FIXTURES" => "1"}, "source" => "s"}],
    "tool" => "swift",
    "source" => "s"
  }
  @script %{"name" => "script test", "test_files" => ["scripts/*-test.sh"], "run" => "sh {files}", "tool" => "shell", "source" => "s"}

  setup do
    workspace = Path.join(System.tmp_dir!(), "test-runner-#{System.unique_integer([:positive])}")
    File.mkdir_p!(workspace)
    on_exit(fn -> File.rm_rf(workspace) end)
    %{workspace: workspace}
  end

  defp toolchain(fields), do: struct!(Toolchain, Keyword.merge([host: :linux, tests: [@exunit, @swift, @script]], fields))

  defp recording(answer) do
    parent = self()

    fn command, dir, env, timeout_ms ->
      send(parent, {:ran, command, dir, env, timeout_ms})
      answer.(command)
    end
  end

  defp ran do
    receive do
      {:ran, command, dir, env, _timeout_ms} -> [{command, dir, env} | ran()]
    after
      0 -> []
    end
  end

  test "changed test files run with their runner, in its dir, with the reader's report flags, and the results merge", ctx do
    runner =
      recording(fn
        "mix test" <> _files -> {:ok, {@ex_unit_output, 2}}
        "make fixtures" -> {:ok, {"", 0}}
        "swift test" <> _args -> {:ok, {"error: emit-module command failed\n\n\e[31mShift.swift:3: error: cannot find 'x'\e[0m\n", 1}}
      end)

    files = ["test/app_test.exs", "macos/Tests/Core/ShiftTests.swift", "lib/app.ex"]
    opts = [workspace: ctx.workspace, command_runner: runner, report_dir: ctx.workspace]

    assert {:ok, outcome} = TestRunner.run(toolchain([]), :changed, files, [host: :macos] ++ opts)

    macos = Path.join(ctx.workspace, "macos")
    workspace = ctx.workspace

    assert [{"mix test test/app_test.exs", ^workspace, %{}}, {"make fixtures", ^macos, %{"FIXTURES" => "1"}}, {"swift test --filter Core.ShiftTests --parallel --xunit-output " <> report, ^macos, %{}}] =
             ran()

    assert String.starts_with?(report, ctx.workspace)

    assert outcome.counts == %{passed: 1, failed: 1, skipped: 0, excluded: 0}
    assert [%{test: "test fails (AppTest)", location: "test/app_test.exs:3"}] = outcome.failures
    assert outcome.duration_ms == 500
    assert outcome.ran == ["test/app_test.exs"]

    assert outcome.errors == [
             %{runner: "swift tests", reason: "the tests did not run (exit status 1)", lines: ["error: emit-module command failed", "Shift.swift:3: error: cannot find 'x'"], ended: :failed}
           ]

    # Off its hosts a runner does not run; with nothing left, the tier is empty.
    assert {:empty, :changed} = TestRunner.run(toolchain([]), :changed, ["macos/Tests/Core/ShiftTests.swift"], opts)
    assert {:empty, :changed} = TestRunner.run(toolchain([]), :changed, ["README.md"], opts)
  end

  test "a runner with none of the given tests under its dir never runs: only `:wider` runs a whole suite", ctx do
    runner = recording(fn _command -> {:ok, {"", 0}} end)
    opts = [workspace: ctx.workspace, command_runner: runner, host: :macos]

    # Its `when` matched, but `swift test` with no test names would run every test.
    assert TestRunner.run(toolchain([]), :changed, ["macos/Sources/Core/Shift.swift"], opts) == {:empty, :changed}

    # One of its test files, but outside its dir.
    outside = Map.merge(@exunit, %{"name" => "core tests", "dir" => "apps/core", "test_files" => ["test/**/*_test.exs", "apps/core/test/**/*_test.exs"]})
    assert TestRunner.run(toolchain(tests: [outside]), :changed, ["test/app_test.exs"], opts) == {:empty, :changed}
    assert TestRunner.run(toolchain(tests: [outside]), :last_failures, [], [last_failures: ["test/app_test.exs"]] ++ opts) == {:empty, :last_failures}
    assert {:ok, _outcome} = TestRunner.run(toolchain(tests: [outside]), :changed, ["apps/core/test/app_test.exs"], opts)
    assert [{"mix test test/app_test.exs", _dir, _env}] = ran()
  end

  test "a runner whose tool Symphony has no reader for passes or fails by its exit status", ctx do
    runner = recording(fn _command -> {:ok, {"checking\nFAIL: retry count\n", 1}} end)

    opts = [workspace: ctx.workspace, command_runner: runner]
    assert {:ok, %{counts: %{passed: 0, failed: 1}, failures: [failure], ran: ["scripts/apt-test.sh"], errors: []}} = TestRunner.run(toolchain([]), :changed, ["scripts/apt-test.sh"], opts)
    assert %{test: "script test", location: nil, lines: lines} = failure

    assert lines == ["checking", "FAIL: retry count"]

    assert [{"sh scripts/apt-test.sh", _dir, _env}] = ran()

    passing = fn _command, _dir, _env, _timeout -> {:ok, {"ok\n", 0}} end
    assert {:ok, %{counts: %{passed: 1, failed: 0}, failures: []}} = TestRunner.run(toolchain([]), :changed, ["scripts/apt-test.sh"], workspace: ctx.workspace, command_runner: passing)
  end

  test ":related runs each runner's `related` on the changed source files; with none in the manifest it is empty", ctx do
    runner = recording(fn _command -> {:ok, {"3 tests, 0 failures\n", 0}} end)

    assert {:ok, %{counts: %{passed: 3}, ran: ["lib/app.ex"]}} =
             TestRunner.run(toolchain([]), :related, ["lib/app.ex", "test/app_test.exs"], workspace: ctx.workspace, command_runner: runner)

    assert [{"mix test --stale lib/app.ex", _dir, _env}] = ran()

    assert {:empty, :related} = TestRunner.run(toolchain(tests: [@script]), :related, ["lib/app.ex"], workspace: ctx.workspace, command_runner: runner)
    assert {:empty, :related} = TestRunner.run(toolchain([]), :related, ["test/app_test.exs"], workspace: ctx.workspace, command_runner: runner)
  end

  test ":wider runs the toolchain's wider runs whose paths changed; :last_failures reruns the files that failed last", ctx do
    wider = [%{"run" => "mix test", "when" => ["lib/orchestrator/**"], "source" => "s"}]
    runner = recording(fn _command -> {:ok, {"1 test, 0 failures\n", 0}} end)
    opts = [workspace: ctx.workspace, command_runner: runner]

    assert {:ok, %{counts: %{passed: 1}, ran: []}} = TestRunner.run(toolchain(wider: wider), :wider, ["lib/orchestrator/state.ex"], opts)
    assert [{"mix test", _dir, _env}] = ran()
    assert {:empty, :wider} = TestRunner.run(toolchain(wider: wider), :wider, ["lib/app.ex"], opts)

    assert {:ok, %{ran: ["test/a_test.exs"]}} = TestRunner.run(toolchain([]), :last_failures, ["ignored"], [last_failures: ["test/a_test.exs", "README.md"]] ++ opts)
    assert [{"mix test test/a_test.exs", _dir, _env}] = ran()
    assert {:empty, :last_failures} = TestRunner.run(toolchain([]), :last_failures, ["test/a_test.exs"], opts)
  end

  test "a runner whose coverage check fails with every test passing says the coverage check failed", ctx do
    covered = Map.put(@exunit, "coverage", true)
    runner = fn _command, _dir, _env, _timeout_ms -> {:ok, {"Coverage below 100%\n2 tests, 0 failures\n", 1}} end

    assert {:ok, %{counts: %{passed: 2}, errors: [error]}} = TestRunner.run(toolchain(tests: [covered]), :changed, ["test/app_test.exs"], workspace: ctx.workspace, command_runner: runner)
    assert error.reason == "every test passed, and the runner's coverage check of what changed failed (exit status 1)"
  end

  test "a failure read from a command that still passed is marked unsteady: the runner ran it again, alone, and it passed", ctx do
    runner = fn _command, _dir, _env, _timeout_ms ->
      {:ok, {@ex_unit_output <> "1 test(s) failed beside the others and passed alone:\n  test/app_test.exs:3\n", 0}}
    end

    assert {:ok, %{failures: [%{location: "test/app_test.exs:3", unsteady: true}], errors: []}} =
             TestRunner.run(toolchain([]), :changed, ["test/app_test.exs"], workspace: ctx.workspace, command_runner: runner)
  end

  test "the secrets the toolchain and the runner name are read into its environment; one with no value leaves it unrun", ctx do
    with_secret = Map.put(@exunit, "secrets", ["API_KEY"])
    runner = recording(fn _command -> {:ok, {"2 tests, 0 failures\n", 0}} end)
    secrets = %{"API_KEY" => "api-value", "DB_URL" => "db-value"}
    opts = [workspace: ctx.workspace, command_runner: runner, secrets: &Map.get(secrets, &1)]

    assert {:ok, %{counts: %{passed: 2}, errors: []}} = TestRunner.run(toolchain(tests: [with_secret], secrets: ["DB_URL"]), :changed, ["test/app_test.exs"], opts)
    assert [{"mix test test/app_test.exs" <> _flags, _dir, env}] = ran()
    assert %{"API_KEY" => "api-value", "DB_URL" => "db-value"} = env

    missing = Map.put(@exunit, "secrets", ["MISSING"])
    assert {:ok, %{counts: nil, errors: [error]}} = TestRunner.run(toolchain(tests: [missing]), :changed, ["test/app_test.exs"], opts)
    assert error.reason == "the secret MISSING the manifest names has no value in this run"
    assert ran() == []

    # With no reader, as on the Mac, no secret is bound and the runner runs.
    assert {:ok, %{errors: []}} = TestRunner.run(toolchain(tests: [missing]), :changed, ["test/app_test.exs"], Keyword.delete(opts, :secrets))
  end

  test "a command that fails with no failing test, times out, cannot start or cannot expand says so", ctx do
    run = fn answer, tests -> TestRunner.run(toolchain(tests: tests), :changed, ["test/app_test.exs"], workspace: ctx.workspace, command_runner: fn _c, _d, _e, _t -> answer end) end
    passing = "Coverage below 100%\n2 tests, 0 failures\n"

    assert {:ok, outcome} = run.({:ok, {passing, 1}}, [@exunit])
    assert %{counts: %{passed: 2}, duration_ms: duration_ms, errors: [error]} = outcome
    assert error.reason == "the command ended with exit status 1 and no failing test"
    assert error.ended == :failed
    assert is_integer(duration_ms)

    assert {:ok, %{counts: nil, ran: [], errors: [%{reason: "stopped after 600 s with no result", lines: ["compiling"], ended: :no_result}]}} =
             run.({:timeout, "compiling\n"}, [@exunit])

    assert {:ok, %{errors: [%{reason: "could not run: :enoent", lines: [], ended: :no_result}]}} = run.({:error, :enoent}, [@exunit])

    modules = %{@exunit | "run" => "mix test {module}"}

    assert {:ok, %{errors: [%{runner: "exunit", reason: "could not expand the command: {module} comes from the repository's facts pack, which Symphony does not build yet"}]}} =
             run.({:ok, {"", 0}}, [modules])

    unreadable_dir = Map.put(@exunit, "dir", "{module_dir}")

    assert {:ok, %{errors: [%{reason: "could not expand the command: {module_dir} comes from the repository's facts pack, which Symphony does not build yet"}]}} =
             run.({:ok, {"", 0}}, [unreadable_dir])

    names = %{@exunit | "run" => "mix test {test_names}"}
    assert {:ok, %{errors: [%{reason: "could not expand the command: {test_names} has no value here"}]}} = run.({:ok, {"", 0}}, [names])

    before = Map.put(@exunit, "before", [%{"run" => "mix ecto.reset", "source" => "s"}])

    assert {:ok, %{counts: nil, errors: [%{reason: "`mix ecto.reset` failed before the tests (exit status 1)", lines: ["no database"], ended: :failed}]}} =
             run.({:ok, {"no database\n", 1}}, [before])

    assert {:ok, %{errors: [%{reason: "`mix ecto.reset` stopped before the tests with no result", lines: ["waiting"], ended: :no_result}]}} =
             run.({:timeout, "waiting\n"}, [before])

    assert {:ok, %{errors: [%{reason: "`mix ecto.reset` could not run: :enoent", lines: [], ended: :no_result}]}} = run.({:error, :enoent}, [before])

    # A tool the host lacks ran no test: an error, never a failed test.
    assert {:ok, %{counts: nil, ran: [], errors: [%{reason: "not installed on this host (exit status 127)", ended: :no_result}]}} =
             run.({:ok, {"sh: mix: command not found\n", 127}}, [@exunit])

    # A failing test whose own output says "command not found" is still a failing test.
    failing = "  1) test runs the tool (AppTest)\n     test/app_test.exs:3\n     ** (ErlangError) sh: lint: command not found\n\n1 test, 1 failure\n"
    assert {:ok, %{counts: %{failed: 1}, failures: [%{test: "test runs the tool (AppTest)"}], errors: []}} = run.({:ok, {failing, 2}}, [@exunit])

    script = %{@exunit | "tool" => "shell"}
    assert {:ok, %{counts: nil, errors: [%{reason: "not installed on this host (exit status 1)"}]}} = run.({:ok, {"error Command \"vitest\" not found.\n", 1}}, [script])
  end

  test "a command the time ran out before is not reached, and a timeout names the time it had", ctx do
    slow_before = Map.put(@exunit, "before", [%{"run" => "make slow", "source" => "s"}])
    script = %{"name" => "script test", "test_files" => ["test/*.exs"], "run" => "sh {files}", "tool" => "shell", "source" => "s"}

    runner =
      recording(fn
        "make slow" ->
          Process.sleep(30)
          {:ok, {"", 0}}
      end)

    opts = [workspace: ctx.workspace, command_runner: runner, timeout_ms: 20]

    assert {:ok, %{counts: nil, errors: errors}} = TestRunner.run(toolchain(tests: [slow_before, script]), :changed, ["test/app_test.exs"], opts)

    assert Enum.map(errors, &{&1.runner, &1.reason}) == [
             {"exunit", "not reached: the time for the tests ran out before it started"},
             {"script test", "not reached: the time for the tests ran out before it started"}
           ]

    assert [{"make slow", _dir, _env}] = ran()

    timing_out = fn _command, _dir, _env, _timeout_ms -> {:timeout, ""} end

    assert {:ok, %{errors: [%{reason: "stopped after 2 s with no result"}]}} =
             TestRunner.run(toolchain(tests: [@exunit]), :changed, ["test/app_test.exs"], workspace: ctx.workspace, command_runner: timing_out, timeout_ms: 1_500)
  end

  test "a file path that needs quoting is quoted for the shell", ctx do
    runner = recording(fn _command -> {:error, :stopped} end)
    TestRunner.run(toolchain([]), :changed, ["test/it's_test.exs"], workspace: ctx.workspace, command_runner: runner)
    assert [{"mix test 'test/it'\\''s_test.exs'", _dir, _env}] = ran()
    assert TestRunner.timeout_ms() == 600_000
  end

  test "test_file? says whether a file is a test of one of the runners on this host" do
    assert TestRunner.test_file?(toolchain([]), "test/app_test.exs")
    refute TestRunner.test_file?(toolchain([]), "macos/Tests/Core/ShiftTests.swift")
    assert TestRunner.test_file?(toolchain([]), "macos/Tests/Core/ShiftTests.swift", :macos)
    refute TestRunner.test_file?(toolchain([]), "lib/app.ex")
  end

  test "the failed tests a command's output names are read by the adapters, and listed so the last line names them" do
    output = "\e[31m/w/Tests/CoreTests/ATests.swift:3: error: -[CoreTests.ATests testOne] : boom\e[0m\nTest Case '-[CoreTests.ATests testOne]' failed (0.1 seconds).\n"

    assert [%{test: "CoreTests.ATests testOne", location: "/w/Tests/CoreTests/ATests.swift:3", lines: ["boom"]}] = failures = TestRunner.failures_in_output(output)

    assert TestRunner.failures_block(failures) ==
             "\nFailed tests, read from the output above:\n- CoreTests.ATests testOne (/w/Tests/CoreTests/ATests.swift:3)\n    boom\n1 test(s) failed: CoreTests.ATests testOne\n"

    assert TestRunner.failures_in_output("all good\n") == []
    assert TestRunner.failures_block([]) == ""

    many = for n <- 1..7, do: %{test: "T test#{n}", location: nil, lines: []}
    assert TestRunner.failures_block(many) =~ "- T test7\n7 test(s) failed: T test1, T test2, T test3, T test4, T test5 and 2 more\n"
  end
end
