defmodule SymphonyElixir.TestRunner.ExitStatusTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.TestRunner
  alias SymphonyElixir.TestRunner.ExitStatus

  test "a runner Symphony has no reader for is one test: passed on exit status 0, failed with its first and last lines otherwise" do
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

  test "a long output of a tool Symphony cannot read keeps where it began as well as where it ended" do
    noise = Enum.map_join(1..600, "\n", &"  at step #{&1} of the page's own trace")
    output = "\e[31mRule: color-contrast\e[0m\n\n" <> noise <> "\n1 failed\n"

    finished = %{exit_status: 1, runner: "playwright", output: output}
    assert {:ok, {_counts, [%{lines: lines}], nil}} = ExitStatus.read_results(finished)
    assert hd(lines) == "Rule: color-contrast"
    assert List.last(lines) == "1 failed"
    assert Enum.count(lines, &(&1 =~ ~r/^\[\.\.\. \d+ lines left out \.\.\.\]$/)) == 1
    assert lines |> Enum.join("\n") |> byte_size() <= 8_000
  end
end
