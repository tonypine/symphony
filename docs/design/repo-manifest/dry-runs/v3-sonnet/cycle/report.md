# Cycle manifest report

## Projects
- cycle (.): root build scripts, build-logic (included build, tooling, ktlint via root `:ktlintCheck`), shell tests for hooks and release scripts
- :app (app): Android frontend com.tonypine.cycle, Roborazzi screenshot tests
- :app-catalog (app-catalog): Android frontend, design-system catalog, screenshot tests
- :core:data (core/data): Room + DataStore library, Robolectric tests
- :core:designsystem (core/designsystem): Compose design system library, screenshot tests
- :core:domain (core/domain): pure Kotlin library, JUnit
- :core:model (core/model): pure Kotlin library, JUnit
- :core:ui (core/ui): Android library, no tests yet

## Unsure
- `tool: gradle` for ktlint: it runs through the ktlint Gradle plugin, so the `ktlint` reader's flags would not apply. Chose `gradle`.
- ktlint is `fast` on the pre-push hook comment (1 to 3 s warm daemon); a cold run is slower.
- Test names use `--tests '*%'` (AGENTS.md shows `'*CycleTextFieldTest'`); `-Proborazzi.test.verify=true` comes from AGENTS.md.
- `wider` (dependents run) triggers on `src/main/**` and `build.gradle.kts` of the module: AGENTS.md says "touched", my reading of "touched" for code.
- Install step copies WORKFLOW.md's `assembleDebug writeRobolectricDeps`; assembleDebug there is only a warm-up.
- JVM modules (:core:model, :core:domain) get no `types` box: no repository command compiles them alone.
- No `generated` box: Room schemas are exported by the build, but no file names a command or a staleness check.
- No `environments.app`: the repo gives no way to run the app (emulator install is in Symphony's own WORKFLOW.md playbook, not a repo script).

## CI oddities
- CI runs one job `build` with a single gradle line for all modules; the manifest splits it per module, so the module-by-module tests are narrower than CI.
- CI installs `platforms;android-37.0` because the runner lags; the manifest copies the step with `$ANDROID_HOME`.
- Release job signs with secrets; `RELEASE_*` secrets are not in the workspace (not needed by the boxes).

## CI the manifest does not cover
- release and linear-update jobs (box none): signed assembleRelease, apksigner checks, GitHub Release, Linear post.
- actionlint (AGENTS.md only, not CI): in `unmapped`, nothing installs it.
- "Upload reports" on failure: not a check.

## Anything the schema has no place for
- Build-cache or per-module Gradle task names that differ by module type (a JVM module has no `assembleDebug`; its `testDebugUnitTest` is an alias that cannot take `--tests`).
- Sandbox needs (`JAVA_HOME` path, `-Djava.io.tmpdir=$TMPDIR` in JAVA_TOOL_OPTIONS) from AGENTS.md and README: env that is Symphony host config, not a workspace fact.
- A dependents map between projects (designsystem -> ui, catalog, app): expressed only through `wider.run` strings.
