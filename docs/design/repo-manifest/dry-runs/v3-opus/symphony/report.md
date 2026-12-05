# Repo manifest report: symphony

## Projects
- `symphony_elixir` (`.`, linux): Mix project (mise.toml erlang 28, elixir 1.19.5-otp-28); mix format, credo, specs.check, run-store audit, settings UI coverage, hex.audit, compile, `mix cover.changed`, Python helper tests, escript smoke, release-launcher and CI script tests. Produces the `symphony` server (api, worker, scheduled) and the `symphony` escript.
- `SymphonyBar` (`macos`, macos, xcode 26.6): Swift package; swift build, gallery build + `--check`, XCTest, update-helper test. Produces the Symphony Mac app and the SymphonyGallery tool. No Swift format or lint config exists.

## Unsure, and CI that looks mistaken
- WORKFLOW.md after_create's `MIX_ENV=test mix deps.compile` gives a reason (lazy_html's NIF download) that is stale: lazy_html is not in mix.lock. Kept in install as the repository runs it.
- macos/Tests/window-tests.json says each `run` is "the line the Mac CI build runs", but CI's driver group runs only qa-appearance, qa-scroll and qa-key; qa-drag-test.py and home-drag-test.py are not run by any workflow.
- sandbox-ci.yml triggers on scripts/qa-dashboard-*.sh, the legacy web dashboard's scripts; still present, so kept.
- `wider` paths are AGENTS.md's list taken literally; dispatch_loop.ex and dispatch_state.ex (beside dispatch/) left out, as AGENTS.md does not name them.
- `specs.check` uses its repeatable `--paths` for the changed files; the repository itself runs it on all of lib/.
- `mix audit.run_store` and `settings.ui_coverage` read the whole project: marked slow though they take seconds.
- Swift: `--filter {test_names/|}` relies on swift test's regex filter; CI runs plain `swift test`, AGENTS.md adds `--disable-sandbox --build-system native`. CI's sandbox step also sets TMPDIR, SWIFTPM_MODULECACHE_OVERRIDE and DIRHELPER_USER_DIR_SUFFIX, which an agent sandbox may need too.
- ExUnit host tags: `:bwrap` and `:flock` only run on Linux with bwrap/socat/flock installed (CI apt-installs them); `:seatbelt`, `:unix_socket`, `:process_table`, `:setpriority` are excluded by probe inside a sandbox. The manifest cannot say which host runs which tags.
- python3 for the helper tests is not pinned anywhere (CI uses the runner's).
- App: `qa-server-start.sh` ends in `exec` (foreground) and needs SYMPHONY_VERIFICATION_PORT; 8090 is the script's own by-hand example. Host macos since the script and WORKFLOW.md place it on the QA VM; the server itself would run on Linux. No stop step.
- Mac check triggers are summarised: the full path groups live in scripts/ci/mac-check-groups.sh, and every group runs when main's release gate is red.

## In CI, not covered by a box
- Dialyzer (CI only per AGENTS.md), whole-suite 4-partition coverage and baseline report, previous-release config load (needs origin).
- Seatbelt tests, SRT profile (unpinned npm), AppKit dialog probe, QA driver tests, sandbox-exec wrapper, Mac app build/bundle/release smoke, update e2e, install script (and its shellcheck), QA signing identity test.
- Not PR checks: release.yml (push to main and tags; runs every Mac group as the release gate), flaky-test-sweep.yml (manual; its report test is mapped), weekly schedules of srt profile and dialog check.
- `box: none`: changes jobs, backend-ci and macos-ci gates, pr-description-check, protected-paths-check.

## Anything the schema has no place for
- Per-host ExUnit tags (Linux-only `:bwrap`/`:flock`, opt-in `--only` tags) inside one runner.
- A trigger that depends on another workflow's state (macos-ci runs every group while main's release gate is red).
- The push gate contract (WORKFLOW.md push_check: `.githooks/pre-push --head` writes tmp/push-check, which Symphony reads).
- Fixed test pairings beyond `when`: mix.exs `cover_changed.covering_tests` (schema.ex and prompt_builder.ex always add named test files); cover.changed reads it itself, so nothing is lost.
