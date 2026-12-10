#!/bin/sh
# One-time setup of the ci-macos VM for the macos-host-e2e job. A person runs it inside the VM (as
# the user the GitHub runners run as, which must be an admin), once:
#
#   tart exec -i ci-macos sh -s < scripts/ci/macos-host-e2e-setup.sh
#   # or, in the VM: sh scripts/ci/macos-host-e2e-setup.sh
#
# It asks for that user's password once (sudo), and:
#   1. lets the runner user run sudo without a password (/etc/sudoers.d/symphony-ci-host-e2e,
#      checked with visudo before it is put in place): the job installs the PR's host agent as a
#      launchd daemon, which makes and deletes sandbox users, as root;
#   2. says whether System Integrity Protection is off, which the desktop job's TCC grants need (the
#      agent offers tcc-grants only when the system TCC database is writable). Turning it off is a
#      person's step in recovery mode (`tart run --recovery ci-macos`, Terminal, `csrutil disable`);
#   3. says whether mise is at /opt/homebrew/bin/mise, where the host agent's runtime cache runs it.
#
# It changes nothing else. Undo step 1 with: sudo rm /etc/sudoers.d/symphony-ci-host-e2e
set -eu

runner_user="${1:-$(id -un)}"
drop_in=/etc/sudoers.d/symphony-ci-host-e2e

if ! dseditgroup -o checkmember -m "$runner_user" admin >/dev/null 2>&1; then
  echo "macos-host-e2e-setup: $runner_user is not an admin of this Mac; run this as the runners' user." >&2
  exit 1
fi

draft="$(mktemp)"
trap 'rm -f "$draft"' EXIT
printf '# The macos-host-e2e job installs and removes a Symphony host agent as root (scripts/ci/macos-host-e2e-setup.sh).\n%s ALL=(ALL) NOPASSWD: ALL\n' "$runner_user" >"$draft"
sudo visudo -cf "$draft" >/dev/null
sudo install -m 0440 -o root -g wheel "$draft" "$drop_in"
echo "1. sudo without a password for $runner_user: $drop_in"

if csrutil status 2>/dev/null | grep -q 'disabled'; then
  echo "2. System Integrity Protection is off: the agent can write the desktop job's TCC grants."
else
  echo "2. System Integrity Protection is ON: the desktop job's TCC grants cannot be written, and the job fails at its desktop step." >&2
  echo "   Turn it off once: stop the VM, tart run --recovery ci-macos, Utilities > Terminal, csrutil disable, restart." >&2
fi

if [ -x /opt/homebrew/bin/mise ]; then
  echo "3. mise: $(/opt/homebrew/bin/mise --version)"
else
  echo "3. mise is missing at /opt/homebrew/bin/mise: brew install mise" >&2
fi
