# Sourced by scripts/ci/linux-host-e2e.sh: a site put up on the host by hand is taken over and deployed, through
# the real Symphony, host agent and Docker. The images are the fixture app's (test/fixtures/deploy_e2e/app), from the
# registry stand-in (test/support/stubs/registry.py); the connectors are test/fixtures/deploy_e2e/connector, tagged as
# cloudflared so that no container of the test dials Cloudflare.
#
# The stages: the dry run of the adoption changes nothing; the adoption; two deploys and a third whose migration
# fails; Symphony restarted with another version of cloudflared; a switch Cloudflare does late, while its version is
# kept up for it and once more when it is gone; a live version that broke, and the deploy that fixes it; a restart of
# Docker. The address is asked several times a second from before the adoption to the late switch, and must answer
# every time. The database is the one made by hand, to its container.
#
# Then a second environment of the repository, from nothing to nothing beside the first: created from the manifest,
# deployed, deployed again with a migration, rolled back with that migration undone, a deploy that fails, moved to
# another host (move.sh), removed. Its app needs `file-storage` too: the app stores a file, which every version after
# it reads; the file storage full to its limit says so and leaves the database room; nothing of it stays behind.
# The first one's containers, volumes and address are the same before and after. In a part of its own the first is
# `deployed_site`'s: taken over, and deployed once.

shop_registry=127.0.0.1:5001
shop_host=shop.e2e.test
shop_name=production
# Where a host's agent mounts the second environment's file storage, of the smallest size it can have.
file_storage=/var/lib/symphony-agent/volumes/shop-preview/file-storage
file_storage_mb=1024

# The repository `shop`, with nothing but its manifest, and Symphony's clone of it. Before Symphony starts.
shop_repository() {
  shop_bare="$work/origins/e2e/shop.git"
  git init -q --bare -b main "$shop_bare"
  git clone -q "$shop_bare" "$work/shop" 2>/dev/null
  mkdir -p "$work/shop/.symphony"
  cp "$repo/test/fixtures/deploy_e2e/manifest.yml" "$work/shop/.symphony/manifest.yml"
  printf -- '---\n---\nThe deploys'"'"' end-to-end test repository.\n' >"$work/shop/WORKFLOW.md"
  shop_commit "by hand" >/dev/null
  git clone -q --no-checkout "file://$shop_bare" "$work/clones/e2e/shop"
}

# Commits version $1 and prints the commit's hash.
shop_commit() {
  printf '%s\n' "$1" >"$work/shop/version"
  git -C "$work/shop" add -A
  git -C "$work/shop" -c user.name=e2e -c user.email=e2e@example.test commit -qm "Version $1"
  git -C "$work/shop" push -q origin HEAD:main
  git -C "$work/shop" rev-parse HEAD
}

# Builds the app's two images as version $1, tagged $2, with the migration $3.
shop_images() {
  for service in site api; do
    sudo docker build -q --target "$service" --build-arg "VERSION=$1" --build-arg "MIGRATION=$3" \
      -t "$shop_registry/e2e/shop-$service:$2" "$repo/test/fixtures/deploy_e2e/app" >>"$work/logs/shop-images.log" 2>&1 \
      || { log "the fixture app did not build:"; tail -20 "$work/logs/shop-images.log" >&2; exit 1; }
  done
}

# Publishes version $1 of the app, as the repository's CI would, and sets `sha`. The host keeps no copy.
shop_publish() {
  sha="$(shop_commit "$1")"
  shop_images "$1" "$sha" "$2"
  for service in site api; do
    layout="$work/images/e2e/shop-$service/$sha"
    mkdir -p "$layout"
    sudo docker save "$shop_registry/e2e/shop-$service:$sha" | tar -x -C "$layout"
    sudo docker image rm "$shop_registry/e2e/shop-$service:$sha" >/dev/null
  done
}

shop_failed() {
  log "STAGE FAILED: $1"
  echo "--- environment" >&2; curl -fsS "$engine/api/v1/infrastructure/environments" >&2 || true
  echo "--- cloudflare stand-in" >&2; curl -fsS "$cloudflare/_stub/state" | jq 'del(.tunnels[].secret)' >&2 || true
  echo "--- containers" >&2; sudo docker ps -a >&2
  echo "--- host agent" >&2; sudo tail -40 /var/log/symphony-agent.log >&2
  exit 1
}

shop_environment() { curl -fsS "$engine/api/v1/infrastructure/environments" | jq '.environments[] | select(.repository_id == "shop")' | jq --arg name "$shop_name" 'select(.name == $name)'; }

