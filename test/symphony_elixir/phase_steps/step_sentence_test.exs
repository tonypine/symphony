defmodule SymphonyElixir.PhaseSteps.StepSentenceTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.PhaseSteps.StepSentence

  defp failure(location, extra \\ %{}), do: Map.merge(%{test: "test #{location}", location: location, lines: []}, extra)
  defp error(reason, lines \\ [], ended \\ :failed), do: %{runner: "exunit", reason: reason, lines: lines, ended: ended}

  test "failing tests read as how many failed and where, never as the last line printed" do
    assert StepSentence.tests(%{failures: [failure("test/a_test.exs:4")], errors: []}) == "1 test failed: test/a_test.exs:4"

    assert StepSentence.tests(%{failures: [failure("test/a_test.exs:4"), failure("test/a_test.exs:9"), failure(nil)], errors: []}) ==
             "3 tests failed: test/a_test.exs:4 and 2 more"

    assert StepSentence.tests(%{failures: [failure(nil), failure(nil)], errors: []}) == "2 tests failed: test"
  end

  test "tests that failed beside a process killed for memory say so" do
    killed = "stopped for memory" |> error() |> Map.put(:stopped_for_memory, true)
    assert StepSentence.tests(%{failures: [failure("test/a_test.exs:4")], errors: [error("not reached"), killed]}) == "1 test failed: test/a_test.exs:4; exunit: stopped for memory"
    assert StepSentence.tests(%{failures: [], errors: [killed]}) == "exunit: stopped for memory"
  end

  test "SY-17: a test that failed beside the others and passed alone says so" do
    unsteady = failure("test/linear/audit_test.exs:416", %{unsteady: true})

    assert StepSentence.tests(%{failures: [unsteady], errors: []}) ==
             "1 test failed: test/linear/audit_test.exs:416, passed when run alone"

    assert StepSentence.tests(%{failures: [unsteady, failure("test/b_test.exs:1")], errors: []}) == "2 tests failed: test/linear/audit_test.exs:416 and 1 more"
  end

  test "a failure whose place other tests share is told by its title, and a passed tier names its flaky tests" do
    stories = for theme <- ["dark", "light"], do: failure("a11y/story.ts:3", %{test: "[desktop] › a11y/stories.spec.ts › button in #{theme}", place_shared: true})
    assert StepSentence.tests(%{failures: stories, errors: []}) == "2 tests failed: [desktop] › a11y/stories.spec.ts › button in dark and 1 more"

    outcome = %{counts: %{passed: 3}, notes: [], not_built_here: [], maybe_not_built: [], flaky: stories}

    assert StepSentence.tests_passed(outcome) ==
             "2 flaky tests failed, then passed when the runner ran it again: [desktop] › a11y/stories.spec.ts › button in dark and 1 more"
  end

  test "a coverage gap names its module and percentage; a runner error says what it says" do
    gap = error("every test passed, and the runner's coverage check of what changed failed (exit status 1)", ["cover.changed: SymphonyElixir.MainWorkflows 99.58%, uncovered: lib/x.ex:3"])
    assert StepSentence.tests(%{failures: [], errors: [gap]}) == "MainWorkflows is below 100% coverage (99.58%)"

    two = error("coverage", ["cover.changed: A.B 99.00%, uncovered: x", "cover.changed: A.C 98.00%, uncovered: y", "cover.changed: A.D 97.00%, uncovered: z"])
    assert StepSentence.tests(%{failures: [], errors: [two]}) == "B and 2 more modules are below 100% coverage"

    assert StepSentence.tests(%{failures: [], errors: [error("the tests did not run (exit status 1)", [], :no_result)]}) ==
             "exunit: the tests did not run (exit status 1)"

    assert StepSentence.tests(%{failures: [], errors: []}) == nil
  end

  test "a runner that goes by its whole command has it cut, so why it failed is kept; a check not started says why" do
    long = %{error("`&&` in this `run` would be passed to `pnpm`") | runner: String.duplicate("a", 400)}
    assert StepSentence.tests(%{failures: [], errors: [long]}) == String.duplicate("a", 79) <> "…: `&&` in this `run` would be passed to `pnpm`"

    finding = %{file: nil, line: nil, message: "`|` in this `check` would be passed", check: "eslint", not_started: true}
    assert StepSentence.checks([%{box: :lint, findings: [finding], unrun: []}]) == "Eslint: `|` in this `check` would be passed"
  end

  test "static checks read box by box" do
    finding = fn file, check -> %{file: file, line: nil, message: "m", check: check} end

    outcomes = [
      %{box: :format, findings: [finding.("lib/a.ex", "mix format"), finding.("lib/b.ex", "mix format"), finding.("lib/b.ex", "mix format")], unrun: []},
      %{box: :lint, findings: [finding.("lib/x.ex", "credo"), finding.("lib/x.ex", "credo")], unrun: []},
      %{box: :types, findings: [finding.("lib/a.ex", "dialyzer"), finding.("lib/b.ex", "dialyzer")], unrun: []},
      %{box: :generated, findings: [finding.("api.json", "gen")], unrun: []},
      %{box: :lint, findings: [], unrun: []}
    ]

    assert StepSentence.checks(outcomes) ==
             "2 files not formatted: lib/a.ex, lib/b.ex; 2 credo issues in lib/x.ex; 2 type warnings in lib/a.ex, lib/b.ex; 1 generated file out of date: api.json"

    many = for name <- ~w(a b c d e), do: finding.("#{name}.ts", "fmt")
    assert StepSentence.checks([%{box: :format, findings: many, unrun: []}]) == "5 files not formatted: a.ts, b.ts, c.ts and 2 more"
    assert StepSentence.checks([%{box: :lint, findings: many, unrun: []}]) == "5 fmt issues in a.ts, b.ts, c.ts and 2 more"

    assert StepSentence.checks([%{box: :lint, findings: [%{file: nil, line: nil, message: "m"}], unrun: []}]) == "1 lint issue"
    assert StepSentence.checks([%{box: :lint, findings: [], unrun: [%{check: "gofmt", reason: "not installed on this host"}]}]) == "gofmt did not run: not installed on this host"
    assert StepSentence.checks([%{box: :lint, findings: [], unrun: []}]) == nil

    # A command that failed and printed nothing says so, whatever its box finds.
    silent = %{check: "tsc", file: nil, line: nil, message: "`tsc` ended with status 2 and printed nothing", silent: true}
    assert StepSentence.checks([%{box: :types, findings: [silent], unrun: []}]) == "`tsc` ended with status 2 and printed nothing"
    warning = %{check: "tsc", file: "a.ts", line: 1, message: "m"}
    assert StepSentence.checks([%{box: :types, findings: [warning, silent], unrun: []}]) == "1 type warning in a.ts; `tsc` ended with status 2 and printed nothing"

    unread = %{check: "biome", file: nil, line: nil, message: "ended with status 1, ...", unread: 1}
    assert StepSentence.checks([%{box: :format, findings: [unread], unrun: []}]) == "`biome` ended with status 1 and named no finding Symphony can read"
    assert StepSentence.checks([%{box: :format, findings: [finding.(nil, "fmt")], unrun: []}]) == "Fmt: m"
  end

  test "a file the formatter cannot read is said apart from the ones not formatted" do
    unreadable = fn file, line -> %{check: "fmt", file: file, line: line, message: "Expected a semicolon", unreadable: true} end
    unformatted = %{check: "fmt", file: "a.ts", line: nil, message: "not formatted"}

    assert StepSentence.checks([%{box: :format, findings: [unformatted, unreadable.("b.ts", 3)], unrun: []}]) ==
             "1 file not formatted: a.ts; the formatter could not read b.ts:3: Expected a semicolon"

    assert StepSentence.checks([%{box: :format, findings: [unreadable.("b.ts", nil), unreadable.("c.ts", 1)], unrun: []}]) ==
             "The formatter could not read b.ts: Expected a semicolon (and 1 more file)"
  end

  test "findings a tool counted and did not print are in the count, and never given a file" do
    printed = fn file -> %{check: "biome", file: file, line: 1, message: "m"} end
    not_printed = %{check: "biome", file: nil, line: nil, message: "Biome counted 3 more and did not print them", not_printed: 3}
    said = fn box, findings -> StepSentence.checks([%{box: box, findings: findings ++ [not_printed], unrun: []}]) end

    assert said.(:format, Enum.map(~w(a.ts b.ts), printed)) == "5 files not formatted: a.ts, b.ts and 3 more"
    assert said.(:lint, Enum.map(~w(a.ts b.ts), printed)) == "5 biome issues, the first 2 in a.ts, b.ts"
    assert said.(:types, [printed.("a.ts")]) == "4 type warnings, the first 1 in a.ts"
    # Two of one file: a finding not printed need not be another file.
    assert said.(:format, Enum.map(~w(a.ts a.ts), printed)) == "At least 1 file not formatted: a.ts; 3 findings counted by the tool and not named"
    assert said.(:format, []) == "3 findings counted by the tool and not named"
  end

  test "the fixes of a step are said by file, committed or left" do
    assert StepSentence.fixed([], []) == nil
    assert StepSentence.fixed(["a.ts"], []) == "Applied the repository's fixes to 1 file and committed: a.ts"
    assert StepSentence.fixed([], ["b.ts"]) == "Applied the repository's fixes to 1 file not committed yet, left to commit: b.ts"

    assert StepSentence.fixed(["a.ts"], ["b.ts"]) ==
             "Applied the repository's fixes to 1 file and committed: a.ts; and to 1 file not committed yet, left to commit: b.ts"

    assert StepSentence.fixes_written(["a.ts"]) == "Applied the repository's fixes to 1 file, which Symphony commits next: a.ts"
    assert StepSentence.fixes_not_committed(["a.ts", "b.ts"]) == "Applied the repository's fixes to 2 files, and could not commit: a.ts, b.ts"
  end

  test "a passed test tier says what it did not run, and nothing when it ran what it was given" do
    ran = fn attrs -> StepSentence.tests_passed(Map.merge(%{counts: %{passed: 2}, notes: [], not_built_here: [], maybe_not_built: []}, attrs)) end

    assert ran.(%{}) == nil
    assert ran.(%{counts: %{passed: 0}}) == "Passed, every test was skipped"
    assert ran.(%{counts: nil, notes: [:no_tests]}) == "Passed, no tests to run"
    assert ran.(%{counts: nil, notes: [:no_tests, :no_results]}) == "No test results read"
    assert ran.(%{not_built_here: ["a_windows_test.go", "b_windows_test.go"]}) == "Not run on this host: a_windows_test.go, b_windows_test.go"
    assert ran.(%{maybe_not_built: ["int_test.go"]}) == "Not counted as run, behind a build condition: int_test.go"
    assert ran.(%{counts: nil, notes: [:no_tests], not_built_here: ["a"]}) == "Passed, no tests to run. Not run on this host: a"
  end
end
