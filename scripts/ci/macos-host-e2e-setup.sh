#!/bin/sh
# Setup of a macOS VM for the macos-host-e2e job, run from the Mac that holds the VM (no person in
# the VM, no password typed):
#
#   scripts/ci/macos-host-e2e-setup.sh [vm]        (ci-macos by default)
#
# Through `tart exec` (which runs as the image's admin user, the user the GitHub runners run as in
# ci-macos), it:
#   1. makes sure that user has sudo without a password: the job installs the PR's host agent as a
#      launchd daemon, which makes and deletes sandbox users, as root. The cirruslabs images already
#      give it (/etc/sudoers.d/admin-nopasswd); otherwise the drop-in
#      /etc/sudoers.d/symphony-ci-host-e2e is added with the image's own admin password
#      ($MACOS_VM_ADMIN_PASSWORD, the cirruslabs images' `admin` by default), checked with visudo
#      before it is put in place;
#   2. checks that mise is at /opt/homebrew/bin/mise, where the host agent's runtime cache runs it,
#      and installs it with Homebrew when it is not.
#
# A VM Symphony makes needs none of this: its set-up (`symphony-agent set-up`) gives it both, and more. That set-up is not
# run here: it ends the admin user's known password and closes the VM's screen, on a VM people still open.
#
# It is idempotent: a second run changes nothing. Undo step 1's drop-in with
# `tart exec <vm> sudo rm /etc/sudoers.d/symphony-ci-host-e2e`.
set -eu

vm="${1:-ci-macos}"
password="${MACOS_VM_ADMIN_PASSWORD:-admin}"

in_vm() { tart exec "$vm" "$@"; }

user="$(in_vm id -un)"
if in_vm sudo -n true 2>/dev/null; then
  echo "1. $user in $vm has sudo without a password"
else
  printf '%s ALL=(ALL) NOPASSWD: ALL\n' "$user" |
    in_vm sh -c 'draft=$(mktemp) && cat >"$draft" && /usr/sbin/visudo -cf "$draft" >/dev/null && echo "$1" | sudo -S -p "" install -m 0440 -o root -g wheel "$draft" /etc/sudoers.d/symphony-ci-host-e2e; status=$?; rm -f "$draft"; exit $status' sh "$password"
  in_vm sudo -n true
  echo "1. $user in $vm now has sudo without a password (/etc/sudoers.d/symphony-ci-host-e2e)"
fi

if ! in_vm test -x /opt/homebrew/bin/mise; then
  in_vm env HOMEBREW_NO_AUTO_UPDATE=1 /opt/homebrew/bin/brew install --quiet mise
fi
echo "2. mise: $(in_vm /opt/homebrew/bin/mise --version)"
