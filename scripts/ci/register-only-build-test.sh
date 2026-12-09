#!/bin/sh
# Tests scripts/ci/register-only-build.sh against a stub lsregister whose dump lists the app built
# here and two other copies of its bundle id. Run: sh scripts/ci/register-only-build-test.sh
set -eu

script="$(cd "$(dirname "$0")" && pwd)/register-only-build.sh"
tmp="$(mktemp -d "${TMPDIR:-/tmp}/register-only-build.XXXXXX")"
trap 'rm -rf "$tmp"' EXIT
tmp="$(cd "$tmp" && pwd -P)"
failed=0

app() {
  mkdir -p "$1/Contents"
  printf '<?xml version="1.0" encoding="UTF-8"?>\n<plist version="1.0"><dict><key>CFBundleIdentifier</key><string>%s</string></dict></plist>\n' "$2" > "$1/Contents/Info.plist"
}
app "$tmp/built/QaFixture.app" com.tonypine.symphony.qa-fixture

cat > "$tmp/lsregister" <<STUB
#!/bin/sh
echo "\$*" >> "$tmp/calls"
[ "\$1" = -dump ] || exit 0
cat <<DUMP
--------------------------------------------------------------------------------
path:                       /Users/admin/Library/Developer/Xcode/DerivedData/SymphonyWindowTests-a/Build/Products/Debug/QaFixture.app (0x7730)
name:                       QaFixture
identifier:                 com.tonypine.symphony.qa-fixture
--------------------------------------------------------------------------------
path:                       /Users/admin/Library/Developer/Xcode/DerivedData/With Space/QaFixture.app (0x78f0)
identifier:                 com.tonypine.symphony.qa-fixture
--------------------------------------------------------------------------------
path:                       $tmp/built/QaFixture.app (0x79bc)
identifier:                 com.tonypine.symphony.qa-fixture
--------------------------------------------------------------------------------
path:                       /System/Applications/Calculator.app (0xde0)
identifier:                 com.apple.calculator
--------------------------------------------------------------------------------
claim id:                   Viewer (0x1)
identifier:                 com.tonypine.symphony.qa-fixture
DUMP
STUB
chmod +x "$tmp/lsregister"

LSREGISTER="$tmp/lsregister" sh "$script" "$tmp/built/QaFixture.app" > "$tmp/out"
expected="-dump
-u /Users/admin/Library/Developer/Xcode/DerivedData/SymphonyWindowTests-a/Build/Products/Debug/QaFixture.app
-u /Users/admin/Library/Developer/Xcode/DerivedData/With Space/QaFixture.app
-f $tmp/built/QaFixture.app"
if [ "$(cat "$tmp/calls")" != "$expected" ]; then
  echo "FAIL lsregister calls:"; cat "$tmp/calls"; failed=1
fi
case "$(cat "$tmp/out")" in
  *"registered $tmp/built/QaFixture.app as the only com.tonypine.symphony.qa-fixture"*) ;;
  *) echo "FAIL output: $(cat "$tmp/out")"; failed=1 ;;
esac

if LSREGISTER="$tmp/lsregister" sh "$script" 2> /dev/null; then
  echo "FAIL no argument exited 0"; failed=1
fi

[ "$failed" = 0 ] && echo "register-only-build: ok"
exit "$failed"
