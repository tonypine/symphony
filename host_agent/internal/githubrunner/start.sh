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
# The caches are kept for the repository's next jobs, and what a week of them left unused is not.
docker system prune --all --force --filter until=168h > /dev/null 2>&1
mkdir -p /opt/cache/tools
chown runner:runner /opt/cache /opt/cache/tools
# GitHub's program reads it from its environment, and its jobs' steps do not inherit it. It stays in the program's starting
# environment, which a process of the same user can read (/proc/<pid>/environ): it registers the runner once, at the start,
# and is worth nothing after.
export ACTIONS_RUNNER_INPUT_JITCONFIG="$configuration"
export HOME=/home/runner USER=runner RUNNER_TOOL_CACHE=/opt/cache/tools AGENT_TOOLSDIRECTORY=/opt/cache/tools
# What setup actions read to know the system.
export ImageOS=ubuntu24
export npm_config_cache=/opt/cache/npm XDG_CACHE_HOME=/opt/cache/xdg
# symphony-build's (package buildstore).
export SYMPHONY_BUILD_STORE=/opt/cache/builds SYMPHONY_BUILD_KEPT=/opt/cache/build-folders
cd /home/runner || exit 71
exec setpriv --reuid=runner --regid=runner --init-groups "$@"
