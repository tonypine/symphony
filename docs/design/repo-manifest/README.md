# Repo manifest: design (v5)

Status: draft, 2026-12-04. The schema lives at `priv/manifest.schema.json` (repository root), not in this folder. Dry runs in `dry-runs/`, grading in `dry-runs/grading-v*.md`.

## What it is

`.symphony/manifest.yml` is the map Symphony runs a repository by. It serves four needs:

| Need | Manifest section | Written by |
|---|---|---|
| 1. What ships, for infrastructure | `products`: kind, platform or roles, the module it is built from, build, artifact | agent |
| 2. What production is made of | `services`: postgres, redis…, with version and the stages that need them | agent |
| 3. Running a change: structure, dependencies and tooling, mapped to Symphony's tool adapters | `toolchain`: runtimes, install, and the checks of each box (format, lint, types, generated, tests), scoped by globs | agent; structure and dependencies from the facts pack |
| 4. A UI drawing the repository's outline | nothing: drawn from products, services and the facts pack's modules and dependencies | derived |

The repository's internal structure (packages, Gradle modules, Mix apps, and their
dependencies) is the facts pack's. The manifest never restates it: products name the module
they are built from, and checks reach modules through `{module}`, `{module_dir}` and
`dependents`. Also: `qa` (the whole app running), `actions`, `ci` and `unmapped`.

A setup turn writes it; a person reviews it as a pull request; later the repo's settings show
it.

The setup turn is one agent session plus Symphony around it:

```
facts pack ──► agent writes manifest ──► validators ──► findings ──┐
 (Symphony)                              (Symphony)                │
                    ▲                                              │
                    └──────────── same session, next round ◄───────┘
```

Symphony does everything that can be done without judgment. The agent interprets, fills gaps
and fixes what the validators find.

## 1. Facts pack

Before the agent starts, Symphony parses the files the repository declares and hands the
result to the agent as `facts.json`. Facts are read from declarations only. A parser that
cannot read a file reports it under `unreadable`; it never returns an empty list in its place.

| Fact | Read from |
|---|---|
| Modules (every workspace unit) | JS workspaces (`package.json` `workspaces`, `pnpm-workspace.yaml`; npm, yarn, pnpm, bun), `[tool.uv.workspace]`, Poetry, Cargo `[workspace]`, `go.work`, `settings.gradle(.kts)` includes, umbrella `mix.exs`, `Package.swift` (`swift package dump-package`), `*.xcodeproj` |
| Per module | path, own name, scripts (`package.json` scripts, `[project.scripts]`, Mix aliases), tool configs present (`biome.json`, `eslint.config.*`, `ruff.toml`/`[tool.ruff]`, `tsconfig*.json`, `.credo.exs`, `vitest.config.*`, …), workspace dependencies |
| Standalone manifests | every `package.json`, `pyproject.toml`, `mix.exs`, `build.gradle(.kts)`, `Cargo.toml`, `go.mod`, `Package.swift` that no workspace claims |
| Runtimes | `.tool-versions`, `mise.toml`, `.nvmrc`, `.node-version`, `packageManager`, `engines`, `requires-python`, `.xcode-version`, Gradle toolchains |
| Lockfiles | which exist, and the package manager each implies |
| Services | compose files (image, tag, ports), CI `services:` |
| CI | each workflow job: name, trigger (events, paths, labels), steps' `run`, services, secrets and vars named |
| Git hooks | `.githooks`, husky, lint-staged, `.pre-commit-config.yaml`, prek |
| Docs | paths of README, CONTRIBUTING, AGENTS.md, CLAUDE.md |
| `unclassified` | top-level directories with code that no module claims (`scripts/`, a lone `Dockerfile`, `hooks/`) |
| `unreadable` | declarations a parser could not read, with the error |

The agent must resolve every `unclassified` entry: cover it with an `ignore` glob or a
check's globs, or put it in `unmapped` with the reason.

The pack's hash is written to the manifest (`facts_hash`). When a later pack hashes
differently (a package added, a workflow changed), Symphony offers a rescan.

### Modules and scope (v5)

v4 listed projects (one per module) with boxes inherited down the tree. That made the
manifest restate the repository's internal structure, and invited agents to promote script
folders to projects. v5 has one toolchain for the whole repository:

- Each check, generated step and test runner is one entry, scoped by `files` / `test_files`
  globs from the root and run in `dir` (default the root).
- `{module}` is the facts pack's name of the module holding the changed files (`:core:data`,
  `@calcom/api-v2`); `{module_dir}` its path. An entry using either runs once per module
  touched. So `./gradlew {module}:lint` covers every Gradle module in one line, and Biome
  configured per package runs with `dir: "{module_dir}"`.
