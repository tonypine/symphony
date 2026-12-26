# Map this repository

You are mapping a repository for Symphony, which runs coding agents on it. Your result is the
repository's manifest: the architecture map (what the repository is made of, how its parts
connect, which end-to-end tests cover them and who owns every file), how to prepare a machine for
it, and which commands format, lint, type-check and test a change. Symphony runs those commands for the coding agents, as written, many times a day.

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
2. **The map: parts.** What the repository is made of, each an entry of `parts` with a dash-case
   `id` (unique across parts and scenarios), its `kind` and the `paths` it owns. Only these kinds:
   - `client`: an interface a person uses (an app, a site, a command-line tool), with the
     `platforms` it runs on (`web`, `ios`, `android`, `macos`, `windows`, `linux`; none for a
     command line). Every app the repository builds counts, a demo app included.
   - `service`: a server written here; `worker`: a program that runs background work (count
     programs, not jobs: one program that answers requests and runs jobs is one service).
   - `library`: code other parts build with (`uses`), published or not.
   - `catalog`: a Storybook or gallery that shows other parts' components one by one; `catalogs`
     names the parts it shows. It is QA's instrument, never a subject.
   - `database`, `queue`, `cache`: a store, its stock image under `service` when the repository
     does not build it; `runtime`: what other parts run inside (an image, a VM); `external`: a
     system the repository talks to and does not ship, with its `stand_in` part when the
     repository has one.
   Then, each from evidence: `uses` (built with), `runs_in`, `ships_with` (delivered inside
   another part) or `delivery` (`release`, `deploy`, `store`, `publish`, `none`): a client,
   service, worker or catalog has exactly one of the two, and every `ships_with` chain ends at a
   `delivery`. `framework`, and `build` per platform (`platform`, `run`, `artifact`) when the
   repository states them.
   **Ownership.** Every file the repository tracks has exactly one owner: the part, `shared`
   entry, scenario (its `test_files`) or `unmapped` entry whose matching path is the longest (a
   plain path beats a glob as long). Claim a part's own directories; give what no part owns
   (docs, CI config, repo tooling) a `shared` entry with the parts a change to it reaches
   (`reaches: []` for docs: they reach nothing). Two claims as long as each other on one file is
   an error: make one longer. Tests of a part sit in the part's paths; they reach nothing.
   **Connections.** Each `from>to` once, with its `protocol` (`http`, `grpc`, `file`, …): who
   calls whom at run time, from config, clients and env files. An API change reaches every client
   connected to it, so a missing connection is a client QA never sees.
   **Design documents.** `design_documents`: each document of the repository that says how its
   interface must look (a design system, the screens), with its `path` and what it `covers` in one
   line. Leave the key out when there is none.
