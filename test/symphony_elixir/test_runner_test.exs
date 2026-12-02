defmodule SymphonyElixir.TestRunnerTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.TestRunner
  alias SymphonyElixir.TestRunner.{ExUnit, SwiftPackage}

  @ex_unit_output """
    1) test fails (AppTest)
       test/app_test.exs:3
       Assertion with == failed

  Finished in 0.5 seconds
  2 tests, 1 failure
  """

  # A workspace shaped like Symphony's: Elixir at the root, a Swift package in `macos/`.
  setup do
    workspace = Path.join(System.tmp_dir!(), "test-runner-#{System.unique_integer([:positive])}")

    for path <- ["mix.exs", "test/app_test.exs", "lib/app.ex", "macos/Package.swift", "macos/Tests/Core/ShiftTests.swift", "macos/Sources/Core/Shift.swift"] do
      File.mkdir_p!(Path.dirname(Path.join(workspace, path)))
      File.write!(Path.join(workspace, path), "")
    end

    %{workspace: workspace}
  end

  test "each file belongs to the nearest project its marker names, grouped by adapter and project", %{workspace: workspace} do
    assert TestRunner.adapters("default") |> length() == 6

    assert TestRunner.group_by_project("default", workspace, ["macos/Tests/Core/ShiftTests.swift", "test/app_test.exs"]) ==
             {:ok,
              [
                %{adapter: ExUnit, project_dir: ".", files: ["test/app_test.exs"]},
                %{adapter: SwiftPackage, project_dir: "macos", files: ["macos/Tests/Core/ShiftTests.swift"]}
              ]}

    assert TestRunner.group_by_project("default", workspace, ["macos/Sources/Core/Shift.swift"]) ==
             {:error, {:not_a_test_file, "macos/Sources/Core/Shift.swift", "Swift package", "macos"}}

    File.rm!(Path.join(workspace, "mix.exs"))
    assert TestRunner.group_by_project("default", workspace, ["test/app_test.exs"]) == {:error, {:no_project, "test/app_test.exs"}}
  end

  test "each group runs once in its project's directory, and the results merge", %{workspace: workspace} do
    {:ok, groups} = TestRunner.group_by_project("default", workspace, ["test/app_test.exs", "macos/Tests/Core/ShiftTests.swift"])
    test_pid = self()

    runner = fn command, dir, _env, timeout_ms ->
      send(test_pid, {:ran, command, dir, timeout_ms})

      if String.starts_with?(command, "mix"),
        do: {:ok, {@ex_unit_output, 2}},
        else: {:ok, {"error: emit-module command failed\n\n\e[31mShift.swift:3: error: cannot find 'x'\e[0m\n", 1}}
    end

    outcome = TestRunner.run(workspace, groups, command_runner: runner, report_dir: workspace)

    assert_received {:ran, "mix test test/app_test.exs", ^workspace, timeout_ms} when timeout_ms <= 600_000
    macos = Path.join(workspace, "macos")
    assert_received {:ran, "swift test" <> swift_args, ^macos, _timeout_ms}
    assert swift_args =~ "--filter Core.ShiftTests"

    assert outcome.counts == %{passed: 1, failed: 1, skipped: 0, excluded: 0}
    assert [%{test: "test fails (AppTest)", location: "test/app_test.exs:3"}] = outcome.failures
    assert outcome.duration_ms == 500
    assert outcome.ran == ["test/app_test.exs"]

    assert outcome.errors == [
             %{project_dir: "macos", reason: "the tests did not run (exit status 1)", lines: ["error: emit-module command failed", "Shift.swift:3: error: cannot find 'x'"]}
           ]
  end

  test "a command that fails with no failing test, times out or cannot start says so", %{workspace: workspace} do
    {:ok, groups} = TestRunner.group_by_project("default", workspace, ["test/app_test.exs"])
    passing = "Coverage below 100%\n2 tests, 0 failures\n"

    assert %{counts: %{passed: 2}, duration_ms: duration_ms, errors: [%{reason: "the command ended with exit status 1 and no failing test"}]} =
             TestRunner.run(workspace, groups, command_runner: fn _command, _dir, _env, _timeout -> {:ok, {passing, 1}} end)

    assert is_integer(duration_ms)

    assert %{counts: nil, ran: [], errors: [%{reason: "stopped after 600 s with no result", lines: ["compiling"]}]} =
             TestRunner.run(workspace, groups, command_runner: fn _command, _dir, _env, _timeout -> {:timeout, "compiling\n"} end)

    assert %{errors: [%{reason: "could not run: :enoent", lines: []}]} = TestRunner.run(workspace, groups, command_runner: fn _command, _dir, _env, _timeout -> {:error, :enoent} end)
  end

  test "a file path that needs quoting is quoted for the shell", %{workspace: workspace} do
    File.write!(Path.join(workspace, "test/it's_test.exs"), "")
    {:ok, groups} = TestRunner.group_by_project("default", workspace, ["test/it's_test.exs"])
    test_pid = self()

    TestRunner.run(workspace, groups, command_runner: fn command, _dir, _env, _timeout -> send(test_pid, {:ran, command}) && {:error, :stopped} end)
    assert_received {:ran, "mix test 'test/it'\\''s_test.exs'"}
    assert TestRunner.timeout_ms() == 600_000
    assert TestRunner.run(workspace, []) == %{counts: nil, failures: [], duration_ms: 0, ran: [], errors: []}
  end

  test "the failed tests a command's output names are read by the adapters, and listed so the last line names them" do
    output = "\e[31m/w/Tests/CoreTests/ATests.swift:3: error: -[CoreTests.ATests testOne] : boom\e[0m\nTest Case '-[CoreTests.ATests testOne]' failed (0.1 seconds).\n"

    assert [%{test: "CoreTests.ATests testOne", location: "/w/Tests/CoreTests/ATests.swift:3", lines: ["boom"]}] = failures = TestRunner.failures_in_output("default", output)

    assert TestRunner.failures_block(failures) ==
             "\nFailed tests, read from the output above:\n- CoreTests.ATests testOne (/w/Tests/CoreTests/ATests.swift:3)\n    boom\n1 test(s) failed: CoreTests.ATests testOne\n"

    assert TestRunner.failures_in_output("default", "all good\n") == []
    assert TestRunner.failures_block([]) == ""

    many = for n <- 1..7, do: %{test: "T test#{n}", location: nil, lines: []}
    assert TestRunner.failures_block(many) =~ "- T test7\n7 test(s) failed: T test1, T test2, T test3, T test4, T test5 and 2 more\n"
  end
end
