#!/bin/bash
# The build cache of a CI runner that keeps its disk between jobs (a self-hosted Mac runner).
# Two things live under $SYMPHONY_CI_CACHE:
#
#   work/<toolchain>/refs/<ref>/<flavour>   the compiler's own folders, one set per branch, so a
#                                      push recompiles what it changed. A new branch starts from
#                                      main's set. Builds run in work/<toolchain>/active/<flavour>;
#                                      copies between the two are APFS clones (no space until changed).
#                                      Each runner of a VM has a work area of its own, at
#                                      $SYMPHONY_CI_WORK (default $SYMPHONY_CI_CACHE/work): its states
#                                      hold absolute paths, so they can't move to another runner's.
#                                      The first job of a runner ($RUNNER_NAME) to use a work area
#                                      claims it (work/.owner); only its owner prunes it freely, and a
#                                      job of another runner in it fails at once (two runners sharing
#                                      one active folder overwrite each other's builds).
#   store/<kind>/<key>/                finished pieces, shared by the VM's runners, filed under a key
#                                      made from the content of the paths that feed them, so a job
#                                      that needs a piece some job already built takes it instead of
#                                      building it again:
#                                        app      macos' SymphonyBar executable (release)
#                                        server   the Symphony release (`make release`), per build number
#                                        gallery  the Component Gallery as an app (`make gallery-app`)
#
# With SYMPHONY_CI_CACHE unset, a job in an account of its own caches in its home (own_account). On GitHub's own runners nothing is cached: `app` and `server` build
# in place, as the workflows did before, and `get` always misses.
#
#   build-store.sh key app                      the app executable's key at HEAD
#   build-store.sh key gallery                  the gallery app's key at HEAD
#   build-store.sh key server <build-number>    the release's key at HEAD for that build number
#   build-store.sh work <ref> <flavour> [--fresh|--fresh-once]   puts the branch's saved state (else
#                                               main's) in the active folder and prints it; --fresh
#                                               empties it; --fresh-once empties it unless this job
#                                               already did, at this commit
#   build-store.sh save <ref> <flavour>         files the active folder's state under the branch (whole:
#                                               copied beside it, then swapped in)
#   build-store.sh stamp                        gives the sources content-made times (after checkout)
#   build-store.sh get <kind> <key> <dest> [--clean]   copies the piece to <dest>; exit 1 on a miss (or a
#                                               piece with no `done` file: one not wholly written).
#                                               --clean takes only a piece from a clean build
#   build-store.sh put <kind> <key> <src> <clean|incremental>
#   build-store.sh app <dest> [--clean]         the executable at <dest>: from the store, else built
#                                               (in <ref>'s working folder, $SYMPHONY_CI_REF) and filed
#   build-store.sh server <build-number> <dest> the release at <dest>: from the store, else built and filed
#   build-store.sh gallery <dest>               the gallery app at <dest>: from the store, else built (on
#                                               <ref>'s debug working folder, the tests') and filed
#   build-store.sh prune                        drops old pieces, never one used in the last
#                                               $SYMPHONY_CI_IN_USE_MINUTES (180) (the other runner may be copying it),
#                                               and trims this runner's own work area: states saves put
#                                               aside, another Xcode's folders, and the branch states and
#                                               active folders and another Xcode's folders not used in
#                                               $SYMPHONY_CI_STALE_HOURS (24), and the runner's own _diag logs
#                                               that old. While the disk has less than $SYMPHONY_CI_MIN_FREE_GB (20)
#                                               free, it drops idle pieces and this runner's branch states,
#                                               oldest first. It deletes nothing outside the cache, the work
#                                               area and the runner's _diag, and refuses a cache or work area
#                                               that is not one (see dedicated_folder)
#   build-store.sh space [<path>...]            reports the disk's free space against that floor, and the
#                                               size of the store, each runner's work area and each <path>
#   build-store.sh room [<path>...]             prune, then, still under the floor, this runner's warm
#                                               states too (main's, the job's branch's, the active folders,
#                                               another Xcode's), oldest first, so the build starts from
#                                               nothing; then space; exit 1 when the floor is still not met,
#                                               naming those sizes, so a full disk is named before a build fails on it
#
# The key lists (APP_INPUTS, SERVER_INPUTS, GALLERY_INPUTS) are the whole contract: a path that feeds a piece and
# is missing from its list lets a job take a stale piece. When unsure, list it. A release never
# takes an incremental piece: main builds clean (`work main <flavour> --fresh`) and files `clean`.
set -euo pipefail

REPO=$(cd "$(dirname "$0")/../.." && pwd)
# Whether this job has a macOS account of its own, kept between its repository's jobs, on a VM whose GitHub jobs Symphony
# runs (symphony-desktop-step is on their PATH). Its cache is in its home, and its runner has a new name at every job.
own_account() { command -v symphony-desktop-step > /dev/null 2>&1; }
ROOT=${SYMPHONY_CI_CACHE:-}
if [ -z "$ROOT" ] && own_account; then ROOT="$HOME/Library/Caches/symphony-ci"; fi
RUNNER=${RUNNER_NAME:-}
if [ -n "$RUNNER" ] && own_account; then RUNNER=$(id -un); fi
# In a job VM Symphony makes for the repository, a job's runner has a new name at every job and its slot stays
# (SYMPHONY_RUNNER_SLOT, with the slot's own SYMPHONY_CI_WORK): the slot is what owns a work area there.
if [ -n "$RUNNER" ] && [ -n "${SYMPHONY_RUNNER_SLOT:-}" ]; then RUNNER="slot-$SYMPHONY_RUNNER_SLOT"; fi
WORK=${SYMPHONY_CI_WORK:-${ROOT:+$ROOT/work}}
KEEP_PIECES=${SYMPHONY_CI_KEEP_PIECES:-30}
KEEP_REFS=${SYMPHONY_CI_KEEP_REFS:-20}
# Longer than any job: a folder touched more recently may be in use by another runner's job.
IN_USE_MINUTES=${SYMPHONY_CI_IN_USE_MINUTES:-180}
# The free space a job needs (a clean gate run builds the app and two releases and copies them).
# Below it, prune drops idle pieces and branch states beyond KEEP_PIECES and KEEP_REFS.
MIN_FREE_GB=${SYMPHONY_CI_MIN_FREE_GB:-20}
# A branch state or active folder of this runner's own work area not used for this long is dropped.
STALE_HOURS=${SYMPHONY_CI_STALE_HOURS:-24}

