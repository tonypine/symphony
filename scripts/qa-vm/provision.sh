#!/bin/sh
# Gives a QA VM (`auto_review.worker_host`) the toolchain project QA passes build with: Go,
# Postgres 18's server binaries, jq, minisign and xcodegen, and the desktop user window tests run as. Run it from the Symphony Mac; it runs itself on the VM over
# SSH, as the QA user, and needs that user's passwordless sudo for the links in /usr/local/bin.
#
#   * Go from the official go.dev darwin-arm64 package, under /usr/local/go. The version is the
#     newest release of --go-version (default 1.26, the job-search-hub server/go.mod pin), or
#     exactly that release when it names a patch (1.26.1). The package's SHA-256 is checked
#     against go.dev's.
#   * Postgres 18 from Homebrew's postgresql@18: initdb, pg_ctl, postgres, psql and pg_dump. It
#     never starts a Postgres service and never creates a cluster: the project's dev server owns
#     its cluster for each pass.
#   * jq, from Homebrew when the VM has none.
#   * minisign, from Homebrew when the VM has none: the QA release pair's build signs the update
#     with it (qa_build_release_pair).
#   * xcodegen, from Homebrew when the VM has none: the window tests' Xcode project is made from
#     macos/UITests/project.yml before they run.
#   * The desktop user, symphony-desktop: the console user window tests (XCUITest, `xcodebuild
#     test`) run as, the only user a desktop job runs as. A standard user, hidden from the login
#     window, logged in automatically at boot (its password is random, made on the VM, kept only in
#     /etc/kcpassword for the auto-login and never printed), with no keychain items added. Developer
#     mode and UI automation are on for it (DevToolsSecurity, the _developer group,
#     automationmodetool), and the window tests' runner
#     (com.tonypine.symphony.SymphonyWindowTests.xctrunner) gets the Accessibility and Screen
#     Recording grants in the system TCC database. Writing that database needs SIP off or Full Disk
#     Access for sshd: when it can't, the script says so and the grants are given once by hand in
#     System Settings › Privacy & Security, logged in as symphony-desktop. The auto-login takes
#     effect at the next boot: restart the VM once after the first run.
#   * symphony-desktop's network: a pf anchor (com.apple/symphony.desktop, which the system's
#     pf.conf already evaluates through its com.apple/* anchor) lets its TCP and UDP out only on the
#     loopback, where the host agent's egress proxy listens, and refuses everything else, so a
#     desktop job's test code, which runs outside the sandbox's profile, has the network policy of
#     a sandboxed run. A LaunchDaemon loads it and turns pf on at every boot. `--desktop-pf-rules`
#     prints the rules.
#   * The QA user's ~/.symphony-qa, where QA passes unpack and launch their app, is shared with
#     symphony-desktop: QA passes run their app and driver in its desktop session.
#   * The macOS UI adapter's host (adapters/macos-appium, Appium's Mac2 driver): Node 22 in mise's
#     shared installs (/usr/local/share/mise, where the host agent finds the adapter's Node);
#     Automation Mode without authentication; WebDriverAgentMac built once, from the Mac2 driver the
#     adapter pins and patched so XCTest's snapshots keep every child of an element (on macOS they
#     keep 1000), at /opt/symphony/wda-mac/<version>-all-children, and signed with the VM's own code-signing
#     certificate ("Symphony WebDriverAgent signing", self-signed, made once in the System keychain),
#     so its designated requirement names that certificate, not one build, and survives a rebuild;
#     the Accessibility and Screen Recording grants in the system TCC database for its runner
#     (WebDriverAgentRunner-Runner.app) and for Xcode Helper where Xcode has one (27 has none), each pinned to the binary's own
#     designated requirement (without Screen Recording its screenshots show only the desktop); and
#     /var/db/symphony-agent/grants.json, the grants the host agent offers as capabilities
#     (`accessibility-grant`, `screen-capture-grant`, `automation-mode-grant`), so placement sends
#     macOS UI sessions only to a host that has them. Each grant is recorded as true, false, or
#     {"unknown": <why>} when the TCC database can't be read here (SIP): a grant then given by hand
#     in System Settings is recorded with `--record-grant <grant>`, and a later run that can't read
#     the database keeps it true. `--appium-mac2` runs this part
#     alone, on a Mac that only runs the adapter (the CI VM ci-macos).
#
# Each tool is linked into /usr/local/bin, and ~/.zshenv puts /usr/local/bin first on the PATH,
# so a non-login SSH shell (the one the QA build and the QA host check run in) finds it. Running it
# again installs nothing. It prints what it installed and skipped, then a report block with each
# tool's version, read from a fresh non-login SSH shell.
#
# It refuses a VM that holds push credentials (a private key in ~/.ssh, GitHub CLI credentials, a
# global git credential helper or a forwarded SSH agent), the checks QA makes before every pass
# (`qa_worker_unsafe`), and never adds any.
#
# Usage:
#   scripts/qa-vm/provision.sh [--go-version 1.26] admin@<host>
#   scripts/qa-vm/provision.sh --appium-mac2 admin@<host>
#   scripts/qa-vm/provision.sh --record-grant <accessibility|screen-capture|automation-mode> admin@<host>
#   scripts/qa-vm/provision.sh --desktop-pf-rules
#   automationmodetool | scripts/qa-vm/provision.sh --automation-mode-free
#   scripts/qa-vm/provision.sh --merged-grants <grant> <state> [<reason>] < grants.json
#
# Exit status: 0 provisioned, 1 a step failed, 2 a bad argument, 3 the VM holds push credentials.
set -eu

