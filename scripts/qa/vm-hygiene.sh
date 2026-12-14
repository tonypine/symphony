#!/bin/bash
# Basic hygiene for a Mac VM that agents and CI jobs look at and drive (the QA VM, the CI runner's VM): nothing on
# its screen but what a test put there. Run it inside the VM, as its logged-in user; it is safe to run again.
#
# Most of it is the desktop scripts Symphony's agent runs in the host VMs it makes, so every Mac VM is made alike:
# desktop-root.sh (with sudo) and desktop-user.sh, in host_agent/internal/sandbox/macuser, say
# what they set. Here, on top: the running session picks the settings up now, a plain grey desktop, a screen large
# enough for the app (2560x1440, or VM_SCREEN), and at the end the same check a desktop job makes before it runs:
# nothing covers the desktop (screen.swift). The menu bar stays: the app under test lives in it.
set -u
uid=$(id -u)
desktop="$(cd "$(dirname "$0")/../../host_agent/internal/sandbox/macuser" && pwd)"

echo "== the Mac's part (desktop-root.sh)"
# Without root, the lock at login and the Mac's sleep stay: nothing else here makes up for it.
sudo -n true 2>/dev/null || { echo "!! the Mac's part needs passwordless sudo for $(id -un)"; exit 1; }
sudo -n bash "$desktop/desktop-root.sh" "$(id -un)" || echo "!! the Mac's part failed in places (above)"
echo "== the user's part (desktop-user.sh)"
bash "$desktop/desktop-user.sh" || echo "!! the user's part failed in places (above)"

echo "== notifications off now"
for label in com.apple.notificationcenterui com.apple.notificationcenterui.agent com.apple.usernoted; do
  launchctl bootout "gui/$uid/$label" 2>/dev/null || true
done
killall NotificationCenter usernoted 2>/dev/null || true

echo "== a plain desktop"
grey="/System/Library/Desktop Pictures/Solid Colors/Stone.png"
[ -f "$grey" ] || grey=$(ls "/System/Library/Desktop Pictures/Solid Colors/"*.png 2>/dev/null | grep -i -m1 "gr[ae]y\|stone\|silver" || true)
if [ -n "$grey" ]; then osascript -e "tell application \"System Events\" to tell every desktop to set picture to \"$grey\"" >/dev/null 2>&1 || true; fi

echo "== nothing reopened at login"
rm -rf "$HOME/Library/Saved Application State/"*.savedState 2>/dev/null || true
pkill -x Terminal 2>/dev/null || true

echo "== a screen of ${VM_SCREEN:=2560x1440}"
# The VM tool sizes the display it offers (`tart set <vm> --display`), but the guest keeps the mode it last used, and a
# fresh image starts at 1024x768: smaller than the app's laptop size. The mode is chosen here, at two pixels a
# point as a Mac's own display has: at one, text and hairlines are soft, and a fault of half a point cannot be seen.
export PATH="/opt/homebrew/bin:$PATH"
command -v displayplacer >/dev/null || brew install -q displayplacer >/dev/null 2>&1 || true
if command -v displayplacer >/dev/null; then
  screen=$(displayplacer list | awk '/Persistent screen id/{print $4; exit}')
  displayplacer "id:$screen res:$VM_SCREEN hz:60 color_depth:7 scaling:on" >/dev/null 2>&1 \
    || echo "!! the display offers no $VM_SCREEN mode: set it on the host (tart set <vm> --display $VM_SCREEN) and restart the VM"
else
  echo "!! displayplacer is not installed; the screen keeps its size"
fi

killall WindowManager Dock Finder 2>/dev/null || true
sleep 2
pgrep -x NotificationCenter >/dev/null && echo "!! NotificationCenter is still running"
echo "== nothing covers the desktop"
if SYMPHONY_DESKTOP_CHECK_ONLY=1 TMPDIR=/tmp swift "$desktop/screen.swift"; then echo "hygiene: done"; else echo "!! the desktop is not ready (above)"; exit 1; fi