# What feeds the SymphonyBar executable. Tests, snapshots, Info.plist and Resources
# are not in it: `make app` assembles those around it on every build.
APP_INPUTS="macos/Sources macos/Package.swift macos/Makefile .xcode-version"
# What feeds `make gallery-app`: the stories, the app's sources they are compiled with, and the fixtures
# it copies into the gallery's bundle.
GALLERY_INPUTS="macos/Gallery macos/Sources macos/Package.swift macos/Makefile .xcode-version macos/Tests/Fixtures test/fixtures/api"
# What feeds `make release`.
SERVER_INPUTS="lib config priv rel host_agent mix.exs mix.lock mise.toml Makefile"

die() { echo "build-store: $*" >&2; exit 2; }
note() { echo "build-store: $*" >&2; }
enabled() { [ -n "$ROOT" ]; }

# The key of a piece: the git object of each input at HEAD, the machine's architecture and the
# words after the inputs (the build number, the build's environment). Uncommitted changes to an
# input have no object, so they turn the cache off for that piece rather than file it under HEAD's key.
key_of() { # "<inputs>" extra...
  local inputs=$1; shift
  local path lines=""
  # shellcheck disable=SC2086
  if [ -n "$(git -C "$REPO" status --porcelain -- $inputs 2>/dev/null)" ]; then return 1; fi
  for path in $inputs; do
    lines="$lines$path $(git -C "$REPO" rev-parse --verify -q "HEAD:$path" || echo absent)
"
  done
  printf '%s%s %s\n' "$lines" "$(uname -m)" "$*" | shasum -a 256 | cut -c1-32
}

app_key() { key_of "$APP_INPUTS" release; }
gallery_key() { key_of "$GALLERY_INPUTS" gallery; }
server_key() { key_of "$SERVER_INPUTS" "build=$1" "sha=${SYMPHONY_BUILD_SHA:-}" "repo=${SYMPHONY_BUILD_REPO:-}"; }

# The Xcode a working folder belongs to (another Xcode starts clean), named as `xcodebuild -version`
# prints it: Xcode-26.6-Build-version-17F42. Read from the selected Xcode's version.plist, not from
# a run of xcodebuild, so every call of a job, and of the other runner's beside it, gets the same name.
toolchain() {
  local plist short build
  plist="$(xcode-select -p 2>/dev/null)/../version.plist"
  if short=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$plist" 2>/dev/null) &&
    build=$(/usr/libexec/PlistBuddy -c 'Print :ProductBuildVersion' "$plist" 2>/dev/null); then
    echo "Xcode-$short-Build-version-$build"
  else
    xcodebuild -version 2>/dev/null | tr -s ' \n' '-' | sed 's/-$//' || echo unknown
  fi
}

safe_ref() { printf '%s' "$1" | tr -c 'A-Za-z0-9._-' '_'; }

copy() { # APFS clones where the disk allows, a plain copy elsewhere
  # A destination it can't clear fails the copy, never one nested in what is left of it.
  rm -rf "$2" 2>/dev/null || return 1
  [ ! -e "$2" ] || return 1
  mkdir -p "$(dirname "$2")"
  cp -cR "$1" "$2" 2>/dev/null || { rm -rf "$2"; cp -R "$1" "$2"; }
}

age_seconds() { echo $(( $(date +%s) - $(stat -f %m "$1" 2>/dev/null || echo 0) )); }
# Older than IN_USE_MINUTES: no job can still be using it.
idle() { [ "$(age_seconds "$1")" -ge $((IN_USE_MINUTES * 60)) ]; }
# Longer than any copy of a piece: a take mark older than this is a stopped job's.
COPY_MINUTES=30
# Whether a job is copying the piece at <entry>: it holds a take mark younger than COPY_MINUTES.
being_copied() {
  local mark
  for mark in "$1"/taken.*; do
    if [ -f "$mark" ] && [ "$(age_seconds "$mark")" -lt $((COPY_MINUTES * 60)) ]; then return 0; fi
  done
  return 1
}
# Not used in STALE_HOURS: not worth keeping warm.
stale() { [ "$(age_seconds "$1")" -ge $((STALE_HOURS * 3600)) ]; }