usage() {
  echo "usage: $0 [--go-version <major.minor[.patch]> | --appium-mac2 | --record-grant <grant>] <user@host> | --desktop-pf-rules | --automation-mode-free | --merged-grants <grant> <state> [<reason>]" >&2
  exit 2
}

valid_go_version() {
  printf '%s\n' "$1" | grep -Eq '^1\.[0-9]+(\.[0-9]+)?$'
}

# The pf rules of symphony-desktop's anchor: its TCP and UDP leave only on the loopback (the
# host agent's egress proxy is there), everything else it sends is refused at once.
desktop_pf_rules() {
  cat <<'RULES'
pass out quick on lo0 proto { tcp udp } from any to any user symphony-desktop
block return out quick proto { tcp udp } from any to any user symphony-desktop
RULES
}

# Whether automationmodetool's answer (on stdin) says Automation Mode needs no password: it is on,
# or it needs no authentication to turn on. The tool prints the state in capitals on some releases
# ("DOES NOT REQUIRE user authentication"), so the match ignores case.
automation_mode_free() {
  grep -Eqi 'automation mode is enabled|does not require user authentication'
}

# adapters/macos-appium/package.json pins appium-mac2-driver at this version, and its lib/host.mjs
# reads WebDriverAgentMac from this path: the build's name says it carries the patch below.
mac2_version=5.3.0
wda=/opt/symphony/wda-mac/$mac2_version-all-children
runner_app="$wda/Build/Products/Debug/WebDriverAgentRunner-Runner.app"

# The grants a host can record (grants.json's keys).
valid_grant() {
  case "$1" in accessibility | screen-capture | automation-mode) return 0 ;; *) return 1 ;; esac
}

# -- On the VM ---------------------------------------------------------------------------------

