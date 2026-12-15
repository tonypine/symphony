#!/usr/bin/env bash
# Checks the argument contract of rel/overlays/bin/symphony-app without a real
# release: a fake release tree whose `erl` prints its argv. The arguments after
# `-extra` must be exactly the caller's, and SYMPHONY_RELEASE_ROOT the release root.
set -euo pipefail

repo="$(cd "$(dirname "$0")/../.." && pwd -P)"
launcher="$repo/rel/overlays/bin/symphony-app"
work="$(mktemp -d "${TMPDIR:-/tmp}/symphony-launcher-test.XXXXXX")"
trap 'rm -rf "$work"' EXIT
failures=0

# Lays out a fake release under $1: ERTS 99.1, release 1.2.3.
make_release() {
  local root="$1"
  mkdir -p "$root/erts-99.1/bin" "$root/releases/1.2.3" "$root/lib"
  # Mix writes this file without a trailing newline.
  printf '99.1 1.2.3' > "$root/releases/start_erl.data"
  cat > "$root/erts-99.1/bin/erl" <<'ERL'
#!/bin/sh
printf 'ROOT=%s\n' "$SYMPHONY_RELEASE_ROOT"
for arg in "$@"; do printf '%s\n' "$arg"; done
ERL
  chmod +x "$root/erts-99.1/bin/erl"
}

# Runs <program> <args...> and checks the fake erl's output for release root $1.
check() {
  local name="$1" root="$2" program="$3"
  shift 3
  local expected actual
  expected="$(
    printf 'ROOT=%s\n' "$root"
    printf '%s\n' -boot "$root/releases/1.2.3/start" -boot_var RELEASE_LIB "$root/lib" \
      -config "$root/releases/1.2.3/sys" -args_file "$root/releases/1.2.3/vm.args" \
      -mode embedded -noshell -extra
    for arg in "$@"; do printf '%s\n' "$arg"; done
  )"
  actual="$("$program" "$@")"
  if [ "$actual" = "$expected" ]; then
    echo "ok - $name"
  else
    echo "not ok - $name"
    diff <(echo "$expected") <(echo "$actual") || true
    failures=$((failures + 1))
  fi
}

# Inside the release, as bin/symphony-app.
release="$work/release"
make_release "$release"
mkdir -p "$release/bin"
cp "$launcher" "$release/bin/symphony-app"
release="$(cd "$release" && pwd -P)"

check "check --config" "$release" "$release/bin/symphony-app" check --config "/tmp/x.yml"
check "--config --port" "$release" "$release/bin/symphony-app" --config "/tmp/x.yml" --port 4040
check "argument with spaces" "$release" "$release/bin/symphony-app" check --config "/tmp/my settings/s y.yml"
check "no arguments" "$release" "$release/bin/symphony-app"

# In the app bundle: Resources/symphony next to Resources/symphony-release/.
resources="$work/App.app/Contents/Resources"
mkdir -p "$resources"
make_release "$resources/symphony-release"
cp "$launcher" "$resources/symphony"
bundle_root="$(cd "$resources/symphony-release" && pwd -P)"

check "bundle layout" "$bundle_root" "$resources/symphony" --config "/tmp/x.yml" --port 4040

# Through symlinks, absolute and relative, to the bundled launcher.
mkdir -p "$work/links/nested"
ln -s "$resources/symphony" "$work/links/symphony"
ln -s ../symphony "$work/links/nested/symphony"
check "absolute symlink" "$bundle_root" "$work/links/symphony" check --config "/tmp/a b.yml"
check "chained relative symlink" "$bundle_root" "$work/links/nested/symphony" check --config "/tmp/x.yml"

# With runtime config, -config points at a writable copy of sys.config in RELEASE_TMP.
printf '%%%% RUNTIME_CONFIG=true\n[].\n' > "$release/releases/1.2.3/sys.config"
config="$(RELEASE_TMP="$work/rt" "$release/bin/symphony-app" check | sed -n '/^-config$/{n;p;}')"
if [[ "$config" == "$work/rt/symphony-1.2.3-"*.runtime ]] && cmp -s "$config.config" "$release/releases/1.2.3/sys.config"; then
  echo "ok - runtime config copied to RELEASE_TMP"
