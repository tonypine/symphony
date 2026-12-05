# Repo manifest report: symphony

## Projects
- `symphony-elixir` (`.`): Mix project (mix.exs, mix.lock, mise.toml erlang 28 / elixir 1.19.5-otp-28); format, credo, specs/audit/ui-coverage/hex.audit lint, compile, `mix cover.changed` tests, Python helper tests, CI script tests.
- `symphony-bar` (`macos`): Swift package (Package.swift, tools 6.2, macOS 26, Xcode 26.6 from .xcode-version); swift build, gallery build, XCTest, update-helper test. No Swift format or lint config exists.

## Unsure
- Workspace host is `macos` for the Swift package, but backend CI runs on Ubuntu: the Linux-only `:bwrap` ExUnit tests never run in the workspace, and macOS-only tags (`:seatbelt`, `:flock`, ...) depend on what the sandbox allows (test_helper.exs excludes by probe).
- Credo: the repo calls `mix credo --strict <files>`; I added `--format oneline` so the output matches `credo-oneline`. Drop it and use `lines` if that flag is unwanted.
- `mix compile --warnings-as-errors` marked `fast` (incremental, ~2 s warm per .githooks/pre-push), though a cold workspace takes ~35 s.
- `specs.check`, `audit.run_store`, `settings.ui_coverage`: whole-project, marked slow. `specs.check --paths` takes paths but one flag per path, which `{files}` cannot express.
- Swift tests: how `{test_names}` joins several names is not defined; I wrote `--filter {test_names}` (one regex filter, so names joined by `|` would work; Symphony's own adapter repeats `--filter`). The `--parallel --xunit-output` flags come from lib/symphony_elixir/test_runner/swift_package.ex, not from CI.
- Swift in the sandbox: AGENTS.md gives `--disable-sandbox --build-system native`; CI also sets `TMPDIR` and `SWIFTPM_MODULECACHE_OVERRIDE` under the scratch path, which may be needed too.
- `install` includes `MIX_ENV=test mix deps.compile` from WORKFLOW.md after_create; its stated reason (`lazy_html` NIF download) is stale: lazy_html is no longer in mix.lock.
- `environments.app`: `scripts/qa-server-start.sh` ends in `exec` and stays in the foreground, so `start` does not return; it needs `SYMPHONY_VERIFICATION_PORT` (I fixed 8090 from the script's example). No stop step in the repo.
- `settings.ui_coverage` `when` names a file under `macos/`, which belongs to the other project; unclear if `when` may cross projects.

## In CI, not covered by a box
- Dialyzer (AGENTS.md: CI only), whole-suite 4-partition coverage + baseline report, escript build/smoke/previous-release config check.
- Seatbelt tests (sandbox-ci), SRT profile (unpinned npm install), AppKit dialog probe, QA driver tests, Mac app build/bundle/smoke, update e2e, install script test, QA signing identity test.
- Release gate (release.yml) runs on push to main only, not on PRs; flaky-test-sweep is manual.
- PR checks with `box: none`: changes jobs, backend-ci and macos-ci summary gates, pr-description-check, protected-paths-check.

## Schema gaps
- No `when` on tests: script tests (launcher_test.sh, update-helper-test.sh, build-store-test.sh) only run when the test file changes, not when the script they test changes (e.g. rel/overlays/bin/symphony-app, scripts/ci/build-store.sh). CI path-groups this in scripts/ci/mac-check-groups.sh.
- No `related` with a test-file argument: `mix cover.changed` finds a module's tests itself (and takes `--file lib/x.ex`), but `{sources}` can't fill a repeated flag.
- Tests whose run takes no files (Python `unittest discover`) have no way to say "runs everything".
- No place for per-host test tags (Linux-only vs macOS-only ExUnit tags), for toolchain installs (`mise trust && mise install`), or for a dev-server `start` that runs in the foreground.
- CI checks in `unmapped` have no box, so the `ci` entries for them leave `box` out; the schema has no "unmapped" value for that.