# The desktop user window tests run as (symphony-desktop): created once, then kept as it is.
desktop_user() {
  user=symphony-desktop
  runner=com.tonypine.symphony.SymphonyWindowTests.xctrunner

  # A password made here and never printed: the auto-login reads it from /etc/kcpassword, and no
  # person logs in as this user. Made only while the auto-login is not this user's yet.
  auto_login=$(sudo -n defaults read /Library/Preferences/com.apple.loginwindow autoLoginUser 2>/dev/null || true)
  if id "$user" >/dev/null 2>&1 && [ "$auto_login" = "$user" ] && sudo -n test -s /etc/kcpassword; then
    note_skipped "user $user" "present, logged in automatically"
  else
    password=$(openssl rand -base64 48 | tr -dc 'A-Za-z0-9' | cut -c1-24)
    if id "$user" >/dev/null 2>&1; then
      sudo -n sysadminctl -resetPasswordFor "$user" -newPassword "$password" >/dev/null 2>&1
    else
      # Not -admin: a standard user.
      sudo -n sysadminctl -addUser "$user" -fullName "Symphony desktop" -password "$password" -home "/Users/$user" >/dev/null 2>&1
      sudo -n createhomedir -c -u "$user" >/dev/null 2>&1 || true
    fi
    id "$user" >/dev/null 2>&1 || { echo "error: could not create the user $user" >&2; exit 1; }
    # /etc/kcpassword: the password XORed with the loginwindow key, padded to a multiple of 12.
    printf '%s' "$password" | sudo -n perl -e '
      my @key = (0x7D, 0x89, 0x52, 0x23, 0xD2, 0xBC, 0xDD, 0xEA, 0xA3, 0xB9, 0x1F);
      local $/; my @bytes = unpack("C*", <STDIN>);
      my $length = (int(@bytes / 12) + 1) * 12;
      my $out = join "", map { chr(($_ < @bytes ? $bytes[$_] : 0) ^ $key[$_ % @key]) } 0 .. $length - 1;
      umask 077; open(my $file, ">", "/etc/kcpassword") or die "kcpassword: $!"; binmode $file; print $file $out; close $file;'
    unset password
    sudo -n chmod 600 /etc/kcpassword
    sudo -n defaults write /Library/Preferences/com.apple.loginwindow autoLoginUser "$user"
    note_installed "user $user, logged in automatically from the next boot"
  fi

  if [ "$(dscl . -read "/Users/$user" IsHidden 2>/dev/null | awk '{print $2}')" = 1 ]; then
    note_skipped "$user hidden" "present"
  else
    sudo -n dscl . -create "/Users/$user" IsHidden 1
    note_installed "$user hidden from the login window"
  fi

  if dseditgroup -o checkmember -m "$user" _developer >/dev/null 2>&1; then
    note_skipped "$user in _developer" "present"
  else
    sudo -n dseditgroup -o edit -a "$user" -t user _developer
    note_installed "$user in _developer"
  fi
  if DevToolsSecurity -status 2>/dev/null | grep -q enabled; then
    note_skipped "developer mode" "on"
  else
    sudo -n DevToolsSecurity -enable >/dev/null
    note_installed "developer mode"
  fi
  automation_mode

  # The runner is signed ad hoc, so its code changes with every build: the grant names its bundle
  # identifier, which is the window tests' own.
  tcc="/Library/Application Support/com.apple.TCC/TCC.db"
  csreq_file=$(mktemp)
  printf 'identifier "%s"\n' "$runner" | csreq -r- -b "$csreq_file"
  csreq=$(xxd -p "$csreq_file" | tr -d '\n')
  rm -f "$csreq_file"
  for service in kTCCServiceAccessibility kTCCServiceScreenCapture; do
    if sudo -n sqlite3 "$tcc" "SELECT 1 FROM access WHERE service = '$service' AND client = '$runner' AND auth_value = 2" 2>/dev/null | grep -q 1; then
      note_skipped "$service for the window tests' runner" "granted"
    elif sudo -n sqlite3 "$tcc" "INSERT OR REPLACE INTO access (service, client, client_type, auth_value, auth_reason, auth_version, csreq, flags, last_modified) VALUES ('$service', '$runner', 0, 2, 4, 1, X'$csreq', 0, CAST(strftime('%s', 'now') AS INTEGER))" 2>/dev/null; then
      note_installed "$service for the window tests' runner"
    else
      echo "note: the system TCC database can't be written here (SIP); grant $service to $runner by hand in System Settings, logged in as $user"
    fi
  done

  desktop_network "$user"
  desktop_qa_folder "$user"
}

# Automation Mode without authentication, which XCTest runners (the window tests', WebDriverAgentMac)
# need to drive the desktop with no one there to type a password.
automation_mode() {
  if automationmodetool 2>&1 | automation_mode_free; then
    note_skipped "UI automation without authentication" "on"
  else
    sudo -n automationmodetool enable-automationmode-without-authentication >/dev/null 2>&1 || true
    if automationmodetool 2>&1 | automation_mode_free; then
      note_installed "UI automation without authentication"
    else
      echo "note: automationmodetool still asks for authentication: $(automationmodetool 2>&1 | tr '\n' ' ')"
    fi
  fi
}

# The macOS UI adapter's host (adapters/macos-appium): Node, Automation Mode, WebDriverAgentMac built
# once at a pinned path and signed with the VM's own certificate, the grants its runner and Xcode
# Helper need, and the grants file the host agent offers as capabilities. Each step is skipped when
# it is already done.
# What WebDriverAgentMac's own patch file (XCTIssue+AMPatcher.m, already in its project, importing
# XCTest and the Objective-C runtime) gets appended. XCTest asks the accessibility client
# (XCAXClient_iOS, on macOS too) for its snapshot parameters; WebDriverAgent on iOS lifts the same
# limits the same way (XCAXClient_iOS+FBSnapshotReqParams.m), WebDriverAgentMac does not.
wda_all_children_patch() {
  cat <<'PATCH'

// Symphony: XCTest's snapshots keep at most 1000 children of an element on macOS, so a page source
// or a query in a pane of more lines ends at its 1000th, without what comes after. As
// WebDriverAgent on iOS does, every snapshot asks for all of them.
static NSDictionary *(*SymphonyOriginalDefaultParameters)(id, SEL);

static NSDictionary *SymphonyAllChildrenDefaultParameters(id self, SEL _cmd)
{
  NSMutableDictionary *parameters = [SymphonyOriginalDefaultParameters(self, _cmd) mutableCopy];
  parameters[@"maxChildren"] = @(INT_MAX);
  parameters[@"maxArrayCount"] = @(INT_MAX);
  return parameters.copy;
}

@implementation XCTIssue (SymphonySnapshotChildren)

+ (void)load
{
  Method method = class_getInstanceMethod(NSClassFromString(@"XCAXClient_iOS"), NSSelectorFromString(@"defaultParameters"));
  if (method == NULL) return;
  SymphonyOriginalDefaultParameters = (NSDictionary *(*)(id, SEL))method_setImplementation(method, (IMP)SymphonyAllChildrenDefaultParameters);
}

@end
PATCH
}

