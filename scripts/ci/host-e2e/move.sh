# Sourced by scripts/ci/linux-host-e2e.sh, after deploys.sh: the site it left live (deployed_site) moves to a second host with its
# data. That host is a container with a Docker of its own (the `docker` image of images/base/images.txt), in which
# this build's agent runs, enrolled as any host is.
#
# The stages: the plan changes nothing; a move stopped while the site is held for it gives the old site back as it was;
# the move, while the address is asked several times a second and rows are written to the old database as fast as it
# takes them: the address answers the site or, while the site is stopped for the copy, the maintenance page (503,
# Retry-After), never an error; every row the old database took is in the new one; the old copy is removed only by the
# site's name, and nothing else on the first host with it.
#
# Before it the second environment (second_environment) moves there with the files its app stored, while files are
# written to the old file storage as fast as it takes them: once the move holds it, it refuses them, and each it took is
# in the new one.

# A command in the second host.
on_second() { sudo docker exec -i symphony-e2e-sites-1 "$@"; }
second_container() { on_second docker ps -q --filter "label=com.docker.compose.project=$1" --filter "label=com.docker.compose.service=$2"; }
moved_sql() { on_second docker exec -i "$(second_container shop-production postgres)" psql -U app -d app -At -v ON_ERROR_STOP=1 -c "$1"; }
move_control() { curl -sS -X POST -H "Authorization: Bearer $(cat "$work/state/control_token")" -H 'content-type: application/json' "$engine/api/v1/control/infrastructure/moves/$1/$2" -d "$3"; }

# An answer kept in the files $1 (its status line and headers) and $2 (its body), on one line: the status line, each
# header, and the first 200 bytes of the body. The `x-stand-in` header says who made it: the Cloudflare stand-in's
# edge (`edge-...`) or a connector's stand-in (`connector-...`); without one, the site or its maintenance page did.
visit_answer() {
  printf '[%s] body: %s' "$(cat "$1" 2>/dev/null | tr -d '\r' | grep . | paste -s -d '|' -)" "$(head -c 200 "$2" 2>/dev/null | tr '\n' ' ')"
}

# What the address answers once, as a line: `site` for the site's page, `maintenance` for the maintenance page with its
# 503 and Retry-After, anything else as it came, with its status line, its headers and the start of its body. $1 names
# the files the answer is kept in, one set for each asker.
shop_visit() {
  body="$work/visit-$1-body" headers="$work/visit-$1-headers"
  rm -f "$body" "$headers"
  status="$(curl -sS -m 10 --cacert "$work/state/hosts-tls/ca.pem" --resolve "$shop_host:443:$address" -o "$body" -D "$headers" \
    -w '%{http_code}' "https://$shop_host/" 2>&1)" || { echo "no answer: $(printf '%s' "$status" | tr '\n' ' ') $(visit_answer "$headers" "$body")"; return; }
  case "$status" in
    200) echo site ;;
    503) if grep -qi '^retry-after: [0-9]' "$headers" && grep -q 'Down for maintenance' "$body"; then echo maintenance; else echo "503 without the maintenance page: $(visit_answer "$headers" "$body")"; fi ;;
    *) echo "$status: $(visit_answer "$headers" "$body")" ;;
  esac
}

# The address asked several times a second until watch_stop: each answer that is neither the site nor the
# maintenance page goes to logs/move-down, and the maintenance page's to logs/move-maintenance.
watch_start() {
  : >"$work/logs/move-down"; : >"$work/logs/move-maintenance"
  (while [ ! -e "$work/move-watched" ]; do
    said="$(shop_visit watch)"
    case "$said" in
      site) ;;
      maintenance) date -u +%T >>"$work/logs/move-maintenance" ;;
      *) echo "$(date -u +%T) $said" >>"$work/logs/move-down" ;;
    esac
    sleep 0.2
  done) &
  echo $! >"$work/move-watch.pid"
}

watch_stop() {
  touch "$work/move-watched"
  wait "$(cat "$work/move-watch.pid")" || true
  rm -f "$work/move-watch.pid" "$work/move-watched" "$work"/visit-*
  [ ! -s "$work/logs/move-down" ] || { cat "$work/logs/move-down" >&2; move_failed "the address answered neither the site nor the maintenance page at some moment"; }
}

