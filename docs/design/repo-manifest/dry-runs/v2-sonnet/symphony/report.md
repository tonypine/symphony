# Manifest report: symphony

Projects (2):
- symphony-elixir (path .): Mix project, Elixir 1.19 / OTP 28 via mise; format, credo, specs, compile, ExUnit + coverage, Python helper tests, shell tests.
- symphony-bar-macos (path macos): Swift package SymphonyBar (macOS 26, Xcode 26.6); build, gallery check, swift test, update-helper shell test. No SwiftLint/SwiftFormat config.

Unsure of:
- `mix cover.changed {files}`: when only lib/ files changed, {files} is empty; I assume the tool then derives tests from git itself (docs/development.md says so). `when` lists lib/** for that.
- Swift commands use the `--disable-sandbox --build-system native` flags from AGENTS.md (agent sandbox); CI runs plain `swift test` with a scratch path.
- `app` environment: taken from scripts/qa-server-start.sh (seeded QA server, port 8090 chosen by me as the doc's example); host linux is a guess, the script is written for the macOS QA VM.
- Cost labels: audit.run_store and settings.ui_coverage are guessed slow; their timing is not stated.
- Shell script tests: only the Xcode-selection and launcher scripts are mapped as runners; the many other scripts/ci/*-test.sh run on the Mac runner only.
- workspace host is linux, but macos project checks are marked hosts: [macos] with no macOS workspace given (schema has one host per workspace).

CI that looks mistaken:
- pr-description-check.yml has its "Validate PR description format" step twice, identical.
- backend-ci `audit` job restores a deps cache and runs `mix deps.get` before hex.audit; harmless.
- Makefile `ci` runs `mix test --cover` unpartitioned while CI partitions it by 4.

CI the manifest does not cover (see unmapped): dialyzer, hex.audit, escript build + smoke + previous-release config check, release boot test, sandbox/AppKit/SRT tagged tests, macOS app job (build, release smoke, update e2e, installer), QA driver tests, release gate and publish.

Schema has no place for:
- A host per project (the macOS project needs a macOS host while the Elixir project runs on linux).
- A check that applies to other projects' paths without a command of its own (settings.ui_coverage reads the macOS Sources).
- Variable placeholders in actions (validate-pr-body takes a file path).
- Runtime tests whose "wider" run depends on a changed module's ownership (wider.when is path globs only; the AGENTS.md list is by module names, approximated by paths).