# Waits until `jq_test` holds for the environment; a deploy that ended otherwise fails the stage at once.
shop_stage() {
  name="$1" jq_test="$2" ended="${3:-false}"
  log "stage: $name"
  deadline=$(($(date +%s) + stage_timeout))
  while [ "$(date +%s)" -lt "$deadline" ]; do
    seen="$(shop_environment 2>/dev/null || true)"
    if printf '%s' "$seen" | jq -e "$jq_test" >/dev/null 2>&1; then log "stage passed: $name"; return 0; fi
    ! printf '%s' "$seen" | jq -e "$ended" >/dev/null 2>&1 || break
    sleep 1
  done
  shop_failed "$name"
}

# One control call, its answer printed whatever its status.
shop_call() {
  method="$1" path="$2"; shift 2
  curl -sS -X "$method" -H "Authorization: Bearer $(cat "$work/state/control_token")" -H 'content-type: application/json' \
    "$engine/api/v1/control/infrastructure/environments/$environment/$path" "$@"
}

shop_ask() { curl -fsS -m 10 --cacert "$work/state/hosts-tls/ca.pem" --resolve "$shop_host:443:$address" "https://$shop_host/"; }

# The address answers exactly $1.
shop_says() {
  for _ in 1 2 3 4; do
    said="$(shop_ask 2>&1)" || true
    [ "$said" = "$1" ] || shop_failed "the address answers '$said', not '$1'"
  done
  log "the address answers: $1"
}

shop_containers() { sudo docker ps -aq --no-trunc --filter "label=com.docker.compose.project=$1"; }
shop_container() { sudo docker ps -aq --no-trunc --filter "label=com.docker.compose.project=$1" --filter "label=com.docker.compose.service=$2"; }

# The container of the newest version of the second environment's api, on the host whose Docker is $@.
preview_api() {
  "$@" ps --format '{{.ID}} {{.Label "com.docker.compose.project"}} {{.Label "com.docker.compose.service"}}' | sed -n 's/^\([0-9a-f]*\) shop-preview-[^ ]* api-.*/\1/p' | head -1
}

# The app stores $2 as the file $1, by the settings it is given, and says the answer's status.
app_stores() { printf '%s' "$2" | sudo docker exec -i "$(preview_api sudo docker)" /app/storage put "$1" image/png; }

# The app reads the file it stored first, as it stored it, on the host whose Docker is $@.
app_reads_photo() {
  read_back="$("$@" exec "$(preview_api "$@")" /app/storage get photo.png 2>&1)" || true
  [ "$read_back" = "$(printf '200\nimage/png\nthe photo')" ] || shop_failed "the app reads '$read_back', not the photo it stored"
  log "the app reads the photo it stored"
}

# The image of a file storage, in the Docker $@. The compose file names it by its digest, which only a pull gives an image.
pull_file_storage() {
  image="$(awk '$1 == "versitygw" { print $2 "@" $3 }' "$repo/images/base/images.txt")"
  for _ in 1 2 3; do "$@" pull -q "$image" >>"$work/logs/shop-images.log" 2>&1 && return; sleep 5; done
  tail -5 "$work/logs/shop-images.log" >&2
  shop_failed "no $image"
}

# Waits for the host $host to read live, with the one migration of the version it serves finished, not down: $1 says when.
host_live() {
  host_reads_live() {
    curl -fsS "$engine/api/v1/infrastructure/hosts" | jq -e --arg host "$host" '.hosts[] | select(.id == $host) | .last_report
      | .status == "live" and ([.services | to_entries[] | select(.key | test("/migrate(-|$)")) | .value] == ["finished"])' >/dev/null
  }
  for _ in $(seq 120); do host_reads_live && break; sleep 1; done
  host_reads_live || { curl -fsS "$engine/api/v1/infrastructure/hosts" | jq '[.hosts[].last_report | {status, services}]' >&2; shop_failed "the host does not read live $1"; }
  log "the host reads live $1"
}

# All a dry run could change, with nothing in it that moves by itself.
shop_state() {
  sudo docker ps -aq --no-trunc | sort | xargs sudo docker inspect \
    | jq -S '[.[] | {Id, Started: .State.StartedAt, Restarts: .RestartCount, Mounts: (.Mounts | sort_by(.Destination)), Config, Networks: ([.NetworkSettings.Networks[]? | .NetworkID] | sort)}]'
  sudo docker network ls -q --no-trunc | sort
  sudo docker volume ls -q | sort
  sudo find /opt/shop /var/lib/symphony-agent -type f -path '*shop*' -exec sha256sum {} + | sort
  curl -fsS "$cloudflare/_stub/state" | jq -S '{tunnels, records}'
  shop_environment | jq -S .
}

