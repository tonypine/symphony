#!/bin/sh
# Tests scripts/ci/host-e2e-gate.sh with a stand-in gh:
#   sh scripts/ci/host-e2e-gate-test.sh
set -u

script="$(cd "$(dirname "$0")" && pwd)/host-e2e-gate.sh"
scratch="$(mktemp -d "${TMPDIR:-/tmp}/gate-test.XXXXXX")"
trap 'rm -rf "$scratch"' EXIT
failures=0

# The stand-in gh prints $RUNNER, or fails with READ_FAILS=1.
cat >"$scratch/gh" <<'GH'
#!/bin/sh
[ "${READ_FAILS:-0}" = 1 ] && exit 1
printf '%s\n' "${RUNNER:-}"
GH
chmod +x "$scratch/gh"
export GATE_GH="$scratch/gh" GITHUB_REPOSITORY=o/r GITHUB_RUN_ID=1

expect() {
  name="$1" status="$2" needle="$3"; shift 3
  output="$(sh "$script" "$@" 2>&1)"
  actual=$?
  if [ "$actual" -ne "$status" ] || ! printf '%s' "$output" | grep -q "$needle"; then
    echo "FAIL $name: status $actual, output: $output"
    failures=$((failures + 1))
  else
    echo "ok   $name"
  fi
}

expect "a passed job passes" 0 "e2e: success" success success e2e
expect "a skipped job passes" 0 "e2e: skipped" success skipped e2e
expect "an unread map fails" 1 "map could not be read" failure skipped e2e
expect "a failed job fails" 1 "e2e: failure" success failure e2e
RUNNER="" expect "a job that never got a runner was superseded: it fails" 1 "never got a runner" success cancelled e2e
RUNNER="runner-1" expect "a job that ran and was cancelled timed out: it fails" 1 "ran on runner-1 and was cancelled" success cancelled e2e
READ_FAILS=1 expect "an unread runner fails" 1 "could not be read" success cancelled e2e

[ "$failures" -eq 0 ] || { echo "$failures failed"; exit 1; }
echo "all passed"
