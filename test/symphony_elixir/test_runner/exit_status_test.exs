defmodule SymphonyElixir.TestRunner.ExitStatusTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.TestRunner
  alias SymphonyElixir.TestRunner.ExitStatus

  test "a runner Symphony has no reader for is one test: passed on exit status 0, failed with its last lines otherwise" do
    assert ExitStatus.name() == "shell"
    assert TestRunner.adapter("pytest") == ExitStatus
    assert TestRunner.adapter("vitest") == SymphonyElixir.TestRunner.Vitest

    assert ExitStatus.read_results(%{exit_status: 0, runner: "apt test", output: "ok\n"}) ==
             {:ok, {%{passed: 1, failed: 0, skipped: 0, excluded: 0}, [], nil}}

    assert {:ok, {%{passed: 0, failed: 1, skipped: 0, excluded: 0}, [failure], nil}} =
             ExitStatus.read_results(%{exit_status: 2, runner: "apt test", output: "retrying\n\nFAIL: gave up\n"})

    assert %{test: "apt test", location: nil, lines: lines} = failure

    assert lines == ["retrying", "FAIL: gave up"]
  end
end
