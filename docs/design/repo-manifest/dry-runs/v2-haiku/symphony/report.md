# Repo manifest dry run: symphony (v2-haiku)

## Projects
- symphony (.): Elixir/Mix app. format, lint, compile, dialyzer, mix test, seatbelt tests, support helpers, shell tests.
- macos (macos/): Swift package SymphonyBar. build (make build), swift test, update-helper shell test.

## Unsure
- Workspace host is macos (the Swift project needs it), but the Elixir CI jobs run on ubuntu-latest. The Elixir checks are mapped onto the macOS workspace as-is. Verify.
- tests "mix test" runs the whole suite (about 500 files, slow). Changed-only option is action cover-changed, but its coverage gate has no place. Decide.
- No app environment: no compose file or dev script brings the app up. Left out.
- No Swift formatter or linter in the repo: macos has no format or lint box.
- lint is "mix lint" (an alias) and dialyzer has no tool name: both tool "other".
- Agent sandbox Swift flags (--disable-sandbox --build-system native, from AGENTS.md/CLAUDE.md) not used; plain "swift test" written.
- cost "fast" for mix compile and mix format is assumed, not measured.
- Mixed CI jobs: "release launcher" (test plus boot) and "coverage" (test plus gate) take one box each; the rest is in unmapped.

## CI that looks mistaken
- sandbox-profile-check installs @anthropic-ai/sandbox-runtime@latest: unpinned, so an upstream release can turn it red with no repo change.
- backend-ci and macos-ci skip code jobs when only .symphony/architecture.md changed; the manifest trigger is "always" and cannot express it.

## CI the manifest does not cover
- 18 ci entries, 16 unmapped entries. Unmapped includes app-running and desktop-lock steps, the coverage gate, dependency audit, release boot test, flaky sweep, and release publish.
- Three repo files no CI job or Makefile target runs: scripts/ci/sweep-failures-test.sh, macos/Tests/home-drag-test.py, macos/Tests/qa-drag-test.py.

## Anything the schema has no place for
- Swift agent-sandbox flags and the sandbox-exec profile.
- Coverage gate across partitions against main's saved baseline (mix coverage.report).
- Runner labels: self-hosted tahoe VM (ci-macos) and the desktop lock that wraps steps.
- Trigger logic: scripts/ci/mac-check-groups.sh groups, the release-gate fallback to all groups when main is red, and the architecture-map skip. trigger is free text, not globs.
- Test partitions (mix test --partitions 4).
- More than one box per CI job.
- Install of a moving package (npm @latest) in the sandbox-profile check.
- Secrets: none mapped. Release signing identity not mapped.
