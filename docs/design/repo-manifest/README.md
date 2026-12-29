# Repo manifest: design (v7)

Status: draft, 2026-12-04; v6 2026-12-08; v7 (the architecture map) 2026-12-14. The schema lives at `priv/manifest.schema.json` (repository root), not in this folder; the v6 and v5 schemas stay beside it as `priv/manifest.v6.schema.json` and `priv/manifest.v5.schema.json`, to check an older manifest before Symphony upgrades it. Dry runs in `dry-runs/`, grading in `dry-runs/grading-v*.md`.

## What it is

`.symphony/manifest.yml` is the map Symphony runs a repository by. It serves four needs:

| Need | Manifest section | Written by |
|---|---|---|
| 1. What the software is made of | `parts`, `connections`, `shared`: each part's kind, platforms, paths, what it uses, runs in and ships with, how it is delivered and built; how parts talk | agent |
| 1b. Running and testing it | `parts[]`: `app` (the app running), `ui` (how QA drives it, by platform), `catalog` (its component catalog); `scenarios` (end-to-end workflows and what they cover) | agent |
| 2. What production is made of | `services`: postgres, redis…, with version and the stages that need them | agent |
| 3. Running a change: structure, dependencies and tooling, mapped to Symphony's tool adapters | `toolchain`: runtimes, install, and the checks of each box (format, lint, types, generated, tests), scoped by globs | agent; structure and dependencies from the facts pack |
| 4. A UI drawing the repository's outline | nothing: drawn from parts, connections and the facts pack's modules and dependencies | derived |

The repository's internal structure (packages, Gradle modules, Mix apps, and their
dependencies) is the facts pack's. The manifest never restates it: parts name the paths
they are built from, and checks reach modules through `{module}`, `{module_dir}` and
`dependents`. Also: `actions`, `ci` and `unmapped`.

### The architecture map (v7)

v6 listed `products`. v7 lists what the software is made of, whether it ships or not:

- `parts[]`: `id` (dash-case, unique across parts and scenarios, the only way anything names a
  part), `kind` (`client`, `service`, `worker`, `library`, `catalog`, `database`, `queue`,
  `cache`, `runtime`, `external`), `platforms` (`web`, `ios`, `android`, `macos`, `windows`,
  `linux`; left out: platform-independent), `framework`, `paths` (what it owns), `uses` (parts
  whose code it uses), `runs_in`, `ships_with` (the part it is delivered inside) or `delivery`
  (`release`, `deploy`, `store`, `publish`, `none`), `build` (per platform), and the v6 blocks `app`, `ui`
  and `catalog`. A `catalog` part lists the parts it shows (`catalogs`); it shares a platform with
  each, is never under test and never a QA pass's subject. A database, cache or queue may run a
  stock `service` image; an `external` part may name its `stand_in`. A part may say `reach:
  direct_calls`: a change to a file its own code calls directly is then read as a change to the
  part (below).
- `connections[]`: `from`, `to` and `protocol` (`http`, `websocket`, `grpc`, `sql`, `queue`,
  `git`, `ssh`, `ui-driver`, `file`); `from>to` is its id. `app.needs` is gone: a client's app
  starts the apps it connects to first.
- `scenarios[]`: an end-to-end workflow, `id`, what it `covers` (part ids or `from>to`
  connections), and either a `run` line with its `tool`, `dir`, `needs` and `test_files`, or the CI
  `workflow` it runs in. A scenario's workflow runs only for the changes that reach the scenario, as
  a required check of pull requests or, for an expensive one, only at a release (its `on:` says
  which): its `changes` job runs `mix manifest.reached_scenarios` (a covered part
  or connection reached through code, its own `test_files`, its `workflow` file, or the manifest
  itself) and skips the end-to-end job otherwise (docs/development.md, Required checks).
- `shared[]`: paths no part owns (docs, CI, tooling) and the parts a change to them `reaches`.

**File storage.** A service that needs `file-storage` (v7 only) gets a place for its files that speaks S3, beside its
database: `FILE_STORAGE_ENDPOINT` (`http://file-storage:7070`), `FILE_STORAGE_REGION` (`us-east-1`) and
`FILE_STORAGE_BUCKET` (`files`, there before the app starts) are plain variables; the keys are in the files
`FILE_STORAGE_ACCESS_KEY_ID_FILE` and `FILE_STORAGE_SECRET_ACCESS_KEY_FILE` name. The client uses path-style addresses.
Only the environment's own services reach it, so a presigned address does not work in a browser: the app serves the
files itself. An upload in parts has 255 parts at most, so a client chooses larger parts for a large file: parts of 5 MB
stop at about 1.2 GB, and the server's error then says, wrongly, "between 1 and 10000".