# Claims the work area for this job's runner, or fails the job when another runner owns it.
# A runner runs one job at a time, so nothing in its own area is in use while its job prunes, and
# its prune needs no IN_USE_MINUTES wait there. The first runner to build or prune in an area
# claims it, and every later job of it renews the claim (the file's time). The owner file is
# always whole: written beside it, then linked in (the claim: fails when the file exists) or
# renamed over it (the renewal), so a reader never sees it half-written.
# A job of another runner in an area whose owner is alive means two runners share it, which breaks
# both runners' builds, so the job stops here naming both. An owner is gone, and the area passes to
# this runner, when no runner of this machine has its name (a runner renamed or removed: each
# runner's ~/runner*/.runner names it) or it had no job in STALE_HOURS. An owner file with no name
# in it is never a gone owner: the job stops, naming the file.
# Exit 1, with nothing claimed, for a job with no RUNNER_NAME (a run by hand, the test's): it keeps the wait.
claim_work() {
  [ -n "$RUNNER" ] && [ -n "$WORK" ] || return 1
  local owner_file="$WORK/.owner" owner tmp
  mkdir -p "$WORK"
  # A claim's temp file left by a job stopped between writing and linking it.
  find "$WORK" -maxdepth 1 -name '.owner.*' -type f -mmin +60 -delete 2>/dev/null || true
  tmp=$(mktemp "$WORK/.owner.XXXXXX") || return 1
  # A write that failed (a full disk) never claims nor replaces the owner file: the job prunes
  # as one that owns nothing, and the next job claims it.
  if ! { echo "$RUNNER" > "$tmp"; } 2>/dev/null || [ ! -s "$tmp" ]; then
    rm -f "$tmp"; note "work: could not write $tmp; $WORK is not claimed by this job"; return 1
  fi
  if ln "$tmp" "$owner_file" 2>/dev/null; then rm -f "$tmp"; return 0; fi
  owner=$(cat "$owner_file" 2>/dev/null || true)
  if [ -z "$owner" ]; then
    rm -f "$tmp"
    echo "::error::The work area $WORK has an owner file with no runner name in it ($owner_file), so runner $RUNNER can't tell whether another runner uses the area. Delete the file if only $RUNNER uses $WORK." >&2
    exit 3
  fi
  if [ "$owner" != "$RUNNER" ]; then
    if ! runner_here "$owner"; then
      note "work: $WORK belonged to runner $owner, which is no runner of this machine now; it is $RUNNER's now"
    elif stale "$owner_file"; then
      note "work: $WORK belonged to runner $owner, which has had no job in $STALE_HOURS hours; it is $RUNNER's now"
    else
      rm -f "$tmp"
      echo "::error::Two runners share the work area $WORK: runner $owner owns it (its last job was $(( $(age_seconds "$owner_file") / 60 )) minutes ago) and runner $RUNNER's job uses it too. Give $RUNNER a work area of its own: SYMPHONY_CI_WORK in its .env." >&2
      exit 3
    fi
  fi
  mv -f "$tmp" "$owner_file"   # renews the claim
}

# Whether a runner of this machine is named <name>: each runner's folder (~/runner, ~/runner-2)
# holds a .runner file with its agentName. With no .runner file at all it can't tell, so yes.
runner_here() {
  local runner_files=("$HOME"/runner*/.runner)
  [ -e "${runner_files[0]}" ] || return 0
  grep -qF "\"agentName\": \"$1\"" "${runner_files[@]}" 2>/dev/null
}

# Removes a folder of the cache, with the active folder's .ref and .fresh beside it. The .ref goes
# first and the folder is renamed out of its place before it is deleted, so a job stopped half-way
# never leaves a half-deleted folder where the next job would build on it; `prune` clears what is
# left of one (clear_leftovers).
drop() {
  local path=${1%/} trash
  rm -f "$path.ref" "$path.fresh"
  [ -e "$path" ] || return 0
  trash=$(aside_name "$path")
  if mv "$path" "$trash" && rm -rf "$trash" 2>/dev/null; then return 0; fi
  note "prune: could not remove all of $path; the next prune tries again"
}
# The name a folder takes when it leaves its place to be deleted: .dropping.<name>.<time>.<pid>,
# beside it. The time is when it left (a rename keeps the folder's own time).
aside_name() { echo "$(dirname "$1")/.dropping.$(basename "$1").$(date +%s).$$"; }
# Deletes what is left of folders set aside to be deleted, once set aside over a minute ago: a
# younger one may be a piece `put` moved aside and is about to move back (a take began meanwhile).
clear_leftovers() {
  local dir leftover since
  for dir in "$@"; do
    for leftover in "${dir%/}"/.dropping.*; do
      [ -e "$leftover" ] || continue
      since=${leftover%.*}; since=${since##*.}
      case "$since" in ''|*[!0-9]*) since=0;; esac
      if [ $(( $(date +%s) - since )) -ge 60 ]; then rm -rf "$leftover" 2>/dev/null || true; fi
    done
  done
}

# A step tests run their own command at (SYMPHONY_CI_TEST_HOOK <stage>), to make a race happen
# where it can: nothing when unset, as on every runner.
test_hook() { if [ -n "${SYMPHONY_CI_TEST_HOOK:-}" ]; then bash -c "$SYMPHONY_CI_TEST_HOOK" test-hook "$1"; fi; }

# A compiler's folder cannot be copied to another path and reused: Swift's module cache refuses
# files compiled under another path. So every build runs in one fixed place, <work>/<toolchain>/active/<flavour>,
# and each branch's state is kept beside it: `work` puts the branch's saved state (else main's) into
# the active place, `save` files the active state back under the branch. A runner runs one job at
# a time and has a work area of its own, so the active place has one user.

# A saved state keeps the object of every source file the branch it came from had. A source this
# branch deleted leaves its object behind, and the linker takes it in with the rest (undefined
# symbols from a file that no longer exists). So an object with no source of that name in the
# checkout is dropped, with the files the compiler wrote beside it, and so are the build plans,
# which the compiler writes again from the sources it finds.
prune_orphans() {
  local dir=$1 obj base stem
  [ -d "$dir" ] || return 0
  while IFS= read -r obj; do
    base=$(basename "$obj" .o)   # File.swift
    stem=${base%.swift}
    [ -n "$(find "$REPO/macos" "$REPO/priv" -name "$base" -not -path '*/.build/*' -print -quit 2>/dev/null)" ] && continue
    note "work: dropping the object of a deleted source: $base"
    rm -f "$(dirname "$obj")/$stem".*
  done < <(find "$dir" -name '*.swift.o' 2>/dev/null)
  find "$dir" -maxdepth 2 -name '*.yaml' -delete 2>/dev/null || true
}