# A site put up on the host by hand, its address at Cloudflare, and the environment that is to take it over.
site_by_hand() {
  log "stage: the site put up by hand"
  for base in postgres:postgres:17-alpine redis:redis:7-alpine; do
    sudo docker tag "$("$repo/scripts/base-image.sh" pull "${base%%:*}" "linux/$(dpkg --print-architecture)")" "${base#*:}"
  done
  # cloudflared's place is taken before anything could pull it.
  connector="$(sed -n 's/^ *image: \(cloudflare.*\)/\1/p' "$repo/test/fixtures/deploy_e2e/by-hand/app.yml")"
  grep -qF "\"$connector\"" "$repo/lib/symphony_elixir/infrastructure/compose.ex" || shop_failed "Symphony runs another cloudflared than $connector"
  shop_connector="$connector"
  sudo docker build -q -t "$connector" "$repo/test/fixtures/deploy_e2e/connector" >>"$work/logs/shop-images.log" 2>&1 \
    || { tail -20 "$work/logs/shop-images.log" >&2; shop_failed "the connector's image"; }
  shop_images by-hand by-hand "select 1"
  mkdir -p "$work/images"
  python3 -B "$repo/test/support/stubs/registry.py" --root "$work/images" --port "${shop_registry##*:}" \
    --username e2e-puller --password e2e-registry-stand-in --log "$work/logs/registry-requests.jsonl" >"$work/logs/registry.log" 2>&1 &
  echo $! >"$work/registry.pid"
  wait_line "$work/logs/registry.log" 's/^registry stub on //p' "$(cat "$work/registry.pid")" >/dev/null

  tunnel="$(curl -fsS -X POST "$cloudflare/client/v4/accounts/a1/cfd_tunnel" -d '{"name":"by-hand"}' | jq -r .result.id)"
  curl -fsS -X PUT "$cloudflare/client/v4/accounts/a1/cfd_tunnel/$tunnel/configurations" \
    -d "{\"config\":{\"ingress\":[{\"hostname\":\"$shop_host\",\"service\":\"http://site:3000\"},{\"service\":\"http_status:404\"}]}}" >/dev/null
  curl -fsS -X POST "$cloudflare/client/v4/zones/z1/dns_records" \
    -d "{\"type\":\"CNAME\",\"name\":\"$shop_host\",\"content\":\"$tunnel.cfargotunnel.com\",\"proxied\":true,\"comment\":\"made by hand\"}" >/dev/null
  tunnels="$(curl -fsS "$cloudflare/_stub/state" | jq '.tunnels | length')"

  # As a person does it: passwords in files, which an address has to escape.
  postgres_password="$(openssl rand -base64 24)/+" redis_password="$(openssl rand -hex 24)"
  escaped="$(jq -rn --arg password "$postgres_password" '$password | @uri')"
  sudo mkdir -p /opt/shop/data/secrets /opt/shop/app/secrets
  printf '%s' "$postgres_password" | sudo tee /opt/shop/data/secrets/postgres_password >/dev/null
  printf '%s' "$redis_password" | sudo tee /opt/shop/data/secrets/redis_password >/dev/null
  printf 'postgres://app:%s@postgres:5432/app' "$escaped" | sudo tee /opt/shop/app/secrets/database_url >/dev/null
  curl -fsS "$cloudflare/client/v4/accounts/a1/cfd_tunnel/$tunnel/token" | jq -rj .result | sudo tee /opt/shop/app/secrets/tunnel_token >/dev/null
  sudo cp "$repo/test/fixtures/deploy_e2e/by-hand/data.yml" /opt/shop/data/compose.yml
  sudo cp "$repo/test/fixtures/deploy_e2e/by-hand/app.yml" /opt/shop/app/compose.yml
  printf 'API_IMAGE=%s\nSITE_IMAGE=%s\n' "$shop_registry/e2e/shop-api:by-hand" "$shop_registry/e2e/shop-site:by-hand" | sudo tee /opt/shop/app/.env >/dev/null
  for project in data app; do
    sudo docker compose --project-directory "/opt/shop/$project" -f "/opt/shop/$project/compose.yml" up -d --wait >>"$work/logs/shop-by-hand.log" 2>&1 \
      || { tail -30 "$work/logs/shop-by-hand.log" >&2; shop_failed "the site put up by hand"; }
  done
  database="$(shop_container shop-production postgres)"
  volumes="$(sudo docker volume ls -q | sort)"
  sudo docker exec "$database" psql -q -U app -d app -c "insert into notes (note) values ('kept')"
  notes="migrated by by-hand, kept"
  shop_says "site by-hand, api by-hand: $notes"

  control POST infrastructure/image_pull_credential -d '{"username":"e2e-puller","token":"e2e-registry-stand-in"}' >/dev/null
  environment="$(control POST infrastructure/environments -d "{\"repository_id\":\"shop\",\"name\":\"production\",\"host_id\":\"$host\",
    \"services\":{\"site\":{}},\"addresses\":{\"site\":{\"subdomain\":\"shop\",\"domain\":\"e2e.test\",\"account_id\":\"$account\"}},\"takes_over\":true}" | jq -r .revision.environment_id)"
}

