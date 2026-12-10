# cycle: scan report

## Projects
- root (`.`): root build scripts and `build-logic` (ktlint); shell tests for `scripts/release` and `.githooks`.
- app (`app`): the Cycle Android app; ktlint, Android Lint, assembleDebug, Robolectric + Roborazzi tests.
- app-catalog (`app-catalog`): design-system catalog app; same boxes as app.
- core-designsystem (`core/designsystem`): Compose components; same boxes, plus a wider run over its dependents.
- core-ui (`core/ui`): empty Android library (only build.gradle.kts); format, lint, types, no tests.
- core-data (`core/data`): Room + DataStore; Robolectric tests; `schemas/` ignored (Room export).
- core-domain, core-model (`core/domain`, `core/model`): pure Kotlin JVM modules; ktlint, lint, JUnit via `test`.

## Unsure
- Gradle modules run from the repo root, but the schema runs commands in the project path, so module commands call `../gradlew` or `../../gradlew` with an absolute task path (`:core:data:...`). The repo itself never calls gradlew from a subdirectory.
- No box takes `{files}`: ktlint, Lint and compile are Gradle tasks with no file arguments. ktlint is marked fast (incremental, 1 to 3 s with a warm daemon per `.githooks/pre-push`), Lint and assembleDebug slow.
- `--tests '{test_names}'`: Gradle needs one `--tests` per name. How Symphony expands `{test_names}` for several classes is undefined.
- JUnit output is a directory of XML files (`build/test-results/<task>`), not one file.
- Android Lint output marked `lines`; Lint mostly prints a summary and writes HTML/XML reports, so file/line parsing may find little. AGP can write SARIF but the repo does not turn it on.
- Types box uses per-module `assembleDebug` (cited from CI). JVM modules have no `assembleDebug` and nothing in the repo names their compile task, so they have no types box; their tests compile them.
- Root `:ktlintFormat` does not reach `build-logic` (only `ktlintCheck` is wired to the included build), so the root fix may leave build-logic violations.
- Install: no lockfile, so nothing is frozen. The install step is `after_create`'s `assembleDebug writeRobolectricDeps`; whether it also fetches every test-only dependency (Roborazzi, Room testing) for an offline sandbox is not certain.
- Network hosts are inferred from the repositories named in settings files (google, gradlePluginPortal, foojay), not from a list in the repo.
- Host `linux`, as CI runs ubuntu. Symphony actually runs agents for this repo on macOS, where AGENTS.md needs `JAVA_HOME=/Library/Java/.../temurin-21.jdk/...` and `-Djava.io.tmpdir=$TMPDIR`; those are macOS paths, so they are not in `workspace.env`.

## CI not covered
- `actionlint` on workflows (AGENTS.md only, not CI, nothing installs it): unmapped.
- release.yml (signed release APKs, apksigner, Linear update): runs after CI on main, not a PR check.
- `build` is one CI job running format, lint, types and tests together; it appears four times in `ci`, once per box, with no project.

## Schema gaps
- No way to say "run from the repo root" per project; Gradle multi-module repos need it.
- Tests have no `when`: a change to `src/test/screenshots/*.png` (Roborazzi references) or to `src/main` of the same module should trigger the screenshot verify, and `related` cannot express it for Gradle.
- No cross-project test link: core-ui has no tests but a change to it must run `:app:verifyRoborazziDebug` (AGENTS.md dependents map). Only `wider` on a project with its own runner can carry it.
- Shell tests: no `related` from `scripts/release/changelog.sh` to `changelog_test.sh` (same-name convention), and `run` needs a shell loop to run several files.
- No place for the screenshot re-record command (`recordRoborazziDebug`), which agents need after an intended UI change.
- No place for workspace setup that is not install: `git config core.hooksPath .githooks`, `local.properties` with `sdk.dir`.
- No place for an Android SDK requirement beyond a free-form runtime entry.
