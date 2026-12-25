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

  test "static checks read box by box" do
    finding = fn file, check -> %{file: file, line: nil, message: "m", check: check} end

    outcomes = [
      %{box: :format, findings: [finding.("lib/a.ex", "mix format"), finding.("lib/b.ex", "mix format"), finding.("lib/b.ex", "mix format")], unrun: []},
      %{box: :lint, findings: [finding.("lib/x.ex", "credo"), finding.("lib/x.ex", "credo")], unrun: []},
      %{box: :types, findings: [finding.("lib/a.ex", "dialyzer"), finding.("lib/b.ex", "dialyzer")], unrun: []},
      %{box: :generated, findings: [finding.(nil, "gen")], unrun: []},
      %{box: :lint, findings: [], unrun: []}
    ]

    assert StepSentence.checks(outcomes) ==
             "2 files not formatted; 2 credo issues in lib/x.ex; 2 type warnings; 1 generated file out of date"

    assert StepSentence.checks([%{box: :lint, findings: [%{file: nil, line: nil, message: "m"}], unrun: []}]) == "1 lint issue"
    assert StepSentence.checks([%{box: :lint, findings: [], unrun: [%{check: "gofmt", reason: "not installed on this host"}]}]) == "gofmt did not run: not installed on this host"
    assert StepSentence.checks([%{box: :lint, findings: [], unrun: []}]) == nil

    # A command that failed and printed nothing says so, whatever its box finds.
    silent = %{check: "tsc", file: nil, line: nil, message: "`tsc` ended with status 2 and printed nothing", silent: true}
    assert StepSentence.checks([%{box: :types, findings: [silent], unrun: []}]) == "`tsc` ended with status 2 and printed nothing"
    warning = %{check: "tsc", file: "a.ts", line: 1, message: "m"}
    assert StepSentence.checks([%{box: :types, findings: [warning, silent], unrun: []}]) == "1 type warning in a.ts; `tsc` ended with status 2 and printed nothing"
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