cmd_work() {
  local ref=${1:?ref} flavour=${2:?flavour} fresh=${3:-}
  enabled || { echo ""; return 0; }
  local base active own seed job
  base="$WORK/$(toolchain)"; active="$base/active/$flavour"
  own="$base/refs/$(safe_ref "$ref")/$flavour"; seed="$base/refs/main/$flavour"
  mkdir -p "$(dirname "$active")"
  claim_work || true   # claims the area for this runner, or stops a job of another runner
  touch "$base"   # a toolchain in use is never pruned
  # --fresh-once: from nothing, unless this job (run, attempt, job, commit) already emptied it and
  # has built in it since. A second build of the same commit in the same job, on top of that clean
  # state, is a clean build too: nothing in it came from another commit.
  job="${GITHUB_RUN_ID:-}.${GITHUB_RUN_ATTEMPT:-}.${GITHUB_JOB:-}.$(git -C "$REPO" rev-parse HEAD 2>/dev/null || true)"
  if [ "$fresh" = "--fresh-once" ]; then
    if [ -n "${GITHUB_RUN_ID:-}" ] && [ "$(cat "$active.fresh" 2>/dev/null)" = "$job" ] &&
      [ "$(cat "$active.ref" 2>/dev/null)" = "$ref" ] && [ -d "$active" ]; then
      note "work: $ref/$flavour was built from nothing earlier in this job; building on it"
      fresh=""
    else
      fresh="--fresh"
    fi
  fi
  if [ "$(cat "$active.ref" 2>/dev/null)" = "$ref" ] && [ -d "$active" ] && [ "$fresh" != "--fresh" ]; then
    : # the active state is already this branch's (the last job was the same branch's)
  else
    # The .ref goes first, as in drop: a job stopped while the folder is emptied or copied over
    # leaves a folder no branch takes for its own.
    rm -f "$active.ref" "$active.fresh"
    if [ "$fresh" = "--fresh" ]; then
      rm -rf "$active"; mkdir -p "$active"; echo "$job" > "$active.fresh"
    elif [ -d "$own" ] && copy "$own" "$active"; then
      :
    elif [ -d "$seed" ] && note "work: $ref/$flavour starts from main's" && copy "$seed" "$active"; then
      :
    else
      rm -rf "$active"; mkdir -p "$active"
    fi
  fi
  echo "$ref" > "$active.ref"
  prune_orphans "$active"
  # a branch in use is the last to be pruned
  if [ -d "$base/refs/$(safe_ref "$ref")" ]; then touch "$base/refs/$(safe_ref "$ref")"; fi
  echo "$active"
}

# The build tools decide what to recompile from each file's time, and git gives every file it
# writes the time of the checkout. So after one branch's job, another branch's files that differ
# all look new, and a switch between branches recompiled nearly everything (measured: 115 s against
# 7 s). `stamp` gives every tracked source file a time made from its content, so the same content
# has the same time whichever job wrote it. Run it after the checkout, before the first build.
STAMP_PATHS="macos"
cmd_stamp() {
  enabled || return 0
  local mode hash _stage path
  # shellcheck disable=SC2086
  git -C "$REPO" ls-files -s -- $STAMP_PATHS | while read -r mode hash _stage path; do
    [ -f "$REPO/$path" ] || continue
    touch -t "$(date -r $((1500000000 + 0x${hash:0:7})) +%Y%m%d%H%M.%S)" "$REPO/$path"
  done
}

# Atomic, as `put` is: the state is copied beside the saved one and swapped in with a rename, so a
# stopped job never leaves a half-written state. The state it replaces goes to work/<toolchain>/old,
# where a copy already reading it can finish; the runner's own next `prune` removes it.
cmd_save() {
  local ref=${1:?ref} flavour=${2:?flavour}
  enabled || return 0
  local base active dir own tmp old
  base="$WORK/$(toolchain)"; active="$base/active/$flavour"
  dir="$base/refs/$(safe_ref "$ref")"; own="$dir/$flavour"
  [ -d "$active" ] && [ "$(cat "$active.ref" 2>/dev/null)" = "$ref" ] || { note "save: the active $flavour is not $ref's; nothing saved"; return 0; }
  mkdir -p "$dir" "$base/old"
  tmp=$(mktemp -d "$dir/.save.XXXXXX")
  copy "$active" "$tmp/state"
  if [ -d "$own" ]; then
    old=$(mktemp -d "$base/old/$(safe_ref "$ref").$flavour.XXXXXX")
    mv "$own" "$old/state"
  fi
  mv "$tmp/state" "$own"; rmdir "$tmp"
  touch "$dir"
}

cmd_get() {
  local kind=${1:?kind} key=${2:?key} dest=${3:?dest} only=${4:-}
  enabled || return 1
  local entry="$ROOT/store/$kind/$key"
  # A piece is whole once its `done` file is there: `put` writes it last, before it renames the
  # piece into place.
  [ -d "$entry" ] && [ -e "$entry/payload" ] && [ -f "$entry/done" ] || return 1
  if [ "$only" = "--clean" ] && [ "$(cat "$entry/mode" 2>/dev/null)" != clean ]; then
    note "get: $kind/$key is from an incremental build; a clean one is wanted"
    return 1
  fi
  # A take mark of its own while it copies (`put` keeps a piece that has one), made inside the
  # piece, so a piece a put just moved away is a miss rather than a mark at an empty key; and
  # removed when the copy ends. A job stopped mid-copy leaves its mark, which counts for
  # COPY_MINUTES only. Touching the folder tells `prune` the piece is in use.
  local mark status=0
  mark=$(mktemp "$entry/taken.XXXXXX" 2>/dev/null) || return 1
  touch -c "$entry"
  # A copy that fails leaves nothing at <dest> and exits 3, so the caller never takes part of a
  # piece, and tells a failed copy from a miss. One more try first: a put that found the mark
  # only after moving the piece aside has moved it back.
  test_hook get-copy
  if ! copy "$entry/payload" "$dest" 2>/dev/null && ! { test_hook get-retry; copy "$entry/payload" "$dest" 2>/dev/null; }; then
    rm -rf "$dest" 2>/dev/null || true
    note "get: copying $kind/$key to $dest failed"
    status=3
  fi
  rm -f "$mark"
  [ "$status" = 0 ] || return "$status"
  note "get: $kind/$key ($(cat "$entry/mode" 2>/dev/null)) -> $dest"
}

