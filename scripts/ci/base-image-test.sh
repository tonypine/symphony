#!/usr/bin/env bash
# Tests scripts/base-image.sh against a stub docker, and that what builds from the images names them
# as the list does. Run: bash scripts/ci/base-image-test.sh
set -euo pipefail

repo="$(cd "$(dirname "$0")/../.." && pwd -P)"
script="$repo/scripts/base-image.sh"
tmp="$(mktemp -d "${TMPDIR:-/tmp}/base-image.XXXXXX")"
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/bin"

# The stub logs every call. It refuses a reference that a line of $tmp/refused begins, with the rest of that line.
cat > "$tmp/bin/docker" <<STUB
#!/bin/sh
echo "\$*" >> "$tmp/calls"
for reference in "\$@"; do :; done
case "\$1 \$2" in
  "image inspect") grep -qx "\$reference" "$tmp/held"; exit ;;
  "logout "*) exit 0 ;;
esac
while read -r prefix answer; do
  case "\$reference" in "\$prefix"*) echo "\$answer" >&2; [ ! -f "$tmp/copies" ] || : > "$tmp/refused"; exit 1 ;; esac
done < "$tmp/refused"
case "\$*" in *--raw*) cat "$tmp/index" ;; *) echo pulled ;; esac
STUB
chmod +x "$tmp/bin/docker"

sha() { printf 'sha256:%064d' "$1"; }
cat > "$tmp/images.txt" <<LIST
# a comment
one  owner/one:1.0  $(sha 1) $(sha 11) $(sha 12)
two  two:2-slim     $(sha 2) $(sha 21) $(sha 22)
LIST
echo "$(sha 11) $(sha 12) $(sha 21) $(sha 22)" > "$tmp/index"
export PATH="$tmp/bin:$PATH" SYMPHONY_BASE_IMAGES="$tmp/images.txt"
unset RUNNER_ENVIRONMENT GITHUB_ACTIONS
copies=ghcr.io/tonypine/symphony-base-images
failed=0

# run <refused lines> <held image> <argument>...
run() {
  printf '%s' "$1" > "$tmp/refused"; echo "$2" > "$tmp/held"; : > "$tmp/calls"; shift 2
  status=0
  "$script" "$@" > "$tmp/out" 2> "$tmp/err" || status=$?
}
check() {
  if [ "$2" != "$3" ]; then printf 'FAIL %s\n  expected: %s\n  got:      %s\n' "$1" "$3" "$2"; failed=1; fi
}
says() {
  if ! grep -qF -- "$2" "$tmp/err"; then printf 'FAIL %s: not said: %s\n%s\n' "$1" "$2" "$(cat "$tmp/err")"; failed=1; fi
}
no_copy="ghcr.io denied
"

run "" "" pull one linux/arm64
check "the copy is read first, by its platform's digest" "$status $(cat "$tmp/out")" "0 $copies@$(sha 12)"
check "Docker Hub is not asked" "$(grep -c "^pull.*docker.io" "$tmp/calls" || true)" 0

run "$no_copy" "" pull two linux/arm64
check "without the copy, Docker Hub's, by the same digest" "$status $(cat "$tmp/out")" "0 docker.io/library/two@$(sha 22)"
says "the fallback is said" "ghcr.io did not give $copies:two-2-slim (denied)"
GITHUB_ACTIONS=true run "$no_copy" "" pull two linux/arm64
says "and is a warning on a GitHub run" "::warning title=Docker Hub was asked::"

run "" "docker.io/owner/one@$(sha 12)" pull one linux/arm64
check "an image this machine has is not pulled" "$(cat "$tmp/out") $(grep -c '^pull' "$tmp/calls" || true)" "docker.io/owner/one@$(sha 12) 0"
# Docker refuses one digest for a second platform ("cannot overwrite digest"), so each has its own.
run "" "$copies@$(sha 12)" pull one linux/amd64
check "one it has for another platform is" "$(cat "$tmp/out")" "$copies@$(sha 11)"
run "" "" pull one
check "with no platform, the index" "$(cat "$tmp/out")" "$copies@$(sha 1)"

run "${no_copy}docker.io toomanyrequests: too many failed login attempts
" "" pull one linux/arm64
check "a pull both refuse fails" "$status $(cat "$tmp/out")" "1 "
says "it names the image" "cannot get the image owner/one:1.0 ($(sha 12))"
says "it names our registry and its answer" "from ghcr.io, $copies:one-1.0: denied"
says "it names Docker Hub and its answer" "from Docker Hub, docker.io: toomanyrequests: too many failed login attempts"

run "$no_copy" "" find one
check "find pulls nothing" "$(cat "$tmp/out") $(grep -c '^pull' "$tmp/calls" || true)" "docker.io/owner/one@$(sha 1) 0"

run "" "" pull one
check "a login is left alone" "$(grep -c '^logout' "$tmp/calls" || true)" 0
RUNNER_ENVIRONMENT=github-hosted run "" "" pull one
check "a hosted runner's own Docker Hub login is dropped before any pull" "$(grep -v "^image inspect" "$tmp/calls" | head -1)" logout

run "" "" publish
check "what is published is not copied again" "$status $(grep -c create "$tmp/calls" || true)" "0 0"
run "ghcr.io unexpected status: 503
" "" publish
check "an answer that is not 'not published' copies nothing" "$status $(grep -c create "$tmp/calls" || true)" "1 0"
says "it says why" "cannot tell whether ghcr.io has $copies:one-1.0: unexpected status: 503"
# The first look finds none; the copy makes it readable.
: > "$tmp/copies"
run "ghcr.io $copies@$(sha 1): not found
" "" publish
check "one that is not there is copied by its digest" "$status $(grep create "$tmp/calls")" "0 buildx imagetools create --tag $copies:one-1.0 docker.io/owner/one@$(sha 1)"
rm "$tmp/copies"
echo "$(sha 11) $(sha 12) $(sha 21)" > "$tmp/index"
run "" "" publish
check "a platform digest the image does not have is refused" "$status" 1
says "it names the image and the digest" "gives two a platform digest that two:2-slim does not have: $(sha 22)"

run "" "" pull three
check "an unknown name is refused" "$status" 2

# The list itself, and the Dockerfile's own default, which a plain `docker build images/run` starts from.
bad="$(awk '!/^#/ && NF && !(NF == 5 && $2 ~ /:[^:]+$/ && ($3 $4 $5) ~ /^(sha256:[0-9a-f]+)+$/ && length($3 $4 $5) == 213)' "$repo/images/base/images.txt")"
check "every image of the list has a tag and three digests" "$bad" ""
check "the run image's BASE is the list's debian" "$(sed -n 's/^ARG BASE=//p' "$repo/images/run/Dockerfile")" "$(awk '$1 == "debian" { print $2 "@" $3 }' "$repo/images/base/images.txt")"
check "the maintenance page a moving site shows is the list's nginx" "$(sed -n 's/^ *@maintenance_image "\(.*\)"$/\1/p' "$repo/lib/symphony_elixir/infrastructure/compose.ex")" "$(awk '$1 == "nginx" { print $2 }' "$repo/images/base/images.txt")"
check "the file storage's server is the list's versitygw" "$(sed -n 's/^ *@versitygw_image "\(.*\)"$/\1/p' "$repo/lib/symphony_elixir/runner/app_services.ex")" "$(awk '$1 == "versitygw" { print $2 "@" $3 }' "$repo/images/base/images.txt")"

[ "$failed" = 0 ] && echo "base-image: all cases passed"
exit "$failed"