# The old version's containers that run, the maintenance page's aside.
old_site_running() { sudo docker ps --filter label=com.docker.compose.project --format '{{.Label "com.docker.compose.project"}}' | grep '^shop-production-' | grep -vxc 'shop-production-maintenance' || true; }
maintenance_running() { sudo docker ps -q --filter label=com.docker.compose.project=shop-production-maintenance | grep -c . || true; }

# Waits until nothing of the old site runs, then checks that the address gives the maintenance page.
held_with_maintenance() {
  for _ in $(seq "$stage_timeout"); do [ "$(old_site_running)" = 0 ] && break; sleep 1; done
  [ "$(old_site_running)" = 0 ] || move_failed "the old site still runs while the move holds it"
  for _ in 1 2 3 4; do
    said="$(shop_visit check)"
    [ "$said" = maintenance ] || move_failed "the address gives '$said' while the site is held, not the maintenance page"
  done
  log "the old site is stopped, and the address gives the maintenance page"
}

move_failed() {
  # Which connector the stand-in's edge asked and what came of it, for the requests no connector answered at once,
  # each of its own answers with its cause, each listing of connectors that failed or was not done, and each
  # connector that runs and could not be read, with what of it.
  echo "--- the Cloudflare stand-in's edge: connectors that did not answer or were not read, its own 530s and 502s, listings not done" >&2
  grep -E '"(connector|answered|listing|unread)": ' "$work/logs/cloudflare-requests.jsonl" 2>/dev/null | grep -v '"result": "answered"' | tail -40 >&2 || true
  echo "--- the second host's containers" >&2; on_second docker ps -a >&2 || true
  echo "--- the second host's agent" >&2; on_second tail -60 /var/log/symphony-agent.log >&2 || true
  shop_failed "$1"
}

second_host() {
  log "stage: a second host"
  # This machine's /dev is its own: a loop device that the agent in there adds is then there too.
  sudo docker run -d --privileged --volume /dev:/dev --name symphony-e2e-sites-1 --hostname sites-1 --label symphony.e2e.host=1 \
    --add-host "two.e2e.test:$address" --env DOCKER_TLS_CERTDIR= \
    "$("$repo/scripts/base-image.sh" pull docker "linux/$(dpkg --print-architecture)")" dockerd --host=unix:///var/run/docker.sock >/dev/null
  for _ in $(seq 60); do on_second docker info >/dev/null 2>&1 && break; sleep 1; done
  on_second docker info >/dev/null || move_failed "the second host's Docker did not start"

  # The registry stand-in listens on this machine's loopback; it is at the same address there.
  python3 -I "$repo/scripts/ci/host-e2e/forward.py" "$address:${shop_registry##*:}" "$shop_registry" >"$work/logs/forward.log" 2>&1 &
  echo $! >"$work/forward.pid"
  sudo docker exec -d symphony-e2e-sites-1 nc -lk -s 127.0.0.1 -p "${shop_registry##*:}" -e nc "$address" "${shop_registry##*:}"
  sudo docker save postgres:17-alpine redis:7-alpine "$shop_connector" | on_second docker load >/dev/null
  pull_file_storage on_second docker
  # The maintenance page the first host shows while the site moves away from it.
  sudo docker tag "$("$repo/scripts/base-image.sh" pull nginx "linux/$(dpkg --print-architecture)")" "$(awk '$1 == "nginx" { print $2 }' "$repo/images/base/images.txt")"

  enrolment="$(control POST infrastructure/hosts/enrolment_tokens -d '{"owner_id":"pac_owned"}')"
  on_second mkdir -p /etc/symphony-agent /var/lib/symphony-agent
  printf '%s' "$enrolment" | jq -rj .token | on_second sh -c 'umask 077 && cat >/etc/symphony-agent/enrolment-token'
  printf '%s' "$enrolment" | jq -rj .agent_url | on_second sh -c 'cat >/etc/symphony-agent/url'
  if printf '%s' "$enrolment" | jq -e .ca_pem >/dev/null; then printf '%s' "$enrolment" | jq -r .ca_pem; else sudo cat /etc/symphony-agent/ca.pem; fi \
    | on_second sh -c 'cat >/etc/symphony-agent/ca.pem'
  # The build Symphony serves: it would update another one, whose exit nothing in there restarts.
  on_second sh -c 'cat >/usr/local/bin/symphony-agent && chmod 0755 /usr/local/bin/symphony-agent' <"$served_agent"
  sudo docker exec -d symphony-e2e-sites-1 sh -c 'exec /usr/local/bin/symphony-agent -config-dir /etc/symphony-agent -max-slots 1 >>/var/log/symphony-agent.log 2>&1'

  second() { curl -fsS "$engine/api/v1/infrastructure/hosts" | jq -r --arg host "$host" '[.hosts[] | select(.id != $host and .last_report != null) | .id] | first // empty'; }
  for _ in $(seq 120); do [ -n "$(second)" ] && break; sleep 1; done
  second="$(second)"
  [ -n "$second" ] || move_failed "the second host did not enrol"
  log "stage passed: a second host"
}