appium_mac2() {
  node_major=22

  if ls -d "$mise_shared/installs/node/$node_major".* >/dev/null 2>&1; then
    note_skipped "Node $node_major (mise shared)" "present"
  else
    [ -x /opt/homebrew/bin/mise ] || "$brew" install --quiet mise
    sudo -n env MISE_DATA_DIR="$mise_shared" MISE_CACHE_DIR="$mise_shared/cache" /opt/homebrew/bin/mise install "node@$node_major" >/dev/null
    sudo -n chmod -R go+rX "$mise_shared"
    note_installed "Node $node_major (mise shared)"
  fi
  node_bin=$(ls -d "$mise_shared/installs/node/$node_major".*/bin | sort -V | tail -1)

  automation_mode

  if [ -d "$runner_app" ] && ls "$wda"/Build/Products/*.xctestrun >/dev/null 2>&1; then
    note_skipped "WebDriverAgentMac $mac2_version" "built at $wda"
  else
    work=$(mktemp -d)
    (cd "$work" && PATH="$node_bin:$PATH" npm pack --silent "appium-mac2-driver@$mac2_version" >/dev/null)
    tar -xzf "$work/appium-mac2-driver-$mac2_version.tgz" -C "$work"
    wda_all_children_patch >> "$work/package/WebDriverAgentMac/WebDriverAgentLib/Categories/XCTIssue+AMPatcher.m"
    sudo -n mkdir -p "$wda"
    sudo -n chown "$(id -un)" "$wda"
    # Built ad hoc, then signed below with the VM's certificate.
    xcodebuild build-for-testing -quiet \
      -project "$work/package/WebDriverAgentMac/WebDriverAgentMac.xcodeproj" -scheme WebDriverAgentRunner \
      -destination platform=macOS -derivedDataPath "$wda" \
      CODE_SIGN_IDENTITY=- CODE_SIGN_STYLE=Manual DEVELOPMENT_TEAM= COMPILER_INDEX_STORE_ENABLE=NO >/dev/null
    rm -rf "$work" "$wda/Build/Intermediates.noindex" "$wda/Index.noindex"
    sudo -n chown -R root:wheel "$wda"
    sudo -n chmod -R go+rX "$wda"
    note_installed "WebDriverAgentMac $mac2_version at $wda"
  fi
  wda_signed "$runner_app"

  helper="$(xcode-select -p)/../Applications/Xcode Helper.app"
  for grant in accessibility screen-capture; do
    case "$grant" in
      accessibility) service=kTCCServiceAccessibility ;;
      screen-capture) service=kTCCServiceScreenCapture ;;
    esac
    state=true
    reason=""
    for app in "$runner_app" "$helper"; do
      # Xcode 27 ships no Xcode Helper: the runner's own grant is the one that counts there.
      [ "$app" = "$helper" ] && [ ! -d "$helper" ] && continue
      tcc_grant "$service" "$app"
      case "$tcc_state" in
        unknown) state=unknown reason=$tcc_reason ;;
        false) [ "$state" = unknown ] || state=false ;;
      esac
    done
    write_grant "$grant" "$state" "$reason"
  done

  if automationmodetool 2>&1 | automation_mode_free; then
    write_grant automation-mode true
  else
    write_grant automation-mode false
  fi
}

# The name of the VM's own code-signing certificate, which WebDriverAgentMac is signed with.
wda_signing_name="Symphony WebDriverAgent signing"
system_keychain=/Library/Keychains/System.keychain

# Signs the app at <path> with the VM's own certificate (made once, self-signed, in the System
# keychain), so its designated requirement names the certificate's leaf, which a rebuild keeps, and
# the grants pinned to it hold across rebuilds. Skipped when it is already signed with it.
wda_signed() {
  app=$1
  if codesign -dvv "$app" 2>&1 | grep -qF "Authority=$wda_signing_name"; then
    note_skipped "WebDriverAgentMac signature" "$wda_signing_name"
    return
  fi
  identity=$(signing_identity)
  if [ -z "$identity" ]; then
    work=$(mktemp -d)
    cat > "$work/certificate.cnf" <<CONFIG
[req]
distinguished_name = name
prompt = no
x509_extensions = extensions
[name]
CN = $wda_signing_name
[extensions]
basicConstraints = critical, CA:false
keyUsage = critical, digitalSignature
extendedKeyUsage = critical, codeSigning
CONFIG
    # A password made here for the import only, never printed.
    password=$(openssl rand -hex 24)
    /usr/bin/openssl req -x509 -newkey rsa:2048 -nodes -days 3650 -config "$work/certificate.cnf" \
      -keyout "$work/key.pem" -out "$work/certificate.pem" >/dev/null 2>&1
    /usr/bin/openssl pkcs12 -export -inkey "$work/key.pem" -in "$work/certificate.pem" -out "$work/identity.p12" \
      -passout "pass:$password" >/dev/null 2>&1
    sudo -n security import "$work/identity.p12" -k "$system_keychain" -P "$password" -T /usr/bin/codesign >/dev/null
    unset password
    rm -rf "$work"
    identity=$(signing_identity)
    [ -n "$identity" ] || { echo "error: the code-signing certificate \"$wda_signing_name\" was not imported" >&2; exit 1; }
    note_installed "code-signing certificate \"$wda_signing_name\" in the System keychain"
  fi
  # Signed by its certificate's hash: a self-signed certificate is not trusted, which signing allows.
  sudo -n codesign --force --deep --sign "$identity" --keychain "$system_keychain" \
    --preserve-metadata=identifier,entitlements "$app" >/dev/null 2>&1
  note_installed "WebDriverAgentMac signed with \"$wda_signing_name\""
}

# The SHA-1 of the VM's own code-signing identity, empty when there is none.
signing_identity() {
  sudo -n security find-identity -p codesigning "$system_keychain" 2>/dev/null |
    awk -v name="\"$wda_signing_name\"" 'index($0, name) { print $2; exit }'
}

# Grants <service> to the app at <path> in the system TCC database, pinned to the app's own
# designated requirement (`codesign -d -r-`). Sets tcc_state: true when it is granted (or was just
# granted), false when the database reads but refuses the write, unknown (tcc_reason, why) when the
# database can't be read here, so a grant given by hand can't be seen.
tcc_grant() {
  service=$1
  app=$2
  tcc="/Library/Application Support/com.apple.TCC/TCC.db"
  client=$(defaults read "$app/Contents/Info" CFBundleIdentifier)
  requirement=$(codesign -d -r- "$app" 2>&1 | sed -n 's/^designated => //p')
  csreq_file=$(mktemp)
  printf '%s\n' "$requirement" | csreq -r- -b "$csreq_file"
  csreq=$(xxd -p "$csreq_file" | tr -d '\n')
  rm -f "$csreq_file"
  tcc_reason=""
  if ! granted=$(sudo -n sqlite3 "$tcc" "SELECT 1 FROM access WHERE service = '$service' AND client = '$client' AND auth_value = 2 AND hex(csreq) = upper('$csreq')" 2>&1); then
    tcc_state=unknown
    tcc_reason="the system TCC database can't be read here: $(printf '%s' "$granted" | head -1)"
    echo "note: $tcc_reason. Grant $service to $app by hand in System Settings, then record it: provision.sh --record-grant <grant> <host>"
  elif [ "$granted" = 1 ]; then
    tcc_state=true
    note_skipped "$service for $client" "granted"
  elif refused=$(sudo -n sqlite3 "$tcc" "INSERT OR REPLACE INTO access (service, client, client_type, auth_value, auth_reason, auth_version, csreq, flags, last_modified) VALUES ('$service', '$client', 0, 2, 4, 1, X'$csreq', 0, CAST(strftime('%s', 'now') AS INTEGER))" 2>&1); then
    tcc_state=true
    note_installed "$service for $client"
  else
    tcc_state=false
    echo "note: the system TCC database refused the grant ($(printf '%s' "$refused" | head -1)); grant $service to $app by hand in System Settings, then record it: provision.sh --record-grant <grant> <host>"
  fi
}

# Records <grant> in grants.json as <state> (true, false, or unknown with <reason>), keeping the
# file's other grants.
write_grant() {
  grants_file=/var/db/symphony-agent/grants.json
  current=$(sudo -n cat "$grants_file" 2>/dev/null || true)
  next=$(printf '%s' "$current" | merged_grants "$node_bin/node" "$1" "$2" "${3:-}")
  if [ "$next" = "$current" ]; then
    note_skipped "grant $1" "$2"
  else
    sudo -n mkdir -p "$(dirname "$grants_file")"
    printf '%s' "$next" | sudo -n tee "$grants_file" >/dev/null
    sudo -n chmod 644 "$grants_file"
    note_installed "grant $1: $2${3:+ ($3)}"
  fi
}

# The grants file on stdin with <grant> set to <state> (true, false, or unknown with <reason>),
# run by the Node at <node>. A grant recorded true stays true when the database can no longer be
# read (unknown): a grant given by hand and recorded is not lost on the next run.
merged_grants() {
  # shellcheck disable=SC2016
  "$1" -e '
    let text = "";
    process.stdin.on("data", (chunk) => (text += chunk)).on("end", () => {
      let grants = {};
      try { grants = JSON.parse(text); } catch {}
      const [grant, state, reason] = process.argv.slice(1);
      if (!(state === "unknown" && grants[grant] === true)) {
        grants[grant] = state === "unknown" ? { unknown: reason } : state === "true";
      }
      process.stdout.write(JSON.stringify(grants));
    });' "$2" "$3" "${4:-}"
}

# Records a grant given by hand in System Settings, once checked where it can be: Automation Mode by
# automationmodetool, a TCC grant in the system TCC database when it can be read here. When it
# can't (SIP), the operator's word is recorded: the adapter checks Accessibility itself at each
# start, and a session's screenshots show what Screen Recording gives.
record_grant() {
  grant=$1
  node_bin=$(ls -d "$mise_shared"/installs/node/*/bin 2>/dev/null | sort -V | tail -1)
  [ -n "$node_bin" ] || { echo "error: no Node in $mise_shared; run provision.sh --appium-mac2 first" >&2; exit 1; }
  case "$grant" in
    automation-mode)
      if automationmodetool 2>&1 | automation_mode_free; then
        write_grant automation-mode true
      else
        echo "error: automationmodetool still asks for authentication; run automationmodetool enable-automationmode-without-authentication" >&2
        exit 1
      fi
      return
      ;;
    accessibility) service=kTCCServiceAccessibility ;;
    screen-capture) service=kTCCServiceScreenCapture ;;
  esac
  tcc="/Library/Application Support/com.apple.TCC/TCC.db"
  [ -d "$runner_app" ] || { echo "error: no WebDriverAgentRunner at $runner_app; run provision.sh --appium-mac2 first" >&2; exit 1; }
  runner=$(defaults read "$runner_app/Contents/Info" CFBundleIdentifier)
  if rows=$(sudo -n sqlite3 "$tcc" "SELECT client FROM access WHERE service = '$service' AND auth_value = 2" 2>&1); then
    if printf '%s\n' "$rows" | grep -qxF "$runner"; then
      write_grant "$grant" true
    else
      echo "error: the system TCC database has no $service grant for $runner; give it in System Settings first" >&2
      exit 1
    fi
  else
    echo "note: the system TCC database can't be read here ($(printf '%s' "$rows" | head -1)); recording the grant given by hand"
    write_grant "$grant" true
  fi
}

