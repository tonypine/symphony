# Map this repository

You are mapping a repository for Symphony, which runs coding agents on it. Your result is the
repository's manifest: what the repository ships, what those products need to run in
production, how to prepare a machine for it, and which commands format, lint, type-check and
test a change. Symphony runs those commands for the coding agents, as written, many times a day.

Symphony has already read what the repository declares and gives it to you as `facts.json`
(the path your task names): every module its workspaces declare (packages, Gradle modules, Mix
apps, with their dependencies on each other), each module's scripts and tool configs,
runtimes, lockfiles, compose services, CI jobs, git hooks, and the directories with code that
no module claims (`unclassified`). Facts are read from declarations, so trust them, and don't
restate them: the manifest never lists modules. Spend your reading on what the facts cannot
tell: what ships, which script is the formatter, what a test needs, what a CI job is for.

Write the manifest to `.symphony/manifest.yml` (or the path your task names), in the format of
the schema at the end, then a short report (below). Symphony then checks it (step 10) and may
send you findings: fix each, in the same session.

## Rules

- **Read, don't run.** Read files only. Don't install anything, run a repository command or
  start a server. The one command you run is the validator (last step). Symphony runs each
  command you write once after you finish, to check it.
- **Evidence for every entry.** Every command, runtime, step, glob and service comes from a file
  in the repository: a lockfile, a script, a CI workflow, a config file, a task runner, the
  README or AGENTS.md. Name it in `source`. Never add something because it is common for the
  stack, and never pick trigger paths or thresholds by your own judgment.
- **Commands as the repository runs them.** Keep the repository's flags. Don't add reporter or
  output-format flags: name the `tool` and Symphony adds what it needs to read the output.
  The only changes you make: put `{files}` where the repository hard-codes a target, drop flags
  that change files from a `check`, and drop unsafe-fix flags.
- **Copy CI faithfully, flag what looks wrong.** When CI looks mistaken (a variable the script
  overrides, a check that can never fail), write what it does and say why in the report.
- **Nothing dropped silently.** Every check CI runs ends up in a box, or in `unmapped` with the
  reason, and in `ci`.
- **When unsure, leave it out and say so.** A wrong command fails every run; a missing one is
  visible.

## How to go about it

1. **Survey.** Read `facts.json` first. Then read what it points at, and check for anything it
   lists under `unreadable`. The facts cover:
   - lockfiles and package managers (`pnpm-lock.yaml`, `yarn.lock`, `package-lock.json`,
     `bun.lock`, `uv.lock`, `poetry.lock`, `mix.lock`, `Cargo.lock`, `go.sum`, the Gradle
     wrapper, `Package.resolved`);
   - workspaces (`workspaces`, `pnpm-workspace.yaml`, `turbo.json`, `nx.json`,
     `[tool.uv.workspace]`, `settings.gradle(.kts)`, umbrella `mix.exs`);
   - runtime versions (`.tool-versions`, `mise.toml`, `.nvmrc`, `.node-version`,
     `packageManager`, `engines`, `requires-python`, Gradle toolchains, `.xcode-version`);
   - task runners (`package.json` scripts, `turbo.json`, `Makefile`, `justfile`, Mix aliases,
     `scripts/`) and git hooks (`.githooks`, husky, lint-staged, pre-commit, prek);
   - tool configs (Biome, ESLint, Prettier, `tsconfig*.json`, Ruff, mypy, pytest, Credo,
     ktlint, detekt, Android Lint, SwiftLint, SwiftFormat, golangci-lint, rustfmt);
   - every CI workflow: each job's commands, services, secrets, env, and what starts it
     (always, a label, changed paths);
   - the README, CONTRIBUTING, AGENTS.md and CLAUDE.md sections on setup, checks and tests.
   If the repository has no code yet (only docs, or nothing), write `status: empty` with what
   you can cite, and stop. Otherwise copy the facts' `hash` into `facts_hash`.