# Stores the file $1 in the old file storage, past the app, which the move stops first, and says the answer's status.
# The keys are in no command.
store_past_app() {
  secrets=/var/lib/symphony-agent/projects/shop-preview/secrets
  at="$(sudo docker inspect -f '{{range .NetworkSettings.Networks}}{{println .IPAddress}}{{end}}' "$(shop_container shop-preview file-storage)" | head -1)"
  printf 'user = "%s:%s"\n' "$(sudo cat "$secrets/file_storage_access_key_id")" "$(sudo cat "$secrets/file_storage_secret_access_key")" \
    | curl -sS -m 10 -K - --aws-sigv4 aws:amz:us-east-1:s3 -o /dev/null -w '%{http_code}' -X PUT --data-binary "$1" "http://$at:7070/files/$1"
}

move_files() {
  log "stage: a move with a file storage"
  reading="$(shop_call GET "move?host_id=$second")"
  printf '%s' "$reading" | jq -e '.move | .blocked == [] and ([.data[].service] | sort) == ["file-storage", "postgres", "redis"]' >/dev/null || move_failed "the plan of the move with files: $reading"
  # One file after another, each written down only once the old file storage said it took it.
  : >"$work/files-taken"; : >"$work/files-refused"
  (file=0
  while [ ! -e "$work/files-over" ]; do
    file=$((file + 1))
    case "$(store_past_app "during/$file" 2>/dev/null)" in
      200) echo "$file" >>"$work/files-taken" ;;
      403) echo "$file" >>"$work/files-refused" ;;
    esac
    sleep 0.1
  done) &
  echo $! >"$work/files.pid"
  moved="$(shop_call POST move -d "{\"host_id\":\"$second\",\"confirmed\":\"$(printf '%s' "$reading" | jq -r .move.digest)\",\"by\":\"e2e\"}")"
  printf '%s' "$moved" | jq -e '.ok == true' >/dev/null || move_failed "the move with files: $moved"
  shop_stage "the second environment is on the second host" ".host_id == \"$second\" and .status == \"live\" and .move.state == \"done\"" '.move.state == "failed"'
  touch "$work/files-over"
  wait "$(cat "$work/files.pid")" || true
  rm -f "$work/files.pid" "$work/files-over"
  [ -s "$work/files-taken" ] || move_failed "the old file storage took no file"
  [ -s "$work/files-refused" ] || move_failed "the old file storage refused no file while it was copied"
  on_second ls "$file_storage/data/buckets/files/during" | sort >"$work/files-came"
  lost="$(sort "$work/files-taken" | comm -23 - "$work/files-came")"
  [ -z "$lost" ] || move_failed "files the old file storage took are not in the new one: $lost"
  shop_says "site five, api five: migrated by five, migrated by six, 0002_stars.sql undone by six"
  app_reads_photo on_second docker
  stored="$(printf 'after the move' | on_second docker exec -i "$(preview_api on_second docker)" /app/storage put after.png image/png 2>&1)" || true
  [ "$stored" = 200 ] || move_failed "the new file storage takes no file: $stored"
  log "$(wc -l <"$work/files-taken") files stored while the site moved, each in the new file storage; $(wc -l <"$work/files-refused") refused while it was copied"
  rm -f "$work/files-taken" "$work/files-refused" "$work/files-came"

  move_control "$(shop_environment | jq -r .move.id)" remove_old_copy '{"confirmed":"shop preview","by":"e2e"}' | jq -e '.ok == true' >/dev/null || move_failed "the removal of the old copy with files"
  shop_stage "the old copy with its files is gone" '.move.old_copy == "removed"'
  ! sudo test -e "$file_storage.ext4" || move_failed "the old file storage's image is still there"
  log "stage passed: a move with a file storage"
}