# symphony-desktop's pf anchor, loaded now and by a LaunchDaemon at every boot.
desktop_network() {
  user=$1
  anchor=com.apple/symphony.desktop
  rules=/etc/pf.anchors/symphony.desktop
  daemon=/Library/LaunchDaemons/com.symphony.desktop-pf.plist
  wanted=$(desktop_pf_rules)
  if [ "$(sudo -n cat "$rules" 2>/dev/null)" = "$wanted" ] && sudo -n test -f "$daemon"; then
    note_skipped "$user network (pf)" "present"
  else
    printf '%s\n' "$wanted" | sudo -n tee "$rules" >/dev/null
    sudo -n chmod 644 "$rules"
    sudo -n tee "$daemon" >/dev/null <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>com.symphony.desktop-pf</string>
  <key>ProgramArguments</key>
  <array><string>/bin/sh</string><string>-c</string><string>/sbin/pfctl -a $anchor -f $rules &amp;&amp; /sbin/pfctl -E</string></array>
  <key>RunAtLoad</key><true/>
</dict>
</plist>
PLIST
    sudo -n chmod 644 "$daemon"
    note_installed "$user network (pf), loopback only"
  fi
  # Loaded now too, not only from the next boot.
  sudo -n pfctl -a "$anchor" -f "$rules" >/dev/null 2>&1 && sudo -n pfctl -E >/dev/null 2>&1 ||
    echo "note: pf did not load $rules now; it loads at the next boot"
}

