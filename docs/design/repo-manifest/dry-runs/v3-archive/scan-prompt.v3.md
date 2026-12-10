# Map this repository

You are mapping a repository for Symphony, which runs coding agents on it. Your result is the
repository's manifest: a file that tells Symphony, for every part of the repository, how to
prepare a machine for it and which commands format, lint, type-check and test it. Symphony runs
those commands for the coding agents, as written, many times a day.

Write the manifest to `.symphony/manifest.yml` (or the path your task names), in the format of
the schema at the end, then a short report (below).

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

1. **Survey.** Before deciding anything, list:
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
   you can cite, and stop.
2. **Projects.** A project is a directory with its own toolchain config: a package with its own
   scripts or tool config, a Python package, a Mix project, a Gradle module, a Swift package.
   A file belongs to the project with the deepest `path` holding it. Tools configured only at
   the root (one Biome, one Vitest for everything) make the root a project that covers the
   packages without their own config: don't give those packages projects of their own just to
   run root tools from inside them. List generated and vendored code under `ignore`.
   - `name`: the project's own name from its own manifest file, never one you make up.
   - `host`: `linux` unless the project needs Apple's toolchain. `requires`: capabilities the
     host must have (`android-sdk 35`, `android-emulator`, `xcode 26.6`, `docker`), each shown
     by a file.
   - `produces`: what the project produces, using only these kinds:
     - `frontend`, with its `platform` (`web`, `android`, `ios`, `macos`, `windows`, `linux`):
       an interface a person uses, written in this repository.
     - `backend`, with its `roles` (`api`, `worker`, `scheduled`): server-side code written in
       this repository. Count programs, not jobs: one program that answers requests and runs
       background work is one backend with roles `[api, worker]`; an API and a worker started
       as separate programs are two backends.
     - `cli`, `library` (shared code that doesn't run on its own) or `tooling` (build, CI and
       script helpers).
     Programs the repository only configures and runs (databases, caches, mail catchers) are
     services (step 7), never products. Add `build`, `artifact`, `app_ids` and `port` when the
     repository states them.
3. **Boxes.** For each project:
   - **format**: layout only. `check` and `fix`; a formatter with no check mode gets `fix` only.
   - **lint**: code problems. `fix` only when the tool fixes safely.
   - **types**: type checks and compiles.
   - **generated**: code generated from other code that must stay current (an API client, an
     app-store index): the command and the paths it writes.
   - **tests**: each test runner.
4. **Scope.** Prefer `{files}`; type checkers and Gradle tasks usually run on the project. Set
   `dir: root` for commands the repository only runs from the root (Gradle tasks with a module
   path, `turbo` filters). Use the placeholder forms for flags that repeat per item
   (`{test_names:--tests %}`) or join (`{test_names/|}`).
5. **Cost.** `fast` when it takes files or is incremental and finishes in seconds. `slow`
   when it reads the whole project from scratch or builds.
6. **Tests in detail.**
   - `test_files` from the runner's config, else its defaults as the repository uses them.
   - `related` only when the runner finds the tests for a source file itself.
   - `when` for what else calls for the runner, from the repository's own words: the script a
     shell test covers, the modules AGENTS.md says a screenshot suite guards.
   - `before`: steps each run needs (migrate, seed), from CI or the test scripts.
   - Services the tests need go under `services` (step 7), with stage `tests` and this
     project. `secrets`: values CI takes from its secrets.
   - `wider` only when the repository says which changes call for a larger run.
   - `hosts` when tests only run on one host (tags, platform checks).
   - Tests that need the whole app running (Playwright, Cypress, Detox, emulator tests) go to
     `unmapped` with "needs the app running: belongs to QA", and in `ci` as `box: app`.
7. **Services.** Every program the repository runs but doesn't write, from compose files, CI
   `services`, test fixtures and dev scripts: its `name` (from the schema's list), `version` and
   `port` as pinned, and `required_by`: each stage that needs it (`tests` with the projects
   whose runners connect to it, `qa` for the app running, `live` when deploy files show it).
8. **Environments.**
   - `workspace`: what every workspace needs whatever its host. `install`: toolchain installs,
     the frozen lockfile install, and generation the checks need. `prepare`: other setup (env files from their
     examples, the git hooks path, `local.properties`). `secrets`: names only. `network`: hosts
     beyond the default registry, each found in a config, lockfile or workflow.
   - `app`: how the whole app comes up, from the repository's compose file or dev scripts:
     `prepare` (env, migrations, seed), `start`, `foreground` when start doesn't return,
     `ready`, and its `host` and `requires`. Leave it out when the repository gives no way to
     run the app.
9. **Actions.** Commands an agent runs on purpose, from the repository's scripts and docs:
   re-record screenshots, regenerate a client, create a migration. Each with one line on when
   to use it.
10. **CI.** One entry per check a pull request shows: every box it covers (`boxes`), projects,
    trigger, `shards` when it runs split in parts, and `pushes_commits` when the job commits
    fixes itself.
11. **Validate.** Run `uv run --with pyyaml --with jsonschema python
    /Users/tonypine/repos/symphony/docs/design/repo-manifest/validate.py <your manifest>` and
    fix what it reports until it prints `valid`. Quote any YAML string holding `: ` or `#`.

## The report

After the manifest, write `report.md` beside it, at most 40 lines:

- the projects, one line each;
- what you were unsure of, and anything in CI that looks mistaken;
- what CI runs that the manifest does not cover;
- anything the schema has no place for.

## Schema

The manifest, written in YAML, must validate against the JSON Schema in
`manifest.schema.json` beside this file.
