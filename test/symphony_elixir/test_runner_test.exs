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
    on_exit(fn -> File.rm_rf(workspace) end)

    for file <- ["test/app_test.exs", "test/a_test.exs", "test/it's_test.exs", "apps/core/test/app_test.exs", "scripts/apt-test.sh"], do: write!(workspace, file, "")
    write!(workspace, "macos/Tests/Core/ShiftTests.swift", "class ShiftTests: XCTestCase { func testAdds() {} }\n")

    %{workspace: workspace}
  end

  defp write!(workspace, file, text) do
    path = Path.join(workspace, file)
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, text)
    file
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
    opts = [host: :linux, workspace: ctx.workspace, command_runner: runner, report_dir: ctx.workspace]

    assert {:ok, outcome} = TestRunner.run(toolchain([]), :changed, files, [host: :macos] ++ opts)

    macos = Path.join(ctx.workspace, "macos")
    workspace = ctx.workspace

    assert [
             {"mix test test/app_test.exs", ^workspace, %{}},
             {"make fixtures", ^workspace, %{"FIXTURES" => "1"}},
             {"swift test --filter '^\\w+\\.ShiftTests/' --parallel --xunit-output " <> report, ^macos, %{}}
           ] =
             ran()

    assert String.starts_with?(report, ctx.workspace)

    # The command that broke is one failed test beside the other's.
    assert outcome.counts == %{passed: 1, failed: 2, skipped: 0, excluded: 0}
    assert [%{test: "test fails (AppTest)", location: "test/app_test.exs:3"}] = outcome.failures
    # Their own times, and what the broken command took.
    assert outcome.duration_ms in 500..1_000
    assert outcome.ran == ["test/app_test.exs", "macos/Tests/Core/ShiftTests.swift"]

    assert outcome.errors == [
             %{
               runner: "swift tests",
               reason: "the tests did not run (exit status 1)",
               lines: ["error: emit-module command failed", "Shift.swift:3: error: cannot find 'x'"],
               ended: :failed,
               exit_status: 1
             }
           ]

    assert outcome.broken == ["macos/Tests/Core/ShiftTests.swift"]
    assert outcome.failed_files == ["test/app_test.exs", "macos/Tests/Core/ShiftTests.swift"]

    # Off its hosts a runner does not run; with nothing left, the tier is empty.
    assert {:empty, :changed} = TestRunner.run(toolchain([]), :changed, ["macos/Tests/Core/ShiftTests.swift"], opts)
    assert {:empty, :changed} = TestRunner.run(toolchain([]), :changed, ["README.md"], opts)
  end

  test "a runner with none of the given tests under its dir never runs: only `:wider` runs a whole suite", ctx do
    runner = recording(fn _command -> {:ok, {"", 0}} end)
    opts = [host: :macos, workspace: ctx.workspace, command_runner: runner]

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

    opts = [host: :linux, workspace: ctx.workspace, command_runner: runner]
    assert {:ok, %{counts: %{passed: 0, failed: 1}, failures: [failure], ran: ["scripts/apt-test.sh"], errors: []}} = TestRunner.run(toolchain([]), :changed, ["scripts/apt-test.sh"], opts)
    assert %{test: "script test", location: nil, lines: lines} = failure

    assert lines == ["checking", "FAIL: retry count"]

    assert [{"sh scripts/apt-test.sh", _dir, _env}] = ran()

    passing = fn _command, _dir, _env, _timeout -> {:ok, {"ok\n", 0}} end
    assert {:ok, %{counts: %{passed: 1, failed: 0}, failures: []}} = TestRunner.run(toolchain([]), :changed, ["scripts/apt-test.sh"], host: :linux, workspace: ctx.workspace, command_runner: passing)
  end

  test ":related runs each runner's `related` on the changed source files; with none in the manifest it is empty", ctx do
    runner = recording(fn _command -> {:ok, {"3 tests, 0 failures\n", 0}} end)

    assert {:ok, %{counts: %{passed: 3}, ran: []}} =
             TestRunner.run(toolchain([]), :related, ["lib/app.ex", "test/app_test.exs"], host: :linux, workspace: ctx.workspace, command_runner: runner)

    assert [{"mix test --stale lib/app.ex", _dir, _env}] = ran()

    assert {:empty, :related} = TestRunner.run(toolchain(tests: [@script]), :related, ["lib/app.ex"], host: :linux, workspace: ctx.workspace, command_runner: runner)
    assert {:empty, :related} = TestRunner.run(toolchain([]), :related, ["test/app_test.exs"], host: :linux, workspace: ctx.workspace, command_runner: runner)
  end

  test ":wider runs the toolchain's wider runs whose paths changed; :last_failures reruns the files that failed last", ctx do
    wider = [%{"run" => "mix test", "when" => ["lib/orchestrator/**"], "source" => "s"}]
    runner = recording(fn _command -> {:ok, {"1 test, 0 failures\n", 0}} end)
    opts = [host: :linux, workspace: ctx.workspace, command_runner: runner]

    assert {:ok, %{counts: %{passed: 1}, ran: []}} = TestRunner.run(toolchain(wider: wider), :wider, ["lib/orchestrator/state.ex"], opts)
    assert [{"mix test", _dir, _env}] = ran()
    assert {:empty, :wider} = TestRunner.run(toolchain(wider: wider), :wider, ["lib/app.ex"], opts)

    assert {:ok, %{ran: ["test/a_test.exs"]}} = TestRunner.run(toolchain([]), :last_failures, ["ignored"], [last_failures: ["test/a_test.exs", "README.md"]] ++ opts)
    assert [{"mix test test/a_test.exs", _dir, _env}] = ran()
    assert {:empty, :last_failures} = TestRunner.run(toolchain([]), :last_failures, ["test/a_test.exs"], opts)
  end

  describe "the last failures' tier with the failed tests named" do
    defp rerun(ctx, names, answer, extra \\ []) do
      runner = recording(answer)
      opts = [host: :linux, workspace: ctx.workspace, command_runner: runner, last_failures: Enum.uniq(Enum.map(names, &elem(&1, 0))), failed_tests: names]
      {:ok, outcome} = TestRunner.run(toolchain(extra), :last_failures, [], opts)
      {outcome, Enum.map(ran(), &elem(&1, 0))}
    end

    defp two_tests!(ctx, file) do
      path = Path.join(ctx.workspace, file)
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, "defmodule T do\n  test \"fails\" do\n  end\n  test \"holds\" do\n  end\nend\n")
      file
    end

    test "only those run, and the file whole when one is gone, its command finds none, or the runners or files are many", ctx do
      file = two_tests!(ctx, "test/two_test.exs")
      passing = fn _command -> {:ok, {"1 test, 0 failures\n", 0}} end

      assert {%{counts: %{passed: 1}, failed_files: []}, ["mix test test/two_test.exs:2"]} = rerun(ctx, [{file, "fails"}], passing)
      assert {_outcome, ["mix test test/two_test.exs"]} = rerun(ctx, [{file, "gone"}], passing)
      assert {_outcome, ["mix test test/two_test.exs", "mix test test/two_test.exs"]} = rerun(ctx, [{file, "fails"}], passing, tests: [@exunit, Map.put(@exunit, "name", "again")])

      finds_none = fn command -> if command =~ ":2", do: {:ok, {"no tests\n", 1}}, else: passing.(command) end
      assert {%{failed_files: [], errors: []}, ["mix test test/two_test.exs:2", "mix test test/two_test.exs"]} = rerun(ctx, [{file, "fails"}], finds_none)

      many = for n <- 1..6, do: {two_tests!(ctx, "test/many#{n}_test.exs"), "fails"}
      assert {_outcome, ["mix test test/many1_test.exs " <> _whole_files]} = rerun(ctx, many, passing)
    end

    test "they are named only when the results tell every one of them for certain", ctx do
      file = two_tests!(ctx, "test/two_test.exs")
      failure = %{test: "test fails (T)", location: "#{file}:2", lines: [], file: file}
      outcome = %{failures: [failure], ran: [file], broken: []}
      assert TestRunner.failed_tests(toolchain([]), outcome, ctx.workspace) == [{file, "fails"}]
      assert TestRunner.failed_tests(toolchain([]), %{outcome | broken: [file]}, ctx.workspace) == []
      unsure = %{outcome | failures: [failure, %{test: "x", location: nil, lines: []}]}
      assert TestRunner.failed_tests(toolchain([]), unsure, ctx.workspace) == []
    end
  end

  test "a runner whose coverage check fails with every test passing says the coverage check failed", ctx do
    covered = Map.put(@exunit, "coverage", true)
    runner = fn _command, _dir, _env, _timeout_ms -> {:ok, {"Coverage below 100%\n2 tests, 0 failures\n", 1}} end

    assert {:ok, %{counts: %{passed: 2}, errors: [error]} = outcome} =
             TestRunner.run(toolchain(tests: [covered]), :changed, ["test/app_test.exs"], host: :linux, workspace: ctx.workspace, command_runner: runner)

    assert error.reason == "every test passed, and the runner's coverage check of what changed failed (exit status 1)"
    # Marked as the coverage gap it is, with the lines it printed (SY-60).
    assert error.coverage_gap
    assert TestRunner.coverage_gap_lines(outcome, 1) == ["2 tests, 0 failures"]
    assert TestRunner.coverage_gap_lines(%{errors: [Map.delete(error, :coverage_gap)]}, 5) == []
  end

  test "a failure read from a command that still passed is marked unsteady: the runner ran it again, alone, and it passed", ctx do
    runner = fn _command, _dir, _env, _timeout_ms ->
      {:ok, {@ex_unit_output <> "1 test(s) failed beside the others and passed alone:\n  test/app_test.exs:3\n", 0}}
    end

    assert {:ok, %{failures: [%{location: "test/app_test.exs:3", unsteady: true}], errors: []}} =
             TestRunner.run(toolchain([]), :changed, ["test/app_test.exs"], host: :linux, workspace: ctx.workspace, command_runner: runner)
  end

  test "the secrets the toolchain and the runner name are read into its environment; one with no value leaves it unrun", ctx do
    with_secret = Map.put(@exunit, "secrets", ["API_KEY"])
    runner = recording(fn _command -> {:ok, {"2 tests, 0 failures\n", 0}} end)
    secrets = %{"API_KEY" => "api-value", "DB_URL" => "db-value"}
    opts = [host: :linux, workspace: ctx.workspace, command_runner: runner, secrets: &Map.get(secrets, &1)]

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
    run = fn answer, tests -> TestRunner.run(toolchain(tests: tests), :changed, ["test/app_test.exs"], host: :linux, workspace: ctx.workspace, command_runner: fn _c, _d, _e, _t -> answer end) end
    passing = "Coverage below 100%\n2 tests, 0 failures\n"

    assert {:ok, outcome} = run.({:ok, {passing, 1}}, [@exunit])
    assert %{counts: %{passed: 2, failed: 1}, duration_ms: duration_ms, errors: [error]} = outcome
    assert %{failed_files: ["test/app_test.exs"], broken: ["test/app_test.exs"]} = outcome
    assert error.exit_status == 1
    assert error.reason == "the command ended with exit status 1 and no failing test"
    assert error.ended == :failed
    assert is_integer(duration_ms)

    assert {:ok, %{files_without_result: ["test/app_test.exs"]}} = run.({:timeout, ""}, [@exunit])

    assert {:ok, %{counts: nil, ran: [], errors: [%{reason: "stopped after 1200 s with no result", lines: ["compiling"], ended: :no_result}]}} =
             run.({:timeout, "compiling\n"}, [@exunit])

    assert {:ok, %{errors: [%{reason: "could not run: no such file or directory", lines: [], ended: :no_result}]}} = run.({:error, :enoent}, [@exunit])

    modules = %{@exunit | "run" => "mix test {module}"}

    assert {:ok, %{errors: [%{runner: "exunit", reason: "could not expand the command: {module} comes from the repository's facts pack, which Symphony does not build yet"}]}} =
             run.({:ok, {"", 0}}, [modules])

    unreadable_dir = Map.put(@exunit, "dir", "{module_dir}")

    assert {:ok, %{errors: [%{reason: "could not expand the command: {module_dir} comes from the repository's facts pack, which Symphony does not build yet"}]}} =
             run.({:ok, {"", 0}}, [unreadable_dir])

    names = %{@exunit | "run" => "mix test {test_names}", "tool" => "shell"}
    assert {:ok, %{errors: [%{reason: "could not expand the command: {test_names} has no value here"}]}} = run.({:ok, {"", 0}}, [names])

    before = Map.put(@exunit, "before", [%{"run" => "mix ecto.reset", "source" => "s"}])

    assert {:ok,
            %{counts: %{passed: 0, failed: 1}, broken: ["test/app_test.exs"], errors: [%{reason: "`mix ecto.reset` failed before the tests (exit status 1)", lines: ["no database"], ended: :failed}]}} =
             run.({:ok, {"no database\n", 1}}, [before])

    killed = "Killed\n\nThe system stopped a process of this command for memory: this run may use 3,345 MB.\n"
    assert {:ok, %{errors: [%{reason: "`mix ecto.reset` was stopped for memory before the tests: this run may use 3,345 MB"}]}} = run.({:ok, {killed, 137}}, [before])

    assert {:ok, %{errors: [%{reason: "`mix ecto.reset` stopped before the tests with no result", lines: ["waiting"], ended: :no_result}]}} =
             run.({:timeout, "waiting\n"}, [before])

    assert {:ok, %{errors: [%{reason: "`mix ecto.reset` could not run: no such file or directory", lines: [], ended: :no_result}]}} = run.({:error, :enoent}, [before])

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

    opts = [host: :linux, workspace: ctx.workspace, command_runner: runner, timeout_ms: 20]

    assert {:ok, %{counts: nil, errors: errors}} = TestRunner.run(toolchain(tests: [slow_before, script]), :changed, ["test/app_test.exs"], opts)

    assert Enum.map(errors, &{&1.runner, &1.reason}) == [
             {"exunit", "not reached: the time for the tests ran out before it started"},
             {"script test", "not reached: the time for the tests ran out before it started"}
           ]

    assert [{"make slow", _dir, _env}] = ran()

    timing_out = fn _command, _dir, _env, _timeout_ms -> {:timeout, ""} end

    assert {:ok, %{errors: [%{reason: "stopped after 2 s with no result"}]}} =
             TestRunner.run(toolchain(tests: [@exunit]), :changed, ["test/app_test.exs"], host: :linux, workspace: ctx.workspace, command_runner: timing_out, timeout_ms: 1_500)
  end

  test "a file path that needs quoting is quoted for the shell", ctx do
    runner = recording(fn _command -> {:error, :stopped} end)
    TestRunner.run(toolchain([]), :changed, ["test/it's_test.exs"], host: :linux, workspace: ctx.workspace, command_runner: runner)
    assert [{"mix test 'test/it'\\''s_test.exs'", _dir, _env}] = ran()
    assert TestRunner.timeout_ms() == 1_200_000
  end

  test "test_file? says whether a file is a test of one of the runners on this host" do
    assert TestRunner.test_file?(toolchain([]), "test/app_test.exs", :linux)
    refute TestRunner.test_file?(toolchain([]), "macos/Tests/Core/ShiftTests.swift", :linux)
    assert TestRunner.test_file?(toolchain([]), "macos/Tests/Core/ShiftTests.swift", :macos)
    refute TestRunner.test_file?(toolchain([]), "lib/app.ex", :linux)
  end

  test "a before step runs from its own dir, the workspace's root when it names none; one whose dir cannot be read runs nothing", ctx do
    site = %{"name" => "site", "test_files" => ["apps/core/test/*.exs"], "run" => "site-tests", "dir" => "apps/core", "tool" => "other", "source" => "s"}
    runner = recording(fn _command -> {:ok, {"", 0}} end)

    run = fn before ->
      TestRunner.run(toolchain(tests: [Map.put(site, "before", before)]), :changed, ["apps/core/test/app_test.exs"], host: :linux, workspace: ctx.workspace, command_runner: runner)
    end

    assert {:ok, %{errors: []}} = run.([%{"run" => "migrate", "source" => "s"}, %{"run" => "seed", "dir" => "scripts", "source" => "s"}])

    assert Enum.map(ran(), &{elem(&1, 0), elem(&1, 1)}) == [
             {"migrate", ctx.workspace},
             {"seed", Path.join(ctx.workspace, "scripts")},
             {"site-tests", Path.join(ctx.workspace, "apps/core")}
           ]

    assert {:ok, %{errors: [%{ended: :no_result}]}} = run.([%{"run" => "seed", "dir" => "{module_dir}", "source" => "s"}])
    assert ran() == []
  end

  test "a wider entry's before steps run in order, each from its own dir, before its run; one that fails stops it and is named", ctx do
    before = [%{"run" => "build core", "source" => "s"}, %{"run" => "build api", "dir" => "scripts", "source" => "s"}]
    wider = [%{"run" => "site-tests", "before" => before, "when" => ["lib/**"], "source" => "s"}]

    run = fn answer ->
      TestRunner.run(toolchain(wider: wider), :wider, ["lib/app.ex"], host: :linux, workspace: ctx.workspace, command_runner: recording(answer))
    end

    assert {:ok, %{counts: %{passed: 1}, errors: []}} = run.(fn _command -> {:ok, {"", 0}} end)

    assert Enum.map(ran(), &{elem(&1, 0), elem(&1, 1)}) == [
             {"build core", ctx.workspace},
             {"build api", Path.join(ctx.workspace, "scripts")},
             {"site-tests", ctx.workspace}
           ]

    assert {:ok, %{counts: %{passed: 0, failed: 1}, errors: [%{runner: "site-tests", reason: "`build api` failed before the tests (exit status 2)", lines: ["no core"], ended: :failed}]}} =
             run.(fn command -> if command == "build api", do: {:ok, {"no core\n", 2}}, else: {:ok, {"", 0}} end)

    assert Enum.map(ran(), &elem(&1, 0)) == ["build core", "build api"]
  end

  test "a command with a shell operator is not started, nor its before steps, and fails with the sentence that says why", ctx do
    runner = recording(fn _command -> {:ok, {"", 0}} end)
    opts = [host: :linux, workspace: ctx.workspace, command_runner: runner]
    before = [%{"run" => "migrate", "source" => "s"}]
    wider = [%{"run" => "pnpm build && pnpm test", "before" => before, "when" => ["lib/**"], "source" => "s"}]

    assert {:ok, %{counts: %{passed: 0, failed: 1}, errors: [error]}} = TestRunner.run(toolchain(wider: wider), :wider, ["lib/app.ex"], opts)

    assert error == %{
             runner: "pnpm build && pnpm test",
             reason: "`&&` in this `run` would be passed to `pnpm` as an argument: Symphony runs it without a shell. Write one command per `run`; a command to run first goes in `before`.",
             lines: [],
             ended: :failed
           }

    related = %{@exunit | "related" => "mix test --stale {sources} | tee log"}
    assert {:ok, %{errors: [%{reason: "`|` in this `related` would be passed to `mix`" <> _why}]}} = TestRunner.run(toolchain(tests: [related]), :related, ["lib/app.ex"], opts)

    changed = %{@exunit | "run" => "mix test {files} && true"}
    assert {:ok, %{broken: ["test/app_test.exs"], errors: [%{ended: :failed}]}} = TestRunner.run(toolchain(tests: [changed]), :changed, ["test/app_test.exs"], opts)
    assert ran() == []
  end

  describe "a runner's services" do
    @site %{
      "name" => "site",
      "test_files" => ["test/*_test.exs"],
      "run" => "site-tests",
      "before" => [%{"run" => "migrate", "source" => "s"}],
      "env" => %{"REDIS_URL" => "redis://its-own"},
      "tool" => "other",
      "source" => "s"
    }

    defp run_site(ctx, start_services) do
      runner = recording(fn _command -> {:ok, {"", 0}} end)
      opts = [host: :linux, workspace: ctx.workspace, command_runner: runner, start_services: start_services]
      TestRunner.run(toolchain(tests: [@site]), :changed, ["test/a_test.exs"], opts)
    end

    test "start before its before steps, which have their variables as its command has, under its own env", ctx do
      parent = self()

      assert {:ok, %{errors: []}} =
               run_site(ctx, fn entry, files, timeout_ms ->
                 send(parent, {:asked, entry["name"], files, timeout_ms, ran()})
                 {:ok, %{"DATABASE_URL" => "postgres://postgres", "REDIS_URL" => "redis://redis"}}
               end)

      assert_received {:asked, "site", ["test/a_test.exs"], timeout_ms, []}
      assert timeout_ms > 0
      env = %{"DATABASE_URL" => "postgres://postgres", "REDIS_URL" => "redis://its-own"}
      assert [{"migrate", _dir, ^env}, {"site-tests", _tests_dir, ^env}] = ran()
    end

    test "that do not start leave the tests with no result, never a failed one, and run nothing", ctx do
      assert {:ok, outcome} = run_site(ctx, fn _entry, _files, _timeout_ms -> {:error, "the service postgres did not start: no such image"} end)
      assert [%{runner: "site", ended: :no_result, reason: "the service postgres did not start: no such image"}] = outcome.errors
      assert outcome.counts in [nil, %{passed: 0, failed: 0, skipped: 0, excluded: 0}]
      assert ran() == []
    end
  end

  describe "what a tier picks" do
    @linux %{os: "linux", architecture: "amd64"}
    @go %{"name" => "go tests", "test_files" => ["tools/**/*_test.go"], "run" => "go test -run ^({test_names/|})$ ./...", "dir" => "tools", "tool" => "go", "source" => "s"}

    # The commands `files` run in `tier`, with `tests` the manifest's runners, each ending well.
    defp picked(ctx, tier, files, tests, extra \\ []) do
      runner = recording(fn _command -> {:ok, {"1 test, 0 failures\n", 0}} end)
      opts = [host: :macos, workspace: ctx.workspace, machine: @linux] ++ extra
      ran = TestRunner.run(toolchain(tests: tests), tier, files, [command_runner: runner] ++ opts)
      planned = TestRunner.planned_commands(toolchain(tests: tests), tier, files, opts)
      commands = for {command, _dir, _env} <- ran(), command != "make fixtures", do: String.replace(command, ~r/ --parallel.*$/, "")
      assert ran == {:empty, tier} == (planned == [])
      commands
    end

    test "never a file that is gone from the workspace", ctx do
      assert picked(ctx, :changed, ["test/a_test.exs", "test/gone_test.exs"], [@exunit]) == ["mix test test/a_test.exs"]
      assert picked(ctx, :changed, ["test/gone_test.exs"], [@exunit]) == []
      assert picked(ctx, :last_failures, [], [@exunit], last_failures: ["test/gone_test.exs"]) == []
    end

    test "by the names read in the files, not by the files' names; a helper is the related tests' to run", ctx do
      swift = Map.put(@swift, "related", "swift test")
      several = write!(ctx.workspace, "macos/Tests/Core/Several.swift", "class ATests: XCTestCase { func testA() {} }\n@Test func b() {}\n")
      helper = write!(ctx.workspace, "macos/Tests/Core/Doubles.swift", "struct FakeClock {}\n")

      assert picked(ctx, :changed, [several, "macos/Tests/Core/ShiftTests.swift", helper], [swift]) ==
               ["swift test --filter '^\\w+\\.ATests/' --filter '^\\w+\\.b\\(' --filter '^\\w+\\.ShiftTests/'"]

      assert picked(ctx, :changed, [helper], [swift]) == []
      assert picked(ctx, :related, [helper], [swift]) == ["swift test"]
      assert picked(ctx, :related, [several], [swift]) == []
    end

    test "every test of the runner, with a file it cannot read whole, or a helper no related test runs for", ctx do
      swift = Map.put(@swift, "related", "swift test --all")
      inherited = write!(ctx.workspace, "macos/Tests/Core/MoreTests.swift", "class MoreTests: BaseTests {}\n")
      not_text = write!(ctx.workspace, "macos/Tests/Core/Bytes.swift", <<0xFF, 0xFE>>)
      helper = write!(ctx.workspace, "macos/Tests/Core/Doubles.swift", "struct FakeClock {}\n")

      assert picked(ctx, :changed, [inherited, "macos/Tests/Core/ShiftTests.swift"], [swift]) == ["swift test"]
      assert picked(ctx, :changed, [not_text], [swift]) == ["swift test"]

      # A path is read from its runner's `dir`: these tests are behind no condition that matters.
      imports = write!(ctx.workspace, "macos/Tests/Core/UITests.swift", "#if canImport(UIKit)\nimport UIKit\n#endif\nclass UITests: XCTestCase { func testUI() {} }\n")
      assert picked(ctx, :changed, [imports], [swift]) == ["swift test --filter '^\\w+\\.UITests/'"]
      conditional = write!(ctx.workspace, "macos/Tests/Core/Conditional.swift", "#if DEBUG\nclass ATests: XCTestCase { func testA() {} }\n#endif\n")
      assert picked(ctx, :changed, [imports, conditional], [swift]) == ["swift test"]
      assert picked(ctx, :changed, [helper], [@swift]) == ["swift test"]
      assert picked(ctx, :changed, [helper, "macos/Tests/Core/ShiftTests.swift"], [@swift]) == ["swift test"]

      # A Go file of benchmarks only: `-run` picks none of them.
      benchmarks = write!(ctx.workspace, "tools/a/bench_test.go", "package a\n\nfunc BenchmarkA(b *testing.B) {}\n")
      tests = write!(ctx.workspace, "tools/a/a_test.go", "package a\n\nfunc TestA(t *testing.T) {}\nfunc TestB(t *testing.T) {}\n")
      assert picked(ctx, :changed, [tests], [@go]) == ["go test -run '^(TestA|TestB)$' ./... -json"]
      assert picked(ctx, :changed, [tests, benchmarks], [@go]) == ["go test ./... -json"]
    end

    test "not a file the machine does not build, which the outcome names", ctx do
      windows = write!(ctx.workspace, "tools/a/a_windows_test.go", "package a\n\nfunc TestA(t *testing.T) {}\n")
      tests = write!(ctx.workspace, "tools/a/a_test.go", "package a\n\nfunc TestA(t *testing.T) {}\n")
      chain = toolchain(tests: [%{@go | "run" => "go test ./..."}])
      opts = [host: :linux, workspace: ctx.workspace, machine: @linux]
      pass = fn _command, _dir, _env, _timeout -> {:ok, {~s({"Action":"pass","Package":"a","Test":"TestA"}), 0}} end

      assert {:ok, %{ran: [^tests], not_built_here: [^windows]}} = TestRunner.run(chain, :changed, [tests, windows], [command_runner: pass] ++ opts)
      assert TestRunner.run(chain, :changed, [windows], opts) == {:empty, :changed}
      assert TestRunner.not_built_here(chain, :changed, [tests, windows], opts) == [windows]
      assert TestRunner.not_built_here(chain, :last_failures, [], [last_failures: [windows]] ++ opts) == [windows]
      assert TestRunner.not_built_here(chain, :related, [windows], opts) == []
      # Behind a condition Symphony cannot tell, it runs with the others, with no filter, and counts for nothing.
      behind_a_tag = write!(ctx.workspace, "tools/a/int_test.go", "//go:build integration\n\npackage a\n\nfunc TestInt(t *testing.T) {}\n")
      run = fn chain, files, answer -> TestRunner.run(chain, :changed, files, [command_runner: recording(fn _command -> answer end)] ++ opts) end
      passed = {:ok, {~s({"Action":"pass","Package":"a","Test":"TestA"}), 0}}

      by_name = toolchain(tests: [@go])

      assert {:ok, %{ran: [^tests], maybe_not_built: [^behind_a_tag], not_built_here: [], errors: []}} =
               run.(by_name, [tests, behind_a_tag], passed)

      assert [{"go test ./... -json", _dir, _env}] = ran()
      assert {:ok, %{ran: [^tests], maybe_not_built: [^behind_a_tag]}} = run.(chain, [tests, behind_a_tag], passed)

      assert {:ok, %{ran: [], maybe_not_built: [^behind_a_tag], errors: [], counts: nil, notes: [:no_results]}} =
               run.(by_name, [behind_a_tag], {:ok, {"", 0}})

      failed = ~s({"Action":"output","Package":"a","Test":"TestInt","Output":"int_test.go:5: no"}\n{"Action":"fail","Package":"a","Test":"TestInt"}\n)
      assert {:ok, outcome} = run.(chain, [tests, behind_a_tag], {:ok, {failed, 1}})
      assert outcome.failed_files == [behind_a_tag]
      # This machine, whichever it is, is none Go knows as `plan9`.
      plan9 = write!(ctx.workspace, "tools/a/a_plan9_test.go", "package a\n")
      assert TestRunner.not_built_here(chain, :changed, [plan9], host: :linux, workspace: ctx.workspace) == [plan9]
    end
  end

  describe "a command that passes and runs no test" do
    defp passes(ctx, tier, files, tests, output \\ "") do
      TestRunner.run(toolchain(tests: tests), tier, files, workspace: ctx.workspace, host: :macos, command_runner: fn _command, _dir, _env, _timeout -> {:ok, {output, 0}} end)
    end

    test "passes when no test file was picked for it", ctx do
      assert {:ok, %{counts: nil, ran: [], errors: [], notes: [:no_tests]}} = passes(ctx, :related, ["lib/app.ex"], [@exunit], "0 tests, 0 failures\n")
      assert {:ok, %{counts: nil, errors: [], notes: [:no_results]}} = passes(ctx, :related, ["lib/app.ex"], [@exunit], "nothing to do\n")
      assert {:ok, %{counts: nil, errors: [], notes: [:no_tests]}} = passes(ctx, :related, ["lib/app.ex"], [@exunit], "There are no tests to run\n")
    end

    test "is an error when a test file was, unless none of its tests is one the command runs", ctx do
      error = %{runner: "exunit", reason: "the command passed and ran no test of the test files it was given", lines: ["0 tests, 0 failures"], ended: :failed, exit_status: 0}

      assert {:ok, %{counts: %{failed: 1}, broken: [_file], errors: [^error]}} =
               passes(ctx, :changed, ["test/app_test.exs"], [@exunit], "0 tests, 0 failures\n")

      before = %{@swift | "before" => []}
      assert {:ok, %{errors: [%{ended: :failed}]}} = passes(ctx, :changed, ["macos/Tests/Core/ShiftTests.swift"], [before])

      benchmarks = write!(ctx.workspace, "tools/a/bench_test.go", "package a\n\nfunc BenchmarkA(b *testing.B) {}\n")
      assert {:ok, %{errors: [], counts: nil, notes: [:no_results]}} = passes(ctx, :changed, [benchmarks], [@go])
    end

    test "is no error when every test was skipped or excluded, and names them when its reader can", ctx do
      output = "not run: test/app_test.exs\nnot run: test/app_test.exs:3: adds\nnot run: test/other_test.exs:4: other\n0 tests, 0 failures (2 excluded)\n"
      app = %{@exunit | "test_files" => ["apps/core/test/*_test.exs"]} |> Map.put("dir", "apps/core")

      assert {:ok, %{errors: [], counts: %{passed: 0, excluded: 2}, ran: ["apps/core/test/app_test.exs"], not_run: not_run} = outcome} =
               passes(ctx, :changed, ["apps/core/test/app_test.exs"], [app], output)

      assert [%{file: "apps/core/test/app_test.exs"}, %{file: "apps/core/test/app_test.exs", line: 3, name: "adds"}, %{file: "apps/core/test/other_test.exs"}] = not_run
      # An event keeps those of the files that were picked.
      assert TestRunner.not_run_of_picked(outcome) == Enum.take(not_run, 2)
      assert TestRunner.not_run_of_picked(%{outcome | not_run: List.duplicate(hd(not_run), 101)}) == nil

      assert {:ok, %{not_run: nil} = unnamed} = passes(ctx, :changed, ["test/app_test.exs"], [@exunit], "1 test, 0 failures, 1 skipped\n")
      assert TestRunner.not_run_of_picked(unnamed) == nil
      assert {:ok, %{not_run: []} = all_ran} = passes(ctx, :changed, ["test/app_test.exs"], [@exunit], "1 test, 0 failures\n")
      assert TestRunner.not_run_of_picked(all_ran) == nil

      # A tool whose reader names no test: Go's.
      go = write!(ctx.workspace, "tools/a/a_test.go", "package a\n\nfunc TestA(t *testing.T) {}\n")
      assert {:ok, %{not_run: nil}} = passes(ctx, :changed, [go], [@go], ~s({"Action":"skip","Package":"a","Test":"TestA"}))
    end
  end

  describe "a command that failed one file's tests passes another only when it is known to have reached it" do
    # Runs `files` (or only some tests of one, `{file, names}`) of a runner whose command ends as `ends` says:
    # what it prints and its status, after it wrote the files of `reports` (a function of the report path).
    defp ended(ctx, tool, run, files, {output, status}, reports \\ fn _report -> [] end) do
      entry = %{"name" => tool, "tool" => tool, "run" => run, "test_files" => Enum.map(List.wrap(files), &file_of/1) ++ ["test/app_test.exs"], "source" => "s"}
      toolchain = toolchain(tests: [entry])

      runner = fn command, dir, _env, _timeout_ms ->
        report = with [path] <- Regex.run(~r/\S+symphony-run-tests-\d+\.xml/, command), do: path |> String.split("=") |> List.last()
        for {path, text} <- reports.(report), do: write!(dir, path, text)
        {:ok, {output, status}}
      end

      opts = [host: :linux, workspace: ctx.workspace, command_runner: runner, report_dir: ctx.workspace]

      {:ok, outcome} =
        case files do
          {file, names} ->
            {:ok, %{tests: tests}} = TestRunner.tests_in(toolchain, file, ctx.workspace)
            TestRunner.run_picked(toolchain, [{file, Enum.filter(tests, &(&1.name in names))}], opts)

          files ->
            TestRunner.run(toolchain, :changed, files, opts)
        end

      outcome
    end

    defp file_of({file, _names}), do: file
    defp file_of(file), do: file

    defp passed(outcome), do: outcome.ran -- outcome.failed_files

    defp junit(cases), do: "<testsuite>" <> Enum.map_join(cases, fn {class, name, body} -> ~s(<testcase classname="#{class}" name="#{name}">#{body}</testcase>) end) <> "</testsuite>"
    @broken ~s(<failure message="no"/>)

    test "ExUnit: by its one summary and the status of a run that ended", ctx do
      files = ["test/app_test.exs", "test/a_test.exs"]
      run = fn output, status -> ended(ctx, "exunit", "mix test {files}", files, {output, status}) end

      assert %{ran: ^files, failed_files: ["test/app_test.exs"], files_without_result: [], errors: []} = run.(@ex_unit_output, 2)

      for {output, status} <- [
            {@ex_unit_output, 137},
            {@ex_unit_output, 1},
            {@ex_unit_output <> "--max-failures reached, aborting test suite\n", 2},
            {@ex_unit_output <> "==> other\n" <> @ex_unit_output, 2}
          ] do
        assert %{ran: ["test/app_test.exs"], files_without_result: ["test/a_test.exs"], counts: %{failed: 1}, errors: [error]} = run.(output, status)
        assert error.reason == "the command ended with exit status #{status}, and its results do not show that it reached test/a_test.exs"
        assert %{ended: :no_result, exit_status: ^status, lines: [_ | _]} = error
      end
    end

    test "a command a process of which was killed for memory says so, whatever its results", ctx do
      files = ["test/app_test.exs", "test/a_test.exs"]

      run = fn output ->
        ended(
          ctx,
          "exunit",
          "mix test {files}",
          files,
          {output <> "\n\nThe system stopped a process of this command for memory: this host ran out of memory for its runs: this one, alone there, used 7,884 MB and is guaranteed 3,072 MB.\n", 137}
        )
      end

      reason = "stopped for memory: this host ran out of memory for its runs: this one, alone there, used 7,884 MB and is guaranteed 3,072 MB"

      assert %{failures: [_failed], errors: [killed, %{ended: :no_result}]} = run.(@ex_unit_output)
      assert %{reason: ^reason, ended: :failed, stopped_for_memory: true, exit_status: 137} = killed
      assert %{failures: [], counts: %{failed: 1}, errors: [%{reason: ^reason}]} = run.("Killed")
    end

    test "a failure of a test file the command was not given is that file's, beside the given ones", ctx do
      output = "ran: every test file\n" <> @ex_unit_output
      run = fn files, output -> ended(ctx, "exunit", "mix cover.changed {files}", files, {output, 1}) end
      # Its globs take every file the test writes.
      assert %{ran: ["test/a_test.exs", "test/app_test.exs"], failed_files: ["test/app_test.exs"], files_without_result: []} = run.(["test/a_test.exs"], output)
      assert %{failed_files: ["test/a_test.exs"]} = run.(["test/a_test.exs"], String.replace(output, "test/app_test.exs:3", "lib/app.ex:3"))

      # A command given no test file (the related tests) is said to have run none.
      runner = fn _command, _dir, _env, _timeout -> {:ok, {output, 1}} end
      opts = [host: :linux, workspace: ctx.workspace, command_runner: runner]
      assert {:ok, %{ran: [], failed_files: [], counts: %{failed: 1}}} = TestRunner.run(toolchain([]), :related, ["lib/app.ex"], opts)
    end

    test "a failure inside a helper of another test file is the failed test's own file's, in every framework", ctx do
      fails = fn at -> ~s(<failure message="no">at #{at}</failure>) end
      report = fn text -> fn report -> [{Path.relative_to(report, ctx.workspace), text}] end end

      js = fn name -> write!(ctx.workspace, name, "test('#{name}', () => {})\n") end
      scripts = [js.("a.test.js"), js.("b.test.js")]
      cases = junit([{"a.test.js", "a.test.js", fails.("b.test.js:9:3")}, {"b.test.js", "b.test.js", ""}])
      assert %{failed_files: ["a.test.js"]} = vitest = ended(ctx, "vitest", "vitest run {files}", scripts, {"", 1}, report.(cases))
      assert passed(vitest) == ["b.test.js"]

      result = fn name, status, said -> %{name: Path.join(ctx.workspace, name), assertionResults: [%{status: status, fullName: name, failureMessages: said}]} end
      results = [result.("a.test.js", "failed", ["at b.test.js:9"]), result.("b.test.js", "passed", [])]
      json = Jason.encode!(%{numPassedTests: 1, numFailedTests: 1, testResults: results})
      assert passed(ended(ctx, "jest", "jest {files}", scripts, {"", 1}, report.(json))) == ["b.test.js"]

      swift = fn name -> write!(ctx.workspace, "Tests/AppTests/#{name}.swift", "import XCTest\nclass #{name}: XCTestCase { func testA() {} }\n") end
      [one, two] = suites = [swift.("OneTests"), swift.("TwoTests")]
      swift_cases = &junit([{"AppTests.OneTests", &1, fails.("#{two}:9")}, {"AppTests.TwoTests", "testA", ""}])
      assert passed(ended(ctx, "swift", "swift test", suites, {"", 1}, report.(swift_cases.("testA")))) == [two]
      # A test no file is known to declare may be of any whose own tests are not all known to have passed.
      assert %{failed_files: [^one]} = ended(ctx, "swift", "swift test", suites, {"", 1}, report.(swift_cases.("testMade")))
      made = junit([{"AppTests.OneTests", "testMade", fails.("#{two}:9")}])
      assert %{failed_files: [^one, ^two]} = ended(ctx, "swift", "swift test", suites, {"", 1}, report.(made))

      # A class that inherits its failed test, and its place, from the other file's.
      write!(ctx.workspace, "build.gradle", "")
      base = write!(ctx.workspace, "src/test/BaseTest.kt", "package a\nopen class BaseTest {\n  @Test fun adds() {}\n}\n")
      heir = write!(ctx.workspace, "src/test/HeirTest.kt", "package a\nclass HeirTest : BaseTest() {\n  @Test fun ends() {}\n}\n")
      of_heir = junit([{"a.HeirTest", "adds", fails.("BaseTest.kt:3")}, {"a.HeirTest", "ends", ""}, {"a.BaseTest", "adds", ""}])
      gradle = ended(ctx, "gradle", "./gradlew test", [base, heir], {"", 1}, fn _report -> [{"build/test-results/test/a.xml", of_heir}] end)
      assert %{failed_files: [^heir]} = gradle
      assert passed(gradle) == [base]

      # The same folder, and the helper's `b_test.go:9` is all Go says of the place.
      write!(ctx.workspace, "go.mod", "module x.dev/m\n")
      [a, b] = for name <- ["A", "B"], do: write!(ctx.workspace, "util/#{String.downcase(name)}_test.go", "package util\nfunc Test#{name}(t *testing.T) {}\n")
      event = fn action, test, output -> Jason.encode!(%{Action: action, Package: "x.dev/m/util", Test: test, Output: output}) <> "\n" end
      output = event.("output", "TestA", "    b_test.go:9: no\n") <> event.("fail", "TestA", "") <> event.("pass", "TestB", "")
      assert passed(ended(ctx, "go", "go test ./...", [a, b], {output, 1})) == [b]
      # A package that did not build ran none of its files; another's ran.
      far = write!(ctx.workspace, "far/c_test.go", "package far\nfunc TestC(t *testing.T) {}\n")
      output = ~s({"Action":"fail","Package":"x.dev/m/util"}\n{"Action":"pass","Package":"x.dev/m/far","Test":"TestC"}\n)
      assert passed(ended(ctx, "go", "go test ./...", [a, b, far], {output, 1})) == [far]

      # ExUnit gives the place of the test itself; a failed `setup_all`'s is its module's own line.
      exunit = ["test/a_test.exs", "test/b_test.exs"]
      for file <- exunit, do: write!(ctx.workspace, file, ~s(test "adds", do: :ok\n))
      output = "  1) test adds (ATest)\n     test/a_test.exs:1\n     no\n     stacktrace:\n       test/b_test.exs:9: BTest.help/0\n\n2 tests, 1 failure\n"
      assert passed(ended(ctx, "exunit", "mix test {files}", exunit, {output, 2})) == ["test/b_test.exs"]

      output =
        "  1) ATest: failure on setup_all callback, all tests have been invalidated\n     ** (RuntimeError) no\n     stacktrace:\n" <>
          "       test/b_test.exs:9: BTest.help/0\n       test/a_test.exs:3: ATest.__ex_unit_setup_all_0/1\n\n2 tests, 0 failures, 1 invalid\n"

      assert %{failed_files: ["test/a_test.exs"], failures: [%{location: "test/a_test.exs:3"}]} = ended(ctx, "exunit", "mix test {files}", exunit, {output, 2})
    end

    test "a failure that cannot be placed blames no file whose tests are all known to have passed", ctx do
      write!(ctx.workspace, "go.mod", "module x.dev/m\n")
      asked = write!(ctx.workspace, "q/c_test.go", "package q\nfunc TestC(t *testing.T) {}\n")
      event = fn action, package, test -> Jason.encode!(%{Action: action, Package: "x.dev/m/#{package}", Test: test}) <> "\n" end
      run = fn output -> ended(ctx, "go", "go test ./...", [asked], {output, 1}) end
      passes = event.("pass", "q", "TestC")

      # No file declares it, a test of the asked file among the passed; then one its results do not name.
      unplaced = run.(event.("fail", "p", "TestA") <> passes)
      assert %{failed_files: [], ran: [^asked], files_without_result: [], counts: %{failed: 1, passed: 1}} = unplaced
      assert %{failed_files: [^asked]} = run.(event.("fail", "p", "TestA"))
      # A package of the same folder name that did not build.
      assert %{failed_files: []} = run.(~s({"Action":"fail","Package":"x.dev/m/far/q"}\n) <> passes)

      # Its package's file that declares it is its own, also where the folder has the asked one's name.
      write!(ctx.workspace, "p/b_test.go", "package p\nfunc TestB(t *testing.T) {}\n")
      other = write!(ctx.workspace, "test/app_test.go", "package test\nfunc TestA(t *testing.T) {}\n")
      toolchain = toolchain(tests: [%{"name" => "go", "tool" => "go", "run" => "go test ./...", "test_files" => ["**/*_test.go", "q/*_test.go"]}])
      runner = fn _command, _dir, _env, _timeout -> {:ok, {event.("fail", "test", "TestA") <> passes, 1}} end
      opts = [host: :linux, workspace: ctx.workspace, command_runner: runner]
      assert {:ok, %{failed_files: [^other], ran: [^asked, ^other]}} = TestRunner.run(toolchain, :changed, [asked], opts)

      # A Swift class of no asked file that inherits its failed test from the asked one's.
      base = write!(ctx.workspace, "Tests/AppTests/BaseTests.swift", "import XCTest\nclass BaseTests: XCTestCase { func testShared() {} }\n")
      cases = junit([{"AppTests.HeirTests", "testShared", @broken}, {"AppTests.BaseTests", "testShared", ""}])
      report = &[{Path.relative_to(&1, ctx.workspace), cases}]
      assert %{failed_files: [], ran: [^base], files_without_result: []} = ended(ctx, "swift", "swift test", [base], {"", 1}, report)
    end

    test "unittest itself: a helper of another test file, inherited tests, files that fail before their tests, one not asked for", ctx do
      base = "import unittest\ndef check(case, value):\n    case.assertEqual(value, 1)\nclass BaseTests(unittest.TestCase):\n    def test_base(self): pass\n"
      write!(ctx.workspace, "tests/test_base.py", base)
      write!(ctx.workspace, "tests/test_a.py", "import unittest, test_base\nclass ATests(unittest.TestCase):\n    def test_a(self): test_base.check(self, 2)\n")
      globs = ["tests/*.py"]
      entry = %{"name" => "py", "tool" => "unittest", "run" => "#{python3()} -m unittest discover -s tests -p 'test_*.py'", "test_files" => globs}

      run = fn files ->
        {:ok, outcome} = TestRunner.run(toolchain(tests: [entry]), :changed, files, host: :linux, workspace: ctx.workspace)
        outcome
      end

      both = ["tests/test_a.py", "tests/test_base.py"]
      assert %{failed_files: ["tests/test_a.py"], failures: [%{location: "tests/test_base.py:3"} = failure]} = outcome = run.(both)
      assert passed(outcome) == ["tests/test_base.py"]
      assert {"tests/test_a.py", %{name: "ATests.test_a"}} = TestRunner.failed_test(toolchain(tests: [entry]), failure, both, ctx.workspace)
      # Only the helper's file was asked for: the failure is the other's, which joins what ran.
      assert %{failed_files: ["tests/test_a.py"], ran: ["tests/test_base.py", "tests/test_a.py"]} = run.(["tests/test_base.py"])

      # Its own file shows in no line of a test it inherits: its module names it.
      write!(
        ctx.workspace,
        "tests/test_base.py",
        "import unittest\nclass Holder:\n    class Shared(unittest.TestCase):\n        def test_shared(self): self.fail('no')\nclass Own(unittest.TestCase):\n    def test_own(self): pass\n"
      )

      write!(ctx.workspace, "tests/test_a.py", "import test_base\nclass ATests(test_base.Holder.Shared): pass\n")
      assert passed(run.(both)) == ["tests/test_base.py"]
      # Not asked for, it is found by its module's name.
      assert %{failed_files: ["tests/test_a.py"], ran: ["tests/test_base.py", "tests/test_a.py"]} = run.(["tests/test_base.py"])

      for source <- ["import gone\n", "def (\n", "import unittest\ndef setUpModule(): raise OSError('no')\nclass ATests(unittest.TestCase):\n    def test_a(self): pass\n"] do
        write!(ctx.workspace, "tests/test_a.py", source)
        assert passed(run.(both)) == ["tests/test_base.py"], source
      end
    end

    test "unittest: by its one `Ran` line, unless it stops at the first failure", ctx do
      for file <- ["t/test_a.py", "t/test_b.py"], do: write!(ctx.workspace, file, "import unittest\nclass A(unittest.TestCase):\n    def test_#{Path.basename(file, ".py")}(self): pass\n")
      bar = String.duplicate("=", 70)
      output = "F.\n#{bar}\nFAIL: test_test_a (test_a.A.test_test_a)\nAssertionError\n\n#{String.duplicate("-", 70)}\nRan 2 tests in 0.001s\n\nFAILED (failures=1)\n"
      run = fn line, ends -> ended(ctx, "unittest", line, ["t/test_a.py", "t/test_b.py"], ends) end

      assert passed(run.("python3 -m unittest discover -s t", {output, 1})) == ["t/test_b.py"]
      assert %{files_without_result: ["t/test_b.py"]} = run.("python3 -m unittest discover -s t", {output, 139})
      for flag <- ["-f", "-vf", "--failfast"], do: assert(%{files_without_result: ["t/test_b.py"]} = run.("python3 -m unittest discover #{flag} -s t", {output, 1}))
    end

    test "go: by each test's own end, in the file's own package", ctx do
      write!(ctx.workspace, "go.mod", "module x.dev/m\n")
      write!(ctx.workspace, "in/go.mod", "module x.dev/in\n")
      one = write!(ctx.workspace, "one/util/a_test.go", "package util\nfunc TestA(t *testing.T) {}\nfunc BenchmarkA(b *testing.B) {}\n")
      two = write!(ctx.workspace, "two/util/b_test.go", "package util\nfunc TestB(t *testing.T) {}\nfunc TestC(t *testing.T) {}\n")
      top = write!(ctx.workspace, "in/c_test.go", "package in\nfunc TestD(t *testing.T) {}\n")
      event = fn action, package, test -> ~s({"Action":"#{action}","Package":"x.dev/#{package}","Test":"#{test}"}\n) end
      run = fn files, events -> ended(ctx, "go", "go test ./...", files, {events, 1}) end
      failed = event.("fail", "m/one/util", "TestA")

      others = event.("pass", "m/two/util", "TestB") <> event.("skip", "m/two/util", "TestC") <> event.("pass", "in", "TestD")
      assert passed(run.([one, two, top], failed <> others)) == [two, top]
      # A panic after `TestB`; then only a package of the same folder name.
      assert %{files_without_result: [^two]} = run.([one, two], failed <> event.("pass", "m/two/util", "TestB"))
      assert %{files_without_result: [^two]} = run.([one, two], failed <> event.("pass", "m/three/util", "TestB") <> event.("pass", "m/three/util", "TestC"))

      File.rm!(Path.join(ctx.workspace, "go.mod"))
      assert %{files_without_result: [^two]} = run.([one, two], failed <> event.("pass", "m/two/util", "TestB") <> event.("pass", "m/two/util", "TestC"))

      # One test of a file after another's panic.
      assert %{ran: [^two], tests_without_result: [unreached], counts: %{failed: 1, skipped: 0}} =
               run.({two, ["TestB", "TestC"]}, event.("fail", "m/two/util", "TestB"))

      assert {^two, %{name: "TestC"}} = unreached
    end

    test "Swift: by the tests of its target in the reports; a file whose tests are not all told is not reached", ctx do
      one = write!(ctx.workspace, "Tests/AppTests/OneTests.swift", "import XCTest\nclass OneTests: XCTestCase { func testA() {} }\n")
      two = write!(ctx.workspace, "Tests/AppTests/TwoTests.swift", "import XCTest\nclass TwoTests: XCTestCase { func testB() {} }\n")

      run = fn cases ->
        report = junit([{"AppTests.OneTests", "testA", @broken} | cases])
        ended(ctx, "swift", "swift test", [one, two], {"", 1}, &[{Path.relative_to(&1, ctx.workspace), report}])
      end

      assert passed(run.([{"AppTests.TwoTests", "testB", ""}])) == [two]
      assert %{files_without_result: [^two]} = run.([])
      assert %{files_without_result: [^two]} = run.([{"OtherTests.TwoTests", "testB", ""}])

      write!(ctx.workspace, two, "import XCTest\nclass TwoTests: BaseTests { func testB() {} }\nclass ThreeTests: XCTestCase { func testB() {} }\n")
      assert %{files_without_result: [^two]} = run.([{"AppTests.ThreeTests", "testB", ""}])
    end

    test "Gradle: by the reports of its classes, its module's and this run's", ctx do
      for module <- ["one", "two"], do: write!(ctx.workspace, "#{module}/build.gradle", "")
      one = write!(ctx.workspace, "one/src/test/ATest.kt", "package a\nclass ATest {\n  @Test fun adds() {}\n}\n")
      two = write!(ctx.workspace, "two/src/test/BTest.kt", "package b\nclass BTest {\n  @Test fun ends() {}\n}\n")
      report = fn module, class, test, body -> {"#{module}/build/test-results/test/#{class}.xml", junit([{class, test, body}])} end
      failed = report.("one", "a.ATest", "adds", @broken)
      run = fn reports -> ended(ctx, "gradle", "./gradlew test", [one, two], {"", 1}, fn _report -> [failed | reports] end) end

      assert %{files_without_result: [^two]} = run.([])
      assert %{files_without_result: [^two]} = run.([report.("two", "c.BTest", "ends", "")])
      assert passed(run.([report.("two", "b.BTest", "ends", "")])) == [two]

      # Its classes cannot be told.
      write!(ctx.workspace, two, "package b\nclass BTest : Base()\n")
      assert %{files_without_result: [^two]} = run.([report.("two", "b.BTest", "ends", "")])
    end

    test "Vitest and Jest: by the file in the report, with a test that ran", ctx do
      for file <- ["a.test.js", "b.test.js"], do: write!(ctx.workspace, file, "test('adds', () => {})\ntest('ends', () => {})\n")
      files = ["a.test.js", "b.test.js"]

      vitest = fn files, cases ->
        ended(
          ctx,
          "vitest",
          "vitest run {files}",
          files,
          {"", 1},
          &[{Path.relative_to(&1, ctx.workspace), junit([{"a.test.js", "adds", ~s(<failure message="no">at a.test.js:1:3</failure>)} | cases])}]
        )
      end

      assert passed(vitest.(files, [{"b.test.js", "adds", ""}, {"b.test.js", "ends", "<skipped/>"}])) == ["b.test.js"]
      assert %{files_without_result: ["b.test.js"]} = vitest.(files, [{"b.test.js", "adds", "<skipped/>"}])
      assert %{files_without_result: ["b.test.js"]} = vitest.(files, [])
      assert %{tests_without_result: [{"a.test.js", %{name: "ends"}}]} = vitest.({"a.test.js", ["adds", "ends"]}, [{"a.test.js", "ends", "<skipped/>"}])
      assert %{tests_without_result: []} = vitest.({"a.test.js", ["adds", "ends"]}, [{"a.test.js", "ends", ""}])

      jest = fn results ->
        report = Jason.encode!(%{numPassedTests: 1, numFailedTests: 1, testResults: results})
        ended(ctx, "jest", "jest {files}", files, {"", 1}, &[{Path.relative_to(&1, ctx.workspace), report}])
      end

      of_file = fn file, status -> %{name: Path.join(ctx.workspace, file), assertionResults: [%{status: status, fullName: "adds", failureMessages: ["at #{file}:1"]}]} end
      assert passed(jest.([of_file.("a.test.js", "failed"), of_file.("b.test.js", "passed")])) == ["b.test.js"]
      assert %{files_without_result: ["b.test.js"]} = jest.([of_file.("a.test.js", "failed")])
      # Stopped by `--bail`, or crashed, it writes no report.
      assert %{broken: ^files, tests_run: []} = ended(ctx, "jest", "jest --bail {files}", files, {"FAIL ./a.test.js\n", 1})
    end

    test "a failure that is no test for certain fails every one of them, and none is said not to be reached", ctx do
      two = write!(ctx.workspace, "b_test.go", "package m\nfunc TestB(t *testing.T) {}\nfunc TestC(t *testing.T) {}\n")
      assert %{tests_without_result: [], failed_files: [^two]} = ended(ctx, "go", "go test ./...", {two, ["TestB", "TestC"]}, {~s({"Action":"fail","Package":"x.dev/m"}\n), 1})
      assert %{tests_without_result: [], broken: [^two]} = ended(ctx, "go", "go test ./...", {two, ["TestB", "TestC"]}, {"panic\n", 2})
    end
  end

  test "the tests of a file are listed by the reader of its runner, on any host", ctx do
    chain = toolchain([])
    tests = write!(ctx.workspace, "test/listed_test.exs", "test \"adds\", do: :ok\n")

    assert TestRunner.tests_in(chain, tests, ctx.workspace) == {:ok, %{select: [tests], tests: [%{name: "adds", line: 1}]}}
    assert {:ok, %{select: ["^\\w+\\.ShiftTests/"]}} = TestRunner.tests_in(chain, "macos/Tests/Core/ShiftTests.swift", ctx.workspace)
    assert TestRunner.tests_in(chain, "scripts/apt-test.sh", ctx.workspace) == :whole_file
    assert TestRunner.tests_in(chain, "lib/app.ex", ctx.workspace) == :not_a_test_file
    assert TestRunner.tests_in(chain, "test/gone_test.exs", ctx.workspace) == {:error, :enoent}
    unreadable_dir = toolchain(tests: [Map.put(@exunit, "dir", "{module_dir}")])
    assert TestRunner.tests_in(unreadable_dir, tests, ctx.workspace) == :unknown
  end

  test "the failed tests a command's output names are read by the adapters, and listed so the last line names them" do
    output = "\e[31m/w/Tests/CoreTests/ATests.swift:3: error: -[CoreTests.ATests testOne] : boom\e[0m\nTest Case '-[CoreTests.ATests testOne]' failed (0.1 seconds).\n"

    assert [%{test: "CoreTests.ATests testOne", location: "/w/Tests/CoreTests/ATests.swift:3", lines: ["boom"]}] = failures = TestRunner.failures_in_output(output)

    assert TestRunner.failures_block(failures) ==
             "\nFailed tests, read from the command's output:\n- CoreTests.ATests testOne (/w/Tests/CoreTests/ATests.swift:3)\n    boom\n1 test(s) failed: CoreTests.ATests testOne\n"

    assert TestRunner.failures_in_output("all good\n") == []
    assert TestRunner.failures_block([]) == ""

    many = for n <- 1..7, do: %{test: "T test#{n}", location: nil, lines: []}
    assert TestRunner.failures_block(many) =~ "- T test7\n7 test(s) failed: T test1, T test2, T test3, T test4, T test5 and 2 more\n"
  end

  # The command runs with the agent's PATH, which may not reach the python3 these tests found
  # (a run image with python from mise only): start the one found.
  defp python3, do: System.find_executable("python3") || "python3"
end