cmd_put() {
  local kind=${1:?kind} key=${2:?key} src=${3:?src} mode=${4:?clean|incremental}
  enabled || return 0
  [ -e "$src" ] || die "put: $src does not exist"
  local entry="$ROOT/store/$kind/$key" tmp
  # A clean piece is never replaced by an incremental one (a piece with no `done` file is no piece).
  if [ "$mode" = incremental ] && [ -f "$entry/done" ] && [ "$(cat "$entry/mode" 2>/dev/null)" = clean ]; then
    note "put: $kind/$key already holds a clean build; kept"; return 0
  fi
  # Nor one a job is copying (a take mark of `get`'s).
  if being_copied "$entry"; then note "put: $kind/$key is being copied by another job; kept"; return 0; fi
  if [ -e "$entry/payload" ] && [ -f "$src" ] && ! cmp -s "$src" "$entry/payload"; then
    note "put: $kind/$key differs from the piece already filed under that key (was $(cat "$entry/mode" 2>/dev/null), now $mode)"
  fi
  mkdir -p "$ROOT/store/$kind"
  tmp=$(mktemp -d "$ROOT/store/$kind/.put.XXXXXX")
  copy "$src" "$tmp/payload"
  echo "$mode" > "$tmp/mode"
  git -C "$REPO" rev-parse HEAD > "$tmp/commit" 2>/dev/null || true
  touch "$tmp/done"
  # The piece it replaces leaves its place by a rename before the new one is renamed in, and is
  # deleted only then, so a job stopped at any point never leaves part of a piece at the key. A
  # take that began between the check above and the rename put its mark in the piece: it goes
  # back, and the new piece is not filed.
  local aside=""
  if [ -e "$entry" ]; then
    test_hook put-swap
    aside=$(aside_name "$entry")
    mv "$entry" "$aside"
    if being_copied "$aside"; then
      mv "$aside" "$entry"; rm -rf "$tmp"; note "put: $kind/$key is being copied by another job; kept"; return 0
    fi
  fi
  if [ -e "$entry" ]; then rm -rf "$tmp"; note "put: $kind/$key was filed by another job meanwhile; kept"
  else mv "$tmp" "$entry"; note "put: $kind/$key ($mode)"; fi
  if [ -n "$aside" ]; then rm -rf "$aside" 2>/dev/null || note "put: could not remove all of $aside; the next prune tries again"; fi
}

# get, for `app` and `server`: exit 0 on a hit, 1 on a miss (the caller builds), and the job stops
# on a failed copy rather than build again on a disk that just refused one.
take_piece() {
  local status=0
  cmd_get "$@" || status=$?
  if [ "$status" -gt 1 ]; then
    echo "::error::build-store: could not copy the $1 piece $2 to $3, so the job stops rather than build it again on this disk. build-store.sh space shows what fills it." >&2
    exit 2
  fi
  return "$status"
}

mode_of() { if [ "${SYMPHONY_CI_REF:-}" = main ]; then echo clean; else echo incremental; fi; }

# The SymphonyBar executable at <dest>.
cmd_app() {
  local dest=${1:?dest} only=${2:-} key="" scratch="" bin
  if enabled; then key=$(app_key) || { note "app: uncommitted changes under the app's inputs; building without the store"; key=""; }; fi
  if [ -n "$key" ]; then take_piece app "$key" "$dest" "$only" && return 0; fi
  if enabled; then
    if [ "$only" = "--clean" ]; then scratch=$(cmd_work "${SYMPHONY_CI_REF:-main}" release-clean --fresh)
    else scratch=$(cmd_work "${SYMPHONY_CI_REF:-main}" release-plain); fi
  fi
  note "app: building SymphonyBar (swift build -c release)"
  # shellcheck disable=SC2086
  (cd "$REPO/macos" && swift build -c release --product SymphonyBar ${scratch:+--scratch-path "$scratch"} >&2)
  # shellcheck disable=SC2086
  bin=$(cd "$REPO/macos" && swift build -c release --show-bin-path ${scratch:+--scratch-path "$scratch"})
  mkdir -p "$(dirname "$dest")"; cp "$bin/SymphonyBar" "$dest"
  if enabled; then if [ "$only" = "--clean" ]; then cmd_save "${SYMPHONY_CI_REF:-main}" release-clean; else cmd_save "${SYMPHONY_CI_REF:-main}" release-plain; fi; fi
  if [ -n "$key" ]; then
    if [ "$only" = "--clean" ]; then cmd_put app "$key" "$dest" clean; else cmd_put app "$key" "$dest" "$(mode_of)"; fi
  fi
}

# The Symphony release for <build-number> at <dest>. Mix compiles in the ref's working folder
# when there is one, so the second release of a job, and the next push, compile little. On main the
# job's first release builds from nothing and its later ones build on that (--fresh-once): the
# gate's three releases (the update test's two and the one the release job publishes) compile once.
# The gallery is compiled against the app's views, so a view's change that breaks a story fails
# here. A tree whose gallery was built already has passed that, and takes the piece.
cmd_gallery() {
  local dest=${1:?dest} key="" scratch=""
  if enabled; then key=$(gallery_key) || { note "gallery: uncommitted changes under the gallery's inputs; building without the store"; key=""; }; fi
  if [ -n "$key" ]; then take_piece gallery "$key" "$dest" && return 0; fi
  if enabled; then scratch=$(cmd_work "${SYMPHONY_CI_REF:-main}" debug); fi
  note "gallery: building SymphonyGallery.app (make gallery-app)"
  # shellcheck disable=SC2086
  (cd "$REPO/macos" && make gallery-app ${scratch:+SWIFT_FLAGS="--scratch-path $scratch"} >&2)
  copy "$REPO/macos/build/SymphonyGallery.app" "$dest" || die "gallery: could not copy the app to $dest"
  if [ -n "$key" ]; then cmd_put gallery "$key" "$dest" "$(mode_of)"; fi
}