2. **Products.** What the repository ships, each built from one module (`path`, as the facts
   give it; `.` for the root). Only these kinds:
   - `frontend`, with its `platform` (`web`, `android`, `ios`, `macos`, `windows`, `linux`): an
     interface a person uses. Every app the repository builds counts, a demo or catalog app
     included.
   - `backend`, with its `roles` (`api`, `worker`, `scheduled`): a server written here. Count
     programs, not jobs: one program that answers requests, runs background work and runs
     things on a timer is one backend with roles `[api, worker, scheduled]`; an API and a worker
     started as separate programs are two backends.
   - `cli`: a command-line tool people install or run.
   - `library`: a package the repository publishes for others to install (npm, PyPI, Hex,
     Maven), shown by a publish config or workflow. An internal package is not one.
   Internal packages and modules, build logic, scripts, git hooks and CI helpers are not
   products. Add `build`, `artifact`, `app_ids` and `port` when the repository states them.
3. **Services.** Every program the products need but the repository doesn't write, from compose
   files, CI `services`, test fixtures and deploy files: its `name` (from the schema's list),
   `version` and `port` as pinned, and `required_by`: each stage that needs it (`tests` with the
   products whose tests connect to it, `qa` for a product's app running, `live` when deploy files show
   it).
4. **Toolchain: the workspace.** One toolchain for the whole repository.
   - `runtimes`, `install` (toolchain installs, the frozen lockfile install, generation the
     checks need), `prepare` (env files from their examples, `local.properties`; never git hook
     installs: Symphony runs the checks itself), `secrets` (names only), `network` (hosts
     beyond the default registry, each found in a file).
   - `host`: `linux` unless most checks need Apple's toolchain. `requires`: capabilities the
     host must have (`android-sdk 35`, `xcode 26.6`, `docker`), each shown by a file.
   - `ignore`: generated and vendored code, as globs from the root.
5. **Toolchain: the boxes.** Each entry is one command, scoped by globs from the root, never
   by module:
   - **format**: layout only. `check` and `fix`; a formatter with no check mode gets `fix` only.
   - **lint**: code problems. `fix` only when the tool fixes safely.
   - **types**: type checks and compiles.
   - **generated**: code generated from other code that must stay current: the command, the
     `paths` it writes and the inputs (`when`).
   - **tests**: each test runner.
   Scope each entry:
   - `files`: which changed files it applies to (`backend/**/*.py`). Leave it out for a check
     that applies to every file (a spell checker, a whitespace hook).
   - `dir`: where it runs (`backend`); default the root. A tool that each module configures and
     runs in its own folder (Biome in every package) gets `dir: "{module_dir}"`.
   - `{files}` where the tool takes files; `{module}` where the repository names the module in
     the command (`./gradlew {module}:lint`, `yarn workspace {module} test`). Symphony fills
     `{module}` from the facts pack. Use the placeholder forms for flags that repeat per item
     (`{test_names:--tests %}`) or join (`{test_names/|}`).
   - Write each command once: one entry with `{module}` covers every module it applies to,
     narrowed by `files`.
   - `cost`: `fast` when it takes files or is incremental and finishes in seconds, `slow` when
     it reads everything from scratch or builds.
   - `hosts` and `requires` on an entry that needs more than the toolchain's.
6. **Tests in detail.**
   - `test_files`: only the files that are tests, from the runner's config or its naming
     (`*Test.kt`, `test_*.py`), never the helpers and fixtures beside them: Symphony passes a
     changed test file's name to the runner.
   - `related` only when the runner finds the tests for a source file itself.
   - `dependents: true` when a change to a module must also run the tests of the modules that
     depend on it (screenshot tests of the apps using a design system); Symphony takes the
     dependents from the facts pack.
   - `when` for what else calls for the runner: the script a shell test covers.
   - `before`: steps each run needs (migrate, seed), from CI or the test scripts. Services go
     under `services` with stage `tests`. `secrets`: values CI takes from its secrets.
   - `toolchain.wider` only when the repository says which changes call for a larger run.
   - Tests that need the whole app running (Playwright, Cypress, XCUITest, Espresso, Maestro,
     Detox) are never a test runner: they are the product's end-to-end suite (step 7), and in
     `ci` as `box: e2e`. Others that need the app running and are no product's suite (contract
     tests against a running server) go to `unmapped` with "needs the app running", and in `ci`
     as `box: app`.
   - Resolve every `unclassified` entry: an `ignore` glob, a check or runner whose globs cover
     it, or `unmapped` with the reason.
