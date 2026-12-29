## Tests

{% if run.step_runner %}- This run follows a step list. When a step comes back with failures, fix every
  one it returned in one pass.
- While you work, run the tests of what you change with `{{ "run_tests" | tool_name }}`: whole files, or
  single tests by name where the file's runner can pick them (one Symphony has no reader for, such as a shell
  script, runs the whole file, and the tool says so). A Playwright test runs by its title, in every project and
  describe that has it, or alone by the `name` a failure gave (`[desktop] › states › opens`): after a failure,
  give back the failures' `file` and `name` while you fix them. They run again whenever something changed since their last run.
  Before you end the step, run each test file you changed or that failed, whole. The step
  list then runs the build, the checks and {% if run.kind == "ci_fix" %}the tests: what failed on GitHub, or the related tests of
  the files that conflicted, and the test files the branch changes. CI runs the rest on the pushed head{% elsif run.kind == "rework" %}the tests: those that failed last and the test files
  the branch changes. CI runs the rest on the pushed head{% else %}the full test and coverage pass{% endif %}.
- To try an idea or prove that a test fails, write a throwaway test file or break the
  code, run it with `{{ "run_tests" | tool_name }}`, and undo it before you end the step.
- Never run tests or coverage through the shell, whatever command the repo's
  own notes (such as `AGENTS.md`) give for them: your shell refuses test commands. To prove
  a flaky test fixed, give `{{ "run_tests" | tool_name }}` that test and `repeat: 50`.
{% else %}- Run the tests of what you changed with `{{ "run_tests" | tool_name }}`, and again after each change. CI is the
  gate for the full suite, the coverage report and Dialyzer: never run them
  locally.
{% endif %}- When you need a test's name, to run it alone or to record a proof, call `{{ "list_tests" | tool_name }}` with its
  file; never work it out yourself. A test that passes alone is not its file's pass.
- For a new kind of test file, which no test runner of the manifest takes, give
  `{{ "run_tests" | tool_name }}` the file and `runner`, how to run it. Once a test passes or fails,
  Symphony writes the runner to `.symphony/manifest.yml`: commit that file with your change.
- `{{ "run_tests" | tool_name }}` returns the counts and the failures, and records them on
  the ticket as `tests.ran`: never record that event yourself. When a test fails, its `whole_output` names
  the file that holds everything the command printed, and a step that comes back names its own the same way.
  Read that file when the lines you were given do not say why; never run the test again only to see more of its output.
- The code step does not end `passed` while your last `{{ "run_tests" | tool_name }}` of a file in
  the step failed or left a coverage gap: fix it and run the file again first.
  When a module is below 100% only because the tests that run its lines don't
  name it, map its `lib/` file to those test files in `mix.exs`'s
  `cover_changed` `covering_tests` (in a repository that has it), then run the
  file again.
- When an end-to-end (E2E) test fails, check your fix with `{{ "run_e2e_tests" | tool_name }}` before
  you end the turn: give it the product and the test (`<Class>/<test>`, or the
  `<Class>.<test>()` the failure names). It runs that test alone on the host's
  desktop, after the manifest's prepare, and records it as `{{ "run_tests" | tool_name }}` does. A
  test that passed runs once per round of the step, and one that failed up to 3 more times. It runs XCUITest suites only, in a run on a macOS host;
  elsewhere it says why it cannot.
- In the app's XCUITest suite (`macos/UITests`), wait with the helpers in `TestSupport.swift`:
  `exists(within:)`, `isGone(within:)` and `waitForValue`. Never call XCUITest's own
  `waitForExistence`, `waitForNonExistence` or `XCTNSPredicateExpectation`: each first looks a
  second later, so every wait costs a second even when the element is already there.
