# Map this repository

You are mapping a repository for Symphony, which runs coding agents on it. Your result is the
repository's manifest: a file that tells Symphony, for every part of the repository, which
commands format, lint, type-check and test it, and what a machine needs to run them. Symphony
runs those commands for the coding agents, so every command you write will be run as written,
many times a day.

Write the manifest to `.symphony/manifest.yml` (or the path your task names), in the format of
the schema at the end. Then write a short report (below).

## Rules

- **Read, don't run.** Read files only. Don't install anything, run a command or start a server.
  Symphony runs each command you write once, after you finish, to check it.
- **Evidence for every entry.** Every command, runtime and install step comes from a file in the
  repository: a lockfile, a `package.json` script, a CI workflow, a config file, a task runner,
  the README. Name it in `source`. Never write a command because it is common for the stack.
- **Nothing dropped silently.** Every check CI runs ends up either in a box (and in `ci`) or in
  `unmapped`, with the reason.
- **When unsure, leave it out and say so** in `unmapped` or the report. A wrong command costs
  more than a missing one: a missing one is visible, a wrong one fails every run.

## How to go about it

1. **Survey.** List, before deciding anything:
   - lockfiles and package managers (`pnpm-lock.yaml`, `yarn.lock`, `package-lock.json`,
     `bun.lock`, `uv.lock`, `poetry.lock`, `mix.lock`, `Cargo.lock`, `go.sum`, Gradle wrapper,
     `Package.resolved`);
   - workspace definitions (`workspaces` in `package.json`, `pnpm-workspace.yaml`, `turbo.json`,
     `nx.json`, `[tool.uv.workspace]`, `settings.gradle(.kts)`, umbrella `mix.exs`);
   - runtime versions (`.tool-versions`, `mise.toml`, `.nvmrc`, `.node-version`,
     `packageManager`, `engines`, `requires-python`, Gradle toolchains, `.swift-version`);
   - task runners and their tasks (`package.json` scripts, `turbo.json` tasks, `Makefile`,
     `justfile`, Mix aliases, `scripts/`);
   - tool configs (`biome.json`, `.eslintrc*`/`eslint.config.*`, `.prettierrc*`,
     `tsconfig*.json`, `ruff`/`mypy`/`pytest` sections, `.credo.exs`, `detekt.yml`,
     `.swiftlint.yml`, `.swiftformat`, `.golangci.yml`, `rustfmt.toml`, pre-commit configs);
   - every CI workflow and each job's commands, services and environment;
   - the README, CONTRIBUTING, AGENTS.md or CLAUDE.md sections on checks and tests.
2. **Projects.** A project is a directory with its own toolchain config: a package with its own
   `package.json` scripts or tool config, a Python package, a Mix project, a Gradle module, a
   Swift package. A file belongs to the project with the deepest `path` holding it, so a
   monorepo usually has a root project (tools configured at the root, like a root Biome or
   Prettier) and one project per app or package. Skip directories that hold no code a person
   edits: build output, vendored or generated code (list generated code under `ignore`).
3. **Boxes.** For each project, fill the boxes it has:
   - **format**: rewrites layout only. Give `check` and `fix`.
   - **lint**: finds code problems. Give `fix` when the tool fixes safely; never an `--unsafe`
     or equivalent flag.
   - **types**: type checks and compiles (`tsc --noEmit`, `mypy`, `mix compile
     --warnings-as-errors`, `swift build`, a Gradle compile task).
   - **tests**: each test runner, with the files that are its tests.
4. **Make commands take files.** A box runs on the files a change touched, so prefer a command
   that takes `{files}`. When the repository's own script hard-codes a target (`biome check ./`,
   `eslint .`) or adds flags that change files in a check, write the tool's own command with
   `{files}` instead, keeping the script's other flags and its config, and cite the script.
   Call tools the way the repository does (`pnpm exec`, `bunx`, `uv run`, `npx`, `./gradlew`,
   `mix`). A tool that cannot take files (most type checkers) runs on the project: no `{files}`.
5. **Cost.** `fast` when it takes files or is incremental and should finish in seconds; it runs
   after each edit. `slow` when it reads the whole project from scratch or builds; it runs once
   at the end.
6. **Tests in detail.**
   - `test_files`: the runner's own patterns from its config, else its defaults as the
     repository uses them.
   - `run` with `{files}`; `{test_names}` when the runner selects by name, not path.
   - `related` only when the runner finds the tests for a source file itself (`vitest related
     --run {sources}`, `jest --findRelatedTests {sources}`).
   - `needs`: services the tests need, from CI `services`, compose files, fixtures or
     `conftest.py` that connect to a database. Tests that need the whole app running
     (Playwright, Cypress, Detox, emulator tests) are not unit tests: put them in `unmapped`
     with the reason "needs the app running: belongs to QA", and describe the app under
     `environments.app` if you can.
   - `output`: a JUnit report path when the runner can write one, else `lines`.
7. **Environments.**
   - `workspace`: `host` is `macos` only when a project needs Apple's toolchain. `runtimes` from
     the version files. `install` is the lockfile's install command, frozen
     (`pnpm install --frozen-lockfile`, `bun install --frozen-lockfile`, `uv sync --frozen`,
     `mix deps.get`), plus any code generation the checks need first (Prisma generate, an
     OpenAPI client), each with its source. `network`: registries and download hosts beyond the
     default ones the install and tools need.
   - `app`: how to bring the whole app up (a compose file, a dev script), its services, its seed
     and how to tell it is ready. Leave it out when the repository gives no way to run the app.
8. **CI.** For each CI job a pull request shows as a check, add an entry to `ci` naming the box
   and project that run the same thing, or `box: none` when it is not a code check (release,
   labels, deploy).

## The report

After the manifest, write `report.md` beside it, at most 40 lines:

- the projects found, one line each;
- what you were unsure of and why;
- what the repository runs in CI that the manifest does not cover;
- anything Symphony would need that the schema has no place for.

## Schema

The manifest must validate against this JSON Schema (written in YAML in the manifest):

<the contents of manifest.schema.json>
