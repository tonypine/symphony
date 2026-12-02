#!/bin/sh
# The Component Gallery outside the checkout (TP-1520): a QA host gets the QA build and no source tree, so the built
# gallery must read every fixture from the copy the build carries (`make gallery-resources`, Gallery/Files.swift).
#
#   sh Tests/gallery-portable-test.sh build/SymphonyGallery
#
# It lays the helper out as the QA build does (Contents/Helpers/SymphonyGallery, its fixtures in
# Contents/Resources/GalleryResources) in a temporary folder, runs it from there, and checks that `--entries`,
# `--check`, `--shot`, `--shot-all` and `--open`'s lookup read from that copy and nothing else, that Home's screen draws
# in every variation, and that a picture it cannot write is reported, not a crash. `make build-gallery` runs it.
set -eu

macos="$(cd "$(dirname "$0")/.." && pwd)"
gallery="$(cd "$(dirname "$1")" && pwd)/$(basename "$1")"
work="$(mktemp -d "${TMPDIR:-/tmp}/gallery-portable.XXXXXX")"
trap 'rm -rf "$work"' EXIT

contents="$work/Symphony.app/Contents"
mkdir -p "$contents/Helpers"
cp "$gallery" "$contents/Helpers/SymphonyGallery"
make -s -C "$macos" gallery-resources GALLERY_RESOURCES="$contents/Resources/GalleryResources"
helper="$contents/Helpers/SymphonyGallery"
copy="$(cd "$contents/Resources/GalleryResources" && pwd -P)"

fail() { echo "gallery-portable-test: $*" >&2; exit 1; }

# Nothing of the checkout around it: the folder it runs in holds only the build.
cd "$work"

"$helper" --entries > "$work/entries.json" || fail "--entries exited $?"
root="$(python3 -c 'import json, sys; print(json.load(open(sys.argv[1]))["root"])' "$work/entries.json")"
# Foundation drops a leading /private from the paths it resolves (/private/tmp reads /tmp): compare real paths.
root="$(cd "$root" 2>/dev/null && pwd -P || echo "$root")"
[ "$root" = "$copy" ] || fail "--entries read its fixtures from $root, not from the copy the build carries ($copy)"
python3 -c 'import json, sys; assert json.load(open(sys.argv[1]))["entries"], "no entries"' "$work/entries.json" ||
  fail "--entries listed no entries"

"$helper" --check > "$work/check.txt" || { cat "$work/check.txt" >&2; fail "--check failed"; }

"$helper" --shot button --out "$work/shots" || fail "--shot button exited $?"
ls "$work/shots" | grep -q 'light' || fail "--shot button drew nothing"

# `--shot-all` draws every entry in one run, into one folder, under `--shot`'s file names (TP-1667): QA draws the
# change's gallery and its base's this way and compares them, so two runs of one build draw the same pictures.
"$helper" --shot-all --width desktop --appearance dark --out "$work/all" > "$work/all.txt" || fail "--shot-all exited $?"
"$helper" --shot-all --width desktop --appearance dark --out "$work/again" > /dev/null || fail "--shot-all exited $? the second time"
python3 - "$work/entries.json" "$work/all" "$work/again" <<'EOF' || fail "--shot-all did not draw every entry the same way twice"
import json, os, sys
entries, first, second = json.load(open(sys.argv[1]))["entries"], sys.argv[2], sys.argv[3]
drawn = sorted(os.listdir(first))
assert drawn, "no picture"
assert all(name.endswith("-dark.png") for name in drawn), "a picture in another appearance"
for entry in entries:
    names = [entry["id"] + "-1-dark.png"] if entry["kind"] == "component" else entry["variations"]
    assert any(any(name.startswith(n.removesuffix(".png")) for n in names) for name in drawn), "nothing of " + entry["id"]
assert drawn == sorted(os.listdir(second)), "the two runs drew other pictures"
# A screen is drawn as a window of its width shows it, never at its whole content's height: at the desktop's width
# (drawn at its own scale) no taller than the desktop window's 1440, and no picture past 16384 pixels on a side.
def size(name):
    head = open(os.path.join(first, name), "rb").read(24)
    return int.from_bytes(head[16:20], "big"), int.from_bytes(head[20:24], "big")
too_big = [f"{name} ({w}×{h})" for name in drawn for (w, h) in [size(name)]
           if w > 16384 or h > 16384 or (name.endswith("-desktop-dark.png") and h > 1440)]
assert not too_big, "pictures taller than their window: " + ", ".join(too_big)
changed = [name for name in drawn if open(os.path.join(first, name), "rb").read() != open(os.path.join(second, name), "rb").read()]
assert not changed, "drawn otherwise the second time: " + ", ".join(changed)
EOF

# Home's screen, every variation, in light and in dark, at the laptop's width, the desktop's and a width in points
# (TP-1684): each a readable PNG no taller than its window (at twice its size at most), as QA's `qa_gallery` asks.
for width in laptop desktop 1400; do
  "$helper" --shot home --width "$width" --out "$work/home" > "$work/home-$width.txt" 2> "$work/home-$width.err" ||
    { cat "$work/home-$width.err" >&2; fail "--shot home --width $width exited $?"; }
done
python3 - "$work/entries.json" "$work/home" <<'EOF2' || fail "Home's screen was not drawn in every variation, appearance and width"
import json, os, sys
entries, folder = json.load(open(sys.argv[1]))["entries"], sys.argv[2]
home = next(entry for entry in entries if entry["id"] == "home")
windows = {"laptop": 900, "desktop": 1440, "1400": 875}
missing, wrong = [], []
for variation in home["variations"]:
    for width, window in windows.items():
        for appearance in ("light", "dark"):
            name = f"{variation}-{width}-{appearance}.png"
            path = os.path.join(folder, name)
            if not os.path.exists(path):
                missing.append(name)
                continue
            head = open(path, "rb").read(24)
            w, h = int.from_bytes(head[16:20], "big"), int.from_bytes(head[20:24], "big")
            if head[:8] != b"\x89PNG\r\n\x1a\n" or not 0 < w <= 16384 or not 0 < h <= 2 * window:
                wrong.append(f"{name} ({w}×{h})")
assert not missing, "not drawn: " + ", ".join(missing)
assert not wrong, "not a readable picture within its window: " + ", ".join(wrong)
EOF2

# A picture the gallery cannot write (its folder is a file) ends the run with exit 1 and the picture's name and why,
# never a Swift fatal error: QA's `qa_gallery` carries that reason into its result.
touch "$work/not-a-folder"
status=0
"$helper" --shot home --variation home-unavailable --width laptop --appearance dark --out "$work/not-a-folder" \
  > "$work/unwritable.txt" 2>&1 || status=$?
[ "$status" = 1 ] || { cat "$work/unwritable.txt" >&2; fail "an unwritable picture exited $status, not 1"; }
grep -q 'Could not write home-unavailable-laptop-dark.png: .*not-a-folder' "$work/unwritable.txt" ||
  { cat "$work/unwritable.txt" >&2; fail "an unwritable picture was not named with why"; }
if grep -q 'Fatal error' "$work/unwritable.txt"; then cat "$work/unwritable.txt" >&2; fail "an unwritable picture crashed the gallery"; fi

# `--open` reads every story before it opens its window; an entry it does not know stops it there, with the list.
if "$helper" --open no-such-entry > "$work/open.txt" 2>&1; then fail "--open no-such-entry opened a window"; fi
grep -q 'The entries: button' "$work/open.txt" || { cat "$work/open.txt" >&2; fail "--open did not reach its entries"; }

echo "gallery-portable-test: the built gallery reads every story from the copy it carries"