# The adoption that was read last is confirmed.
take_over() {
  log "stage: the adoption"
  digest="$(printf '%s' "$reading" | jq -r .adoption.digest)"
  adopted="$(shop_call POST adoption -d "{\"project\":\"shop-by-hand\",\"confirmed\":\"$digest\",\"by\":\"e2e\"}")"
  printf '%s' "$adopted" | jq -e '.deploy | .kind == "adopted" and .state == "running"' >/dev/null || shop_failed "the adoption: $adopted"
  shop_stage "taken over: healthy, with Symphony's connector" \
    '.status == "live" and .live.kind == "adopted" and .health.site == "healthy" and .health.postgres == "healthy"' '.status == "failed"'
  for _ in $(seq 60); do [ -n "$(sudo docker ps -q --filter label=com.docker.compose.project=symphony_edge)" ] && break; sleep 1; done
  [ -n "$(sudo docker ps -q --filter label=com.docker.compose.project=symphony_edge)" ] || shop_failed "Symphony's connector does not run"
  shop_says "site by-hand, api by-hand: $notes"
  host_live "with a site taken over"
}

# Deploys version $1, which becomes the live one, and sets `live_deploy`.
deploy_live() {
  shop_publish "$1" "select 1"
  live_deploy="$(shop_call POST deploy -d "{\"commit\":\"$sha\",\"by\":\"e2e\"}" | jq -r .deploy.id)"
  shop_stage "the deploy of version $1 is live" ".live.id == \"$live_deploy\" and .status == \"live\"" ".deploy.id == \"$live_deploy\" and .status == \"failed\""
  notes="$notes, migrated by $1"
  shop_says "site $1, api $1: $notes"
}

# The site as `deploys` leaves it, without what it checks on the way: taken over, and version four live.
deployed_site() {
  site_by_hand
  reading="$(shop_call GET "adoption?project=shop-by-hand")"
  take_over
  deploy_live four
}

# How many versions of the site have containers on the first host.
running() { sudo docker ps -a --filter "label=com.docker.compose.project" --format '{{.Label "com.docker.compose.project"}}' | grep '^shop-production-' | sort -u | wc -l; }

