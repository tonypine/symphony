# cycle: manifest report

## Projects (9)
- `cycle` (.): root; release shell scripts, pre-push hook and their shell tests, actionlint on workflows, repo-wide ktlintCheck for root scripts.
- `build-logic`: included build of Gradle convention plugins; ktlint only, through the root `:ktlintCheck`.
- `:app`: Cycle Android app (com.tonypine.cycle); ktlint, Android Lint, assembleDebug, JUnit/Robolectric + Roborazzi screenshots.
- `:app-catalog`: Cycle Catalog Android app (com.tonypine.cycle.catalog); same boxes as `:app`.
- `:core:designsystem`: Compose Foundation design system; same boxes, screenshot tests.
- `:core:ui`: Android library, no sources or tests yet; boxes kept because AGENTS.md names its check.
- `:core:model`, `:core:domain`: pure Kotlin JVM modules; ktlint, Android Lint, `test`.
- `:core:data`: Room + DataStore Android library; Robolectric tests incl. migration tests over `schemas/`.

## Unsure
- JVM modules: `testDebugUnitTest` there is a plain alias task, so `--tests` cannot go on it; I used `:core:model:test` / `:core:domain:test` for targeted runs.
- `--tests '*%'` follows AGENTS.md's `--tests '*CycleTextFieldTest'`; assumes `{test_names}` gives a class name (simple or qualified both match).
- `requires: android-sdk 37` left off the JVM modules; any Gradle invocation configures the Android modules too, so they may need the SDK anyway.
- Network hosts dl.google.com, plugins.gradle.org, api.foojay.io are what `google()`, `gradlePluginPortal()` and the foojay resolver plugin in settings.gradle.kts resolve to; only services.gradle.org is written literally.
- `assembleDebug` mapped as `types` for all five Android modules (CI's root task runs in each); README says it "builds app and app-catalog".
- build-logic has a ktlint check but no fix: root `ktlintFormat` does not depend on build-logic's, and no command for it is written anywhere.
- actionlint is named in AGENTS.md but nothing in the repo installs or pins it.
- Install step copies after_create's `./gradlew --quiet assembleDebug writeRobolectricDeps`; the assembleDebug part makes install a full build.
- No `app` environment: the repo only says `./gradlew :app:installDebug` on a connected device/emulator, with no start or ready signal.

## CI that looks mistaken
- Nothing clearly wrong. CI pins `platforms;android-37.0` by hand; a comment says to keep it in step with compileSdk.

## CI not covered
- `release.yml` (after CI succeeds on a push to main, not a PR check): signed `assembleRelease` of both apps, apksigner/aapt2 verification, GitHub Release, Linear update. Not in `ci` or any box.
- CI "Upload reports" step (artifact upload on failure): not a check.

## Schema has no place for
- A repo-wide wider run: AGENTS.md's full set for build-logic / libs.versions.toml changes is attached to `:app`'s tests only.
- Host-specific env the repo asks for in the macOS agent sandbox: `JAVA_HOME=/Library/Java/JavaVirtualMachines/temurin-21.jdk/Contents/Home` and `JAVA_TOOL_OPTIONS=-Djava.io.tmpdir=$TMPDIR`, and the QA playbook's `ANDROID_USER_HOME`/`--no-daemon` build env.
- A check that a build regenerates committed files (Room `schemas/*.json` exported by KSP); no repo command checks it, so no `generated` entry.
