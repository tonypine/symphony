# Report: symphony

Projects listed (2 of 2 facts projects; 0 left as plain libraries):
- symphony_elixir (.): backend [api, worker] + cli; format, lint, types, 3 test runners.
- SymphonyBar (macos): macos frontend, host macos, xcode 26.6; swift build, swift test, shell and python tests; format/lint set to [] so root Elixir checks are not inherited.

Unsure of:
- backend roles [api, worker] and the product split (release vs escript) are inferred from mix.exs and Makefile; no port stated, none given.
- `mix cover.changed {files}` as the test run, from AGENTS.md; CI itself runs `mix test --cover --partitions 4`.
- Shell test glob (scripts/ci/*-test.sh etc.) from CI step names; some need apt/macOS and may not run everywhere.
- `wider` for cover.changed --all left out: AGENTS.md names areas in words only, no paths.
- Dialyzer is unmapped because AGENTS.md forbids running it locally.

CI that looks mistaken or odd:
- backend-ci `dialyzer` job reads `steps.toolchain.outputs.key` but the "Read the Erlang, Elixir and Dialyzer versions" step has no `id: toolchain` in the facts, so the PLT cache key may be empty.
- coverage-report has `if: null` and runs even when `changes` says code is false.

Unclassified entries:
- .agents/skills, .codex, docs/design: unmapped (no checks found).
- macos/Resources, priv/qa_driver, scripts/*: unmapped; covered only by their own tests or CI scripts.
- macos/Tests: mapped under SymphonyBar tests (shell and python).
- test/support: python tests mapped (support-test); swift helpers unmapped.

Facts that look wrong:
- Facts list the whole `workflow_call` input set under every macos-checks job; fine, but job names show as "macos checks (x)" where the PR check names are likely "checks / macos checks (x)".
- Release gate is a reusable-workflow call (`uses`), so it has no steps in the facts.

CI not covered by the manifest: dialyzer, coverage report merge, escript build and smoke, release launcher boot, Seatbelt, AppKit probe, SRT profile, macOS app build/e2e/installer, gallery check, sandboxed Swift build, pr_body.check, protected_paths.check, flaky sweep, release. All in `unmapped` and `ci`.

Schema gaps: no place for CI path-trigger lists beyond a string; no way to say a check needs `bubblewrap socat` (apt tools) or a self-hosted runner; no `when` for macos groups computed by scripts/ci/mac-check-groups.sh.