deploys() {
  site_by_hand

  # Asked all along: every answer that is not the site's is written down.
  : >"$work/logs/shop-down"
  (while [ ! -e "$work/shop-watched" ]; do
    said="$(shop_visit deploys)"
    [ "$said" = site ] || echo "$(date -u +%T) $said" >>"$work/logs/shop-down"
    sleep 0.2
  done) &
  echo $! >"$work/shop-watch.pid"

  log "stage: the dry run of the adoption changes nothing"
  shop_state >"$work/shop-before"
  reading="$(shop_call GET "adoption?project=shop-by-hand")"
  printf '%s' "$reading" | jq -e '.adoption | .blocked == [] and (.adopts | length) > 5' >/dev/null || shop_failed "the adoption's dry run: $reading"
  printf '%s' "$reading" | jq -r '.adoption | (.adopts[] | "  adopts " + .), (.changes[] | "  changes " + .), (.stays[] | "  stays " + .)' >&2
  refused="$(shop_call POST adoption -d '{"project":"shop-by-hand","confirmed":"not-what-was-read"}')"
  printf '%s' "$refused" | jq -e '.error.code == "cannot_adopt"' >/dev/null || shop_failed "an adoption not confirmed: $refused"
  # A pass of the agent's, which would act on anything left behind.
  sleep 20
  shop_state >"$work/shop-after"
  diff "$work/shop-before" "$work/shop-after" >&2 || shop_failed "the dry run changed something"
  log "stage passed: the dry run of the adoption changes nothing"

  take_over

  log "stage: the first deploy"
  shop_publish one "select 1"
  plan="$(shop_call GET plan)"
  printf '%s' "$plan" | jq -e --arg sha "$sha" '.plan | .commit == $sha and .migration == "/app/migrate" and ([.changes[].what] | contains(["site", "api", "migration"]))' >/dev/null \
    || shop_failed "the plan: $plan"
  pressed="$(shop_call POST deploy -d "{\"commit\":\"$sha\",\"by\":\"e2e\"}" | jq -r .deploy.id)"
  again="$(shop_call POST deploy -d "{\"commit\":\"$sha\",\"by\":\"e2e\"}" | jq -r .deploy.id)"
  [ "$pressed" = "$again" ] && [ "$pressed" != null ] || shop_failed "pressed twice: '$pressed', then '$again'"
  shop_stage "the first deploy is live" ".live.id == \"$pressed\" and .status == \"live\"" '.status == "failed"'
  notes="$notes, migrated by one"
  shop_says "site one, api one: $notes"
  for _ in $(seq 60); do [ -z "$(shop_containers shop-by-hand)" ] && break; sleep 1; done
  [ -z "$(shop_containers shop-by-hand)" ] || shop_failed "the app put up by hand is still there"

  log "stage: the second deploy"
  shop_publish two "alter table notes add column if not exists at timestamptz default now()"
  first="$(sudo docker ps -a --filter "label=com.docker.compose.service" --format '{{.Label "com.docker.compose.project"}}' | grep '^shop-production-' | sort -u)"
  second="$(shop_call POST deploy -d '{"by":"e2e"}' | jq -r .deploy.id)"
  shop_stage "the second deploy is live" ".live.id == \"$second\" and .status == \"live\"" '.status == "failed"'
  notes="$notes, migrated by two"
  shop_says "site two, api two: $notes"
  for _ in $(seq 60); do [ -z "$(shop_containers "$first")" ] && break; sleep 1; done
  [ -z "$(shop_containers "$first")" ] || shop_failed "the replaced version is still there"
  host_live "after a deploy with a migration"

  log "stage: a deploy whose migration fails"
  shop_publish three "select broken from notes"
  third="$(shop_call POST deploy -d "{\"commit\":\"$sha\",\"by\":\"e2e\"}" | jq -r .deploy.id)"
  shop_stage "the failed migration is told, and the second version stays" \
    ".deploy.id == \"$third\" and .deploy.state == \"failed\" and (.deploy.cause | test(\"migration ended\")) and (.deploy.output | test(\"broken\")) and .live.id == \"$second\"" \
    ".live.id == \"$third\""
  for _ in $(seq 60); do [ "$(running)" = 1 ] && break; sleep 1; done
  [ "$(running)" = 1 ] || shop_failed "the failed version left containers"
  shop_says "site two, api two: $notes"

  log "stage: another version of the connector"
  connectors() { sudo docker ps -a --filter label=com.docker.compose.project=symphony_edge --format '{{.Image}} {{.Status}}'; }
  shop_connector="${connector%:*}:next"
  sudo docker tag "$connector" "$shop_connector"
  kill "$(cat "$work/engine.pid")"
  for _ in $(seq 150); do kill -0 "$(cat "$work/engine.pid")" 2>/dev/null || break; sleep 0.2; done
  start_engine
  for _ in $(seq 120); do case "$(connectors)" in "$shop_connector "*"(healthy)") break ;; esac; sleep 1; done
  case "$(connectors)" in "$shop_connector "*"(healthy)") ;; *) shop_failed "the host's connector was not replaced: $(connectors)" ;; esac
  log "stage passed: another version of the connector"
  shop_says "site two, api two: $notes"

  log "stage: a switch Cloudflare does late"
  ingress() { curl -fsS "$cloudflare/client/v4/accounts/a1/cfd_tunnel/$tunnel/configurations" | jq -c .result.config.ingress; }
  rules="$(ingress)"
  shop_publish late "select 1"
  curl -fsS -X POST "$cloudflare/_stub/lose_next_rules" >/dev/null
  late="$(shop_call POST deploy -d "{\"commit\":\"$sha\",\"by\":\"e2e\"}" | jq -r .deploy.id)"
  # Its switch gets no answer and the next try is refused: it fails, and stays up as long as the first may be done.
  shop_stage "the deploy whose switch got no answer has failed, and says what stays up" \
    ".deploy.id == \"$late\" and .deploy.state == \"failed\" and .live.id == \"$second\" and (.cause | test(\"Symphony keeps the failed version up until\"))" \
    ".live.id == \"$late\""
  notes="$notes, migrated by late"
  landed="$(curl -fsS -X POST "$cloudflare/_stub/land" | jq -c .ingress)"
  [ "$landed" != null ] && [ "$landed" != "$rules" ] || shop_failed "the late switch is '$landed', and was '$rules'"
  for _ in $(seq 60); do [ "$(ingress)" = "$rules" ] && break; sleep 1; done
  [ "$(ingress)" = "$rules" ] || shop_failed "the rules are not back: $(ingress)"
  for _ in $(seq 180); do [ "$(running)" = 1 ] && break; sleep 1; done
  [ "$(running)" = 1 ] || shop_failed "the failed version left containers"
  shop_says "site two, api two: $notes"
  log "stage passed: a switch Cloudflare does late"

  touch "$work/shop-watched"
  wait "$(cat "$work/shop-watch.pid")" || true
  rm -f "$work/shop-watch.pid" "$work/shop-watched"
  [ ! -s "$work/logs/shop-down" ] || { cat "$work/logs/shop-down" >&2; shop_failed "the site did not answer at some moment"; }
  log "the address answered at every moment from the adoption to here"

  log "stage: the same switch done once more, its version gone"
  [ "$(curl -fsS -X POST "$cloudflare/_stub/land" | jq -c .ingress)" = "$landed" ] || shop_failed "the switch was not done again"
  shop_stage "Symphony puts the rules back, and says so" '.status == "failed" and (.cause | test("which is not what Symphony set: Symphony put it back"))'
  [ "$(ingress)" = "$rules" ] || shop_failed "the rules are not what they were"
  shop_says "site two, api two: $notes"

  log "stage: the live version breaks"
  broken="$(sudo docker ps --filter "label=com.docker.compose.service" --format '{{.ID}} {{.Label "com.docker.compose.project"}} {{.Label "com.docker.compose.service"}}' \
    | sed -n 's/^\([0-9a-f]*\) shop-production-[^ ]* api-.*/\1/p')"
  sudo docker exec "$broken" touch /tmp/broken
  # A pass of the agent's that could not bring the version up, and the connector still said to be healthy.
  reported() {
    curl -fsS "$engine/api/v1/infrastructure/hosts" | jq -e --arg host "$host" '.hosts[] | select(.id == $host) | .last_report
      | .status == "failed" and ([.services | to_entries[] | select(.key | startswith("symphony_edge/")) | .value] == ["healthy"])
        and ([.services | to_entries[] | select(.key | test("^shop-production-.*/api-")) | .value] == ["unhealthy"])' >/dev/null
  }
  for _ in $(seq 120); do reported && break; sleep 1; done
  reported || { curl -fsS "$engine/api/v1/infrastructure/hosts" >&2; shop_failed "the broken version is not told, or hides the connector"; }
  ! shop_ask >/dev/null 2>&1 || shop_failed "the site answers with its api broken"
  log "stage passed: the live version breaks"
  deploy_live four

  log "stage: a restart of Docker"
  sudo systemctl restart docker
  for _ in $(seq 120); do shop_ask >/dev/null 2>&1 && break; sleep 1; done
  shop_stage "the site is healthy after Docker's restart" ".live.id == \"$live_deploy\" and ([.health[]] | length) == 4 and all(.health[]; . == \"healthy\")"
  shop_says "site four, api four: $notes"

  what_held
}