7. **Running and testing each product.** On the product it is about, each only when the
   repository gives a way:
   - `app`: how the product comes up, from the repository's compose file, dev scripts or its
     end-to-end CI job: `prepare` (env, migrations, seed), `start`, `foreground` when start
     doesn't return, `ready`, `services` it needs started, `needs` (other products whose app
     must run first), its `host` and `requires`. `env` holds stand-ins and fixtures only, never a
     secret's value; `secrets` names them.
   - `ui`: how QA's tools drive it. `adapter` only when not the platform's default (web:
     `web-playwright`, macOS: `macos-appium`, Android: `android-appium`); `target`: `base_url` for
     web, `bundle_id` for macOS, `app_package` for Android. For a web product,
     `target.test_id_attribute` is the attribute its markup gives test ids with: a
     `testIdAttribute` set in a Playwright config wins; else the one of `data-testid`, `data-cy`,
     `data-test`, `data-qa` the app's own markup uses most (Cypress projects use `data-cy`).
     Leave it out when that is `data-testid`, the default. Never on macOS or Android, which read
     `accessibilityIdentifier` and `resource-id`.
   - `catalog`: where its components are seen one by one: a Storybook (`kind: storybook`), a
     gallery app (`kind: gallery`, its `product`, `launch_args`) or a page (`kind: url`,
     `url_template`).
   - `e2e`: its one end-to-end suite, from its config and the CI job that runs it: `tool`
     (`playwright`, `cypress`, `xcuitest`, `espresso`, `maestro`, else `other`), the `run` line
     from the product's `path` that runs the whole suite, `needs` (`desktop` for a suite that
     drives a desktop app's windows, `emulator` for Android), and `test_files`: the globs of the
     suite's own files when they sit outside every test runner's sources (an Xcode UI test target
     no package builds, a `e2e/` folder only the suite's tool reads). One map: a product with two
     suites names the one its pull requests are gated on, and the other goes to `unmapped`.
8. **Actions.** Commands an agent runs on purpose, from the repository's scripts and docs:
   re-record screenshots, regenerate a client, create a migration. Each with one line on when
   to use it.
9. **CI.** One entry per check a pull request shows: every box it covers (`boxes`), the products it is about when not all,
    trigger, `shards` when it runs split in parts, and `pushes_commits` when the job commits
    fixes itself.
10. **Validate.** Run `uv run --with pyyaml --with jsonschema python
    /Users/tonypine/repos/symphony/docs/design/repo-manifest/validate.py <your manifest>` and
    fix what it reports until it prints `valid`. Quote any YAML string holding `: ` or `#`.
    Then run Symphony's check, the command your task names (it checks the manifest against the
    facts, then runs each command once on one real file), and treat what it prints as findings:
    - fix the entry the finding names, from the evidence; reread the file it cites;
    - when the finding shows the command cannot work as written and no file gives a better
      one, move the entry to `unmapped` with the finding as the reason;
    - never silence a finding by dropping the entry without an `unmapped` line;
    - run the check again. You get at most three rounds; then finish, with what is still
      failing in `unmapped`.

## The report

After the manifest, write `report.md` beside it, at most 40 lines:

- the products you listed, one line each, and any module you considered and left out;
- what you were unsure of, and anything in CI that looks mistaken;
- each `unclassified` entry and what you did with it;
- facts that look wrong (a parser misread), so Symphony's parsers can be fixed;
- what CI runs that the manifest does not cover;
- anything the schema has no place for.

## Schema

The manifest, written in YAML, is version 6 and must validate against the JSON Schema in
`priv/manifest.schema.json` at the repository root.
