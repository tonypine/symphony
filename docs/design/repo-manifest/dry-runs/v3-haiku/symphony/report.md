# Repo manifest report: symphony (v3-haiku dry run)

## Projects
- symphony_elixir (path ., linux): Elixir backend, format/lint/types/tests, produces backend `symphony` roles api+worker.
- SymphonyBar (path macos, macos host, xcode 26.6): Swift package, types via make build, SwiftPM and QA-driver tests, produces frontend macos `Symphony`.

## Unsure / looks wrong
- types: Swift uses `make build` (swift build); CI compiles via `make app`. Kept the lighter one; swap if wanted.
- Elixir fast format/credo use {files}; CI runs them on the whole project.
- `mix compile --warnings-as-errors` is only in .githooks/pre-push and AGENTS.md, not CI.
- Elixir tests run `mix test {files}` only: no `related`, so a lib/ change runs no test on the fast path. Left out `wider` because the repo names paths only in prose (AGENTS.md: orchestrator, dispatch/, run store, ticket record, pauses/).
- Product CLI: the `symphony` escript is also the CLI (`symphony check`); listed once as backend.
- LiveView dashboard (lib/symphony_elixir_web) not listed as frontend; repo notes call it legacy.
- app environment left out: `./bin/symphony` needs an operator symphony.yml and tokens; no QA-ready URL in the repo.
- services: none. Ecto is a dep but no database adapter; Mnesia is built into OTP.
- CI looks mistaken: none found. Note `macos-ci` and `backend-ci` skip their checks on map-only changes by design.

## CI not covered by boxes
- coverage report (100% gate over merged partitions): unmapped, no per-change box.
- `mix hex.audit`, the release boot test, the escript smoke test, previous-release config check: unmapped.
- macOS install-script test, e2e update test (box app), appkit_dialog test, flaky sweep, release publish: unmapped or none.
- `mix test --only seatbelt`, `--only srt_profile`: mapped to tests as whole-suite runs, tag filter not expressible.
- macos/Tests/qa-drag-test.py, home-drag-test.py, gallery-portable-test.sh: not run by CI, not mapped.

## Anything the schema has no place for
- Desktop lock: the Mac QA-driver tests and appkit_dialog must hold scripts/ci/desktop-lock.sh; no field for a lock.
- Test tags: `--only seatbelt`, `srt_profile`, `appkit_dialog`, `real_claude` have no way to select a tag.
- Coverage gate: no field for a whole-suite or per-change coverage threshold on a runner.
- `related` needs the runner to find tests itself; ExUnit does not, so no related run is possible.
- Host-only sandbox-exec and Xcode-selection steps: no place for runner-side wrappers.
- `requires` on the project level shows xcode but the schema has no source field for it.
