# Sourced by scripts/ci/linux-host-e2e.sh: a job GitHub queued gets a runner on the host, through the real Symphony, host agent
# and Docker, and GitHub's own runner program, from GitHub's image. What is stood in is GitHub (test/support/stubs/github.py), so
# the configuration the program gets is none of GitHub's and it stops at once: which is how a runner breaks, and what has the job
# run again, once, after Symphony was restarted. Sysbox is stood in too (sysbox-stand-in says why).

github_jobs_failed() {
  log "STAGE FAILED: $1"
  echo "--- github stand-in" >&2; curl -fsS "$gh_url/_stub/actions" >&2 || true
  echo "--- hosts" >&2; curl -fsS "$engine/api/v1/infrastructure/hosts" | jq '[.hosts[].last_report | {github_runner, github_runners}]' >&2 || true
  echo "--- agent" >&2; sudo tail -30 /var/log/symphony-agent.log >&2
  grep -rh "GitHub" "$work/logs/engine.log" "$work/logs/symphony" 2>/dev/null | tail -20 >&2
  exit 1
}

github_jobs_limit() {
  control PUT "infrastructure/hosts/$host/limits" \
    -d "{\"places\":2,\"tickets\":1,\"github_jobs\":$1,\"kept_for_github\":0,\"heavy_steps\":1}" >/dev/null \
    || github_jobs_failed "the host's limits were refused"
}

runner_ended() { grep -rhE "A GitHub runner ended .*lost=true reason=GitHub's runner program stopped" "$work/logs/engine.log" "$work/logs/symphony" 2>/dev/null; }

# What the job's container is held to, read while it is there: its control group, its memory limit and what is guaranteed to it,
# with the limit of the group, which is the memory the host's runs and GitHub jobs share.
read_github_job_memory() {
  for id in $(sudo docker ps -aq --filter label=symphony.github-runner); do
    limits="$(sudo docker inspect --format '{{.HostConfig.CgroupParent}} {{.HostConfig.Memory}} {{.HostConfig.MemoryReservation}}' "$id" 2>/dev/null)" || continue
    echo "$limits $(systemctl show --property MemoryMax --value symphonyruns.slice)" >>"$work/logs/github-job-memory.log"
  done
}

github_job_shares_the_memory() {
  awk '$1 == "symphonyruns.slice" && $2 > 0 && $2 == $4 && $3 > 0 && $3 <= $2 { found = 1 } END { exit !found }' "$work/logs/github-job-memory.log"
}

github_job_runs_and_breaks() {
  sudo install -m 0755 "$repo/scripts/ci/host-e2e/sysbox-stand-in" /usr/local/bin/sysbox-stand-in
  [ -f /etc/docker/daemon.json ] && sudo cp /etc/docker/daemon.json "$work/docker-daemon.json" || printf '{}' >"$work/docker-daemon.json"
  jq '.runtimes["sysbox-runc"] = {"path": "/usr/local/bin/sysbox-stand-in"}' "$work/docker-daemon.json" | sudo tee /etc/docker/daemon.json.new >/dev/null
  sudo mv /etc/docker/daemon.json.new /etc/docker/daemon.json
  sudo kill -s HUP "$(pgrep -o -x dockerd)"
  # Queued first: Symphony asks GitHub for its jobs as soon as a host takes them, and then within a minute.
  curl -fsS -X POST "$gh_url/_stub/job?repo=$owner_repo" >/dev/null
  github_jobs_limit 1
  log "stage: GitHub's runner runs on the host"
  # Its image is over 1 GB (github_runner_image gets it ahead).
  : >"$work/logs/github-job-memory.log"
  for _ in $(seq 1800); do [ -n "$(runner_ended)" ] && break; read_github_job_memory; sleep 0.5; done
  [ -n "$(runner_ended)" ] || github_jobs_failed "GitHub's runner runs on the host"
  [ "$(curl -fsS "$gh_url/_stub/actions" | jq -r '.registered[0].name | startswith("rnr_")')" = true ] || github_jobs_failed "its registration"
  ! sudo grep -q "bm90IGEgY29uZmlndXJhdGlvbg" /var/log/symphony-agent.log "$work/logs/engine.log" || github_jobs_failed "the configuration is in a log"
  github_job_shares_the_memory \
    || github_jobs_failed "its container shares the runs' memory (group, limit, guarantee, the group's limit): $(sort -u "$work/logs/github-job-memory.log")"
  log "stage passed: GitHub's runner runs on the host"
  curl -fsS -X POST "$gh_url/_stub/job?repo=$owner_repo&conclusion=failure" >/dev/null
  sleep 5
}

# After Symphony was restarted: it reads from GitHub that the job failed, on a runner it knows to have broken.
github_job_runs_again() {
  log "stage: the job its runner dropped runs again"
  for _ in $(seq "$stage_timeout"); do
    [ "$(curl -fsS "$gh_url/_stub/actions" | jq -c .reruns)" = "[600]" ] && break
    sleep 1
  done
  [ "$(curl -fsS "$gh_url/_stub/actions" | jq -c .reruns)" = "[600]" ] || github_jobs_failed "the job its runner dropped runs again"
  github_jobs_limit 0
  for _ in $(seq 60); do [ -z "$(github_runners_left)" ] && break; sleep 1; done
  [ -z "$(github_runners_left)" ] || github_jobs_failed "a runner left nothing on the host: $(github_runners_left)"
  log "stage passed: the job its runner dropped runs again"
}

github_runners_left() {
  sudo docker ps -a --filter label=symphony.github-runner --format '{{.Names}}'
  sudo docker network ls --filter label=symphony.github-runner --format '{{.Name}}'
  sudo iptables -S | grep symphony-github- || true
}

github_jobs_teardown() {
  for name in $(sudo docker ps -a --filter label=symphony.github-runner --format '{{.Names}}'); do sudo docker rm -f "$name" >/dev/null; done
  for name in $(sudo docker network ls --filter label=symphony.github-runner --format '{{.Name}}'); do sudo docker network rm "$name" >/dev/null; done
  for name in $(sudo docker volume ls --format '{{.Name}}' | grep '^symphony-github-greet-'); do sudo docker volume rm "$name" >/dev/null; done
  if [ -f "$work/docker-daemon.json" ]; then
    sudo cp "$work/docker-daemon.json" /etc/docker/daemon.json
    sudo kill -s HUP "$(pgrep -o -x dockerd)" 2>/dev/null || true
    sudo rm -f /usr/local/bin/sysbox-stand-in
  fi
}
