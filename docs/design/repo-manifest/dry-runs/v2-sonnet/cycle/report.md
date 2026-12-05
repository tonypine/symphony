# Cycle manifest report

## Projects (8)
- cycle (.): root; ktlint, actionlint, the three shell test scripts (hooks, release scripts)
- app: Android app; Gradle lint, assembleDebug, Robolectric + Roborazzi tests
- app-catalog: design system catalog app; same boxes
- core-data: Room/DataStore; lint, assembleDebug, Robolectric tests
- core-designsystem: Compose tokens/components; lint, assembleDebug, Robolectric + screenshot tests
- core-domain: pure Kotlin; lint, tests
- core-model: pure Kotlin; lint, tests
- core-ui: Android library; lint, assembleDebug; no tests (core/ui has no src/test)

## Unsure about
- Per-module lint/types/tests commands (`:app:lint`, `:core:data:assembleDebug`) are decomposed from CI's root `./gradlew lint ... assembleDebug`; the repo itself only runs them root-wide.
- ktlint runs root-wide (`./gradlew ktlintCheck`), no per-file mode; its `when` globs come from `.githooks/pre-push needs_ktlint`. Lint and types have no `when`; they run on the project's own files.
- Test `when` lists follow AGENTS.md's module dependents map. Targeted `--tests` runs are not mapped (unclear how `{test_names}` expands with no names); whole-module `verifyRoborazziDebug`/`testDebugUnitTest` used instead.
- `environments.app`: ready command `adb shell pm path com.tonypine.cycle` is mine (from application_ids in WORKFLOW.md), the repo gives none. No stop step.
- `network` hosts follow from `google()`, `gradlePluginPortal()`, foojay plugin, wrapper URL; hostnames are not written in any file.
- Gradle needs JDK 21 and `ANDROID_HOME`; the manifest has no way to say ANDROID_HOME itself.
- actionlint is only named in AGENTS.md prose, not in CI; the host needs it installed.

## CI looks mistaken / odd
- AGENTS.md says JVM modules run `test`, and the example command uses `testDebugUnitTest`; JvmLibraryConventionPlugin aliases it, so both work.
- The wider full-set run (AGENTS.md) is attached to core-designsystem only.

## CI runs that the manifest does not cover
- release.yml (workflow_run after CI on main; signing and Linear secrets): listed in unmapped.
- Upload reports step: ci `none`.

## Anything the schema has no place for
- The repo's whole-repo Gradle runs (ktlintCheck, lint, full set) belong to no one project; `wider` hangs on one project's test runner.
- Android emulator app flow: WORKFLOW.md's `android_app` playbook (build command, `apk_path`, `application_ids`) has no fields; only start/ready fit.
- Room schema files committed as build output (generated box needs a command the repo does not state).
- Dependency map between modules (`projects.*`) is only expressible as hand-written `when` globs.
