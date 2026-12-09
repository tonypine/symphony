# cycle manifest report

(Written by the scan session and saved by the coordinator, since the subagent's Write tool refused report files.)

## Projects listed
- cycle (root): ktlint format, Android Lint, `assembleDebug` as types, and three shell test runners (changelog script, Linear update script, pre-push hook).
- build-logic and :convention: `lint`, `types` and `tests` set to `[]`. ktlint is inherited from the root, whose `ktlintCheck` depends on the included build.
- :app: frontend android (com.tonypine.cycle), Roborazzi verify.
- :app-catalog: frontend android (com.tonypine.cycle.catalog), Roborazzi verify.
- :core:designsystem, :core:ui, :core:model, :core:domain, :core:data: tests, with `wider` runs of dependents taken from AGENTS.md.
- Facts projects left as libraries with no boxes of their own: 0. All 10 non-root projects are listed.

## Unsure
- AGENTS.md contradicts itself for :core:model and :core:domain. The prose says the pure Kotlin modules run `test`, but its example runs `:core:model:testDebugUnitTest`. Used `test`, since both modules apply `cycle.jvm.library`.
- Gradle test commands run the whole module. AGENTS.md has a per-class form (`--tests '*X' -Proborazzi.test.verify=true`), but it names the module, so it was not turned into `{test_names}`.
- `cost: fast` for ktlint rests on the pre-push script comment (1 to 3 seconds with a warm daemon).
- No `related` on the Roborazzi runners, because the runner does not map sources to tests.
- `requires: android-sdk 37` comes from `platforms;android-37.0` in ci.yml.

## CI that looks mistaken
- Nothing clearly wrong. CI runs `lint` and `assembleDebug` from the root, which covers every module. The release job only runs after CI passes on main.

## Unclassified entries
- `.ai/skills` (1 python file): under `ignore` on the root project; an agent skill helper with no check.
- `.githooks` and `scripts/release` (shell): covered by the shell test runners. Both listed in `unmapped`, because no shell formatter or linter is configured.

## Facts that look wrong
- None. `workspace.install` has no lockfile install, because Gradle has no lockfile. The wrapper properties are the only lockfile entry.

## CI the manifest does not cover
- The release and linear-update jobs are mapped with box `none`. They build and publish releases rather than check code.
- `actionlint` is named in AGENTS.md but not run in CI. In `unmapped`: no config, install step or job names it.
- `checkNoMaterialDependencies` runs inside `assembleDebug`, so the types box covers it.

## Schema gaps
- `ci.trigger` has no form for `workflow_run`. Written as a quoted string.
- No place for the QA build in WORKFLOW.md (`android_app.build` runs `:app:assembleDebug` and leaves app-debug.apk). `environments.app` requires `start` and `ready`, which an APK does not have.
