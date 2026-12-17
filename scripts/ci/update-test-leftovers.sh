#!/bin/sh
# Removes what a killed update test (macos/Tests/e2e/update_restart_e2e.py) left on this Mac: the
# throwaway signing certificate it trusted and the keychain it put on the user's search list
# (test/support/macos_release/signing.py).
#
#   scripts/ci/update-test-leftovers.sh <work root>   those of the tests run under this folder
#   scripts/ci/update-test-leftovers.sh --all         every one on this Mac, its folder gone or not
#
# The first is safe beside another runner's update test. --all is not: run it under the desktop lock
# (scripts/ci/desktop-lock.sh), which every update test holds. Nothing left is no failure; what can't be
# removed is named and fails.
set -u

[ $# -eq 1 ] || { echo "usage: $0 <work root> | --all" >&2; exit 2; }
system_keychain=/Library/Keychains/System.keychain
name_prefix="Symphony E2E "
failed=0

certificates="$(mktemp -d "${TMPDIR:-/tmp}/update-test-leftovers.XXXXXX")"
trap 'rm -rf "$certificates"' EXIT

# Its trust, then the certificate itself, which trusting it added to the System keychain.
remove_certificate() {
  sha1="$(/usr/bin/openssl x509 -in "$1" -noout -fingerprint -sha1 | sed 's/.*=//; s/://g')"
  security find-certificate -a -Z "$system_keychain" 2>/dev/null | grep -q "SHA-1 hash: $sha1" || return 0
  sudo -n security remove-trusted-cert -d "$1" 2>/dev/null || true
  if sudo -n security delete-certificate -Z "$sha1" "$system_keychain"; then
    echo "removed the throwaway certificate $sha1"
  else
    echo "the throwaway certificate $sha1 could not be removed" >&2
    failed=1
  fi
}

# delete-keychain takes it off the search list too; one whose file is gone is only taken off.
remove_keychain() {
  security delete-keychain "$1" 2>/dev/null || true
  rm -f "$1"
  if listed_keychains | grep -qxF "$1"; then
    others="$(listed_keychains | grep -vxF "$1")"
    old_ifs="$IFS"; IFS='
'
    # shellcheck disable=SC2086 # one path per line
    security list-keychains -d user -s $others
    IFS="$old_ifs"
  fi
  if listed_keychains | grep -qxF "$1"; then
    echo "the keychain $1 is still on the search list" >&2
    failed=1
  else
    echo "removed the throwaway keychain $1"
  fi
}

listed_keychains() { security list-keychains -d user | sed 's/^ *"//; s/" *$//'; }

if [ "$1" = --all ]; then
  security find-certificate -a -c "$name_prefix" -p "$system_keychain" 2>/dev/null \
    | awk -v folder="$certificates" '/BEGIN CERTIFICATE/ { n++ } n { print > (folder "/" n ".pem") }'
  for certificate in "$certificates"/*.pem; do [ -f "$certificate" ] && remove_certificate "$certificate"; done
  listed_keychains | grep '/symphony-e2e/.*/signing/e2e\.keychain-db$' >"$certificates/keychains"
else
  for certificate in "$1"/*/signing/cert.pem; do [ -f "$certificate" ] && remove_certificate "$certificate"; done
  for keychain in "$1"/*/signing/e2e.keychain-db; do [ -f "$keychain" ] && echo "$keychain"; done >"$certificates/keychains"
fi
while IFS= read -r keychain; do remove_keychain "$keychain"; done <"$certificates/keychains"
exit "$failed"
