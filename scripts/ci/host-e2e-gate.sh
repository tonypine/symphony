#!/bin/sh
# The required check of a host end-to-end workflow (its gate job): passes when the map was read
# and the scenario's job passed or was skipped (the change reaches nothing it covers), and fails
# otherwise.
#
#   sh scripts/ci/host-e2e-gate.sh <changes result> <job result> <job name> [--cancel-superseded]
#
# A job that reads `cancelled` while the run is not cancelled either never ran or ran and stopped.
# One that never got a runner was superseded: a newer run took its place in the queue of its
# concurrency group (one pending job per group). With --cancel-superseded the gate cancels its run
# then, so the check reads cancelled, not failed, and the PR watcher runs it again. One that ran
# on a runner timed out or was stopped: the gate fails, and nothing runs it again on its own.
#
# The job's runner is read from GitHub (`gh api`, GITHUB_REPOSITORY and GITHUB_RUN_ID); GATE_GH
# names another command for the tests.
set -u

changes="$1" result="$2" job="$3" cancel_superseded="${4:-}"
gh_command="${GATE_GH:-gh}"

echo "changes: $changes"
echo "$job: $result"
[ "$changes" = "success" ] || { echo "the map could not be read: the gate fails"; exit 1; }

case "$result" in
  success | skipped) exit 0 ;;
  cancelled) ;;
  *) exit 1 ;;
esac

runner="$($gh_command api "repos/$GITHUB_REPOSITORY/actions/runs/$GITHUB_RUN_ID/jobs" \
  --jq ".jobs[] | select(.name == \"$job\") | .runner_name // \"\"")" || {
  echo "$job was cancelled, and which runner it had could not be read: the gate fails"
  exit 1
}

if [ -n "$runner" ]; then
  echo "::error::$job ran on $runner and was cancelled: it timed out or was stopped"
  exit 1
fi

echo "::warning::$job never got a runner: a newer run took its place in the queue"
if [ "$cancel_superseded" = "--cancel-superseded" ]; then
  $gh_command run cancel "$GITHUB_RUN_ID" --repo "$GITHUB_REPOSITORY" || true
  sleep "${GATE_CANCEL_WAIT:-60}"
fi
exit 1
