# Report: symphony manifest (dry run v3-sonnet)

## Projects (2)
- symphony_elixir (.): Elixir 1.19 / OTP 28 service; backend [api, worker, scheduled] + escript cli. Linux.
- SymphonyBar (macos): Swift package, Symphony.app (frontend macos) + SymphonyBarCore/UI libraries. macOS, Xcode 26.6.

## Unsure
- Roles of the backend: guessed from README/mix.exs (HTTP control API, polling, report scheduler). No port stated, so none given.
- Elixir tests run through `mix cover.changed` (AGENTS.md says so), not `mix test` as CI does (`mix test --cover --partitions 4`). I could not run it to see its file handling.
- `wider` lists only the orchestrator, dispatch/ and pauses/ paths; AGENTS.md also names run store and ticket record without paths.
- App environment: port 8090 and the /api/v1/state URL come from a comment in scripts/qa-server-start.sh, not from a compose file.
- `swift test {test_names:--filter %}`: not verified that suite names derive from test files here.
- Python and shell test runners are my grouping of scripts the Makefile and workflows call.
- No Swift or Elixir-only lint beyond credo; no SwiftLint/SwiftFormat config exists.
- CI oddity: macos-ci runs only the Mac groups the changed paths select (mac-check-groups.sh), so a PR may skip Mac checks until the release gate on main.

## CI not covered by a box (all in `unmapped` + `ci`)
- Release smoke test, previous-release config load, launcher boot, install script test.
- Mac e2e update/restart/rollback, QA driver tests (need app or desktop).
- sandbox-ci (seatbelt), macos-dialog-check (appkit), sandbox-profile-check (srt): tag-excluded tests in separate workflows.
- pr-description-check, protected-paths-check, flaky-test-sweep (scheduled), release.
- backend-ci's apt install of bubblewrap and socat plus the AppArmor sysctl (tests tagged :bwrap): not a workspace step; Linux-only and needs sudo.

## Anything the schema has no place for
- Several test tags (:seatbelt, :bwrap, :appkit_dialog, :srt_profile) are excluded by default and run through `--only TAG`; the runner has no way to say "also run this tagged subset".
- `mix.exs` ignore_modules (modules excluded from the 100% coverage rule) cannot be expressed.
- Changed-path groups that choose which Mac checks run (scripts/ci/mac-check-groups.sh) cannot be expressed as per-check triggers.
- System packages (bubblewrap, socat) and sudo sysctl for the Linux sandbox tests.
- Per-step desktop lock (scripts/ci/desktop-lock.sh) for steps that use the screen.
- Self-hosted runner labels ([self-hosted, macOS, tahoe]) for CI jobs.