nothing_published() {
  published="$(sudo docker ps --format '{{.Names}} {{.Ports}}' | grep -e '->' || true)"
  [ -z "$published" ] || shop_failed "a port is published on the host: $published"
}

# None of the secrets $@ is in a container's settings, an answer, a file of the agent's (its volumes hold the sites') or a log.
secrets_kept() {
  sudo docker ps -aq | xargs sudo docker inspect >"$work/shop-inspected"
  curl -fsS "$engine/api/v1/infrastructure/environments" >>"$work/shop-inspected"
  sudo find /var/lib/symphony-agent -path /var/lib/symphony-agent/volumes -prune -o -type f -not -path '*/secrets/*' -exec cat {} + >>"$work/shop-inspected"
  for secret in "$@"; do
    [ -n "$secret" ] || shop_failed "a secret to look for is empty"
    ! grep -qF -e "$secret" "$work/shop-inspected" || shop_failed "a secret is in a container's settings, an answer or a file of the agent's"
    ! sudo grep -rqF -e "$secret" "$work/logs" /var/log/symphony-agent.log || shop_failed "a secret is in a log"
  done
  rm -f "$work/shop-inspected"
}

# What held through every deploy, and that no secret of the site's is where it must not be.
what_held() {
  [ "$(shop_container shop-production postgres)" = "$database" ] || shop_failed "the database's container was made again"
  for volume in $volumes; do sudo docker volume inspect "$volume" >/dev/null || shop_failed "the volume $volume is gone"; done
  # A second host that took a site has a tunnel of its own, which goes with the host: it is none of the deploys'.
  [ "$(curl -fsS "$cloudflare/_stub/state" | jq --arg second "symphony-host-${second:-}" '[.tunnels[] | select(.name != $second)] | length')" = "$tunnels" ] \
    || shop_failed "a tunnel was made"
  curl -fsS "$cloudflare/_stub/state" | jq -e "[.records[] | select(.name == \"$shop_host\")] | length == 1 and .[0].content == \"$tunnel.cfargotunnel.com\"" >/dev/null \
    || shop_failed "the DNS record moved"
  nothing_published
  secrets_kept "$postgres_password" "$escaped" "$redis_password" "$(sudo cat /opt/shop/app/secrets/tunnel_token)"
  rm -f "$work/shop-before" "$work/shop-after"
  log "a site put up by hand was taken over and deployed twice, with its data and no moment down"
}