else
  echo "not ok - runtime config copied to RELEASE_TMP (got -config $config)"
  failures=$((failures + 1))
fi
rm "$release/releases/1.2.3/sys.config"

# `host ssh`: the release (a fake that records its calls and hands over a command) starts the session,
# the launcher runs the command with its own streams and has its end recorded, and the status is the
# command's.
session="$work/session"
make_release "$session"
mkdir -p "$session/bin"
cp "$launcher" "$session/bin/symphony-app"
cat > "$session/erts-99.1/bin/erl" <<'ERL'
#!/bin/sh
while [ "$1" != -extra ]; do shift; done
shift
echo "$*" >> "$CALLS"
echo "noise of the release"
[ "$2" = ssh-ended ] && exit "${END_STATUS:-0}"
[ -z "$(cat)" ] || echo "the release read the command's input" >> "$CALLS"
[ -z "${REFUSED:-}" ] || { echo "no such host" >&2; exit 1; }
[ -d "$SYMPHONY_HOST_SSH_HANDOFF" ] && echo "$SYMPHONY_HOST_SSH_HANDOFF" > "$CALLS.folder"
cat "$HANDED_OVER" > "$SYMPHONY_HOST_SSH_HANDOFF/ssh.sh"
echo ssh_1 > "$SYMPHONY_HOST_SSH_HANDOFF/session"
ERL
export CALLS="$work/calls" HANDED_OVER="$work/handed-over.sh"

# Compares what a `host ssh` gave (standard output, status, the release's calls) with what it should.
check_session() {
  local name="$1" expected="$2" actual
  actual="$(cat "$work/out")|$status|$(tr '\n' ';' < "$CALLS")"
  if [ "$actual" = "$expected" ] && { [ ! -f "$CALLS.folder" ] || [ ! -e "$(cat "$CALLS.folder")" ]; }; then
    echo "ok - $name"
  else
    echo "not ok - $name (got $actual)"
    failures=$((failures + 1))
  fi
  rm -f "$CALLS" "$CALLS.folder"
}

echo 'cat; echo " and an error" >&2; exit 7' > "$HANDED_OVER"
status=0
printf 'the input' | "$session/bin/symphony-app" host ssh vm -- cat > "$work/out" 2> "$work/err" || status=$?
check_session "host ssh keeps the streams and the status" "the input|7|host ssh vm -- cat;host ssh-ended ssh_1 7;"
grep -q "and an error" "$work/err" || { echo "not ok - host ssh keeps standard error"; failures=$((failures + 1)); }

status=0
"$session/bin/symphony-app" host screenshot vm desk.png < /dev/null > "$work/out" 2> /dev/null || status=$?
check_session "host screenshot runs as host ssh does" "|7|host screenshot vm desk.png;host ssh-ended ssh_1 7;"

status=0
END_STATUS=1 "$session/bin/symphony-app" host ssh vm -- cat < /dev/null > "$work/out" 2> /dev/null || status=$?
check_session "an end that is not recorded leaves the status" "|7|host ssh vm -- cat;host ssh-ended ssh_1 7;"

status=0
REFUSED=1 "$session/bin/symphony-app" host ssh vm < /dev/null > "$work/out" 2> "$work/err" || status=$?
check_session "a refused host ssh runs nothing" "|1|host ssh vm;"
grep -qx "no such host" "$work/err" || { echo "not ok - a refusal is on standard error"; failures=$((failures + 1)); }

# Ctrl-C reaches the whole foreground group: the command ends, and its end is still recorded.
# shellcheck disable=SC2016 # expanded by the handed-over script
echo 'kill -INT "$PPID"; kill -INT $$; sleep 5' > "$HANDED_OVER"
status=0
"$session/bin/symphony-app" host ssh vm < /dev/null > "$work/out" 2> /dev/null || status=$?
check_session "Ctrl-C ends the command, and its end is recorded" "|130|host ssh vm;host ssh-ended ssh_1 130;"

# No release next to the launcher.
mkdir -p "$work/empty/bin"
cp "$launcher" "$work/empty/bin/symphony-app"
if "$work/empty/bin/symphony-app" check 2>/dev/null; then
  echo "not ok - missing release fails"
  failures=$((failures + 1))
else
  echo "ok - missing release fails"
fi

[ "$failures" -eq 0 ]
