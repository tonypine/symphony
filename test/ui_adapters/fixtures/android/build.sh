#!/bin/sh
# Builds the Android fixture app (conformance.json's app_package) without Gradle, from the SDK's own
# tools: aapt2 for the manifest and the ids, javac and d8 for the code, zipalign and apksigner with a
# throwaway debug key. CI builds it (ui-adapters-ci.yml, `ui adapters (android: appium)`); nothing
# else does.
#
#   test/ui_adapters/fixtures/android/build.sh <out dir>
#
# Needs an SDK with build-tools;35.0.0 and platforms;android-35 (ANDROID_HOME, else the one adb on
# PATH is in, as the adapter finds it), and a JDK on PATH. Prints the APK's path.
set -eu

ANDROID_HOME="${ANDROID_HOME:-$(dirname "$(dirname "$(command -v adb)")")}"

here="$(cd "$(dirname "$0")" && pwd -P)"
out="$(mkdir -p "$1" && cd "$1" && pwd -P)"
tools="$ANDROID_HOME/build-tools/35.0.0"
platform="$ANDROID_HOME/platforms/android-35/android.jar"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

mkdir -p "$work/compiled" "$work/gen" "$work/classes" "$work/dex"
"$tools/aapt2" compile --dir "$here/res" -o "$work/compiled/res.zip"
"$tools/aapt2" link -I "$platform" --manifest "$here/AndroidManifest.xml" --java "$work/gen" \
  -o "$work/unsigned.apk" "$work/compiled/res.zip"
javac --release 11 -classpath "$platform" -d "$work/classes" \
  $(find "$here/src" "$work/gen" -name '*.java')
"$tools/d8" --lib "$platform" --min-api 29 --output "$work/dex" $(find "$work/classes" -name '*.class')
(cd "$work/dex" && zip -q "$work/unsigned.apk" classes.dex)
"$tools/zipalign" -f 4 "$work/unsigned.apk" "$work/aligned.apk"
keytool -genkeypair -keystore "$work/debug.keystore" -storepass android -keypass android -alias debug \
  -keyalg RSA -keysize 2048 -validity 1 -dname "CN=QA Fixture" > /dev/null 2>&1
"$tools/apksigner" sign --ks "$work/debug.keystore" --ks-pass pass:android --key-pass pass:android \
  --out "$out/qa-fixture.apk" "$work/aligned.apk"
echo "$out/qa-fixture.apk"