# What the host and Cloudflare hold of the environment $1: containers with when they started, volumes, networks, files,
# images of volumes that are attached, records.
shop_holds() {
  sudo docker ps -aq --no-trunc --filter label=com.docker.compose.project | xargs -r sudo docker inspect \
    | jq -S --arg project "shop-$1" '[.[] | select(.Config.Labels["com.docker.compose.project"] | . == $project or startswith($project + "-")) | {Id, Started: .State.StartedAt}] | sort_by(.Id) | .[]'
  sudo docker volume ls -q | grep -E "^shop-$1(-|_)" | sort || true
  sudo docker network ls --format '{{.Name}}' | grep -E "^shop-$1(-|_)" | sort || true
  sudo find /var/lib/symphony-agent/projects /var/lib/symphony-agent/volumes -maxdepth 1 -name "shop-$1*" 2>/dev/null | sort
  sudo losetup -l -n -O BACK-FILE | grep -F "/volumes/shop-$1/" || true
  curl -fsS "$cloudflare/_stub/state" | jq -S --arg name "$2" '.records[] | select(.name == $name)'
}

second_environment() {
  log "stage: a second environment, from nothing to nothing"
  shop_holds production "$shop_host" >"$work/shop-first"
  [ -s "$work/shop-first" ] || shop_failed "the first environment holds nothing to compare"
  first_environment="$environment" first_host="$shop_host"

  # From here on the manifest says where the migrations and their undo scripts are.
  mkdir -p "$work/shop/db/undo"
  sed -i 's|command: \[/app/migrate\]|command: [/app/migrate], files: "db/*.sql", undo: { command: [/app/undo], files: "db/undo/*.sql" }|' "$work/shop/.symphony/manifest.yml"
  sed -i 's|needs: \[postgres, redis\]|needs: [postgres, redis, file-storage]|' "$work/shop/.symphony/manifest.yml"
  grep -q '/app/undo' "$work/shop/.symphony/manifest.yml" && grep -q 'redis, file-storage' "$work/shop/.symphony/manifest.yml" || shop_failed "the manifest was not changed"
  pull_file_storage sudo docker
  echo "the notes" >"$work/shop/db/0001_notes.sql"
  shop_publish five "select 1"
  five="$sha"

  shop_name=preview shop_host=preview.e2e.test
  created="$(control POST infrastructure/environments -d "{\"repository_id\":\"shop\",\"name\":\"preview\",\"host_id\":\"$host\",
    \"services\":{\"site\":{\"memory_mb\":256},\"api\":{\"memory_mb\":256},\"postgres\":{\"memory_mb\":512},\"redis\":{\"memory_mb\":256},
      \"file-storage\":{\"memory_mb\":256,\"storage_limit_mb\":$file_storage_mb}},
    \"addresses\":{\"site\":{\"subdomain\":\"preview\",\"domain\":\"e2e.test\",\"account_id\":\"$account\"}}}")"
  environment="$(printf '%s' "$created" | jq -r .revision.environment_id)"
  [ "$environment" != null ] && [ "$environment" != "$first_environment" ] || shop_failed "the second environment: $created"
  shop_stage "created, and nothing of it runs" '.status == "draft" and .live == null'
  [ -z "$(shop_holds preview "$shop_host")" ] || shop_failed "creating it started something: $(shop_holds preview "$shop_host")"

  shop_call POST deploy -d "{\"commit\":\"$five\",\"by\":\"e2e\"}" >/dev/null
  shop_stage "its first deploy is live" ".live.commit == \"$five\" and .status == \"live\"" '.status == "failed"'
  shop_says "site five, api five: migrated by five"
  limit="$(sudo docker inspect "$(shop_container shop-preview postgres)" | jq '.[0].HostConfig.Memory')"
  [ "$limit" = $((512 * 1024 * 1024)) ] || shop_failed "postgres may use $limit bytes"
  stored="$(app_stores photo.png 'the photo' 2>&1)" || true
  [ "$stored" = 200 ] || shop_failed "the app stores a file: $stored"
  app_reads_photo sudo docker
  file_storage_full
  nothing_published
  storage_keys=/var/lib/symphony-agent/projects/shop-preview/secrets
  secrets_kept "$(sudo cat "$storage_keys/file_storage_access_key_id")" "$(sudo cat "$storage_keys/file_storage_secret_access_key")"

  echo "stars" >"$work/shop/db/0002_stars.sql"
  echo "no stars" >"$work/shop/db/undo/0002_stars.sql"
  shop_publish six "alter table notes add column stars int"
  shop_call POST deploy -d "{\"commit\":\"$sha\",\"by\":\"e2e\"}" >/dev/null
  shop_stage "its second deploy is live" ".live.commit == \"$sha\" and .status == \"live\"" '.status == "failed"'
  shop_says "site six, api six: migrated by five, migrated by six"
  app_reads_photo sudo docker

  plan="$(shop_call GET "plan?commit=$five")"
  printf '%s' "$plan" | jq -e '.plan | .kind == "rollback" and .migrations == ["0002_stars.sql"] and .undo.available' >/dev/null || shop_failed "the plan of the rollback: $plan"
  shop_call POST deploy -d "{\"commit\":\"$five\",\"by\":\"e2e\",\"undo_migrations\":true}" >/dev/null
  shop_stage "rolled back, its migration undone" ".live.commit == \"$five\" and .status == \"live\" and .cause == null" '.status == "failed" or (.live != null and .cause != null)'
  shop_says "site five, api five: migrated by five, migrated by six, 0002_stars.sql undone by six"
  columns="$(sudo docker exec "$(shop_container shop-preview postgres)" psql -U app -d app -Atc "select count(*) from information_schema.columns where table_name = 'notes' and column_name = 'stars'")"
  [ "$columns" = 0 ] || shop_failed "the column of the migration is still there"
  app_reads_photo sudo docker

  shop_publish seven "select broken from notes"
  shop_call POST deploy -d "{\"commit\":\"$sha\",\"by\":\"e2e\"}" >/dev/null
  shop_stage "a deploy of it that fails leaves the live version" \
    ".deploy.commit == \"$sha\" and .deploy.state == \"failed\" and .live.commit == \"$five\"" ".live.commit == \"$sha\""
  shop_says "site five, api five: migrated by five, migrated by six, 0002_stars.sql undone by six"
}

