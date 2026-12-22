#!/bin/bash
# shellcheck disable=SC2012  # ls lists the test's own made-up folders, all plain names, in the order checks compare
# Tests scripts/ci/build-store.sh, scripts/ci/mac-check-groups.sh and scripts/ci/map-only.sh on made-up inputs: no build.
#   bash scripts/ci/build-store-test.sh
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
tmp=$(mktemp -d "${TMPDIR:-/tmp}/build-store-test.XXXXXX")
trap 'rm -rf "$tmp"' EXIT
failures=0
# A home of the test's own: prune reads ~/runner*/.runner and must never touch the machine's. No
# free-space floor, so the machine's own disk never sets prune off; the room checks set their own.
export HOME="$tmp/home"; mkdir -p "$HOME"
unset RUNNER_WORKSPACE
export SYMPHONY_CI_MIN_FREE_GB=0
check() { # name expected actual
  if [ "$2" = "$3" ]; then echo "ok [$1]"; return; fi
  echo "FAIL [$1]: wanted '$2', got '$3'"; failures=$((failures + 1))
  # An annotation, so the failing check is read from the run's summary, not from its whole log.
  if [ -n "${GITHUB_ACTIONS:-}" ]; then echo "::error::build store test: $1: wanted '$2', got '$3'"; fi
}
# Gives <path> the time of <seconds> ago. The prune checks set every time they compare: their
# order never rests on the clock moving on between two steps (a sleep, a touch a moment later),
# which a busy or resynced VM clock does not promise.
age() { touch -t "$(date -r $(( $(date +%s) - $2 )) +%Y%m%d%H%M.%S)" "$1"; }
# Makes what a delete left in <dir> look set aside <seconds> ago (its name carries the time).
set_aside_ago() {
  local leftover since
  for leftover in "$1"/.dropping.*; do
    [ -e "$leftover" ] || continue
    since=${leftover%.*}; since=${since##*.}
    mv "$leftover" "${leftover%."$since".*}.$(( $(date +%s) - $2 )).${leftover##*.}"
  done
}

# A made-up repository with the script in it, so keys read its HEAD.
repo="$tmp/repo"
mkdir -p "$repo/scripts/ci" "$repo/macos/Sources/App" "$repo/macos/Tests" "$repo/lib" "$repo/docs"
cp "$here/build-store.sh" "$repo/scripts/ci/"
echo "let a = 1" > "$repo/macos/Sources/App/a.swift"; echo "// test" > "$repo/macos/Tests/t.swift"
echo "26.6" > "$repo/.xcode-version"; echo "defmodule A do end" > "$repo/lib/a.ex"; echo "doc" > "$repo/docs/x.md"
git -C "$repo" init -q; git -C "$repo" add -A
git -C "$repo" -c user.email=t@t -c user.name=t commit -q -m one
store="bash $repo/scripts/ci/build-store.sh"
commit() { git -C "$repo" add -A; git -C "$repo" -c user.email=t@t -c user.name=t commit -q -m "$1"; }

export SYMPHONY_CI_CACHE="$tmp/cache"
# The runner sets its own work area (SYMPHONY_CI_WORK); the test makes its own.
unset RUNNER_NAME SYMPHONY_CI_WORK SYMPHONY_CI_IN_USE_MINUTES
app1=$($store key app); server1=$($store key server 7)
echo "more" >> "$repo/docs/x.md"; echo "// more" >> "$repo/macos/Tests/t.swift"; commit docs
check "a change outside a piece's inputs keeps its key" "$app1 $server1" "$($store key app) $($store key server 7)"
gallery1=$($store key gallery)
echo "let b = 2" >> "$repo/macos/Sources/App/a.swift"; commit app
app2=$($store key app); gallery2=$($store key gallery)
check "a change to the app's sources changes the app's key" changed "$([ "$app1" != "$app2" ] && echo changed || echo same)"
check "and the gallery's, compiled with them" changed "$([ "$gallery1" != "$gallery2" ] && echo changed || echo same)"
mkdir -p "$repo/macos/Gallery"; echo "// a story" > "$repo/macos/Gallery/Story.swift"; commit story
check "a story's change changes the gallery's key" changed "$([ "$gallery2" != "$($store key gallery)" ] && echo changed || echo same)"
check "and leaves the app's" "$app2" "$($store key app)"
check "and leaves the release's key" "$server1" "$($store key server 7)"
check "another build number is another release" changed "$([ "$server1" != "$($store key server 8)" ] && echo changed || echo same)"
echo "x" >> "$repo/lib/a.ex"
check "uncommitted changes to an input give no key" refused "$($store key server 7 2>/dev/null || echo refused)"
check "but leave the other piece's key" "$app2" "$($store key app)"
git -C "$repo" checkout -q -- lib

# The store: a miss, a hit, clean against incremental.
echo one > "$tmp/piece"
check "an empty store misses" miss "$($store get app k1 "$tmp/out" 2>/dev/null && echo hit || echo miss)"
$store put app k1 "$tmp/piece" incremental 2>/dev/null
check "a filed piece is found" one "$($store get app k1 "$tmp/out" 2>/dev/null && cat "$tmp/out")"
check "an incremental piece is not a clean one" miss "$($store get app k1 "$tmp/out" --clean 2>/dev/null && echo hit || echo miss)"
echo two > "$tmp/piece"; $store put app k1 "$tmp/piece" clean 2>/dev/null
check "a clean build replaces it" two "$($store get app k1 "$tmp/out" --clean 2>/dev/null && cat "$tmp/out")"
echo three > "$tmp/piece"; $store put app k1 "$tmp/piece" incremental 2>/dev/null
check "and an incremental one never replaces a clean one" two "$($store get app k1 "$tmp/out" 2>/dev/null && cat "$tmp/out")"
mkdir "$tmp/dir"; echo in > "$tmp/dir/f"; $store put server k2 "$tmp/dir" incremental 2>/dev/null
check "a folder is a piece too" in "$($store get server k2 "$tmp/outdir" 2>/dev/null && cat "$tmp/outdir/f")"

# A piece is taken only whole: a put stopped before its piece was in place, a piece at its key
# with no `done` file (one not wholly written), and a delete stopped half-way all read as a miss.
pieces="$SYMPHONY_CI_CACHE/store/server"
mkdir -p "$pieces/.put.cut"; echo half > "$pieces/.put.cut/payload"
check "a put stopped before its piece was in place leaves a miss" miss "$($store get server cut "$tmp/o1" 2>/dev/null && echo hit || echo miss)"
mkdir -p "$pieces/nodone"; echo half > "$pieces/nodone/payload"; echo clean > "$pieces/nodone/mode"
check "a piece with no done file is a miss" miss "$($store get server nodone "$tmp/o2" 2>/dev/null && echo hit || echo miss)"
# A put over a piece it can't wholly delete (a file it can't remove) still files the new one whole.
mkdir -p "$tmp/dir2/locked"; echo two > "$tmp/dir2/f"; $store put server k3 "$tmp/dir" incremental 2>/dev/null
mkdir -p "$pieces/k3/payload/locked"; touch "$pieces/k3/payload/locked/x"; chmod 555 "$pieces/k3/payload/locked"
$store put server k3 "$tmp/dir2" incremental 2>/dev/null
check "a put whose old piece can't be wholly deleted still files the new one whole" two "$($store get server k3 "$tmp/o3" 2>/dev/null && cat "$tmp/o3/f")"
chmod -R u+w "$pieces"; rm -rf "$pieces"/.dropping.*
# A prune whose delete of a piece stops half-way leaves no part of it at its key.
mkdir -p "$pieces/k2/payload/locked"; touch "$pieces/k2/payload/locked/x"; chmod 555 "$pieces/k2/payload/locked"
SYMPHONY_CI_KEEP_PIECES=0 SYMPHONY_CI_IN_USE_MINUTES=0 $store prune 2>/dev/null
check "a delete of a piece stopped half-way leaves a miss, not part of the piece" miss "$($store get server k2 "$tmp/o4" 2>/dev/null && echo hit || echo miss)"
chmod -R u+w "$pieces"
SYMPHONY_CI_IN_USE_MINUTES=0 $store prune 2>/dev/null
check "a prune keeps what a delete set aside under a minute ago (a put may move it back)" yes "$(leftovers=("$pieces"/.dropping.*); [ -e "${leftovers[0]}" ] && echo yes || echo no)"
set_aside_ago "$pieces" 120
SYMPHONY_CI_IN_USE_MINUTES=0 $store prune 2>/dev/null
check "and the next prune clears what is left of it" no "$(leftovers=("$pieces"/.dropping.*); [ -e "${leftovers[0]}" ] && echo yes || echo no)"
check "as it clears a stopped put's folder" no "$([ -d "$pieces/.put.cut" ] && echo yes || echo no)"
# The pieces those checks used up are filed again for the checks below.
$store put app k1 "$tmp/piece" clean 2>/dev/null; $store put server k2 "$tmp/dir" incremental 2>/dev/null
# A copy that fails (here: a folder it can't write in) leaves nothing and is no hit; app and server
# stop on it rather than build again.
ro="$tmp/read-only"; mkdir -p "$ro"; chmod 555 "$ro"
check "a get whose copy fails exits 3" 3 "$($store get server k2 "$ro/out" >/dev/null 2>&1; echo $?)"
check "leaving nothing at its destination" no "$([ -e "$ro/out" ] && echo yes || echo no)"
app_key=$($store key app); echo app-bin > "$tmp/app-bin"; $store put app "$app_key" "$tmp/app-bin" clean 2>/dev/null
check "app stops on a failed copy rather than exit 0" 2 "$($store app "$ro/SymphonyBar" >/dev/null 2>&1; echo $?)"
check "naming the failed copy in the run's annotations" yes "$(out=$($store app "$ro/SymphonyBar" 2>&1 || true); grep -q "::error::build-store: could not copy the app piece" <<< "$out" && echo yes || echo no)"
chmod 755 "$ro"; rm -rf "$SYMPHONY_CI_CACHE/store/app/$app_key"   # the piece counts below leave it out
# A put never replaces a piece a job is copying (its take mark is there), only while it copies:
# a finished take leaves no mark, and a stopped job's mark counts for 30 minutes only.
mkdir -p "$tmp/dir3"; echo other > "$tmp/dir3/f"
touch "$pieces/k2/taken.copying"
$store put server k2 "$tmp/dir3" incremental 2>/dev/null
check "a put keeps a piece a job is copying" in "$($store get server k2 "$tmp/o6" 2>/dev/null && cat "$tmp/o6/f")"
check "and a finished take leaves no mark of its own" "taken.copying" "$(cd "$pieces/k2" && ls -d taken.*)"
age "$pieces/k2/taken.copying" 2400
$store put server k2 "$tmp/dir3" incremental 2>/dev/null
check "a stopped job's mark older than 30 minutes no longer keeps it" other "$($store get server k2 "$tmp/o9" 2>/dev/null && cat "$tmp/o9/f")"
$store get server k2 "$tmp/o10" 2>/dev/null; $store put server k2 "$tmp/dir" incremental 2>/dev/null
check "and a branch job's finished take never keeps main's put out" in "$($store get server k2 "$tmp/o11" 2>/dev/null && cat "$tmp/o11/f")"
# A take that begins between put's check and its swap (the test's hook makes it happen there): the
# put moves the piece back and files nothing, so the copy goes on reading it.
check "a take that begins as a put swaps the piece makes the put move it back" in "$(SYMPHONY_CI_TEST_HOOK="[ \"\$1\" = put-swap ] && touch '$pieces/k2/taken.late' || true" $store put server k2 "$tmp/dir3" incremental 2>/dev/null; $store get server k2 "$tmp/o14" 2>/dev/null && cat "$tmp/o14/f")"
check "leaving nothing aside" no "$(leftovers=("$pieces"/.dropping.*); [ -e "${leftovers[0]}" ] && echo yes || echo no)"
rm -f "$pieces/k2/taken.late"
# A copy that fails once (the piece away a moment: that move-back) is tried once more.
hook="case \"\$1\" in get-copy) mv '$pieces/k2/payload' '$tmp/payload-away';; get-retry) mv '$tmp/payload-away' '$pieces/k2/payload';; esac"
check "a get whose first copy fails tries once more" in "$(SYMPHONY_CI_TEST_HOOK="$hook" $store get server k2 "$tmp/o15" 2>/dev/null && cat "$tmp/o15/f")"
# A get racing a put: the piece moved away under it is a miss, never a mark left at an empty key.
mv "$pieces/k2" "$tmp/k2-aside"
check "a get of a piece a put just moved away misses" 1 "$($store get server k2 "$tmp/o12" >/dev/null 2>&1; echo $?)"
check "and leaves nothing at the key" no "$([ -e "$pieces/k2" ] && echo yes || echo no)"
mv "$tmp/k2-aside" "$pieces/k2"
# A get onto a destination it can't clear (a file it can't delete) fails, and never nests the piece in it.
mkdir -p "$tmp/o13/locked"; touch "$tmp/o13/locked/x"; chmod 555 "$tmp/o13/locked"
check "a get onto a destination it can't clear exits 3" 3 "$($store get server k2 "$tmp/o13" >/dev/null 2>&1; echo $?)"
check "without nesting the piece in it" no "$([ -e "$tmp/o13/payload" ] || [ -e "$tmp/o13/f" ] && echo yes || echo no)"
chmod -R u+w "$tmp/o13"
# A piece with no done file can never be taken: prune drops it once no job used it in 30 minutes.
mkdir -p "$pieces/legacy-old/payload" "$pieces/legacy-new/payload"; age "$pieces/legacy-old" 3600
SYMPHONY_CI_IN_USE_MINUTES=180 $store prune 2>/dev/null
check "prune drops a piece with no done file at once, past 30 minutes" "no yes" "$([ -d "$pieces/legacy-old" ] && echo yes || echo no) $([ -d "$pieces/legacy-new" ] && echo yes || echo no)"
rm -rf "$pieces/legacy-new"
# A piece with no done file (filed before done files, or not wholly written) is no clean piece to keep.
mkdir -p "$pieces/legacy/payload"; echo old > "$pieces/legacy/payload/f"; echo clean > "$pieces/legacy/mode"
$store put server legacy "$tmp/dir" incremental 2>/dev/null
check "an incremental put replaces a clean piece with no done file" in "$($store get server legacy "$tmp/o7" 2>/dev/null && cat "$tmp/o7/f")"
# Two puts racing for one key can leave one's folder inside the piece the other filed; prune clears it.
mkdir -p "$pieces/legacy/.put.raced"; age "$pieces/legacy/.put.raced" 36000
SYMPHONY_CI_IN_USE_MINUTES=60 $store prune 2>/dev/null
check "prune clears a racing put's folder left inside a piece, and keeps the piece" "no in" "$([ -d "$pieces/legacy/.put.raced" ] && echo yes || echo no) $($store get server legacy "$tmp/o8" 2>/dev/null && cat "$tmp/o8/f")"

# Working folders: one active place, each branch's state beside it.
main=$($store work main release --fresh 2>/dev/null); echo main-state > "$main/state"; $store save main release 2>/dev/null
a=$($store work pr-a release 2>/dev/null)
check "every branch builds in the same folder" "$main" "$a"
check "a new branch starts from main's state" main-state "$(cat "$a/state")"
echo a-state > "$a/state"; $store save pr-a release 2>/dev/null
b=$($store work feature/b release 2>/dev/null); echo b-state > "$b/state"; $store save feature/b release 2>/dev/null
check "a branch gets its own state back" a-state "$(cat "$($store work pr-a release 2>/dev/null)/state")"
check "main's is untouched" main-state "$(cat "$($store work main release 2>/dev/null)/state")"
check "--fresh empties it" "" "$(ls "$($store work main release --fresh 2>/dev/null)")"
# A saved state's object of a source the branch deleted is dropped; one with a source stays.
orph="$($store work main release --fresh 2>/dev/null)/x/App.build"; mkdir -p "$orph"
touch "$orph/a.swift.o" "$orph/gone.swift.o" "$orph/gone.swift.d"
$store work main release >/dev/null 2>&1
check "an object whose source was deleted is dropped" "a.swift.o" "$(ls "$orph" | tr '\n' ' ' | sed 's/ $//')"
$store work main release --fresh >/dev/null 2>&1
$store save pr-a release 2>/dev/null
check "a save for another branch than the active one saves nothing" a-state "$(cat "$($store work pr-a release 2>/dev/null)/state")"
check "a save leaves no copy half-way" "" "$(find "$SYMPHONY_CI_CACHE"/work/*/refs/pr-a -mindepth 1 -maxdepth 1 ! -name release)"

# A switch of the active folder to another branch, or a --fresh, stopped half-way (here: a file it
# can't delete) leaves the folder no branch's: the next job of the old branch never builds on it.
switch="$tmp/work-switch"
cut_active=$(SYMPHONY_CI_WORK="$switch" $store work pr-old release --fresh 2>/dev/null)
mkdir -p "$cut_active/locked"; touch "$cut_active/locked/x"; chmod 555 "$cut_active/locked"
check "a switch stopped half-way fails" fails "$(SYMPHONY_CI_WORK="$switch" $store work pr-new release >/dev/null 2>&1 && echo ran || echo fails)"
check "and leaves the folder no branch's" "" "$(cat "$cut_active.ref" 2>/dev/null)"
check "so is a --fresh stopped half-way" fails "$(SYMPHONY_CI_WORK="$switch" $store work pr-old release --fresh >/dev/null 2>&1 && echo ran || echo fails)"
check "leaving it no branch's either" "" "$(cat "$cut_active.ref" 2>/dev/null)"
chmod -R u+w "$cut_active"
check "and the old branch's next job starts it over" "" "$(ls "$(SYMPHONY_CI_WORK="$switch" $store work pr-old release 2>/dev/null)")"
# The same with a saved state to copy in: the copy can't clear the folder, so it fails too, and
# never nests the state inside what is left.
echo saved > "$(SYMPHONY_CI_WORK="$switch" $store work pr-saved release --fresh 2>/dev/null)/state"; SYMPHONY_CI_WORK="$switch" $store save pr-saved release 2>/dev/null
SYMPHONY_CI_WORK="$switch" $store work pr-old release --fresh >/dev/null 2>&1
mkdir -p "$cut_active/locked"; touch "$cut_active/locked/x"; chmod 555 "$cut_active/locked"
check "a switch to a saved state over a folder it can't clear fails" fails "$(SYMPHONY_CI_WORK="$switch" $store work pr-saved release >/dev/null 2>&1 && echo ran || echo fails)"
check "with no branch's .ref" "" "$(cat "$cut_active.ref" 2>/dev/null)"
check "and no state nested in the folder" no "$([ -e "$cut_active/release" ] || [ -e "$cut_active/state" ] && echo yes || echo no)"
chmod -R u+w "$cut_active"

# --fresh-once: from nothing once per job and commit; that job's later builds take the clean state.
once() { GITHUB_RUN_ID="$1" GITHUB_RUN_ATTEMPT=1 GITHUB_JOB="$2" $store work main mix --fresh-once 2>/dev/null; }
echo stale > "$(once 1 app)/state"
check "--fresh-once empties it the first time in a job" "" "$(ls "$(once 2 app)")"
echo built > "$(once 2 app)/state"
check "and keeps it for the same job's next build" built "$(cat "$(once 2 app)/state")"
check "another job starts from nothing" "" "$(ls "$(once 2 release)")"
echo built > "$(once 3 app)/state"
check "and so does another run" "" "$(ls "$(once 4 app)")"
echo built > "$(once 5 app)/state"; echo "x" >> "$repo/docs/x.md"; commit five
check "and the same job at another commit" "" "$(ls "$(once 5 app)")"
echo built > "$(once 6 app)/state"; $store work pr-a mix >/dev/null 2>&1; $store work main mix >/dev/null 2>&1
check "a state another branch's job put in the folder is never taken for the job's" "" "$(ls "$(once 6 app)")"
echo built > "$(GITHUB_RUN_ID="" $store work main mix --fresh-once 2>/dev/null)/state"
check "outside a GitHub job it is --fresh" "" "$(ls "$(GITHUB_RUN_ID="" $store work main mix --fresh-once 2>/dev/null)")"

# Two runners on one VM: each has a work area of its own (SYMPHONY_CI_WORK), and the default is today's.
check "the default work area is the cache's work folder" "$SYMPHONY_CI_CACHE/work" "$(dirname "$(dirname "$(dirname "$a")")")"
two=$(SYMPHONY_CI_WORK="$tmp/work-2" $store work pr-a release 2>/dev/null)
check "another runner builds in its own work area" "$tmp/work-2" "$(dirname "$(dirname "$(dirname "$two")")")"
check "from nothing: saved states hold absolute paths, so they are not shared" "" "$(ls "$two")"
echo two-state > "$two/state"; SYMPHONY_CI_WORK="$tmp/work-2" $store save pr-a release 2>/dev/null
check "its save stays in its own area" a-state "$(cat "$($store work pr-a release 2>/dev/null)/state")"
check "and is its own next time" two-state "$(cat "$(SYMPHONY_CI_WORK="$tmp/work-2" $store work pr-a release 2>/dev/null)/state")"
SYMPHONY_CI_WORK="$tmp/work-2" $store save pr-a release 2>/dev/null
check "a save puts the state it replaced aside" yes "$([ -n "$(ls -A "$tmp"/work-2/*/old)" ] && echo yes || echo no)"

# Content-made times: the same content has the same time after git rewrote the file.
$store stamp; before=$(stat -f %m "$repo/macos/Sources/App/a.swift")
cp "$repo/macos/Sources/App/a.swift" "$tmp/copy"; rm "$repo/macos/Sources/App/a.swift"; sleep 1; cp "$tmp/copy" "$repo/macos/Sources/App/a.swift"
$store stamp
check "a rewritten file with the same content keeps its time" "$before" "$(stat -f %m "$repo/macos/Sources/App/a.swift")"
echo "let c = 3" >> "$repo/macos/Sources/App/a.swift"; commit c; $store stamp
check "new content has a new time" changed "$([ "$before" != "$(stat -f %m "$repo/macos/Sources/App/a.swift")" ] && echo changed || echo same)"

# Pruning keeps the newest.
for n in 1 2 3 4; do echo "$n" > "$tmp/piece"; $store put app "old$n" "$tmp/piece" incremental 2>/dev/null; done
# k1 was used 50 minutes ago, old1 to old4 40 to 10 minutes ago: all within the last 3 hours.
age "$SYMPHONY_CI_CACHE/store/app/k1" 3000
for n in 1 2 3 4; do age "$SYMPHONY_CI_CACHE/store/app/old$n" $(( (5 - n) * 600 )); done
# pr-a was used last, then main, then feature/b.
refs=$(echo "$SYMPHONY_CI_CACHE"/work/*/refs)
age "$refs/pr-a" 600; age "$refs/main" 900; age "$refs/feature_b" 1200
SYMPHONY_CI_KEEP_PIECES=2 $store prune 2>/dev/null
check "prune keeps what was used in the last 3 hours" "k1 old1 old2 old3 old4" "$(ls "$SYMPHONY_CI_CACHE/store/app" | tr '\n' ' ' | sed 's/ $//')"
SYMPHONY_CI_KEEP_REFS=1 $store prune 2>/dev/null
check "branches too, another runner may be building one" "feature_b main pr-a" "$(ls "$SYMPHONY_CI_CACHE"/work/*/refs | tr '\n' ' ' | sed 's/ $//')"
mkdir -p "$SYMPHONY_CI_CACHE/work/Xcode-1.0-Build-old/active"
$store prune 2>/dev/null
check "and another Xcode's folders" yes "$([ -d "$SYMPHONY_CI_CACHE/work/Xcode-1.0-Build-old" ] && echo yes || echo no)"
export SYMPHONY_CI_IN_USE_MINUTES=0
SYMPHONY_CI_KEEP_PIECES=2 $store prune 2>/dev/null
check "past that, prune keeps the newest pieces" "old3 old4" "$(ls "$SYMPHONY_CI_CACHE/store/app" | tr '\n' ' ' | sed 's/ $//')"
SYMPHONY_CI_KEEP_REFS=1 $store prune 2>/dev/null
check "and the newest branches, and main" "main pr-a" "$(ls "$SYMPHONY_CI_CACHE"/work/*/refs | tr '\n' ' ' | sed 's/ $//')"
check "and drops the states saves put aside" "" "$(ls -A "$SYMPHONY_CI_CACHE"/work/*/old)"
check "and another Xcode's folders" no "$([ -d "$SYMPHONY_CI_CACHE/work/Xcode-1.0-Build-old" ] && echo yes || echo no)"
unset SYMPHONY_CI_IN_USE_MINUTES

# A disk short of room: prune drops idle pieces and branch states past the count limits, oldest
# first, until the floor is met. A made-up disk: its free space is a capacity less the cache's size,
# so what prune removes frees room as it would on the runner.
export SYMPHONY_CI_CACHE="$tmp/room" SYMPHONY_CI_MIN_FREE_GB=1
mb() { head -c 1048576 /dev/zero > "$1"; }
for n in 1 2 3 4; do mb "$tmp/piece"; $store put app "p$n" "$tmp/piece" incremental 2>/dev/null; done
for ref in main pr-x pr-y; do mb "$($store work "$ref" release --fresh 2>/dev/null)/state"; $store save "$ref" release 2>/dev/null; done
rstore="$SYMPHONY_CI_CACHE/store/app"; rrefs=$(echo "$SYMPHONY_CI_CACHE"/work/*/refs)
# main is the oldest but is always kept; p4 was used 10 minutes ago, so a job may be copying it.
age "$rrefs/main" 39600; age "$rstore/p1" 36000; age "$rstore/p2" 32400; age "$rrefs/pr-x" 28800
age "$rstore/p3" 25200; age "$rrefs/pr-y" 18000; age "$rstore/p4" 600
used_kb() { du -sk "$SYMPHONY_CI_CACHE" | awk '{ print $1 }'; }
roomy() { # capacity in KB: free = capacity - the cache's size
  export SYMPHONY_CI_FREE_KB_COMMAND="echo \$(( $1 - \$(du -sk '$SYMPHONY_CI_CACHE' | awk '{ print \$1 }') ))"
}
left() { echo "$(ls "$rstore" | tr '\n' ' ')| $(ls "$rrefs" | tr '\n' ' ' | sed 's/ $//')"; }
roomy $(( 1048576 + $(used_kb) + 10240 ))
$store prune 2>/dev/null
check "with room, prune keeps what the count limits allow" "p1 p2 p3 p4 | main pr-x pr-y" "$(left)"
# Two megabytes and a half short: the three oldest idle ones go, and no more.
roomy $(( 1048576 + $(used_kb) - 2560 ))
$store prune 2>/dev/null
check "short of room, prune drops the oldest idle ones until the floor is met" "p3 p4 | main pr-y" "$(left)"
check "and the disk is back over the floor" ok "$($store room >/dev/null 2>&1 && echo ok || echo short)"
check "the report names the free space and the floor" "the floor is 1 GB" "$($store space | grep -o 'the floor is 1 GB')"
# Room that no prune can make: every idle one goes, never main's state, the active folder or a piece in use.
roomy $(( $(used_kb) + 1024 ))
check "when nothing idle is left, room fails" 1 "$($store room >/dev/null 2>&1; echo $?)"
check "having kept what is in use and main's state" "p4 | main" "$(left)"
check "and the active folder" yes "$([ -f "$(dirname "$rrefs")/active/release/state" ] && echo yes || echo no)"
check "its error names the free space and the floor" yes "$(out=$($store room 2>/dev/null || true); grep -q '::error::.*GB free.*under the 1 GB' <<< "$out" && echo yes || echo no)"
unset SYMPHONY_CI_FREE_KB_COMMAND; export SYMPHONY_CI_MIN_FREE_GB=0

# A runner's own work area: the first runner to use it claims it, and only its own jobs prune it
# without waiting, since a runner runs one job at a time. The other runner's area is never touched.
export SYMPHONY_CI_CACHE="$tmp/own"
# The machine's runners, each named in its folder's .runner, as the GitHub runner writes it.
mkdir -p "$tmp/home/runner/_diag" "$tmp/home/runner-2/_diag"
echo '{ "agentId": 1, "agentName": "ci-a", "poolId": 1 }' > "$tmp/home/runner/.runner"
echo '{ "agentId": 2, "agentName": "ci-b", "poolId": 1 }' > "$tmp/home/runner-2/.runner"
as() { local runner=$1; shift; HOME="${RUNNERS_HOME:-$tmp/home}" RUNNER_NAME="$runner" $store "$@"; }   # build-store.sh in a job of <runner>
for ref in main pr-cur pr-recent pr-stale; do
  mb "$(as ci-a work "$ref" release --fresh 2>/dev/null)/state"; as ci-a save "$ref" release 2>/dev/null
done
as ci-a save pr-stale release 2>/dev/null   # puts pr-stale's previous state aside
mb "$(as ci-a work pr-cur sandbox --fresh 2>/dev/null)/state"
mb "$(as ci-a work pr-cur release 2>/dev/null)/state2"
own="$SYMPHONY_CI_CACHE/work"; base=$(echo "$own"/*/)
mkdir -p "$own/Xcode-1.0-Build-old/active" "$own/Xcode-0.9-Build-older/active"
check "the first runner to build in a work area claims it" ci-a "$(cat "$own/.owner")"
# The other runner's work area, with a state its job just put aside.
other="$SYMPHONY_CI_CACHE/work-ci-b"
mkdir -p "$other/$(basename "$base")/old/pr-b.release.x"; echo ci-b > "$other/.owner"
# pr-recent was used an hour ago; pr-stale, pr-cur and the sandbox folder over a day ago.
age "$base/refs/pr-recent" 3600; age "$base/refs/pr-stale" 90000; age "$base/refs/pr-cur" 90000
age "$base/active/sandbox.ref" 90000
# Xcode 1.0's folder was used an hour ago (a branch that moves .xcode-version), 0.9's over a day ago.
age "$own/Xcode-1.0-Build-old" 3600; age "$own/Xcode-0.9-Build-older" 90000
listing() { echo "$(ls "$base/refs" | tr '\n' ' ')| $(ls "$base/active" | tr '\n' ' ')| $(ls -A "$base/old" | wc -l | tr -d ' ')"; }
# In a job VM a slot owns its work area: two jobs of the slot, each with a runner of another name, both use it, and
# another slot's job in it stops.
slot_area="$tmp/slot-area"
slot() { local n=$1 runner=$2; shift 2; HOME="$tmp/no-runners" SYMPHONY_RUNNER_SLOT="$n" SYMPHONY_CI_WORK="$slot_area" RUNNER_NAME="$runner" $store "$@"; }
slot 1 rnr_first work pr-a release > /dev/null 2>&1
check "a slot's next job, its runner of another name, uses the slot's work area" "ok slot-1" "$(slot 1 rnr_second work pr-a release > /dev/null 2>&1 && echo ok) $(cat "$slot_area/.owner")"
check "another slot's job in it stops" "exit 3" "$(slot 2 rnr_third work pr-a release > /dev/null 2>&1; echo "exit $?")"
# Another runner's job in it (its SYMPHONY_CI_WORK lost, say) stops at once, naming both runners.
shared=$(SYMPHONY_CI_WORK="$own" as ci-b room 2>&1; echo "exit $?")
check "a job of another runner in a claimed work area fails at once" "exit 3" "$(echo "$shared" | tail -1)"
check "naming the area and both runners" yes "$(grep -q "::error::Two runners share the work area $own: runner ci-a owns it.*runner ci-b's job uses it too" <<< "$shared" && echo yes || echo no)"
check "and so does its build" "exit 3" "$(SYMPHONY_CI_WORK="$own" as ci-b work pr-b release >/dev/null 2>&1; echo "exit $?")"
check "never claiming the area" ci-a "$(cat "$own/.owner")"
check "nor dropping anything in it" "main pr-cur pr-recent pr-stale | release release.ref sandbox sandbox.fresh sandbox.ref | 1" "$(listing)"
SYMPHONY_CI_REF=pr-cur as ci-a prune 2>/dev/null
check "its owner's prune drops stale branches, unused active folders and states put aside at once" "main pr-cur pr-recent | release release.ref | 0" "$(listing)"
check "and another Xcode's folders not used in a day" no "$([ -d "$own/Xcode-0.9-Build-older" ] && echo yes || echo no)"
check "but keeps another Xcode's used since" yes "$([ -d "$own/Xcode-1.0-Build-old" ] && echo yes || echo no)"
check "and never the other runner's work area" yes "$([ -d "$other/$(basename "$base")/old/pr-b.release.x" ] && echo yes || echo no)"
mkdir -p "$base/old/pr-recent.release.y"
check "a job with no runner name (a run by hand) keeps the wait" yes "$($store prune 2>/dev/null; [ -d "$base/old/pr-recent.release.y" ] && echo yes || echo no)"
# An owner with no job for a day is gone (removed or renamed): its area passes to the runner using it.
age "$own/.owner" 90000
check "an area whose owner had no job for a day passes to the runner using it" "ok ci-b" "$(SYMPHONY_CI_WORK="$own" as ci-b prune 2>/dev/null && echo ok) $(cat "$own/.owner")"
# An owner no runner of this machine is named (renamed or re-registered) is gone at once.
renamed="$SYMPHONY_CI_CACHE/work-renamed"; mkdir -p "$renamed"; echo ci-old > "$renamed/.owner"
taken=$(SYMPHONY_CI_WORK="$renamed" as ci-b prune 2>&1; echo "exit $?")
check "an area whose owner is no runner here passes to the runner using it" "exit 0 ci-b" "$(echo "$taken" | tail -1) $(cat "$renamed/.owner")"
check "with a note naming the old owner" yes "$(grep -q "belonged to runner ci-old, which is no runner of this machine now" <<< "$taken" && echo yes || echo no)"
echo ci-a > "$renamed/.owner"
check "while a live other runner's area still fails the job" "exit 3" "$(SYMPHONY_CI_WORK="$renamed" as ci-b prune >/dev/null 2>&1; echo "exit $?")"
check "and so it does when no runner's file says which runners there are" "exit 3" "$(SYMPHONY_CI_WORK="$renamed" RUNNERS_HOME="$tmp/no-runners" as ci-b prune >/dev/null 2>&1; echo "exit $?")"

# On a VM whose jobs run in accounts of their own, every job has a runner of a new name, and the account is what stays.
accounts="$tmp/accounts"; mkdir -p "$accounts/bin" "$accounts/home"
printf '#!/bin/sh\n' > "$accounts/bin/symphony-desktop-step"; chmod +x "$accounts/bin/symphony-desktop-step"
in_account() { (unset SYMPHONY_CI_CACHE; HOME="$accounts/home" PATH="$accounts/bin:$PATH" RUNNER_NAME="$1" $store "${@:2}"); }
kept="$accounts/home/Library/Caches/symphony-ci"
check "a job in an account of its own caches in its home" yes "$(in_account one-job-1 work main release --fresh 2>/dev/null | grep -q "^$kept/work/" && echo yes || echo no)"
check "claiming the area in the account's name" "$(id -un)" "$(cat "$kept/work/.owner")"
check "so the next job, its runner of another name, uses it" 0 "$(in_account one-job-2 work main release > /dev/null 2>&1; echo $?)"

# A drop stopped half-way (here: a file it can't delete) never leaves a half-deleted folder in
# place: the .ref goes first and the folder leaves its place before it is deleted.
cut="$SYMPHONY_CI_CACHE/work-cut"
mb "$(SYMPHONY_CI_WORK="$cut" as ci-a work pr-c sandbox --fresh 2>/dev/null)/state"
cbase=$(echo "$cut"/*/); mkdir -p "$cbase/active/sandbox/locked"; touch "$cbase/active/sandbox/locked/f"; chmod 555 "$cbase/active/sandbox/locked"
age "$cbase/active/sandbox.ref" 90000
SYMPHONY_CI_WORK="$cut" as ci-a prune 2>/dev/null
check "a drop stopped half-way leaves neither the folder nor its .ref in place" "" "$(ls "$cbase/active")"
check "only a hidden leftover" yes "$(leftovers=("$cbase"/active/.dropping.sandbox.*); [ -e "${leftovers[0]}" ] && echo yes || echo no)"
check "so the next build of that branch does not build on it" "" "$(ls "$(SYMPHONY_CI_WORK="$cut" as ci-a work pr-c sandbox 2>/dev/null)")"
chmod -R u+w "$cbase/active"; set_aside_ago "$cbase/active" 120
SYMPHONY_CI_WORK="$cut" as ci-a prune 2>/dev/null
check "and the next prune clears the leftover" no "$(leftovers=("$cbase"/active/.dropping.*); [ -e "${leftovers[0]}" ] && echo yes || echo no)"

# Still short of room after the idle ones: before the job builds (`room`), the owner's warm states
# go too, oldest first, and the job fails only when nothing more may go, naming what is left. The
# end of a job (`prune`) never drops them.
export SYMPHONY_CI_MIN_FREE_GB=1
rm -rf "$SYMPHONY_CI_CACHE"; mkdir -p "$SYMPHONY_CI_CACHE"
for n in 1 2; do mb "$tmp/piece"; $store put app "p$n" "$tmp/piece" incremental 2>/dev/null; done
for ref in main pr-x pr-cur; do mb "$(as ci-a work "$ref" release --fresh 2>/dev/null)/state"; as ci-a save "$ref" release 2>/dev/null; done
base=$(echo "$SYMPHONY_CI_CACHE"/work/*/); rstore="$SYMPHONY_CI_CACHE/store/app"
# p2 was used 10 minutes ago: the other runner may be copying it.
age "$rstore/p1" 36000; age "$rstore/p2" 600; age "$base/refs/pr-x" 28800
mb "$(mkdir -p "$SYMPHONY_CI_CACHE/work/Xcode-1.0-Build-old/active" && echo "$SYMPHONY_CI_CACHE/work/Xcode-1.0-Build-old/active")/state"
age "$SYMPHONY_CI_CACHE/work/Xcode-1.0-Build-old" 21600
age "$base/refs/main" 18000; age "$base/refs/pr-cur" 10800; age "$base/active/release" 3600
warm() { echo "$(ls "$rstore" | tr '\n' ' ')| $(ls "$base/refs" | tr '\n' ' ')| $(ls "$base/active" | tr '\n' ' ' | sed 's/ $//')"; }
xcode_old() { [ -d "$SYMPHONY_CI_CACHE/work/Xcode-1.0-Build-old" ] && echo kept || echo dropped; }
# Two megabytes and a half short: p1 and pr-x are idle; the oldest warm folder (Xcode 1.0's) is next.
roomy $(( 1048576 + $(used_kb) - 2560 ))
SYMPHONY_CI_REF=pr-cur as ci-a prune 2>/dev/null
check "short of room at the end of a job, only the idle ones go" "p2 | main pr-cur | release release.fresh release.ref kept" "$(warm) $(xcode_old)"
check "before a job builds, the oldest warm folder goes too, and room is met" "0 p2 | main pr-cur | release release.fresh release.ref dropped" "$(SYMPHONY_CI_REF=pr-cur as ci-a room >/dev/null 2>&1; echo $?) $(warm) $(xcode_old)"
roomy $(( $(used_kb) + 1024 ))
check "when nothing more may go, room fails" 1 "$(SYMPHONY_CI_REF=pr-cur as ci-a room >/dev/null 2>&1; echo $?)"
check "having dropped every warm state, never a piece the other runner may use" "p2 | | " "$(warm)"
check "its error names the sizes left" yes "$(out=$(SYMPHONY_CI_REF=pr-cur as ci-a room 2>/dev/null || true); grep -q '::error::.*GB free.*under the 1 GB.*What is left: [0-9.]* GB .*/store' <<< "$out" && echo yes || echo no)"
unset SYMPHONY_CI_FREE_KB_COMMAND; export SYMPHONY_CI_MIN_FREE_GB=0

# Room's second phase takes active folders by their .ref's time (what `work` writes), not the
# folder's own: an active folder just built in goes after an older branch state.
export SYMPHONY_CI_MIN_FREE_GB=1
rm -rf "$SYMPHONY_CI_CACHE"; mkdir -p "$SYMPHONY_CI_CACHE"
mb "$(as ci-a work main release --fresh 2>/dev/null)/state"; as ci-a save main release 2>/dev/null
mb "$(as ci-a work pr-cur debug --fresh 2>/dev/null)/state"
base=$(echo "$SYMPHONY_CI_CACHE"/work/*/)
age "$base/active/debug" 36000; age "$base/active/debug.ref" 60; age "$base/refs/main" 18000
age "$base/active/release" 600; age "$base/active/release.ref" 30000
roomy $(( 1048576 + $(used_kb) - 1536 ))   # a megabyte and a half short: two of the three go
SYMPHONY_CI_REF=pr-cur as ci-a room >/dev/null 2>&1
check "room's second phase drops active folders by their .ref's time, oldest first" "debug debug.fresh debug.ref | " "$(ls "$base/active" | tr '\n' ' ')| $(ls "$base/refs" | tr '\n' ' ')"
unset SYMPHONY_CI_FREE_KB_COMMAND

# Every prune of a runner's job drops its own _diag logs not written in a day; never the other runner's.
diag="$tmp/home/runner/_diag"; mkdir -p "$diag/pages" "$tmp/home/runner-2/_diag"
touch "$diag/Worker_old.log" "$diag/pages/old.log" "$diag/Worker_new.log" "$tmp/home/runner-2/_diag/Worker_old.log"
age "$diag/Worker_old.log" 90000; age "$diag/pages/old.log" 90000; age "$tmp/home/runner-2/_diag/Worker_old.log" 90000
RUNNER_WORKSPACE="$tmp/home/runner/_work/symphony" as ci-a prune 2>/dev/null
check "a runner's prune drops its own _diag logs older than a day" "Worker_new.log" "$(find "$diag" -type f -exec basename {} \; | tr '\n' ' ' | sed 's/ $//')"
check "and never the other runner's" yes "$([ -f "$tmp/home/runner-2/_diag/Worker_old.log" ] && echo yes || echo no)"

# The owner file is never seen half-written: two runners claiming one fresh area at once, one wins
# and the other fails, every time; never both.
both=0
for n in 1 2 3 4 5 6 7 8 9 10; do
  race="$tmp/race-$n"
  SYMPHONY_CI_WORK="$race" as ci-a prune >/dev/null 2>&1 & first=$!
  SYMPHONY_CI_WORK="$race" as ci-b prune >/dev/null 2>&1 & second=$!
  a_exit=0; b_exit=0; wait "$first" || a_exit=$?; wait "$second" || b_exit=$?
  if [ "$a_exit" = 0 ] && [ "$b_exit" = 0 ]; then both=$((both + 1)); fi
  if [ "$a_exit" != 0 ] && [ "$b_exit" != 0 ]; then both=$((both + 100)); fi
done
check "two runners claiming one area at once: exactly one wins, ten times out of ten" 0 "$both"
# An owner file with no name in it (one written by hand, say) is never a gone owner: the job stops.
empty="$tmp/empty-owner"; mkdir -p "$empty"; : > "$empty/.owner"
blank=$(SYMPHONY_CI_WORK="$empty" as ci-b prune 2>&1; echo "exit $?")
check "an owner file with no name fails the job" "exit 3" "$(tail -1 <<< "$blank")"
check "naming the file" yes "$(grep -q "::error::The work area $empty has an owner file with no runner name in it" <<< "$blank" && echo yes || echo no)"
check "and claiming nothing" "" "$(cat "$empty/.owner")"

# A write of the owner file that fails (a full disk: here, a file size limit of 0) never claims an
# area nor replaces a good owner file; the job prunes as one that owns nothing.
full() { (ulimit -f 0; trap '' XFSZ; "$@"); }
fresh_area="$tmp/full-fresh"
check "a prune whose owner write fails still runs" 0 "$(full env SYMPHONY_CI_WORK="$fresh_area" HOME="$tmp/home" RUNNER_NAME=ci-a bash "$repo/scripts/ci/build-store.sh" prune >/dev/null 2>&1; echo $?)"
check "and claims nothing" no "$([ -e "$fresh_area/.owner" ] && echo yes || echo no)"
good_area="$tmp/full-good"; mkdir -p "$good_area"; echo ci-a > "$good_area/.owner"
check "on an area with an owner file, it still runs" 0 "$(full env SYMPHONY_CI_WORK="$good_area" HOME="$tmp/home" RUNNER_NAME=ci-a bash "$repo/scripts/ci/build-store.sh" prune >/dev/null 2>&1; echo $?)"
check "and never empties a good owner file" ci-a "$(cat "$good_area/.owner")"
check "nor leaves its temp file" "" "$(find "$good_area" "$fresh_area" -name '.owner.*')"
# A claim's temp file left by a stopped job goes after an hour.
touch "$good_area/.owner.OLDONE" "$good_area/.owner.NEWONE"; age "$good_area/.owner.OLDONE" 7200
SYMPHONY_CI_WORK="$good_area" as ci-a prune 2>/dev/null
check "a claim's temp file older than an hour goes, a newer one stays" ".owner.NEWONE" "$(find "$good_area" -name '.owner.*' -exec basename {} \;)"

# Prune deletes only in folders of the build cache's own: pointed at a home folder, a folder above
# it, or a folder holding anything else, it refuses and deletes nothing.
fake_home="$tmp/fake-home"; mkdir -p "$fake_home/Documents" "$fake_home/work/Xcode-1.0/old/x" "$fake_home/store/app/k/payload"
touch "$fake_home/notes.txt"; age "$fake_home/store/app/k" 90000; age "$fake_home/work/Xcode-1.0" 90000
snapshot() { find "$fake_home" | sort | shasum | cut -c1-12; }
before=$(snapshot)
check "a cache at the home folder is refused" 4 "$(HOME="$fake_home" SYMPHONY_CI_CACHE="$fake_home" SYMPHONY_CI_IN_USE_MINUTES=0 $store prune >/dev/null 2>&1; echo $?)"
check "and so is a work area there, for a runner's job too" 4 "$(HOME="$fake_home" SYMPHONY_CI_CACHE="$tmp/cache" SYMPHONY_CI_WORK="$fake_home" RUNNER_NAME=ci-a $store room >/dev/null 2>&1; echo $?)"
check "and a folder above the home folder" 4 "$(HOME="$fake_home/Documents" SYMPHONY_CI_CACHE="$fake_home" $store prune >/dev/null 2>&1; echo $?)"
check "and a folder holding what is not the cache's" 4 "$(HOME="$tmp/home" SYMPHONY_CI_CACHE="$fake_home" SYMPHONY_CI_IN_USE_MINUTES=0 $store prune >/dev/null 2>&1; echo $?)"
check "having deleted nothing" "$before" "$(snapshot)"
check "naming why" yes "$(grep -q "::error::build-store: refusing to prune: $fake_home holds" <<< "$(HOME="$tmp/home" SYMPHONY_CI_CACHE="$fake_home" $store prune 2>&1)" && echo yes || echo no)"
check "the cache's own folders get the marker" yes "$([ -f "$tmp/cache/.symphony-build-store" ] && [ -f "$tmp/cache/work/.symphony-build-store" ] && echo yes || echo no)"
check "and a work area holding what is not the cache's" 4 "$(SYMPHONY_CI_CACHE="$tmp/cache" SYMPHONY_CI_WORK="$fake_home" $store prune >/dev/null 2>&1; echo $?)"
check "still having deleted nothing" "$before" "$(snapshot)"
# A link in a work area would let prune delete in the folder it points to: refused.
linked="$tmp/linked-work"; mkdir -p "$linked" "$tmp/link-target/refs/pr-x"; ln -s "$tmp/link-target" "$linked/Xcode-9.9"
age "$tmp/link-target/refs/pr-x" 90000
check "a work area holding a link is refused" 4 "$(SYMPHONY_CI_CACHE="$tmp/cache" SYMPHONY_CI_WORK="$linked" RUNNER_NAME=ci-a $store prune >/dev/null 2>&1; echo $?)"
check "deleting nothing where it points" yes "$([ -d "$tmp/link-target/refs/pr-x" ] && echo yes || echo no)"
# A link deeper down (a branch state, a store kind) is refused too.
deep="$tmp/deep-cache"; mkdir -p "$deep/store" "$deep/work/Xcode-1.0/refs" "$tmp/deep-target/k"
ln -s "$tmp/deep-target" "$deep/store/app"
check "a cache with a link below its top level is refused" 4 "$(SYMPHONY_CI_CACHE="$deep" SYMPHONY_CI_KEEP_PIECES=0 SYMPHONY_CI_IN_USE_MINUTES=0 $store prune >/dev/null 2>&1; echo $?)"
rm "$deep/store/app"; ln -s "$tmp/deep-target" "$deep/work/Xcode-1.0/refs/pr-x"
check "and so is a work area with a linked branch state" 4 "$(SYMPHONY_CI_CACHE="$deep" RUNNER_NAME=ci-a SYMPHONY_CI_IN_USE_MINUTES=0 $store prune >/dev/null 2>&1; echo $?)"
check "deleting nothing where they point" yes "$([ -d "$tmp/deep-target/k" ] && echo yes || echo no)"
# What Finder writes into a folder it shows is no reason to refuse it.
finder="$tmp/finder-cache"; mkdir -p "$finder/store" "$finder/work"; touch "$finder/.DS_Store" "$finder/._store" "$finder/work/.DS_Store"
check "Finder's files are no reason to refuse a cache" "0 yes" "$(SYMPHONY_CI_CACHE="$finder" $store prune >/dev/null 2>&1; echo "$? $([ -f "$finder/.DS_Store" ] && echo yes || echo no)")"
# The first marker it can't write (a full disk, a read-only folder) fails with the cause.
unmarked="$tmp/unmarked"; mkdir -p "$unmarked/store"; chmod 555 "$unmarked"
marker_out=$(SYMPHONY_CI_CACHE="$unmarked" $store prune 2>&1; echo "exit $?")
chmod 755 "$unmarked"
check "a marker it can't write fails the prune" "exit 5" "$(tail -1 <<< "$marker_out")"
check "naming the file and the cause" yes "$(grep -q "::error::build-store: could not write $unmarked/.symphony-build-store (the disk is full" <<< "$marker_out" && echo yes || echo no)"
check "a cache folder not made yet prunes nothing and fails nothing" 0 "$(SYMPHONY_CI_CACHE="$tmp/not-yet" $store prune >/dev/null 2>&1; echo $?)"

# With no cache (GitHub's own runners) nothing is kept and nothing fails.
unset SYMPHONY_CI_CACHE
check "no cache: no working folder" "" "$($store work main release)"
check "no cache: get misses" miss "$($store get app k1 "$tmp/out" 2>/dev/null && echo hit || echo miss)"
check "no cache: put, save, stamp and prune do nothing" ok "$($store put app k9 "$tmp/piece" clean && $store save main release && $store stamp && $store prune && echo ok)"
check "no cache: space reports the checkout's disk" yes "$(grep -q '^disk: .* GB free' <<< "$($store space)" && echo yes || echo no)"
check "an unknown command is refused" 2 "$($store nonsense >/dev/null 2>&1; echo $?)"

# The groups of checks a pull request needs.
groups() { gate=$1; shift; printf '%s\n' "$@" | sh "$here/mac-check-groups.sh" "$gate" | grep '=true' | cut -d= -f1 | tr '\n' ' ' | sed 's/ $//'; }
check "a UI source file" "any build unit e2e" "$(groups success macos/Sources/SymphonyBarUI/Row.swift)"
check "a Core source file" "any build unit e2e" "$(groups success macos/Sources/SymphonyBarCore/Model.swift)"
check "a Swift test only" "any unit" "$(groups success macos/Tests/SymphonyBarUITests/RowTests.swift)"
check "server code only" "" "$(groups success lib/symphony_elixir/orchestrator.ex test/symphony_elixir/x_test.exs README.md)"
check "the gallery's stories" "any build" "$(groups success macos/Gallery/ButtonStories.swift)"
check "an end-to-end test" "any e2e" "$(groups success macos/UITests/SymphonyE2ETests/HomeTests.swift)"
check "the manifest, which names the end-to-end tests" "any e2e" "$(groups success .symphony/manifest.yml)"
check "the fixtures the end-to-end tests show" "any unit e2e" "$(groups success macos/Tests/Fixtures/director-app/home-queue/home.json)"
check "the updater's sources" "any build unit update e2e" "$(groups success macos/Sources/SymphonyBarCore/AutoUpdate.swift)"
check "the update test's XCUITests" "any update e2e" "$(groups success macos/UITests/SymphonyE2ETests/UpdateRestartTests.swift)"
check "QA mode's notification report, which the update test reads" "any build unit update e2e" "$(groups success macos/Sources/SymphonyBarCore/QANotificationReport.swift)"
check "the release's packaging" "any update smoke" "$(groups success mix.lock)"
check "the design notes alone need no Mac check" "" "$(groups success docs/design/director-ticket-page.md)"
check "the catalog meets the unit tests that read it" "any unit" "$(groups success docs/design/catalog/stories.js)"
check "so does its counterpart table" "any unit" "$(groups success docs/design/catalog-counterparts.md)"
check "the install script" "any installer" "$(groups success scripts/install-macos.sh)"
check "a red gate on main turns every group on" "any build unit sandbox helpers update smoke installer e2e" "$(groups failure README.md)"
check "so does a change to the checks themselves" "any build unit sandbox helpers update smoke installer e2e" "$(groups success .github/workflows/macos-checks.yml)"
check "and to the desktop lock" "any build unit sandbox helpers update smoke installer e2e" "$(groups success scripts/ci/desktop-lock.sh)"
check "and to what runs a step at the desktop" "any build unit sandbox helpers update smoke installer e2e" "$(groups success scripts/ci/desktop-step.sh)"
check "but not to its test alone" "any helpers" "$(groups success scripts/ci/desktop-lock-test.sh)"

# Whether backend-ci's jobs have anything to check.
code() { printf '%s\n' "$@" | sh "$here/map-only.sh"; }
check "the architecture map alone skips backend-ci's jobs" "code=false" "$(code .symphony/architecture.md)"
check "the map with any other path does not" "code=true" "$(code .symphony/architecture.md lib/symphony_elixir/orchestrator.ex)"
check "nor in the other order" "code=true" "$(code README.md .symphony/architecture.md)"
check "nor another file of that folder" "code=true" "$(code .symphony/instructions/005-ticket.md)"
check "no path at all runs the checks" "code=true" "$(sh "$here/map-only.sh" < /dev/null)"

if [ "$failures" -gt 0 ]; then echo "$failures failure(s)"; exit 1; fi
echo "build-store-test: all passed"