# The QA user's ~/.symphony-qa, where QA passes unpack their app: symphony-desktop, whose desktop
# session the app and its driver run in, reads and writes it, and the QA user what it makes there.
# The QA user's home itself gives symphony-desktop only the way through.
desktop_qa_folder() {
  user=$1
  rights=list,add_file,search,add_subdirectory,delete_child,readattr,writeattr,readextattr,writeextattr,readsecurity,file_inherit,directory_inherit
  mkdir -p "$HOME/.symphony-qa/runs"
  if ls -led "$HOME" | grep -q "user:$user allow search"; then
    note_skipped "$user through ~" "present"
  else
    sudo -n chmod +a "user:$user allow search" "$HOME"
    note_installed "$user through ~"
  fi
  if ls -led "$HOME/.symphony-qa" | grep -q "user:$user allow list"; then
    note_skipped "~/.symphony-qa shared with $user" "present"
  else
    sudo -n chmod -R +a "user:$user allow $rights" "$HOME/.symphony-qa"
    sudo -n chmod -R +a "user:$(id -un) allow $rights" "$HOME/.symphony-qa"
    note_installed "~/.symphony-qa shared with $user"
  fi
}

remote() {
  go_version=$1
  mode=$2
  grant=$3
  [ "$grant" != none ] || grant=""
  installed=""
  skipped=""
  note_installed() { installed="$installed $1"; echo "installed: $1"; }
  note_skipped() { skipped="$skipped $1"; echo "skipped: $1 ($2)"; }

  found=""
  for key in "$HOME"/.ssh/id_*; do
    case "$key" in *.pub) ;; *) if [ -e "$key" ]; then found="$found; has a private key ~/.ssh/${key##*/}"; fi ;; esac
  done
  if [ -e "$HOME/.config/gh/hosts.yml" ]; then found="$found; has GitHub CLI credentials in ~/.config/gh"; fi
  if [ -n "$(git config --global --get credential.helper 2>/dev/null || true)" ]; then found="$found; has a global git credential helper"; fi
  if [ -n "${SSH_AUTH_SOCK:-}" ]; then found="$found; has a forwarded SSH agent"; fi
  if [ -n "$found" ]; then
    echo "refused: this QA VM ${found#; }. QA must not run where PR code can reach push credentials; remove them first." >&2
    exit 3
  fi

  if ! sudo -n true 2>/dev/null; then
    echo "error: $(id -un) needs passwordless sudo on this VM to link the tools into /usr/local/bin" >&2
    exit 1
  fi

  brew=/opt/homebrew/bin/brew
  if [ ! -x "$brew" ]; then
    echo "error: Homebrew is not installed at /opt/homebrew on this VM" >&2
    exit 1
  fi
  export HOMEBREW_NO_AUTO_UPDATE=1 HOMEBREW_NO_INSTALL_CLEANUP=1 HOMEBREW_NO_ENV_HINTS=1
  export PATH="/usr/local/bin:/opt/homebrew/bin:$PATH"
  sudo -n mkdir -p /usr/local/bin
  mise_shared=/usr/local/share/mise

  case "$mode" in
    appium-mac2 | record-grant)
      if [ "$mode" = appium-mac2 ]; then appium_mac2; else record_grant "$grant"; fi
      echo "installed:${installed:- nothing}"
      echo "skipped:${skipped:- nothing}"
      return
      ;;
  esac

  # Links /usr/local/bin/<name> to <target> unless it already points there.
  link() {
    if [ "$(readlink "/usr/local/bin/$1" 2>/dev/null || true)" = "$2" ]; then
      note_skipped "link $1" "already linked"
    else
      sudo -n ln -sf "$2" "/usr/local/bin/$1"
      note_installed "link $1 -> $2"
    fi
  }

  # jq first: the Go step reads go.dev's release list with it.
  if [ -x /opt/homebrew/bin/jq ] || [ -x /usr/local/bin/jq ] || [ -x /usr/bin/jq ]; then
    note_skipped jq "present"
  else
    "$brew" install --quiet jq
    note_installed jq
  fi
  if [ ! -e /usr/local/bin/jq ] && [ -x /opt/homebrew/bin/jq ]; then link jq /opt/homebrew/bin/jq; fi

  if [ -x /opt/homebrew/bin/minisign ] || [ -x /usr/local/bin/minisign ]; then
    note_skipped minisign "present"
  else
    "$brew" install --quiet minisign
    note_installed minisign
  fi
  if [ ! -e /usr/local/bin/minisign ] && [ -x /opt/homebrew/bin/minisign ]; then link minisign /opt/homebrew/bin/minisign; fi

  if [ -x /opt/homebrew/bin/xcodegen ] || [ -x /usr/local/bin/xcodegen ]; then
    note_skipped xcodegen "present"
  else
    "$brew" install --quiet xcodegen
    note_installed xcodegen
  fi
  if [ ! -e /usr/local/bin/xcodegen ] && [ -x /opt/homebrew/bin/xcodegen ]; then link xcodegen /opt/homebrew/bin/xcodegen; fi

  if "$brew" list --versions postgresql@18 >/dev/null 2>&1; then
    note_skipped postgresql@18 "present"
  else
    "$brew" install --quiet postgresql@18
    note_installed postgresql@18
  fi
  pg_bin="$("$brew" --prefix postgresql@18)/bin"
  for tool in initdb pg_ctl postgres psql pg_dump; do link "$tool" "$pg_bin/$tool"; done

  # 1.26 takes any 1.26.x already installed, and the newest one otherwise; 1.26.1 takes only itself.
  case "$go_version" in
    *.*.*) go_match="go$go_version" go_present="go$go_version" ;;
    *) go_match="go$go_version." go_present="go$go_version.[0-9]*" ;;
  esac
  current=$(/usr/local/go/bin/go env GOVERSION 2>/dev/null || true)
  # shellcheck disable=SC2254
  case "$current" in
    $go_present) note_skipped "Go $current" "present" ;;
    *)
      release=$(curl -fsSL 'https://go.dev/dl/?mode=json&include=all' | jq -r --arg match "$go_match" '
        [.[] | select(.stable) | .files[]
          | select(.os == "darwin" and .arch == "arm64" and .kind == "installer")
          | select(.version == $match or ($match | endswith(".")) and (.version | startswith($match)))
        ] | first | select(.) | "\(.version) \(.filename) \(.sha256)"')
      if [ -z "$release" ]; then
        echo "error: go.dev lists no stable darwin-arm64 package for Go $go_version" >&2
        exit 1
      fi
      # shellcheck disable=SC2086
      set -- $release
      pkg=$(mktemp -d)/$2
      curl -fsSL -o "$pkg" "https://go.dev/dl/$2"
      if [ "$(shasum -a 256 "$pkg" | cut -d' ' -f1)" != "$3" ]; then
        echo "error: $2 does not match go.dev's SHA-256" >&2
        exit 1
      fi
      sudo -n installer -pkg "$pkg" -target / >/dev/null
      rm -rf "$(dirname "$pkg")"
      note_installed "Go $1"
      ;;
  esac
  for tool in go gofmt; do link "$tool" "/usr/local/go/bin/$tool"; done

  # A non-login zsh, which runs SSH commands, reads only ~/.zshenv.
  marker="# symphony-qa-vm: /usr/local/bin first"
  if grep -qF "$marker" "$HOME/.zshenv" 2>/dev/null; then
    note_skipped "~/.zshenv PATH" "present"
  else
    printf '\n%s\nexport PATH="/usr/local/bin:$PATH"\n' "$marker" >> "$HOME/.zshenv"
    note_installed "~/.zshenv PATH"
  fi

  desktop_user
  appium_mac2

  echo "installed:${installed:- nothing}"
  echo "skipped:${skipped:- nothing}"
}

