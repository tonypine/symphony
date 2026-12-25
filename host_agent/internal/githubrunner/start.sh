#!/bin/bash
# Starts the job's own Docker, then GitHub's runner, as the image's user and with its configuration out of every command line.
set -u
configuration="$(cat /run/symphony/configuration)"
rm -f /run/symphony/configuration
dockerd > /var/log/dockerd.log 2>&1 &
for _ in $(seq 60); do
  docker info > /dev/null 2>&1 && break
  sleep 1
done
if ! docker info > /dev/null 2>&1; then
  echo "the job's Docker did not start:"
  tail -n 20 /var/log/dockerd.log
  exit 70
fi
# What the last job left in this Docker and in the caches is there only while it leaves room: the agent decides it before the
# start (prepareDisk in disks.go). Where the caches are, the container's environment says (cacheVariables in disks.go).
cache="$(dirname "$RUNNER_TOOL_CACHE")"
mkdir -p "$RUNNER_TOOL_CACHE"
chown runner:runner "$cache" "$RUNNER_TOOL_CACHE"
# GitHub's program reads it from its environment, and its jobs' steps do not inherit it. It stays in the program's starting
# environment, which a process of the same user can read (/proc/<pid>/environ): it registers the runner once, at the start,
# and is worth nothing after.
export ACTIONS_RUNNER_INPUT_JITCONFIG="$configuration"
export HOME=/home/runner USER=runner
# What setup actions read to know the system.
export ImageOS=ubuntu24
cd /home/runner || exit 71
exec setpriv --reuid=runner --regid=runner --init-groups "$@"
