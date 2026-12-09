# cycle: manifest report (v3, haiku dry run)

## Projects
- cycle (.): root Gradle build; format (ktlintCheck, covers build-logic), lint, compile, shell tests for scripts/release and .githooks
- :app (app): unit + screenshot tests, Cycle APK
- :app-catalog (app-catalog): unit + screenshot tests, Cycle Catalog APK
- :core:designsystem: screenshot + unit tests, wider run for core:ui, app-catalog, app
- :core:data: unit tests (Robolectric)
- :core:domain: unit tests, wider run for core:data
- :core:model: unit tests, wider run for core:domain and core:data
- :core:ui: library, no test sources (see unsure)

## Unsure
- Root "cycle" is a project only so repo-wide Gradle tasks have a home. Its files are everything outside the modules, including build-logic and scripts.
- ktlint is in `format`, assembleDebug in `types`, android lint in `lint`. All run from root (dir root) because Gradle runs them repo-wide.
- Android SDK platform 37 is in install (sdkmanager, as CI does). local.properties is not written: WORKFLOW.md's after_create has fallback logic for ANDROID_HOME, so I left it to Symphony's workspace hook.
- app-catalog artifact omitted: no build output path is stated in the repo.
- Network hosts (dl.google.com, plugins.gradle.org, api.foojay.io) come from settings.gradle.kts repositories and the foojay resolver. Not checked against a lockfile.
- Build commands for the apps use the WORKFLOW.md and CI forms; no release signing is recorded (it is secrets, and release.yml is not a PR check).
- :core:ui has no test sources. AGENTS.md says its check is testDebugUnitTest, which runs nothing; I did not add a test entry for it.

## CI looks mistaken or wasteful
- Job build runs `./gradlew lint` unscoped, on every module, on every PR. Slow; no fault, but no per-module scoping.
- `testDebugUnitTest` on :core:ui and the core modules runs trivially where there are no tests (core:ui). Harmless, but it hides that core:ui is untested.

## Not covered by the manifest
- .github/workflows/release.yml: runs after CI on main, not a PR check. Not in ci.
- actionlint: AGENTS.md says workflow changes are checked with it, but no CI step or pinned version runs it. Not mapped.
- scripts/release/changelog.sh and linear_update.sh have no product entry; the root project's tooling product has no repository-given name.

## Anything the schema has no place for
- core:ui to app dependency (AGENTS.md map): wider exists only on tests, and core:ui has no tests.
- Sandbox JAVA_HOME and Gradle java.io.tmpdir workaround (AGENTS.md Validation, README Agent sandbox): environment of the operator, not the repo.
- Git hook activation via core.hooksPath is a prepare step, but its per-clone wording is in AGENTS.md only.
- Dependency-module map for runs beyond tests (AGENTS.md) is prose; only expressed through wider.
- No app run environment (app.start/ready): no compose file or dev script; installDebug needs a device.
