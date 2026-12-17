#!/bin/sh
# Smoke-tests a packaged `symphony`: Symphony.app's launcher
# (Contents/Resources/symphony, next to the release in symphony-release/) or a
# release's bin/symphony-app. Prints each command's full
# output and exit code, so a failing release run shows what the binary did.
#
#   1. `symphony --help` prints its usage and exits 1.
#   2. `symphony check --config CONFIG` prints "Config OK" and exits 0, and
#      exits 1 when a worktree repo CONFIG names doesn't exist.
#   3. With a second instance of the binary running as the service, holding the
#      node name symphony@127.0.0.1, `check` still prints "Config OK" and exits 0,
#      and still exits 1 for broken YAML, an unknown key and a missing file.
#
# Each run gets a fresh HOME, so no state from an earlier run is reused. The
# release runs in place, and the release must be unchanged.
# `check` rejects a `strategy: worktree` repo that doesn't exist, so each fresh
# HOME gets an empty git repo at every `repo: ~/...` path CONFIG names.
# A fresh HOME has no login keychain, so Symphony keeps its secret store's key in a
# file: asking the Keychain for it opens a "Keychain Not Found" dialog that stays on
# the desktop and takes the clicks of whatever runs there next. A process the
# service started and left behind is ended, and fails the test.
# The run uses its own epmd port, so a Symphony already running on this machine
# neither blocks the service instance nor stands in for it, and its HTTPS listener for
# hosts takes a free port, so it never holds the one another Symphony here serves hosts on.
#
# BINARY may also be the `mix escript.build` escript (bin/symphony), as PR CI
# runs it. Only the release takes the node name, so for an escript step 3 runs
# the error cases without a service.
#
# Usage:
#   scripts/release/smoke_test.sh BINARY CONFIG
set -eu

