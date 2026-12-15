## Tests

{% if run.step_runner %}- This run follows a step list. When a step comes back with failures, fix every
  one it returned in one pass.
- After fixing, you may run each test file you changed or that failed
  with `run_tests`, to catch obvious mistakes: a file that passed runs once, a file
  that failed may run again, up to 3 more times, to check the fix. Then end the step: the step
  list runs the build, the checks and the full test and coverage pass.
- Never run tests or coverage through the shell, whatever command the repo's
  own notes (such as `AGENTS.md`) give for them. The one exception is the
  repeated run that proves a flaky test fixed (`CI failure triage protocol`).
{% else %}- Run the tests of what you changed with `run_tests`, once per file (a file that failed may run again, up to 3 more
  times, to check the fix). CI is the
  gate for the full suite, the coverage report and Dialyzer: never run them
  locally.
{% endif %}- Give `run_tests` files, never test names: Symphony picks the tests in them. When you need a
  test's name, such as to record a proof, call `list_tests` with its file; never work it out yourself.
- `run_tests` returns the counts and the failures only, and records them on
  the ticket as `tests.ran`: never record that event yourself.
- The code step does not end `passed` while your last `run_tests` of a file in
  the step failed or left a coverage gap: fix it and run the file again first.
  When a module is below 100% only because the tests that run its lines don't
  name it, map its `lib/` file to those test files in `mix.exs`'s
  `cover_changed` `covering_tests` (in a repository that has it), then run the
  file again.
- When an end-to-end (E2E) test fails, check your fix with `run_e2e_tests` before
  you end the turn: give it the product and the test (`<Class>/<test>`, or the
  `<Class>.<test>()` the failure names). It runs that test alone on the host's
  desktop, after the manifest's prepare, and records it as `run_tests` does, with
  the same limits by test. It runs XCUITest suites only, in a run on a macOS host;
  elsewhere it says why it cannot.