**Deploy.** An optional top-level `deploy` block (v7, and v6 as it stands, so a repository can deploy
before its map is rewritten) is all Symphony needs to run the repository on a host
(`RepoManifest.Deploy`): `services`, by name (the part's `id`, so that it has that part's kind), each with
its `stack` (what a person reads it is made of; without it the part's framework or language), its `image` without a tag, its `port`, its plain `env` and what it `needs` (other services by name;
`postgres` and `redis` come as the files `DATABASE_URL_FILE` and `REDIS_URL_FILE` name, `file-storage` as below), the `secrets` a person sets for each
environment before a deploy, by variable name, each with the `min_length` its value must have (`SETUP_SECRET: {min_length: 16}`:
the service reads the value from the file `SETUP_SECRET_FILE` names), and its `address_env`, the variables that hold a web
app's address in the environment (`PUBLIC_ORIGIN: {service: site, value: origin}`, or `hostname`); `public`, the
web app people reach, or a list of them, each with an address of its own in an environment, where all but one may be off; and `migrate`, the `service` whose image holds the
migration and its `command`, run once per deploy before any new container starts, with `files`, the glob of the
migrations (so that a person reads which ones a deploy runs), and `undo`, the `command` in the same image that undoes the
migrations it is given the file names of, newest first, with the glob of its `files`: a migration `0002_x.sql` has an undo script when a file of the same
name, or `0002_x.down.sql` or `0002_x.undo.sql`, is there. `workflow` is the GitHub Actions workflow file that builds and publishes the
images (`.github/workflows/images.yml`): a version without images then says how that workflow went and has only it run again. Left out,
any workflow that failed on the commit is named, which may have nothing to do with the images. The images are tagged
with the full commit they were built for and carry their own `HEALTHCHECK`. Symphony refuses a
service named and not declared, needs that loop, and an `env`, a secret or an `address_env` that sets a variable it gives itself or another
of them sets. A secret's value is never in the repository, and Symphony gives a name no meaning: that is the app's.

**Design documents.** An optional top-level `design_documents` list names the documents that say how the
repository's interface must look, in the order QA judges by them: each a `path` (a file, from the root)
and what it `covers`, in one line. QA's prompt lists them after the designs attached to the ticket or its
parent. Left out, the repository has none: QA is told so and judges by the app's existing screens and the
changed stories of its catalog, when the map has one.

```yaml
design_documents:
  - path: docs/design/design-system.md
    covers: "The tokens, patterns and components every screen is built of."
```

A branch's own list is the one its runs go by, as the rest of what the software is. A path the repository
does not have is refused as the map's paths are, at a push and in `manifest_check`. Added to v7 with no new
version: a manifest without it reads as before.

**Ownership.** Every file the repository tracks has one owner: the longest matching path among the
parts' `paths`, the scenarios' `test_files`, the `shared` entries and the `unmapped` entries'
`paths`. A glob is as long as its characters before the first wildcard; a plain path beats a glob
as long; `.` is the shortest.