if [ $# -ne 2 ]; then
  echo "usage: $0 BINARY CONFIG" >&2
  exit 2
fi

binary="$1"
config="$2"
failed=0
work="$(mktemp -d "${TMPDIR:-/tmp}/symphony-smoke.XXXXXX")"
service_pid=""
epmd=""
ERL_EPMD_PORT="$((20000 + $$ % 20000))"
export ERL_EPMD_PORT
export SYMPHONY_SECRETS_KEY_SOURCE=file SYMPHONY_HOSTS_PORT=0
# The worktree repos under HOME, as paths relative to it: `Projects/symphony`
# for `repo: ~/Projects/symphony`.
home_repos="$(sed -n 's|^[[:space:]]*repo:[[:space:]]*~/\([^[:space:]#]*\).*|\1|p' "$config")"
add_home_repos=1
# The release's launcher sits next to symphony-release/ (in the app) or in the
# release's bin/; anything else is the escript, which runs on the Erlang on PATH,
# found here with the real HOME: a version manager's shims may not resolve under
# a fresh one.
escript=0
binary_dir="$(cd "$(dirname "$binary")" && pwd -P)"
release=""
if [ -f "$binary_dir/symphony-release/releases/start_erl.data" ]; then
  release="$binary_dir/symphony-release"
elif [ -f "$binary_dir/../releases/start_erl.data" ]; then
  release="$(cd "$binary_dir/.." && pwd -P)"
else
  escript=1
  PATH="$(erl -noshell -eval 'io:put_chars(code:root_dir()), halt().')/bin:$PATH"
  export PATH
fi

# The pids of every process below `pid`.
descendants() {
  for child in $(pgrep -P "$1"); do
    echo "$child"
    descendants "$child"
  done
}

# Stops the service; what it started has 10 seconds to end with it.
stop_service() {
  [ -n "$service_pid" ] || return 0
  started="$(descendants "$service_pid")"
  kill "$service_pid" 2>/dev/null || true
  wait "$service_pid" 2>/dev/null || true
  service_pid=""
  for pid in $started; do
    seconds=0
    while [ "$seconds" -lt 10 ] && kill -0 "$pid" 2>/dev/null; do
      seconds=$((seconds + 1))
      sleep 1
    done
    if kill -0 "$pid" 2>/dev/null; then
      echo "::error::The symphony service left a process behind: $(ps -o pid=,command= -p "$pid")"
      kill "$pid" 2>/dev/null || true
      failed=1
    fi
  done
}

cleanup() {
  stop_service
  if [ -n "$epmd" ]; then
    "$epmd" -kill >/dev/null 2>&1 || true
  fi
  rm -rf "$work"
}
trap cleanup EXIT

# Creates an empty git repo at each of the config's worktree repos under HOME.
create_home_repos() {
  for repo in $home_repos; do
    git init -q "$1/$repo"
  done
}

# Lists the release's files with their sizes and modification times.
release_fingerprint() {
  find "$release" -type f -exec stat -f '%z %m %N' {} + | sort
}

# run EXPECTED_EXIT EXPECTED_TEXT ARGS...
run() {
  expected_exit="$1"
  expected_text="$2"
  shift 2
  home="$(mktemp -d "$work/home.XXXXXX")"
  if [ "$add_home_repos" -eq 1 ]; then
    create_home_repos "$home"
  fi
  echo "::group::$binary $*"
  set +e
  output="$(HOME="$home" "$binary" "$@" 2>&1)"
  code=$?
  set -e
  printf '%s\n' "$output"
  echo "exit code: $code"
  echo "::endgroup::"
  rm -rf "$home"

  if [ "$code" -ne "$expected_exit" ]; then
    echo "::error::symphony $* exited $code, expected $expected_exit."
    failed=1
  fi
  if ! printf '%s\n' "$output" | grep -qF "$expected_text"; then
    echo "::error::symphony $* did not print '$expected_text'."
    failed=1
  fi
}

# Starts the binary as the service in the background and waits until it has
# registered symphony@127.0.0.1 with epmd.
start_service() {
  service_home="$work/service-home"
  service_log="$work/service.log"
  mkdir -p "$service_home"
  create_home_repos "$service_home"
  echo "::group::$binary --config $config --port 0 (background service)"
  HOME="$service_home" "$binary" --config "$config" --port 0 >"$service_log" 2>&1 &
  service_pid=$!

  attempt=0
  while [ "$attempt" -lt 120 ]; do
    if [ -n "$epmd" ] && "$epmd" -names 2>/dev/null | grep -q '^name symphony '; then
      "$epmd" -names
      echo "::endgroup::"
      return 0
    fi
    if ! kill -0 "$service_pid" 2>/dev/null; then
      break
    fi
    attempt=$((attempt + 1))
    sleep 1
  done

  cat "$service_log"
  echo "::endgroup::"
  echo "::error::The symphony service did not register symphony@127.0.0.1 with epmd."
  return 1
}

if [ -n "$release" ]; then
  epmd="$(find "$release" -path '*/erts-*/bin/epmd' -type f | head -n 1)"
  release_fingerprint >"$work/release-before.txt"
fi

run 1 "Usage: symphony" --help
run 0 "Config OK" check --config "$config"

if [ -n "$home_repos" ]; then
  add_home_repos=0
  run 1 "workspaces.repo does not exist" check --config "$config"
  add_home_repos=1
fi

printf 'issues: [\n' >"$work/broken.yml"
sed 's/^issues:/issuez:/' "$config" >"$work/unknown-key.yml"

check_errors() {
  run 1 "Failed to parse symphony.yml" check --config "$work/broken.yml"
  run 1 "unknown symphony.yml key" check --config "$work/unknown-key.yml"
  run 1 "Symphony config file not found" check --config "$work/missing.yml"
}

if [ "$escript" -eq 1 ]; then
  check_errors
elif start_service; then
  run 0 "Config OK" check --config "$config"
  check_errors
else
  failed=1
fi

if [ -n "$release" ]; then
  stop_service
  release_fingerprint >"$work/release-after.txt"
  if ! diff -u "$work/release-before.txt" "$work/release-after.txt"; then
    echo "::error::The release under $release changed while symphony ran; it must run in place, read-only."
    failed=1
  fi
fi

exit "$failed"