cmd_server() {
  local build=${1:?build number} dest=${2:?dest} key="" work="" built
  if enabled; then key=$(server_key "$build") || { note "server: uncommitted changes under the release's inputs; building without the store"; key=""; }; fi
  if [ -n "$key" ]; then take_piece server "$key" "$dest" && return 0; fi
  note "server: building the Symphony release for build $build (make release)"
  if enabled; then
    if [ "${SYMPHONY_CI_REF:-main}" = main ]; then work=$(cmd_work main mix --fresh-once); else work=$(cmd_work "$SYMPHONY_CI_REF" mix); fi
    export MIX_BUILD_ROOT="$work/_build" MIX_DEPS_PATH="$work/deps"
    built="$work/_build/prod/rel/symphony"
  else
    built="$REPO/_build/prod/rel/symphony"
  fi
  # Mix keeps the application file (it carries the build number) while mix.exs is unchanged, so a
  # second build would report the first one's number.
  rm -f "${MIX_BUILD_ROOT:-$REPO/_build}/prod/lib/symphony_elixir/ebin/symphony_elixir.app"
  (cd "$REPO" && env -u SYMPHONY_AGENT_RUNTIME SYMPHONY_BUILD_NUMBER="$build" make release >&2)
  [ -d "$built/releases/0.0.1-$build" ] || die "server: make release did not produce build $build in $built"
  rm -rf "$dest"; mkdir -p "$(dirname "$dest")"; ditto "$built" "$dest"
  if enabled; then cmd_save "${SYMPHONY_CI_REF:-main}" mix; fi
  if [ -n "$key" ]; then cmd_put server "$key" "$dest" "$(mode_of)"; fi
}

# Whether <folder> is a folder of the build cache's own, which prune may delete in: it exists, is
# not /, the home folder or a folder above it, and holds the store's marker file. A folder without
# the marker gets it when everything in it is the cache's own (<names>: globs), as the
# cache's and work areas' folders are when the script made them; otherwise prune refuses it, so a
# SYMPHONY_CI_CACHE or SYMPHONY_CI_WORK pointed at a person's folder deletes nothing.
MARKER=.symphony-build-store
dedicated_folder() { # <folder> <names>
  local folder=$1 names=$2 real home entry name
  [ -d "$folder" ] || { note "prune: $folder does not exist; nothing to prune"; return 1; }
  real=$(cd "$folder" && pwd -P); home=$(cd "${HOME:-/}" 2>/dev/null && pwd -P || echo /)
  case "$home/" in "$real"/*|"$real") refuse "$folder is / or the home folder or a folder above it";; esac
  [ "$real" = / ] && refuse "$folder is /"
  # A link would let prune delete in the folder it points to. Prune walks no deeper than three
  # levels (store/<kind>/<key>, <Xcode>/refs/<branch>, <Xcode>/active/<flavour>) and deletes below
  # them with rm -rf, which removes a link and never what it points to.
  entry=$(find -P "$folder" -mindepth 1 -maxdepth 3 -type l -print -quit 2>/dev/null)
  if [ -n "$entry" ]; then refuse "$folder holds ${entry#"$folder"/}, a link; the build cache's folders are its own"; fi
  [ -f "$folder/$MARKER" ] && return 0
  for entry in "$folder"/* "$folder"/.[!.]*; do
    [ -e "$entry" ] || continue
    name=$(basename "$entry")
    matches_any "$name" "$names $FINDER_NAMES" || refuse "$folder holds $name, which is not the build cache's, and has no $MARKER file"
  done
  if ! touch "$folder/$MARKER" 2>/dev/null; then
    echo "::error::build-store: could not write $folder/$MARKER (the disk is full, or the folder is not writable), so nothing was pruned. Free space on the runner's disk outside the build cache, or make the folder writable." >&2
    exit 5
  fi
}
# Whether <name> matches one of the space-separated glob <patterns>. In a subshell with globbing
# off, so the patterns are never matched against the current folder; no here-string, which needs
# a temp file a full disk refuses.
matches_any() ( # <name> <patterns>
  set -f
  for pattern in $2; do
    # shellcheck disable=SC2254  # the pattern is a glob on purpose
    case "$1" in $pattern) exit 0;; esac
  done
  exit 1
)
# A work area's folder of one Xcode (the only folders prune deletes in it).
is_toolchain_folder() { [ ! -L "${1%/}" ] || return 1; case "$(basename "$1")" in Xcode-*|unknown) return 0;; *) return 1;; esac; }
refuse() {
  echo "::error::build-store: refusing to prune: $*. SYMPHONY_CI_CACHE and SYMPHONY_CI_WORK must name folders of the build cache's own." >&2
  exit 4
}
# What Finder writes into any folder it shows: never a reason to refuse one, and never deleted.
FINDER_NAMES='.DS_Store ._* .localized .fseventsd .Spotlight-V100 .Trashes .TemporaryItems'
CACHE_NAMES='store work work-* .owner .owner.* .dropping.*'
WORK_NAMES='Xcode-* unknown .owner .owner.* .dropping.*'

# prune [--for-room]: --for-room (from `room`, before a job builds) may drop the warm states too.
cmd_prune() {
  enabled || return 0
  local kind dir n
  dedicated_folder "$ROOT" "$CACHE_NAMES" || return 0
  mkdir -p "$WORK"
  dedicated_folder "$WORK" "$WORK_NAMES" || return 0
  for kind in "$ROOT"/store/*/; do
    [ -d "$kind" ] || continue
    n=0
    # newest first; `get` touches a piece, so one in use stays
    while IFS= read -r dir; do
      # A piece with no `done` file can never be taken (filed before done files, or not wholly
      # written): it goes once no job has used it in COPY_MINUTES (a job of the code before may).
      if [ ! -f "$dir/done" ]; then
        if [ "$(age_seconds "$dir")" -ge $((COPY_MINUTES * 60)) ]; then note "prune: $dir (no done file)"; drop "$dir"; fi
        continue
      fi
      n=$((n + 1))
      if [ "$n" -gt "$KEEP_PIECES" ] && idle "$dir"; then note "prune: $dir"; drop "$dir"; fi
    done < <(ls -1dt "$kind"*/ 2>/dev/null)
    # A put's folder, and one two puts racing for a key left inside the piece the other filed.
    for dir in "$kind".put.* "$kind"*/.put.*; do if [ -e "$dir" ] && idle "$dir"; then rm -rf "$dir"; fi; done
    clear_leftovers "$kind"
  done
  if claim_work; then prune_own_work; prune_runner_logs; else prune_shared_work; fi
  prune_for_room "${1:-}"
}