3. **Services.** Every program the parts need but the repository doesn't write, from compose
   files, CI `services`, test fixtures and deploy files: its `name` (from the schema's list),
   `version` and `port` as pinned, and `required_by`: each stage that needs it (`tests` with the
   `parts` whose tests connect to it, `qa` for a part's app running, `live` when deploy files show
   it).
4. **Toolchain: the workspace.** One toolchain for the whole repository.
   - `runtimes`, `install` (toolchain installs, the frozen lockfile install, generation the
     checks need), `prepare` (env files from their examples, `local.properties`; never git hook
     installs: Symphony runs the checks itself), `secrets` (names only), `network` (hosts
     beyond the default registry, each found in a file). A runtime or a setup command that exists
     only on some platforms names them: `xcodegen: {version: "2.49.0", platforms: [macos]}`, and
     `platforms: [macos]` on the command.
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
   - Every test runner's `test_files` names the test files of the parts it tests: Symphony reads
     them as tests, which reach no part.
   - `when` for what else calls for the runner: the script a shell test covers.
   - `before`: steps each run needs (migrate, seed), from CI or the test scripts. Each runs from
     its own `dir`, default the root. Services go
     under `services` with stage `tests`; a runner that needs only some of them names them in its own
     `services` (`[]` for none). `secrets`: values CI takes from its secrets.
   - `toolchain.wider` only when the repository says which changes call for a larger run.
     Its `run` is one command; what must run first (a build) goes in its `before`.
   - Tests that need the whole app running (Playwright, Cypress, XCUITest, Espresso, Maestro,
     Detox) are never a test runner: they are a scenario (step 7), and in
     `ci` as `box: e2e`. Others that need the app running and are no scenario (contract
     tests against a running server) go to `unmapped` with "needs the app running", and in `ci`
     as `box: app`.
   - Resolve every `unclassified` entry: an `ignore` glob, a check or runner whose globs cover
     it, or `unmapped` with the reason.
7. **Running, driving and testing each part.** On the part it is about, each only when the
   repository gives a way:
   - `app`: how the part comes up, from the repository's compose file, dev scripts or its
     end-to-end CI job: `prepare` (env, migrations, seed), `start`, `foreground` when start
     doesn't return, `ready`, `services` it needs started, its `host` and `requires`. What must
     run first is what it connects to (`connections`), never a list of its own. `env` holds
     stand-ins and fixtures only, never a secret's value; `secrets` names them.
   - `ui`, keyed by platform (one entry per platform the part runs on): how QA's tools drive it
     there. `adapter` only when not the platform's default (web: `web-playwright`, macOS:
     `macos-appium`, Android: `android-appium`); `app_id`: the web app's base URL, the macOS or
     iOS bundle id, the Android package. Each part's `app_id` is its own on a platform; a catalog
     launched through another part's bundle names the program it runs there
     (`target.executable`, a path inside the bundle). A macOS part `macos-appium` drives names the
     build its session starts: `target.build`, one of its `app.builds`, which has an `artifact`.
     For a web part,
     `target.test_id_attribute` is the attribute its markup gives test ids with: a
     `testIdAttribute` set in a Playwright config wins; else the one of `data-testid`, `data-cy`,
     `data-test`, `data-qa` the app's own markup uses most (Cypress projects use `data-cy`).
     Leave it out when that is `data-testid`, the default. Never on macOS or Android, which read
     `accessibilityIdentifier` and `resource-id`.
   - `places`, on a part's `ui` platform: its named places, what QA opens by name. One for each page a
     person reaches, from the app's router or navigation code, plus the page of each kind of record and
     Settings, each with:
     - a name (`orders`, `order`: lower case, `_` between words) and a `description` in a few words;
     - `params` for a record's id: its `pattern`, and as `example` a value the seed or fixtures hold;
       the launch settings that serve that data as `test_data`;
     - `open`, the first of these the app has: `url` (web), `deep_link` (a scheme its Android
       manifest or `Info.plist` declares), `request` (a request file it reads, as
       `target.qa_root.open_request`), else `steps`, the clicks from its first page;
     - `proof`, an element only that place shows: a test id from its markup, else a role and name.
       Never a header or menu every page has;
     - `files`, globs of the files its screen is made of.
     A page whose proof you cannot cite in a file is left out and named in the report. Symphony's
     check opens each place (`mix ui_places.check`): one that fails is a finding like any other.
   - `catalog`, on a catalog part (or a client drawing its own): where components are seen one by
     one: a Storybook (`kind: storybook`), a gallery app (`kind: gallery`, `launch_args`,
     `draw_args`) or a page (`kind: url`, `url_template`).
   - `scenarios`: each end-to-end suite, from its config and the CI job that runs it: its `id`,
     what it `covers` (parts, or `from>to` connections), `tool` (`playwright`, `cypress`,
     `xcuitest`, `espresso`, `maestro`, else `other`), the `run` line that runs the whole suite
     (and its `dir`), `needs` (`desktop` for a suite that drives a desktop app's windows,
     `emulator` for Android), its `workflow` when CI runs it, and `test_files`: the globs of the
     suite's own files (an Xcode UI test target no package builds, an `e2e/` folder only the
     suite's tool reads).
8. **Actions.** Commands an agent runs on purpose, from the repository's scripts and docs:
   re-record screenshots, regenerate a client, create a migration. Each with one line on when
   to use it.
9. **CI.** One entry per check a pull request shows: every box it covers (`boxes`), the `parts`
    it is about when not all, trigger, its `workflow` and `job`, `shards` when it runs split in
    parts, `test_runners` (the `name` of each `toolchain.tests` entry whose tests the job runs), and
    `pushes_commits` when the job commits fixes itself. Every workflow is a `ci`
    entry's, a scenario's or `unmapped`; in a workflow pull requests run, list every job (a job
    calling a reusable workflow is covered by that workflow's entries).
10. **Validate.** Run `uv run --with pyyaml --with jsonschema python
    /Users/tonypine/repos/symphony/docs/design/repo-manifest/validate.py <your manifest>` and
    fix what it reports until it prints `valid`. Quote any YAML string holding `: ` or `#`.
    Then run Symphony's check, the command your task names (it checks the map's rules and every
    file's single owner against the files the repository tracks, the manifest against the
    facts, then runs each command once on one real file), and treat what it prints as findings:
    - fix the entry the finding names, from the evidence; reread the file it cites;
    - when the finding shows the command cannot work as written and no file gives a better
      one, move the entry to `unmapped` with the finding as the reason;
    - never silence a finding by dropping the entry without an `unmapped` line;
    - run the check again. You get at most three rounds; then finish, with what is still
      failing in `unmapped`.

## The report

After the manifest, write `report.md` beside it, at most 40 lines:

- the parts you listed, one line each, and any module you considered and left out;
- what you were unsure of, and anything in CI that looks mistaken;
- each `unclassified` entry and what you did with it;
- facts that look wrong (a parser misread), so Symphony's parsers can be fixed;
- what CI runs that the manifest does not cover;
- anything the schema has no place for.

## Schema

The manifest, written in YAML, is version 7 and must validate against the JSON Schema in
`priv/manifest.schema.json` at the repository root, and keep the map's rules
(`SymphonyElixir.RepoManifest.MapRules`, docs/design/repo-manifest/README.md): references resolve,
no cycle in `uses`, `runs_in` or `ships_with`, one owner per file.
