#!/bin/sh
# Tests scripts/ci/host-e2e-gate.sh with a stand-in gh:
#   sh scripts/ci/host-e2e-gate-test.sh
set -u

script="$(cd "$(dirname "$0")" && pwd)/host-e2e-gate.sh"
scratch="$(mktemp -d "${TMPDIR:-/tmp}/gate-test.XXXXXX")"
trap 'rm -rf "$scratch"' EXIT
failures=0

# The stand-in gh: `api` prints $RUNNER (or fails with READ_FAILS=1); `run cancel` leaves a mark.
cat >"$scratch/gh" <<'GH'
#!/bin/sh
case "$1" in
  api) [ "${READ_FAILS:-0}" = 1 ] && exit 1; printf '%s\n' "${RUNNER:-}" ;;
  run) touch "$SCRATCH/cancelled" ;;
esac
GH
chmod +x "$scratch/gh"
export GATE_GH="$scratch/gh" GATE_CANCEL_WAIT=0 SCRATCH="$scratch" GITHUB_REPOSITORY=o/r GITHUB_RUN_ID=1

expect() {
  name="$1" status="$2" needle="$3" cancelled="$4"; shift 4
  rm -f "$scratch/cancelled"
  output="$(sh "$script" "$@" 2>&1)"
  actual=$?
  marked=no; [ -e "$scratch/cancelled" ] && marked=yes
  if [ "$actual" -ne "$status" ] || ! printf '%s' "$output" | grep -q "$needle" || [ "$marked" != "$cancelled" ]; then
    echo "FAIL $name: status $actual, cancelled $marked, output: $output"
    failures=$((failures + 1))
  else
    echo "ok   $name"
  fi
}

expect "a passed job passes" 0 "mac-host: success" no success success mac-host --cancel-superseded
expect "a skipped job passes" 0 "mac-host: skipped" no success skipped mac-host --cancel-superseded
expect "an unread map fails" 1 "map could not be read" no failure skipped mac-host --cancel-superseded
expect "a failed job fails" 1 "mac-host: failure" no success failure mac-host --cancel-superseded
RUNNER="" expect "a job that never got a runner was superseded: the run is cancelled" 1 "never got a runner" yes success cancelled mac-host --cancel-superseded
RUNNER="" expect "without --cancel-superseded a superseded job only fails" 1 "never got a runner" no success cancelled e2e
RUNNER="ci-macos-1" expect "a job that ran and was cancelled timed out: it fails, the run is not cancelled" 1 "ran on ci-macos-1 and was cancelled" no success cancelled mac-host --cancel-superseded
READ_FAILS=1 expect "an unread runner fails" 1 "could not be read" no success cancelled mac-host --cancel-superseded

[ "$failures" -eq 0 ] || { echo "$failures failed"; exit 1; }
echo "all passed"