**Reach** (`RepoManifest.Reach.trace/2`). A change reaches its files' owners (a test file, one a
toolchain test runner's or a scenario's `test_files` names, reaches none) and every part that
uses, runs in or catalogs them, at any depth (`code_parts`); then every part with a connection to a
reached one, and what uses or runs in it (`parts`: an API change reaches its clients; a catalog
draws from fixtures, so a connection never reaches it). QA gets one pass per reached client and
platform (a client on no platform: one with none); each pass takes as its instrument every
catalog that shows the client or a reached part it uses on that platform. A catalog is never a
pass's subject: a change reaching only a catalog gets machine checks only. The reach is recorded on
the ticket (`reach.traced`). A `reach: direct_calls` part (Symphony's runner, built from the
server's library) is also reached by a change to a file its own code calls directly: one step of the
compiled code's dependency graph (`mix xref graph`, compile, export and runtime edges from a file
the part owns to one it does not), read when the reach is traced (`RepoManifest.DirectCalls`), never
listed in the map or kept. `mix manifest.reached_scenarios` reads it in CI's checkout and fails when
the graph cannot be read, so a scenario covering the part is never skipped on a guess; a file the
part reaches only through another file does not count. The End-to-end tests step runs each scenario with a `run` line that
covers a part of `code_parts` or a connection with one at an end, or whose `test_files` changed
(a change to the manifest, Symphony's own file, reaches none). A run is placed by its change (`RepoManifest.placement/3`):
a coding run on the host its reached scenarios need (the emulator, a Mac's desktop), else a Mac
when a macOS-only check takes a changed file or a reached part runs on macOS and not Linux, else
Linux; a QA run by its passes' platforms. A branch with no change yet takes the repository's placement
(`placement/2`); a change to the manifest alone needs nothing beyond Linux.

**Rules.** Besides the schema, Symphony refuses a map, naming the place and the part, when: an id
repeats; a reference (`uses`, `runs_in`, `ships_with`, `stand_in`, `catalogs`, `covers`,
connection ends, `shared.reaches`, `ci[].parts`, `services[].required_by[].parts`,
`toolchain.tests[].services`, `ci[].test_runners`) names nothing;
a `ui` key, build platform or UI adapter is off the part's platforms; `uses`, `runs_in` or
`ships_with` loops, or a `ships_with` chain reaches no delivery; a client, service, worker or
catalog has neither or both of `ships_with` and `delivery`; a field sits on a kind it does not
belong to; a catalog shares no platform with a part it shows; a connection repeats or has no
protocol; two clients or catalogs share an app id and executable on a platform (a part launched
from another's bundle names the program it runs, `ui.<platform>.target.executable`, and the
adapter refuses a process that is not that program); two parts claim one path. Against the
repository's tracked files (at a push and in `manifest_check`; a push is refused for what its branch
adds, and for a file no entry owns that it changes): a file no entry owns, a file two
claims as long hold, a `.github/workflows/*` file no `ci` entry, scenario or `unmapped` path names,
a job of a workflow pull requests run that no `ci` entry names when that workflow's entries name
jobs (a job calling a workflow a `ci` entry or scenario names is covered by it), and a path, test
glob, workflow or design document that matches nothing. A manifest upgraded from an older version
is spared both sets: it never said what they read.

**Upgrade from v6.** Symphony upgrades a v6 manifest in memory (`upgraded_from: 6`): each product
becomes a part whose id is its name in dash case (`-2` on a clash), `frontend` a client,
`backend` a service, `cli` a client, `library` a library; a product another names as its
catalog's `product` becomes a catalog of it, taking the catalog's arguments; `platform` becomes
`platforms`, `path` `paths`, `build`/`artifact` `build`; `ui` is keyed by platform with its
`bundle_id`, `app_package` or `base_url` as `app_id`; `app.needs` becomes connections with no
protocol; `e2e` becomes the scenario `<id>-e2e` covering the part, run from its path; `ci` and
`services` name parts. A v5 manifest goes through v6 first.

### Which manifest a run goes by

A run on a branch takes `parts`, `connections`, `shared` and `services` from the manifest of the tree it
works on, and everything else (the toolchain and its checks, the scenarios, `ci`, `deploy`) from its
base's (`RepoManifest.with_software_of/2`). So an app or a catalog the branch adds is started by its own
runs and its own QA, and no branch weakens the checks it is judged by. A branch's app is given only the
secrets the base's manifest names, and a service from a registry other than Docker Hub only when the
base declares it. A test runner of the base's that names its `services` also gets the ones the branch's
entry of the same runner adds: a service lets a test run and weakens no check. A coding run reads its
workspace's manifest again each time it opens an app or runs tests, and starts the services it says they need.

### A part's app, ui, catalog; e2e (v6)

v5 had one top-level `qa`, the whole app running. v6 kept how a product runs and is tested on
the product itself; v7 keeps `app`, `ui` and `catalog` on the part, and moves `e2e` to `scenarios`:

- `app`: how the product's app environment is prepared, started and known to be up (`prepare`,
  `start`, `foreground`, `ready`, `stop`), with its `env` (stand-ins and fixtures, never a
  secret's value), `secrets` (names), `services`, `host`, `requires`, the other products whose app
  it `needs` started first (Symphony starts them in that order and refuses a cycle), and other
  `builds` a QA pass may ask for by name (a signed release pair, an update feed).
- `ui`: the UI adapter QA's tools drive it with (`web-playwright`, `macos-appium`,
  `android-appium`; left out, the platform's default), its pinned `version`, and what it opens
  (`target`: `base_url`, `bundle_id`, `app_package`). A web product's `target.test_id_attribute`
  names the attribute its markup gives test ids with (left out: `data-testid`); macOS reads
  `accessibilityIdentifier` and Android `resource-id`, so the key is invalid there.
  `target.build` names one of the product's `app.builds`: Symphony builds it once per tree and the
  session starts that artifact, not the app the system knows by its id. A part `macos-appium` drives
  must name one, and the build an `artifact`: a Mac that never opened the app finds nothing by its
  bundle id. `target.update` says how QA
  drives the app's own updater: the variable the app reads its update feed's URL from
  (`feed_url_env`) and the one its update helper runs in place of `open` (`relaunch_env`).
  `target.qa_root` names the folder a QA-mode launch of the app writes its own reports in: the
  variable the app reads its path from (`env`, set by QA at each start), its element report in it
  (`element_report`, `{pid}` its process id) and its request logs (`request_logs`, one JSON line a
  request). Left out, the app gets no such variable and `ui_look`'s `app_report` and `ui_requests`
  are not available for it: an adapter never assumes a product's names.
  `launch_settings` is the allow-list of settings a QA pass may start the app in (`ui_start_app`'s
  `settings`), by name: each has a `description` and either closed `values` (each with what it
  sets) or an open value, one matching its `pattern` or naming a folder under its `directory`, with
  one `effect` whose `{value}` is the value picked (a directory's: the folder's path from the
  repository root). What a value sets is what the platform takes at launch: `env` (macOS: variables
  over `app.env`), `arguments` (macOS and Android, which passes them on the start intent) and
  `route` (web: the path the first page opens) and `local_storage` (web: what the page's local
  storage holds before it loads). A pass picks nothing outside the list. `appearance` says how the
  app takes light and dark: values that set nothing for one that follows the system's, or values that
  set `local_storage` alone for one that keeps its own there.
  `places` names the app's places: its pages, and what else a check is made on (a record's page, a
  tab, a sheet). Each has a `description`; its `params` (each a `pattern` and an `example` that exists
  in the place's data); the `launch_settings` it cannot open without (the app is started again in
  them) and the `test_data` that holds the examples (never a reason to start it again); one way to
  `open` it: `url` (web), `deep_link` (Android, iOS, a Mac app with a scheme), `request` (what the
  app's request file says, `target.qa_root.open_request`) or `steps` (recorded actions, replayed by
  code); the place it opens `over`, for a sheet; its `proof`, an element (`test_id`, `role`, `name`) or
  what the app's `report` says, which no other place may show; and the `files` its screen is made of,
  or the `parts`, when the map has their paths already. Load refuses a place that names a setting, param,
  place or part that does not exist, and the check of the map a `files` glob that matches nothing.
  `mix ui_places.check <adapter> --product <part>` opens each and proves it.
