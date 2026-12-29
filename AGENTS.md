# Symphony

This repository contains the Elixir agent orchestration service that polls Linear, creates per-issue workspaces, and runs coding-agent harnesses in them: claude first, with codex and opencode supported.

## Environment

- Elixir: `1.19.x` (OTP 28) via `mise`.
- Install deps: `mix setup`.
- Local pre-push checks: format, compile with warnings as errors, lint, and the tests and
  coverage of what changed, in one command (see below).
- CI gate: `make all` (format check, lint, full test suite with 100% coverage, Dialyzer).


## Codebase-Specific Conventions

- Runtime config is loaded from `WORKFLOW.md` front matter via `SymphonyElixir.Workflow` and `SymphonyElixir.Config`.
- Keep the implementation aligned with [`SPEC.md`](SPEC.md) where practical.
  - The implementation may be a superset of the spec.
  - The implementation must not conflict with the spec.
  - If implementation changes meaningfully alter the intended behavior, update the spec in the same
    change where practical so the spec stays current.
- Prefer adding config access through `SymphonyElixir.Config` instead of ad-hoc env reads.
- Workspace safety is critical:
  - Never run an agent turn's cwd in source repo.
  - Workspaces must stay under configured workspace root.
- Orchestrator behavior is stateful and concurrency-sensitive; preserve retry, reconciliation, and cleanup semantics.
- Follow `docs/logging.md` for logging conventions and required issue/session context fields.

## Tests and Validation

Inside a Symphony run, tests run as the run's instructions say (the tool that runs the tests and
the step list; the instructions name each tool exactly as you call it); the commands below are for
working outside a run.

Split checks by cost. Cheap checks run locally before every push; the full test suite, the
coverage report and Dialyzer run in CI, which is the gate.

```bash
mix format --check-formatted
mix compile --warnings-as-errors
mix specs.check
mix credo --strict <changed files>
mix cover.changed
```

CI fails a push when any module is below 100% line coverage, so check the modules you changed
before pushing: `mix cover.changed` runs the changed test files and the tests for the `lib/`
modules changed since `origin/main` once, in several processes at once, and fails when a test
fails or, naming the uncovered lines, when one of the modules it checks is below 100%. It is the test run
and the coverage run in one: don't run `mix test` on the same files before it. It skips `mix.exs`'s `ignore_modules`, as CI does. It picks the changed test files, the
`test/<path>_test.exs` of each changed `lib/<path>.ex` and the test files that name a changed
module. When the branch edits or deletes a test file, it also checks every module that file names (a
deleted one, at the merge-base), since the file may have been their only coverage: the modules it
checks are the ones CI's coverage report fails the change on. When the tests that cover a
module don't name it, map its `lib/` file to them in `mix.exs`'s `cover_changed` `covering_tests`:
they then run whenever the file changes or one of its modules is checked, here and in a run's Changed tests step
(`mix cover.changed <test files>` checks them once by hand). It cover-compiles only the modules it checks, so it costs no more
than the same `mix test`. A test that failed runs first, alone, on the next run.

Do not run `make all`, `make check`, `make coverage`, the full `mix test`, `mix test --stale` (it
runs the whole suite in a fresh workspace) or Dialyzer locally;
`make all` is an optional extra for changes to shared infrastructure (config schema, orchestrator
core). A coverage gap CI reports is fixed like any other red check.

When a change touches code many tests depend on (the orchestrator, `dispatch/`, the run store,
the ticket record, `pauses/`), run `mix cover.changed --all` in place of `mix cover.changed`: one
pass runs every Elixir test, in 8 processes at once, and checks the changed modules' coverage from
it, so no test runs twice. Without the coverage check, every Elixir test runs with
`scripts/test-parts.sh`, not `mix test`:
it runs the test files in 8 processes at once (under 2 minutes, against about 9 for one
`mix test`), runs the tests that failed last time first and stops there while one still fails,
runs a failed test once more alone before it counts, and prints only the failures and one summary
line. The test of another module that breaks is then seen before the push, not one CI run at a
time.

In the Claude sandbox, build and test the Swift package (`macos/`) with
`swift build --disable-sandbox --build-system native` and
`swift test --disable-sandbox --build-system native`. `--disable-sandbox` skips SwiftPM's own
`sandbox-exec`, which can't nest inside the agent sandbox; `--build-system native` keeps `TMPDIR` for
the link step. Plain `swiftc` needs `-module-cache-path <workspace dir>`.

To profile slow validation work before optimizing tests, use:

```bash
make test-profile
make coverage-profile
make dialyzer-profile
```

## Required Rules

- Public functions (`def`) in `lib/` must have an adjacent `@spec`.
- `defp` specs are optional.
- `@impl` callback implementations are exempt from local `@spec` requirement.
- Keep changes narrowly scoped; avoid unrelated refactors.
- Follow existing module/style patterns in `lib/symphony_elixir/*`.

Validation command:

```bash
mix specs.check
```

## PR Requirements

- PR body must follow `.github/pull_request_template.md`. There is no test plan
  section; validation evidence lives on the ticket's record.
- `## References` (required, bullets): only links that exist: Ticket, design
  decision thread, design review, Loom. Drop a line rather than write "n/a".
- `## This PR` (required): short, behaviour in plain words. Open with
  `Nothing changes on screen.` when nothing user-visible changes. Use a list only
  when the PR adds more than one distinct piece.
- `### Important facts` (optional subsection of `## This PR`, bullets) is a closed
  list. Use it only for: a new feature flag and its default; another flag or
  setting that must also be on; a migration or backfill; a new dependency; a new
  environment variable. Risks, caveats, design rationale and follow-ups do not go
  there.
- `## Stack` (optional): what all the parts of a stack deliver together, written
  once and repeated verbatim on every PR in the stack. Omit it when the PR stands
  alone. It is not a list of PRs; don't describe or number the parts.
- Validate PR body locally when needed:

```bash
mix pr_body.check --file /path/to/pr_body.md
```

## Docs Update Policy

If behavior/config changes, update docs in the same PR:

- `README.md` for project concept, goals, and run instructions.
- `WORKFLOW.md` for workflow/config contract changes (front matter: hooks, push check, `playbook`
  settings). It is agent-protected.
- `.symphony/architecture.md` for changes to what the software is made of: a piece added, removed
  or no longer used, or a main flow that goes another way. One line per piece (yes, no or unused,
  what it is here, where to start reading). The Conductor reads it at every turn, since it cannot
  read the code.
- `.symphony/instructions/NNN-name.md` for changes to the agent instructions themselves. Agents
  may edit these; `symphony workflow preview` shows them assembled into the prompt.
