defmodule SymphonyElixir.TestRunner.ExUnitTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.TestRunner.ExUnit, as: ExUnitAdapter

  @output """
  Running ExUnit with seed: 1, max_cases: 24

  ..

    1) test parses a shift (Cycle.ShiftTest)
       test/cycle/shift_test.exs:12
       Assertion with == failed
       code:  assert Shift.parse("x") == :ok
       left:  :error
       right: :ok
       stacktrace:
         test/cycle/shift_test.exs:13: (test)

  .
    2) test boom (Cycle.BoomTest)
       test/cycle/boom_test.exs:4
       ** (RuntimeError) boom
       stacktrace:
         (elixir 1.19.0) lib/enum.ex:1: Enum.map/2

    3) Cycle.SetupTest: failure on setup_all callback, all tests have been invalidated
       ** (RuntimeError) setup

  Finished in 0.3 seconds (0.1s async, 0.2s sync)
  \e[31m1 doctest, 10 tests, 2 failures, 1 excluded, 1 skipped, 1 invalid\e[0m
  """

  test "it is the manifest's exunit tool" do
    assert ExUnitAdapter.name() == "exunit"
  end

  test "it reads the counts, the failures and the time from ExUnit's text" do
    assert {:ok, {counts, [shift, boom, setup], 300}} = ExUnitAdapter.read_results(%{output: @output})
    assert counts == %{passed: 6, failed: 3, skipped: 1, excluded: 1}

    assert shift == %{
             test: "test parses a shift (Cycle.ShiftTest)",
             file: "test/cycle/shift_test.exs",
             location: "test/cycle/shift_test.exs:12",
             lines: [
               "Assertion with == failed",
               "code:  assert Shift.parse(\"x\") == :ok",
               "left:  :error",
               "right: :ok",
               "stacktrace:",
               "  test/cycle/shift_test.exs:13: (test)"
             ]
           }

    # Frames outside the project are left out, with their header.
    assert boom.lines == ["** (RuntimeError) boom"]
    assert %{location: nil, lines: ["** (RuntimeError) setup"]} = setup
  end

  test "it reads a green mix cover.changed as its passed tests" do
    output = "cover.changed: running 1 test file(s) in 1 part(s), no coverage:\n  test/a_test.exs\ncover.changed: 230 tests passed in 1 part(s)\n230 tests, 0 failures\n"
    assert {:ok, {%{passed: 230, failed: 0}, [], nil}} = ExUnitAdapter.read_results(%{output: output})
  end

  test "output with no summary, as after a compile error, has no results" do
    assert ExUnitAdapter.read_results(%{output: "== Compilation error in file lib/x.ex ==\n** (CompileError) undefined"}) == :none
    assert ExUnitAdapter.parse("  1) test cut short (M)") == {nil, [%{test: "test cut short (M)", location: nil, lines: []}], nil}
  end

  test "Elixir 1.19's summary, with the excluded apart from the tests" do
    counts = fn line -> line |> ExUnitAdapter.parse() |> elem(0) end
    assert counts.("0 failures (3 excluded)\n") == %{passed: 0, failed: 0, skipped: 0, excluded: 3}
    assert counts.("5 tests, 1 failure, 1 skipped (2 excluded)\n") == %{passed: 3, failed: 1, skipped: 1, excluded: 2}
    assert counts.("2 properties, 3 tests, 0 failures, 2 invalid, 1 skipped (2 excluded)\n") == %{passed: 2, failed: 2, skipped: 1, excluded: 2}
  end

  test "the tests a run names as not run are read from its output, a file alone when none of its tests ran" do
    not_run = [%{file: "test/a_test.exs"}, %{file: "test/a_test.exs", line: 3, name: "a: b adds"}]
    output = "cover.changed: 2 tests passed\n" <> Enum.map_join(not_run, "\n", &ExUnitAdapter.not_run_line/1) <> "\n\e[32m2 tests, 0 failures\e[0m\n"
    assert ExUnitAdapter.tests_not_run(output) == not_run
    assert ExUnitAdapter.tests_not_run("2 tests, 0 failures\n") == []
  end

  test "a file's tests are read by Elixir's parser, one whose name is made as it runs said so" do
    source = ~S"""
    defmodule ATest do
      # test "in a comment", do: :ok
      @moduledoc ~s(test "in a string", do: :ok)
      use ExUnit.Case

      describe "a shift" do
        test "adds \"one\"", %{made_up_atom_nothing_else_names: _a} do
          assert :another_made_up_atom
        end

        test ~s(says "why"), do: assert(true)
        test "waits for its code"

        for n <- [1, 2] do
          test "adds #{n}", do: assert(unquote(n))
        end

        test @name, do: assert(true)
      end

      describe "of #{@kind}" do
        test "works", do: assert(true)
        test "over " <>
               "lines", do: assert(true)
      end

      property "holds", do: assert(true)
      doctest A
    end
    """

    assert {:ok, %{select: ["test/a_test.exs"], tests: tests}} = ExUnitAdapter.tests_in("test/a_test.exs", source)

    assert tests == [
             %{name: ~s(a shift adds "one"), line: 7},
             %{name: ~s(a shift says "why"), line: 11},
             %{name: "a shift waits for its code", line: 12},
             %{name: ~S(a shift adds #{n}), line: 15, computed: true},
             %{name: "a shift @name", line: 18, computed: true},
             %{name: ~S(of #{@kind} works), line: 22, computed: true},
             %{name: ~S(of #{@kind} test "over " <>), line: 23, computed: true},
             %{name: "holds", line: 27},
             %{name: "doctest", line: 28, computed: true}
           ]

    assert_raise ArgumentError, fn -> String.to_existing_atom("made_up_atom_nothing" <> "_else_names") end
    assert ExUnitAdapter.tests_in("test/a_test.exs", "defmodule A do\n") == :unknown
  end

  test "the tests read in this file are the ones ExUnit has of it" do
    {:ok, %{tests: tests}} = ExUnitAdapter.tests_in("test/a_test.exs", File.read!(__ENV__.file))
    assert Enum.sort(Enum.map(tests, &"test #{&1.name}")) == Enum.sort(Enum.map(__MODULE__.__ex_unit__().tests, &to_string(&1.name)))
  end

  test "some tests of a file run by their lines with `mix test`, the manifest's own when it is that, else ExUnit's" do
    picked = %{select: [], tests: [%{name: "adds", line: 3}, %{name: "ends", line: 9}, %{name: "n \#{n}", line: 9, computed: true}]}

    for {run, template} <- [
          {"mix test --color {files}", "mix test --color {files}"},
          {"MIX_ENV=test mix test {files}", "MIX_ENV=test mix test {files}"},
          {"mix cover.changed {files}", "mix test {files}"},
          {"mix test --cover {files}", "mix test {files}"},
          {"mix test", "mix test {files}"}
        ],
        do: assert(ExUnitAdapter.pick(%{"run" => run}, "test/a_test.exs", picked) == {:ok, %{template: template, files: ["test/a_test.exs:3:9"], names: :none, arguments: []}}, run)
  end

  test "a failure is the test at its line, else the one it names whole" do
    tests = [%{name: "doctest", line: 2, computed: true}, %{name: "adds", line: 3}, %{name: "math adds", line: 5}]
    failed = fn name, location -> ExUnitAdapter.failed_test(%{test: name, location: location, lines: []}, "test/a_test.exs", tests) end
    assert %{line: 5} = failed.("test whatever 1 (ATest)", "test/a_test.exs:5")
    assert %{line: 5} = failed.("test math adds (ATest)", nil)
    assert %{line: 3} = failed.("test adds (ATest)", "test/support/case.ex:9")
    assert failed.("doctest A.b/1 (1) (ATest)", "test/a_test.exs:2") == nil
    assert failed.("test other adds (ATest)", nil) == nil
  end
end
