#!/bin/sh
# Which groups of Mac checks (.github/workflows/macos-checks.yml) a pull request needs, from the
# paths it changed, one per line on stdin. Prints `<group>=true|false` for each group and `any`,
# as GitHub's step outputs. The first argument is the conclusion of the release gate's last run on
# main: while it is `failure`, every group runs, so a pull request proves a fix for a check its own
# paths would skip, and nothing merges onto a red main unchecked.
#
# A group listed here with too few paths skips a check a change needed, here and in main's release gate, which asks
# the same list (mac-checks-left.sh; `smoke` and `update` run there whatever changed). When unsure, list the path.
set -eu

gate="${1:-}"
build=false unit=false sandbox=false helpers=false update=false smoke=false installer=false e2e=false places=false
all() { build=true unit=true sandbox=true helpers=true update=true smoke=true installer=true e2e=true places=true; }

while IFS= read -r path; do
  case "$path" in
    # The checks themselves, and what the desktop steps run under: prove the whole set.
    .github/workflows/macos-ci.yml | .github/workflows/macos-checks.yml | scripts/ci/mac-check-groups.sh | scripts/ci/desktop-lock.sh | scripts/ci/desktop-step.sh | \
      scripts/ci/mac-app-places.sh) all ;;
  esac
  case "$path" in
    macos/Sources/* | macos/Gallery/* | macos/Package.swift | macos/Makefile | macos/Info.plist | macos/Resources/* | .xcode-version) build=true ;;
  esac
  case "$path" in
    # The catalog and its counterpart table are read by the unit tests (DesignTokensCatalogTests,
    # CatalogCounterpartsTests): an entry added to the catalog alone must meet them.
    macos/Sources/* | macos/Tests/* | macos/Package.swift | test/fixtures/api/* | .xcode-version | docs/design/catalog/* | \
      docs/design/catalog-counterparts.md) unit=true ;;
    # What Symphony reads a Swift file's tests with, which the unit tests' job compares with Swift's own list.
    lib/symphony_elixir/test_runner/swift_tests.ex | lib/symphony_elixir/test_runner/source_code.ex | lib/symphony_elixir/test_runner/build_condition.ex | \
      scripts/ci/swift-tests-check.exs | test/fixtures/swift_tests/*) unit=true ;;
  esac
  case "$path" in
    # The sandbox step builds the small package with the env Symphony gives a session: not the app.
    test/fixtures/swift_tests/* | .xcode-version | lib/symphony_elixir/agent_tmp_dir.ex) sandbox=true ;;
  esac
  case "$path" in
    scripts/ci/* | scripts/qa/* | test/support/* | macos/Resources/update-helper.sh | macos/Tests/update-helper-test.sh | .xcode-version) helpers=true ;;
  esac
  case "$path" in
    macos/Resources/update-helper.sh | macos/Sources/*/Update* | macos/Sources/*/AutoUpdate* | macos/Sources/*Updater* | macos/Tests/e2e/* | macos/Info.plist | macos/Makefile | rel/* | mix.exs | mix.lock | \
      macos/UITests/SymphonyE2ETests/UpdateRestartTests.swift | macos/UITests/project.yml | macos/Sources/*/QANotification* | \
      scripts/release/* | test/support/macos_release/* | test/support/stubs/* | lib/symphony_elixir/tracker/memory.ex | .xcode-version) update=true ;;
  esac
  case "$path" in
    rel/* | mix.exs | mix.lock | mise.toml | Makefile | config/config.exs | config/runtime.exs | lib/symphony_elixir/cli.ex | lib/symphony_elixir/paths.ex | \
      lib/symphony_elixir/release_node.ex | lib/symphony_elixir/release_cookie.ex | scripts/release/* | .xcode-version | macos/Package.swift | \
      macos/Info.plist | macos/Makefile | symphony.yml | .github/workflows/release.yml | .github/workflows/release-checks.yml | .github/workflows/release-publish.yml) smoke=true ;;
  esac
  case "$path" in
    scripts/install-macos.sh) installer=true ;;
  esac
  case "$path" in
    # The app, and the end-to-end tests that drive it on the API fixtures (macos/UITests/SymphonyE2ETests/HomeTests.swift).
    macos/Sources/* | macos/UITests/* | macos/Package.swift | macos/Makefile | macos/Info.plist | macos/Resources/* | \
      macos/Tests/Fixtures/director-app/* | .symphony/manifest.yml | .xcode-version) e2e=true ;;
  esac
  case "$path" in
    # The manifest names the app's places, the files each one's screen is made of and those of the code that opens them
    # (repo_manifests_test.exs holds this list to it); which places a change reaches is read in the job
    # (scripts/ci/mac-app-places.sh).
    macos/Sources/* | .symphony/manifest.yml | lib/symphony_elixir/ui_driver/place_opening.ex | lib/symphony_elixir/ui_driver/place_check.ex | \
      adapters/macos-appium/lib/app_requests.mjs | scripts/ci/mac-ui-adapter.sh) places=true ;;
  esac
done

if [ "$gate" = failure ]; then all; fi

any=false
for value in $build $unit $sandbox $helpers $update $smoke $installer $e2e $places; do
  if [ "$value" = true ]; then any=true; fi
done

for group in any build unit sandbox helpers update smoke installer e2e places; do
  eval "echo \"$group=\$$group\""
done