# -- On the Symphony Mac -----------------------------------------------------------------------

if [ "${1:-}" = "--desktop-pf-rules" ]; then
  [ $# -eq 1 ] || usage
  desktop_pf_rules
  exit 0
fi

if [ "${1:-}" = "--automation-mode-free" ]; then
  [ $# -eq 1 ] || usage
  automation_mode_free
  exit $?
fi

if [ "${1:-}" = "--merged-grants" ]; then
  [ $# -eq 3 ] || [ $# -eq 4 ] || usage
  shift
  merged_grants node "$@"
  exit 0
fi

if [ "${1:-}" = "--remote" ]; then
  [ $# -eq 4 ] || usage
  # The rest of this script is still on stdin, so nothing it runs may read stdin.
  remote "$2" "$3" "$4" < /dev/null
  exit 0
fi

go_version=1.26
mode=full
grant=""
while [ $# -gt 1 ]; do
  case "$1" in
    --go-version) [ $# -ge 3 ] || usage; go_version=$2; shift 2 ;;
    --appium-mac2) mode=appium-mac2; shift ;;
    --record-grant) [ $# -ge 3 ] || usage; mode=record-grant; grant=$2; shift 2 ;;
    *) usage ;;
  esac
done
[ $# -eq 1 ] || usage
host=$1
case "$host" in -* | "") usage ;; esac
valid_go_version "$go_version" || { echo "error: --go-version takes a Go release such as 1.26 or 1.26.1" >&2; exit 2; }
if [ "$mode" = record-grant ] && ! valid_grant "$grant"; then
  echo "error: --record-grant takes accessibility, screen-capture or automation-mode" >&2
  exit 2
fi

ssh_opts="-o ForwardAgent=no -o ClearAllForwardings=yes"
# ssh joins the command's words with spaces and the VM's shell splits them again, so an empty word
# would vanish: every argument is a checked word with no space, and no grant is "none".
# shellcheck disable=SC2086
ssh $ssh_opts "$host" /bin/sh -s -- --remote "$go_version" "$mode" "${grant:-none}" < "$0"

if [ "$mode" != full ]; then
  # shellcheck disable=SC2086
  ssh $ssh_opts "$host" 'ls -d /opt/symphony/wda-mac/*/Build/Products/Debug/WebDriverAgentRunner-Runner.app; cat /var/db/symphony-agent/grants.json; echo'
  exit 0
fi

# A fresh SSH session, so the versions come from the PATH a non-login shell gets.
echo "symphony-qa-provision:begin host=$host"
# shellcheck disable=SC2086
ssh $ssh_opts "$host" 'for tool in go pg_ctl initdb jq minisign xcodegen; do command -v "$tool" >/dev/null || { echo "missing: $tool"; exit 1; }; done; go version; pg_ctl --version; initdb --version; jq --version; minisign -v; xcodegen --version; id symphony-desktop'
echo "symphony-qa-provision:end"