- `catalog`: where its components can be seen one by one (`kind`: `storybook`, `gallery` or
  `url`; the catalog's `product`, a `url_template` or `launch_args`). A gallery's `draw_args`
  draw entries with no window, all in one run (`{list}`, required: a file of the entries to draw, each with its
  width, appearance and folder; the manifest's schema says what the program answers), for
  `ui_catalog_draw` and the stepped pass's comparison.
- `e2e`: the product's one end-to-end suite, `{tool, run, needs, test_files}`: the tool (`xcuitest`,
  `playwright`, `cypress`, `espresso`, `maestro`, `other`), the line that runs it from the
  product's `path`, what it needs (`desktop`: a desktop job on a macOS host; `emulator`), and the
  suite's own files (`test_files`, globs from the root), which only the suite reads: no toolchain
  entry counts them among the files under its `dir`, the related tests tier takes none of them as a
  source and `run_tests` refuses them, so a code round that changed only them reruns
  no check or test runner the run already passed on its inputs. A
  coding run of a manifest with a desktop suite goes only to a macOS host whose desktop user is at
  the desktop (`desktop`). `grants`, which an older manifest may name, is accepted and ignored. One
  map, never a list. The End-to-end tests step of a coding run runs the whole suite of every
  product a change touches (every product with one when the manifest changes); which tests run is
  the tool's business (`-only-testing`, `--grep`), never the manifest's.

**Upgrade from v5.** Symphony reads a v5 manifest as it is (checked against the v5 schema), then
upgrades it in memory, writing nothing to the repository: `qa` becomes the `app` of the first
`backend` product, else the first `frontend` one (a `qa` with neither is invalid); the end-to-end
tests the same commit declares in `macos/Tests/window-tests.json` become one `xcuitest` suite
(`needs: [desktop]`) on the first `macos` frontend product, its `run` the first test's
`xcodebuild test` line with every test's `-only-testing` target, the tests marked `off` left out
and their `covers` dropped.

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
- `before` on a runner: steps run each time before it, each from its own `dir` (default the root,
  never the runner's `dir`), with the runner's `env`.
- `services` on a runner: the services it needs, by name. Symphony starts them before its `before`
  steps when they do not run yet, and gives both their variables (`DATABASE_URL`), which name the tests' own
  database, never the one the run's app fills. Left out, it needs every
  service `required_by` the stage `tests` (one that names `parts` only for test files of theirs); `[]` is none.
  Added to v7 with no new version: a manifest without it reads as before.
- `test_runners` on a `ci` entry: the test runners (`toolchain.tests[].name`) that run what the check runs. When
  the check fails on a pull request, the CI Fix run runs all their tests on its fix before it pushes. Left out,
  the run has only what the check's own result names (Elixir test files), else it leaves the check to CI and says so. Added to v7 with no new version.
- `toolchain.wider`: a larger run the repository asks for when certain paths change. Commands to run
  first (building what the tests import) go in its `before`, with the shape and meaning of a runner's; an
  entry has no `dir`, `env` or `services`. Added to v7 with no new version.
- One command per `check`, `fix`, `run` and `related` of the boxes `format`, `lint`, `types`, `generated`,
  `tests` and `wider`, and per `run` of a scenario that needs the desktop: Symphony splits it into words and
  runs it without a shell, so `&&`, `||`, `;`, `|`, `&`, `>`, `>>`, `<`, `2>` and `2>&1` as a word of their own would
  be passed to the program as arguments. `manifest_check` refuses one, and so does a push that adds it; a step
  that meets one fails and says so. Inside quotes (`sh -c 'a && b'`) they are the argument's own text.

## 2. Validators

Run after every round, cheapest first. A layer runs only when the one before passed. Each
failure is a finding with the manifest path, what is wrong and the evidence.

1. **Schema.** `validate.py`: YAML parses and matches the schema of its version, `priv/manifest.schema.json` (v7), `priv/manifest.v6.schema.json` (v6) or `priv/manifest.v5.schema.json` (v5) at the repository root (moved there: Symphony validates manifests against it, with ExJsonSchema, in `lib/symphony_elixir/repo_manifest/schema.ex`).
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
| `check.py <repo> <manifest> <facts> [--probe <workdir>]` | Layers 1 to 3 in order, stopping at the first that fails; then warnings that never fail it: a declared `ui.target.test_id_attribute` that appears nowhere in its product's source |

A probe failure means "fails on main", which is not always a manifest mistake: Symphony's own
probe found a real Hex advisory (`mix hex.audit`) and a gallery that draws differently twice.
Before a failure goes to the agent as a finding, the real Symphony compares it with CI's latest
result for that check on main; a check that is also red there goes to the person, not the agent.

Not yet in the probe: detecting a command that ignores `{files}`, `wider` runs, and a product's
`app` and `e2e` (QA's and the End-to-end tests step's layer). The cross-check covers their commands
(`products[].app` prepare, start, stop and builds; `products[].e2e` from the product's path) and
`products[].app.requires`.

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

## 5. Not in v6

From the v3 reports, left for later: test tags and `--only` subsets, a suite-wide coverage
threshold, compound CI triggers (label and paths and fork trust), checks that need services
(`prisma migrate diff`), a build box, runner labels and repo-wide hook
runners (prek `--all-files`). The dependents map comes from the facts pack (workspace
dependencies), not the manifest. The desktop lock is not the manifest's either: a macOS host's
agent holds it for every desktop job and QA session (`host_agent/internal/desktop`), and a
product asks for it only through `e2e.needs: [desktop]`.