- `dependents: true` on a runner also runs it for the modules that depend on a changed one,
  from the facts pack's dependency graph.
- `toolchain.wider`: a larger run the repository asks for when certain paths change.

## 2. Validators

Run after every round, cheapest first. A layer runs only when the one before passed. Each
failure is a finding with the manifest path, what is wrong and the evidence.

1. **Schema.** `validate.py`: YAML parses and matches the schema, `priv/manifest.schema.json` at the repository root (moved there: Symphony validates manifests against it).
2. **Cross-check against the facts.** Mechanical:
   - every product's `path` is a facts module; every glob in `files` and `test_files` matches a file; product names in `services` and `ci` exist;
   - every `unclassified` entry is resolved;
   - every `source` names a file that exists, and for a command, the file contains the
     command's program and its main arguments (a script named in `package.json` exists, a Mix
     alias exists, a Make target exists);
   - every CI job in the facts is in `ci`, and every `ci` entry is a job;
   - every service in compose or CI services is in `services` or `unmapped`;
   - `requires` capabilities are backed by a fact (an Android SDK version in Gradle, an Xcode
     version in `.xcode-version` or CI).
3. **Probe.** In a disposable workspace on the right host class, after `install` and
   `prepare`, Symphony runs each command once:
   - each check and fix on one real file its globs match, with `{module}` filled from the facts (fix on a copy);
   - each test `run` on one test file, and `related` on one source file;
   - each `generated` command, which must leave the tree unchanged on a clean checkout.
   A finding is a non-zero exit that is not the tool reporting a problem in the file, a
   command that ignores `{files}` (runs the whole suite when given one file), or a tool whose
   output Symphony's reader for the named `tool` cannot parse. Services named by the tests
   are started for the test probes.
4. **Budget.** At most three rounds of findings. What still fails after the third goes to
   `unmapped` with the last finding as its reason, and the run is marked partial. A partial
   run, or a schema failure in round one twice running, escalates to a larger model.

Findings go back to the same agent session as a message, so it keeps what it read.

## Tools (dry-run versions)

In `tools/`, run with `uv run`:

| Script | Does |
|---|---|
| `facts.py <repo> <out.json>` | Writes the facts pack |
| `crosscheck.py <repo> <manifest> <facts>` | Layer 2 |
| `probe.py <repo> <manifest> <facts> <workdir> [--reuse] [--only PATH] [--full]` | Layer 3, in a clone of HEAD. Provides `workspace.runtimes` through `mise exec`, starts `tests` services with Docker when it runs, skips what needs a missing secret, host or Docker |
| `check.py <repo> <manifest> <facts> [--probe <workdir>]` | Layers 1 to 3 in order, stopping at the first that fails |

A probe failure means "fails on main", which is not always a manifest mistake: Symphony's own
probe found a real Hex advisory (`mix hex.audit`) and a gallery that draws differently twice.
Before a failure goes to the agent as a finding, the real Symphony compares it with CI's latest
result for that check on main; a check that is also red there goes to the person, not the agent.

Not yet in the probe: detecting a command that ignores `{files}`, `wider` runs, and the `app`
environment (that is QA's layer).

## 3. Model

Dry runs v3 (all valid, tokens per scan alike): Sonnet matched Opus on four repos out of
five; Haiku missed products, services and half the commands. Default Sonnet; Opus on
escalation. The facts pack is expected to remove most of Haiku's misses (they were inventory,
not judgment): worth one more Haiku round once the pack exists.

## 4. Measuring

- **Gold set.** One reviewed manifest per test repo in `dry-runs/gold/<repo>/manifest.yml`:
  Opus output, corrected by hand, reviewed by Tony.
- **Score per field**, against the gold manifest:
  - products: found / missed / extra, with kind, platform or roles, and path;
  - services: name and stages;
  - commands: each (box, command, scope) in gold: found / missed / extra; test_files globs;
  - CI jobs: box assignment.
- **Rounds** to pass all validators, and tokens.
- 3 runs per model per repo; report the mean and the worst run, since a scan is run once per
  repo and the worst run is the one a person gets.

## 5. Not in v5

From the v3 reports, left for later: test tags and `--only` subsets, a suite-wide coverage
threshold, compound CI triggers (label and paths and fork trust), checks that need services
(`prisma migrate diff`), a build box, runner labels, the desktop lock, and repo-wide hook
runners (prek `--all-files`). The dependents map comes from the facts pack (workspace
dependencies), not the manifest.