# A prune outside a runner's job (no RUNNER_NAME): a runner's job may be using the area, so only
# what no job can still be using goes.
prune_shared_work() {
  local kind dir n
  for kind in "$WORK"/*/; do
    if [ ! -d "$kind" ] || ! is_toolchain_folder "$kind"; then continue; fi
    if [ "$(basename "$kind")" != "$(toolchain)" ]; then
      if idle "$kind"; then note "prune: $kind (another Xcode)"; drop "$kind"; fi
      continue
    fi
    n=0
    while IFS= read -r dir; do
      [ "$(basename "$dir")" = main ] && continue
      n=$((n + 1))
      if [ "$n" -gt "$KEEP_REFS" ] && idle "$dir"; then note "prune: $dir"; drop "$dir"; fi
    done < <(ls -1dt "$kind"refs/*/ 2>/dev/null)
    for dir in "$kind"refs/*/.save.* "$kind"old/*; do if [ -e "$dir" ] && idle "$dir"; then rm -rf "$dir"; fi; done
  done
}

# This runner's own work area: no other job uses it, so the wait is not needed. What the job
# builds on stays warm: main's state, its branch's, and every folder used in the last STALE_HOURS,
# another Xcode's too (a branch that moves .xcode-version and main take turns on the runner).
prune_own_work() {
  local kind dir n name current
  current=$(safe_ref "${SYMPHONY_CI_REF:-main}")
  clear_leftovers "$WORK"
  for kind in "$WORK"/*/; do
    if [ ! -d "$kind" ] || ! is_toolchain_folder "$kind"; then continue; fi
    if [ "$(basename "$kind")" != "$(toolchain)" ]; then
      if stale "$kind"; then note "prune: $kind (another Xcode, not used in $STALE_HOURS hours)"; drop "$kind"; fi
      continue
    fi
    clear_leftovers "$kind" "$kind"refs "$kind"active
    n=0
    while IFS= read -r dir; do
      name=$(basename "$dir")
      if [ "$name" = main ] || [ "$name" = "$current" ]; then continue; fi
      n=$((n + 1))
      if [ "$n" -gt "$KEEP_REFS" ] || stale "$dir"; then note "prune: $dir"; drop "$dir"; fi
    done < <(ls -1dt "$kind"refs/*/ 2>/dev/null)
    # Each save puts the state it replaced aside; a copy that could read it ran in this runner's
    # own job, which is over.
    for dir in "$kind"refs/*/.save.* "$kind"old/*; do if [ -e "$dir" ]; then note "prune: $dir"; rm -rf "$dir"; fi; done
    # An active folder no job built in for STALE_HOURS (its .ref is written by every `work`).
    for dir in "$kind"active/*/; do
      [ -d "$dir" ] || continue
      if stale "${dir%/}.ref"; then note "prune: $dir (not built in for $STALE_HOURS hours)"; drop "$dir"; fi
    done
  done
}

# The runner's own diagnostic logs (<runner>/_diag: one Runner and one Worker log per job, and the
# step logs' pages and blocks), which the runner never deletes: those not written in STALE_HOURS.
# This runner's only (its folder is two up from RUNNER_WORKSPACE, <runner>/_work/<repo>).
prune_runner_logs() {
  [ -n "${RUNNER_WORKSPACE:-}" ] || return 0
  local diag
  local runner_dir
  runner_dir=$(dirname "$(dirname "$RUNNER_WORKSPACE")")
  diag="$runner_dir/_diag"
  # A runner's folder holds its .runner; anything else is not a runner's _diag.
  [ -d "$diag" ] && [ -f "$runner_dir/.runner" ] || return 0
  find "$diag" -type f -mmin +$((STALE_HOURS * 60)) -delete 2>/dev/null || true
}

# The free space, in KB, of the volume the cache is on. SYMPHONY_CI_FREE_KB_COMMAND replaces the
# reading (the test's made-up disk, which frees what prune removes).
free_kb() {
  if [ -n "${SYMPHONY_CI_FREE_KB_COMMAND:-}" ]; then bash -c "$SYMPHONY_CI_FREE_KB_COMMAND"; return; fi
  local at=${ROOT:-$REPO}
  until [ -e "$at" ]; do at=$(dirname "$at"); done   # the cache's folder before its first job
  df -Pk "$at" | awk 'NR == 2 { print $4 }'
}
short_of_room() { [ "$(free_kb)" -lt $((MIN_FREE_GB * 1024 * 1024)) ]; }
gb() { awk -v kb="$1" 'BEGIN { printf "%.1f", kb / 1048576 }'; }

