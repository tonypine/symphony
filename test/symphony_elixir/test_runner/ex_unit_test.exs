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

  test "it runs exactly the files with mix test, and knows its project and test files" do
    assert ExUnitAdapter.name() == "ExUnit"
    assert ExUnitAdapter.command(["test/a_test.exs"], %{}) == ["mix", "test", "test/a_test.exs"]
    assert ExUnitAdapter.test_file?("test/cycle/shift_test.exs")
    refute ExUnitAdapter.test_file?("lib/cycle/shift.ex")

    dir = Path.join(System.tmp_dir!(), "ex-unit-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    refute ExUnitAdapter.project?(dir)
    File.write!(Path.join(dir, "mix.exs"), "")
    assert ExUnitAdapter.project?(dir)
  end

  test "it reads the counts, the failures and the time from ExUnit's text" do
    assert {:ok, {counts, [shift, boom, setup], 300}} = ExUnitAdapter.read_results(%{output: @output})
    assert counts == %{passed: 6, failed: 3, skipped: 1, excluded: 1}

    assert shift == %{
             test: "test parses a shift (Cycle.ShiftTest)",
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

  test "output with no summary, as after a compile error, has no results" do
    assert ExUnitAdapter.read_results(%{output: "== Compilation error in file lib/x.ex ==\n** (CompileError) undefined"}) == :none
    assert ExUnitAdapter.parse("  1) test cut short (M)") == {nil, [%{test: "test cut short (M)", location: nil, lines: []}], nil}
  end
end