move_site() {
  # Not the site's: it stays (host_contents makes the same one).
  sudo docker volume create e2e-by-hand >/dev/null
  expected="site four, api four: $notes"
  old_database="$(shop_container shop-production postgres)" old_cache="$(shop_container shop-production redis)"
  sudo docker exec "$old_database" psql -q -U app -d app -c "create table visits (id int primary key)"
  redis_old() { sudo docker exec "$old_cache" redis-cli -a "$redis_password" --no-auth-warning "$@"; }
  [ "$(redis_old set cart kept)" = OK ] || move_failed "the old Redis takes no write"

  log "stage: the plan of the move changes nothing"
  shop_state >"$work/shop-before"
  reading="$(shop_call GET "move?host_id=$second")"
  printf '%s' "$reading" | jq -e '.move | .blocked == [] and .to == "sites-1" and (.saving_off_seconds > 0) and ([.data[].service] | sort) == ["postgres", "redis"] and all(.data[]; .bytes > 0)' >/dev/null \
    || move_failed "the plan of the move: $reading"
  refused="$(shop_call POST move -d "{\"host_id\":\"$second\",\"confirmed\":\"not-what-was-read\"}")"
  printf '%s' "$refused" | jq -e '.error.code == "cannot_move"' >/dev/null || move_failed "a move not confirmed: $refused"
  shop_state >"$work/shop-after"
  diff "$work/shop-before" "$work/shop-after" >&2 || move_failed "the plan of the move changed something"
  log "stage passed: the plan of the move changes nothing"

  log "stage: a move stopped while the site is held"
  watch_start
  given_up="$(shop_call POST move -d "{\"host_id\":\"$second\",\"confirmed\":\"$(printf '%s' "$reading" | jq -r .move.digest)\",\"by\":\"e2e\"}")"
  printf '%s' "$given_up" | jq -e '.ok == true' >/dev/null || move_failed "the move to stop: $given_up"
  # The second host is frozen once the site is to stop there, so the copy can't end before the stop does.
  shop_stage "the old site is to stop" '.move.steps[1].state == "current"' '.move.state == "failed"'
  sudo docker pause symphony-e2e-sites-1 >/dev/null
  held_with_maintenance
  given_up="$(shop_environment | jq -r .move.id)"
  move_control "$given_up" stop '{"by":"e2e"}' | jq -e '.ok == true' >/dev/null || move_failed "the stop of the move"
  sudo docker unpause symphony-e2e-sites-1 >/dev/null
  shop_stage "the old site is back" '.move.state == "failed" and .move.saving == true and .host_id != "'"$second"'"'
  for _ in $(seq 60); do [ "$(maintenance_running)" = 0 ] && break; sleep 1; done
  [ "$(maintenance_running)" = 0 ] || move_failed "the maintenance page still runs after the move was stopped"
  [ "$(old_site_running)" -gt 0 ] || move_failed "the old site does not run again"
  shop_says "$expected"
  watch_stop
  log "stage passed: a move stopped while the site is held"

  log "stage: the move"
  reading="$(shop_call GET "move?host_id=$second")"
  printf '%s' "$reading" | jq -e '.move.blocked == []' >/dev/null || move_failed "the plan of the move after one was stopped: $reading"
  watch_start
  # One row after another, each written down only once the old database said it took it.
  # Its end is a mark of its own: watch_stop takes the watch's away as soon as the watch has seen it.
  : >"$work/visits"
  (visit=0
  while [ ! -e "$work/visits-over" ]; do
    visit=$((visit + 1))
    sudo docker exec "$old_database" psql -q -U app -d app -c "insert into visits values ($visit)" >/dev/null 2>&1 && echo "$visit" >>"$work/visits"
    sleep 0.1
  done) &
  echo $! >"$work/visits.pid"
  moved="$(shop_call POST move -d "{\"host_id\":\"$second\",\"confirmed\":\"$(printf '%s' "$reading" | jq -r .move.digest)\",\"by\":\"e2e\"}")"
  printf '%s' "$moved" | jq -e '.ok == true' >/dev/null || move_failed "the move: $moved"
  shop_stage "the site is on the second host" ".host_id == \"$second\" and .status == \"live\" and .move.state == \"done\"" '.move.state == "failed"'
  shop_says "$expected"
  sleep 3
  touch "$work/visits-over"
  wait "$(cat "$work/visits.pid")" || true
  rm -f "$work/visits.pid" "$work/visits-over"
  watch_stop
  [ -s "$work/logs/move-maintenance" ] || move_failed "the address never gave the maintenance page while the site moved"

  # Symphony's own records say the same: the data is asked only at the end of it.
  taken="$(sort -n "$work/visits")"
  [ "$(printf '%s\n' "$taken" | wc -l)" -gt 5 ] || move_failed "the old database took hardly any row: $taken"
  [ "$(moved_sql 'select id from visits order by id')" = "$taken" ] || move_failed "the rows the old database took are not those of the new one"
  moved_sql "insert into visits values (0)" >/dev/null || move_failed "the new database takes no row"
  on_second docker exec "$(second_container shop-production redis)" redis-cli -a "$redis_password" --no-auth-warning get cart | grep -qx kept \
    || move_failed "what Redis held did not come with the site"
  [ "$(maintenance_running)" = 0 ] || move_failed "the maintenance page still runs on the first host"
  log "$(printf '%s\n' "$taken" | wc -l) rows written while the site moved, each in the new database; the address answered the site or its maintenance page at every moment"

  log "stage: what the first host keeps"
  for _ in $(seq 90); do [ "$(sudo docker inspect -f '{{.State.Running}}' "$old_database")" = false ] && [ "$(running)" = 0 ] && break; sleep 1; done
  [ "$(sudo docker inspect -f '{{.State.Running}}' "$old_database" "$old_cache" | sort -u)" = false ] || move_failed "the old data still runs"
  [ "$(running)" = 0 ] || move_failed "the version on the first host still runs"
  old_volumes="$(sudo docker inspect -f '{{range .Mounts}}{{if eq .Type "volume"}}{{.Name}} {{end}}{{end}}' "$old_database" "$old_cache")"
  for volume in $old_volumes; do sudo docker volume inspect "$volume" >/dev/null || move_failed "the old volume $volume is gone"; done
  log "stage passed: what the first host keeps"

  log "stage: the old copy removed"
  move="$(shop_environment | jq -r .move.id)"
  move_control "$move" remove_old_copy '{"confirmed":"another site"}' | jq -e '.error.code == "cannot_move"' >/dev/null || move_failed "the old copy's removal without the site's name"
  sudo docker inspect "$old_database" >/dev/null || move_failed "the old data went without a yes"
  move_control "$move" remove_old_copy '{"confirmed":"shop production","by":"e2e"}' | jq -e '.ok == true' >/dev/null || move_failed "the old copy's removal"
  shop_stage "the old copy is gone" '.move.old_copy == "removed"'
  for volume in $old_volumes; do ! sudo docker volume inspect "$volume" >/dev/null 2>&1 || move_failed "the old volume $volume is still there"; done
  sudo docker volume inspect e2e-by-hand >/dev/null || move_failed "a volume that is not the site's went with it"
  shop_says "$expected"

  # No row and no password of the site's outside its data.
  on_second sh -c 'docker ps -aq | xargs docker inspect; find /var/lib/symphony-agent -type f -not -path "*/secrets/*" -exec cat {} +' >"$work/move-inspected"
  on_second cat /var/log/symphony-agent.log >"$work/logs/second-host-agent.log"
  for secret in "$postgres_password" "$escaped" "$redis_password"; do
    ! grep -qF -e "$secret" "$work/move-inspected" || move_failed "a secret is in a container's settings or a file of the second host's agent"
    ! sudo grep -rqF -e "$secret" "$work/logs" /var/log/symphony-agent.log || move_failed "a secret is in a log"
  done
  ! sudo grep -rqF -e "migrated by by-hand" "$work/state" "$work/logs/engine.log" "$work/logs/second-host-agent.log" /var/log/symphony-agent.log || move_failed "a row of the site's is in Symphony's state or a log"
  rm -f "$work/move-inspected" "$work/shop-before" "$work/shop-after" "$work/visits"
  log "the site moved to a second host with its data, and no moment without an answer"
}

move_teardown() {
  sudo docker unpause symphony-e2e-sites-1 >/dev/null 2>&1 || true
  sudo docker cp symphony-e2e-sites-1:/var/log/symphony-agent.log "$work/logs/second-host-agent.log" 2>/dev/null || true
  sudo docker rm -f -v symphony-e2e-sites-1 >/dev/null 2>&1 || true
}