# The second environment is taken away from the host it moved to, and no host keeps anything of it.
second_environment_removed() {
  refused="$(shop_call POST remove -d '{"name":"production","by":"e2e"}')"
  printf '%s' "$refused" | jq -e '.error.code == "cannot_remove"' >/dev/null || shop_failed "removed by another's name: $refused"
  shop_call POST remove -d '{"name":"preview","by":"e2e"}' >/dev/null
  for _ in $(seq "$stage_timeout"); do [ -z "$(shop_environment)" ] && break; sleep 1; done
  [ -z "$(shop_environment)" ] || shop_failed "the second environment was not removed"
  left="$(shop_holds preview "$shop_host")"
  [ -z "$left" ] || shop_failed "removing it left: $left"
  left="$(on_second sh -c 'docker ps -aq --filter label=com.docker.compose.project=shop-preview; docker volume ls -q | grep "^shop-preview"; ls -d /var/lib/symphony-agent/*/shop-preview*; grep shop-preview /proc/mounts' 2>/dev/null || true)"
  [ -z "$left" ] || shop_failed "removing it left on the second host: $left"

  environment="$first_environment" shop_host="$first_host" shop_name=production
  shop_holds production "$shop_host" >"$work/shop-first-after"
  diff "$work/shop-first" "$work/shop-first-after" >&2 || shop_failed "the first environment is not as it was"
  rm -f "$work/shop-first" "$work/shop-first-after"
  shop_says "site four, api four: $notes"
  log "stage passed: a second environment, from nothing to nothing"
}

# The file storage takes no more than its limit: with no room left it refuses a file in words an S3 client knows, keeps
# what it has, and the database beside it still writes. The room is taken past it, which is quicker than files are.
file_storage_full() {
  size_mb="$(($(sudo stat -c %s "$file_storage.ext4") / 1024 / 1024))"
  [ "$size_mb" = "$file_storage_mb" ] || shop_failed "the file storage has $size_mb MB"
  # Not all of it at once, since the disk needs some of its room to say where the rest is; dd ends where there is none.
  sudo fallocate -l "$(($(sudo df --output=avail -B1 "$file_storage" | tail -1) - 32 * 1024 * 1024))" "$file_storage/ballast"
  sudo dd if=/dev/zero of="$file_storage/ballast" bs=64k oflag=append conv=notrunc 2>/dev/null || true
  # A file of many blocks: with the last one left the server takes a tiny file's bytes, has no room for what it notes
  # beside them, and answers 500.
  stored="$(app_stores late.png "$(head -c 200000 /dev/zero | tr '\0' x)" 2>&1)" || true
  [ "$stored" = 507 ] || shop_failed "a file stored with no room left: $stored"
  sudo docker exec "$(shop_container shop-preview postgres)" psql -q -U app -d app -v ON_ERROR_STOP=1 -c "create table beside_it (id int)" -c "insert into beside_it values (1)" -c "drop table beside_it" \
    || shop_failed "the database takes no write while the file storage is full"
  app_reads_photo sudo docker
  sudo rm "$file_storage/ballast"
  stored="$(app_stores late.png 'room again' 2>&1)" || true
  [ "$stored" = 200 ] || shop_failed "a file stored once there is room again: $stored"
  log "the file storage was full to its limit, and nothing else was"
}

# What the stages above left on the host, whatever stopped them.
deploys_teardown() {
  for project in $(sudo docker ps -a --format '{{.Label "com.docker.compose.project"}}' | grep -E '^(shop-|symphony_edge$)' | sort -u); do
    sudo docker compose -p "$project" down --volumes >/dev/null 2>&1 || true
  done
  sudo umount "$file_storage" 2>/dev/null || true
  sudo rm -rf /opt/shop
}
