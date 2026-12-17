#!/bin/sh
# Tests scripts/ci/update-test-leftovers.sh with a stand-in security and sudo, on scratch folders:
#   sh scripts/ci/update-test-leftovers-test.sh
set -u

script="$(cd "$(dirname "$0")" && pwd)/update-test-leftovers.sh"
scratch="$(mktemp -d "${TMPDIR:-/tmp}/update-leftovers-test.XXXXXX")"
trap 'rm -rf "$scratch"' EXIT
failures=0

# The stand-in Mac: $MAC/system holds the System keychain's certificates, one file each, and $MAC/list
# the search list.
mkdir -p "$scratch/bin"
printf '#!/bin/sh\nshift\nexec "$@"\n' >"$scratch/bin/sudo"
cat >"$scratch/bin/security" <<'SECURITY'
#!/bin/sh
sha1_of() { /usr/bin/openssl x509 -in "$1" -noout -fingerprint -sha1 | sed 's/.*=//; s/://g'; }
case "$1 $*" in
  "find-certificate "*" -Z "*) for f in "$MAC"/system/*; do [ -f "$f" ] && echo "SHA-1 hash: $(sha1_of "$f")"; done ;;
  "find-certificate "*) for f in "$MAC"/system/e2e*; do [ -f "$f" ] && cat "$f"; done ;;
  "remove-trusted-cert "*) echo untrusted >>"$MAC/log" ;;
  "delete-certificate "*) for f in "$MAC"/system/*; do [ "$(sha1_of "$f")" = "$3" ] && [ -z "${STUCK:-}" ] && rm "$f" && exit 0; done; exit 1 ;;
  "list-keychains "*" -s"*) shift 4; for k in "$@"; do echo "$k"; done >"$MAC/list" ;;
  "list-keychains "*) sed 's/.*/    "&"/' "$MAC/list" ;;
  "delete-keychain "*) [ -f "$2" ] || exit 1; rm "$2"; grep -vxF "$2" "$MAC/list" >"$MAC/new"; mv "$MAC/new" "$MAC/list" ;;
esac
SECURITY
chmod +x "$scratch/bin/"*
export PATH="$scratch/bin:$PATH" MAC="$scratch/mac"
login="/Users/ci/Library/Keychains/login keychain-db"

certificate() { /usr/bin/openssl req -x509 -newkey rsa:2048 -nodes -keyout /dev/null -out "$1" -days 1 -subj "/CN=$2" 2>/dev/null; }

# This job's test, another job's beside it and the Mac's own certificate and keychain.
setup() {
  rm -rf "$MAC" "$scratch/a" "$scratch/b"
  mkdir -p "$MAC/system"
  printf '%s\n' "$login" >"$MAC/list"
  certificate "$MAC/system/own" "Symphony"
  for job in a b; do
    signing="$scratch/$job/symphony-e2e/symphony-e2e.1/signing"
    mkdir -p "$signing"
    certificate "$signing/cert.pem" "Symphony E2E $job"
    cp "$signing/cert.pem" "$MAC/system/e2e-$job"
    touch "$signing/e2e.keychain-db"
    echo "$signing/e2e.keychain-db" >>"$MAC/list"
  done
}

check() {
  name="$1" status="$2" certificates="$3" keychains="$4"; shift 4
  output="$(sh "$script" "$@" 2>&1)"
  actual=$?
  left="$(cd "$MAC/system" && echo *)"
  listed="$(wc -l <"$MAC/list" | tr -d ' ')"
  if [ "$actual" -ne "$status" ] || [ "$left" != "$certificates" ] || [ "$listed" != "$keychains" ] || ! grep -qxF "$login" "$MAC/list"; then
    echo "FAIL $name: status $actual, certificates: $left, keychains: $listed, output: $output"
    failures=$((failures + 1))
  else
    echo "ok   $name"
  fi
}

setup
check "a cancelled job removes its own, never another job's" 0 "e2e-b own" 2 "$scratch/a/symphony-e2e"
check "a second time there is nothing left to remove" 0 "e2e-b own" 2 "$scratch/a/symphony-e2e"
setup
rm -rf "$scratch/a" "$scratch/b"
check "--all removes what killed jobs left, their folders gone" 0 "own" 1 --all
check "--all on a clean Mac passes" 0 "own" 1 --all
setup
STUCK=1 check "a certificate that can't be removed fails" 1 "e2e-a e2e-b own" 2 "$scratch/a/symphony-e2e"

[ "$failures" -eq 0 ] || { echo "$failures failed"; exit 1; }
echo "all passed"
