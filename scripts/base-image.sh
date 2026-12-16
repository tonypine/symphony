#!/usr/bin/env bash
# The images Symphony's own builds start from (images/base/images.txt), each read by its digest from
# our copy on ghcr.io, and from Docker Hub when the copy cannot be read: a machine with no ghcr.io
# login, or a version whose copy is not published yet. Both hold the same bytes.
#
#   scripts/base-image.sh pull <name> [platform]  pulls it (unless this machine has it) and prints its reference
#   scripts/base-image.sh find <name>             prints the reference to read it by, and pulls nothing
#   scripts/base-image.sh publish                 copies to ghcr.io what is not there yet; needs a login that may push
#
# A failure names the image, each registry asked and what it answered.
#
# GitHub's hosted runners come with a Docker Hub login of GitHub's own. When Docker Hub refuses that
# login it refuses every pull made with it, public images too, so it is dropped here first: these
# images need none.
set -euo pipefail

copies="ghcr.io/tonypine/symphony-base-images"
list="${SYMPHONY_BASE_IMAGES:-$(cd "$(dirname "$0")/.." && pwd -P)/images/base/images.txt}"

usage() {
  echo "usage: scripts/base-image.sh pull <name> [platform] | find <name> | publish" >&2
  exit 2
}

say() { echo "base-image: $*" >&2; }

# Sets `source` (the image on Docker Hub), `digest`, and the references of the original and its copy.
read_image() {
  local line
  line="$(awk -v name="$1" '$1 == name { print $2, $3 }' "$list")"
  if [ -z "$line" ]; then
    say "images/base/images.txt names no image '$1'"
    exit 2
  fi
  read -r source digest <<< "$line"
  original="docker.io/${source%:*}@$digest"
  case "$source" in */*) ;; *) original="docker.io/library/${source%:*}@$digest" ;; esac
  copy="$copies@$digest"
  copy_tag="$copies:$1-${source##*:}"
}

drop_hosted_login() {
  if [ "${RUNNER_ENVIRONMENT:-}" = github-hosted ]; then docker logout > /dev/null 2>&1 || true; fi
}

# Runs the command given with each reference in turn, the copy's first; prints the first it succeeds with.
first_that_works() {
  local name="$1" answer copy_answer
  shift
  if copy_answer="$("$@" "$copy" 2>&1)"; then
    echo "$copy"
    return
  fi
  say "$name: ghcr.io did not give $copy_tag ($copy_answer); asking Docker Hub"
  # On main every copy is published, so this is a fault to look at there: a login or a copy is missing.
  if [ "${GITHUB_ACTIONS:-}" = true ]; then echo "::warning title=Docker Hub was asked::ghcr.io did not give $copy_tag" >&2; fi
  if answer="$("$@" "$original" 2>&1)"; then
    echo "$original"
    return
  fi
  say "cannot get the image $source ($digest):"
  say "  from ghcr.io, $copy_tag: $copy_answer"
  say "  from Docker Hub, docker.io: $answer"
  exit 1
}

held() {
  [ "$(docker image inspect --format '{{.Os}}/{{.Architecture}}' "$1" 2> /dev/null)" = "$2" ]
}

pull() {
  local name="$1" platform="$2" reference
  read_image "$name"
  for reference in "$copy" "$original"; do
    if [ -n "$platform" ] && held "$reference" "$platform"; then
      echo "$reference"
      return
    fi
  done
  drop_hosted_login
  if [ -n "$platform" ]; then first_that_works "$name" docker pull --quiet --platform "$platform"; else first_that_works "$name" docker pull --quiet; fi
}

find_image() {
  read_image "$1"
  drop_hosted_login
  first_that_works "$1" docker buildx imagetools inspect
}

# Only an answer that the copy, or the whole package (before the first copy), does not exist means
# "not published": any other failure stops here rather than copy again.
publish() {
  local name answer
  drop_hosted_login
  for name in $(awk '!/^#/ && NF { print $1 }' "$list"); do
    read_image "$name"
    if answer="$(docker buildx imagetools inspect "$copy" 2>&1)"; then
      say "$copy_tag is published already."
    elif ! printf '%s' "$answer" | grep -Eqi 'not found|manifest unknown|no such manifest|name unknown'; then
      say "cannot tell whether ghcr.io has $copy_tag: $answer"
      exit 1
    else
      say "copying $source to $copy_tag"
      if ! answer="$(docker buildx imagetools create --tag "$copy_tag" "$original" 2>&1)"; then
        say "cannot copy $source from Docker Hub to ghcr.io, $copy_tag: $answer"
        exit 1
      fi
      if ! answer="$(docker buildx imagetools inspect "$copy" 2>&1)"; then
        say "$copy_tag was pushed, but ghcr.io does not give it by $digest: $answer"
        exit 1
      fi
    fi
  done
}

case "${1:-}" in
  pull) [ $# -ge 2 ] && [ $# -le 3 ] || usage; pull "$2" "${3:-}" ;;
  find) [ $# -eq 2 ] || usage; find_image "$2" ;;
  publish) [ $# -eq 1 ] || usage; publish ;;
  *) usage ;;
esac