# Below the floor: every idle piece and every branch state of this Xcode but main's, oldest first,
# one at a time until the floor is met (in a work area this runner does not own, only idle ones).
# Never the active folders, main's state or anything used in the last IN_USE_MINUTES. Then, with
# --for-room (`room`, before the job builds) and in this runner's own area only, its warm states:
# the job's branch's, main's, the active folders and another Xcode's folders, oldest first; the
# next build starts from nothing, which is slower but needs no person. The end of a job never
# drops them: the job's own files and the other runner's build still fill the disk then.
prune_for_room() {
  local for_room=${1:-}
  short_of_room || return 0
  note "prune: $(gb "$(free_kb)") GB free, under the floor of $MIN_FREE_GB GB: dropping idle pieces and branch states, oldest first"
  local owned="" current dir
  if claim_work; then owned=yes; fi
  current=$(safe_ref "${SYMPHONY_CI_REF:-main}")
  drop_oldest_first < <(
    for dir in "$ROOT"/store/*/*/; do
      if [ -d "$dir" ] && idle "$dir"; then echo "$(stat -f %m "$dir") $dir"; fi
    done
    for dir in "$WORK/$(toolchain)"/refs/*/; do
      [ -d "$dir" ] || continue
      if [ "$(basename "$dir")" = main ]; then continue; fi
      if [ -n "$owned" ] && [ "$(basename "$dir")" = "$current" ]; then continue; fi
      if [ -n "$owned" ] || idle "$dir"; then echo "$(stat -f %m "$dir") $dir"; fi
    done
  ) && return 0
  if [ -n "$owned" ] && [ "$for_room" = --for-room ]; then
    note "prune: $(gb "$(free_kb)") GB free, still under the floor: dropping this runner's warm build states, oldest first"
    drop_oldest_first < <(
      for dir in "$WORK/$(toolchain)"/refs/*/; do
        if [ -d "$dir" ]; then echo "$(stat -f %m "$dir") $dir"; fi
      done
      # An active folder by its .ref's time: every `work` writes it, while the folder's own time
      # moves only when an entry right in it changes.
      for dir in "$WORK/$(toolchain)"/active/*/; do
        if [ -d "$dir" ]; then echo "$(stat -f %m "${dir%/}.ref" 2>/dev/null || stat -f %m "$dir") $dir"; fi
      done
      for dir in "$WORK"/*/; do
        if [ -d "$dir" ] && is_toolchain_folder "$dir" && [ "$(basename "$dir")" != "$(toolchain)" ]; then echo "$(stat -f %m "$dir") $dir"; fi
      done
    ) && return 0
  elif [ -n "$owned" ]; then
    note "prune: $(gb "$(free_kb)") GB free; the warm build states stay, the next job's room step drops them if it needs to"
    return 0
  fi
  note "prune: nothing more may go, and $(gb "$(free_kb)") GB is free"
}

# Drops the "<time> <path>" lines it reads, oldest first, until the floor is met; exit 1 when it
# is still not met.
drop_oldest_first() {
  local entry path
  while IFS= read -r entry; do
    short_of_room || return 0
    path=${entry#* }
    note "prune: $path (for room)"; drop "$path"
  done < <(sort -n)
  short_of_room || return 0
  return 1
}

# The size of each folder of the cache (the store and every runner's work area) and of each <path>,
# one "<size> GB <path>" a line. du counts an APFS clone in full, so they add up to more than the disk holds.
sizes() {
  local path
  for path in ${ROOT:+"$ROOT"/*} ${WORK:+"$WORK"} "$@"; do
    if [ -e "$path" ]; then echo "$(du -sk "$path" 2>/dev/null | awk '{ printf "%.1f", $1 / 1048576 }') GB $path"; fi
  done | awk '!seen[$0]++'
}

cmd_space() {
  echo "disk: $(gb "$(free_kb)") GB free on the volume of ${ROOT:-$REPO}; the floor is $MIN_FREE_GB GB"
  sizes "$@" | sed 's/^/size: /'
}

cmd_room() {
  cmd_prune --for-room
  cmd_space "$@"
  if short_of_room; then
    echo "::error::The runner's disk has $(gb "$(free_kb)") GB free after pruning the build cache, under the $MIN_FREE_GB GB a job needs. What is left: $(sizes "$@" | paste -sd ';' - | sed 's/;/; /g'). Space outside these folders is not the build cache's."
    return 1
  fi
}

command=${1:-}; [ $# -gt 0 ] && shift
case "$command" in
  key)
    case "${1:-}" in
      app) app_key || die "key: uncommitted changes under: $APP_INPUTS";;
      server) server_key "${2:?build number}" || die "key: uncommitted changes under: $SERVER_INPUTS";;
      gallery) gallery_key || die "key: uncommitted changes under: $GALLERY_INPUTS";;
      *) die "key: app | server <build-number> | gallery";;
    esac;;
  inputs) case "${1:-}" in app) echo "$APP_INPUTS";; server) echo "$SERVER_INPUTS";; gallery) echo "$GALLERY_INPUTS";; *) die "inputs: app | server | gallery";; esac;;
  work) cmd_work "$@";;
  save) cmd_save "$@";;
  stamp) cmd_stamp;;
  get) cmd_get "$@";;
  put) cmd_put "$@";;
  app) cmd_app "$@";;
  server) cmd_server "$@";;
  gallery) cmd_gallery "$@";;
  prune) cmd_prune;;
  space) cmd_space "$@";;
  room) cmd_room "$@";;
  *) sed -n '2,68p' "$0" >&2; exit 2;;
esac
