//go:build !windows

package macuser

import (
	"bytes"
	"context"
	"encoding/base64"
	"encoding/json"
	"image/color"
	"image/png"
	"os"
	"path/filepath"
	"reflect"
	"regexp"
	"strings"
	"testing"
)

// fakeProvisioningTool stands in for every tool ProvisionDesktop runs. It records its command line
// in <root>/s/argv and does what the real tool leaves behind, reading the host's state from files in
// <root>/s. <root>/s/fail.<tool>, when there, holds the start of the arguments on which the tool
// fails (empty: any), saying "boom from <tool>" on stderr and "half done" on stdout, status 3.
const fakeProvisioningTool = `#!/bin/sh
state="$(dirname "$(dirname "$0")")/s"
tool=$(basename "$0")
printf '%s %s\n' "$tool" "$*" >> "$state/argv"
if [ -f "$state/fail.$tool" ]; then
  match=$(cat "$state/fail.$tool")
  case "$*" in "$match"*) echo "half done"; echo "boom from $tool" >&2; exit 3 ;; esac
fi
case "$tool" in
DevToolsSecurity)
  case "$1" in
  -status) cat "$state/devtools" 2> /dev/null || echo "Developer mode is currently enabled." ;;
  -enable) echo "Developer mode is currently enabled." > "$state/devtools" ;;
  esac ;;
automationmodetool)
  case "$1" in
  "") cat "$state/automation" 2> /dev/null || echo "Automation Mode is enabled." ;;
  enable-automationmode-without-authentication)
    [ -f "$state/automation-stuck" ] || echo "Automation Mode is enabled." > "$state/automation" ;;
  esac ;;
mise)
  node="$MISE_DATA_DIR/installs/node/22.11.0/bin"
  mkdir -p "$node"
  printf '#!/bin/sh\n' > "$node/node"; chmod +x "$node/node"
  printf '#!/bin/sh\nexec "%s/npm" "$@"\n' "$(dirname "$0")" > "$node/npm"; chmod +x "$node/npm" ;;
npm) touch appium-mac2-driver-5.3.0.tgz ;;
swiftc)
  while [ $# -gt 0 ]; do [ "$1" = -o ] && out=$2; shift; done
  printf 'built' > "$out" ;;
xcodebuild)
  while [ $# -gt 0 ]; do [ "$1" = -derivedDataPath ] && build=$2; shift; done
  mkdir -p "$build/Build/Products/Debug/WebDriverAgentRunner-Runner.app/Contents" "$build/Build/Intermediates.noindex" "$build/Index.noindex"
  touch "$build/Build/Products/WebDriverAgentRunner_macosx.xctestrun" ;;
codesign)
  case "$1" in
  -dvv) if [ -f "$state/signed" ]; then echo "Authority=Symphony WebDriverAgent signing" >&2; else echo "Signature=adhoc" >&2; fi ;;
  -d) echo "Executable=$3" >&2; echo "designated => identifier \"$(basename "$3")\" and certificate leaf = H\"0a1b\"" ;;
  --force) touch "$state/signed" ;;
  esac ;;
openssl)
  case "$1" in pkcs12) cat > "$state/openssl-stdin" ;; esac ;;
security)
  case "$1" in
  find-identity) [ -f "$state/identity" ] && echo '  1) 0123ABCD "Symphony WebDriverAgent signing"'; echo "     1 valid identities found" ;;
  -i) cat > "$state/security-stdin"; case "$(cat "$state/security-stdin")" in import*) touch "$state/identity" ;; esac ;;
  esac ;;
csreq) cat >> "$state/csreq-stdin"; printf '\372\336\014' > "$3" ;;
sqlite3)
  case "$2" in
  SELECT*sshd-keygen-wrapper*) [ -f "$state/no-ssh-grant" ] || echo 1 ;;
  SELECT*) cat "$state/tcc-granted" 2> /dev/null ;;
  INSERT*) echo "$2" >> "$state/tcc-inserts" ;;
  esac ;;
dscl) [ -f "$state/not-ours" ] || echo 'Comment: made by symphony-agent' ;;
defaults)
  case "$*" in
  "read com.apple.network.local-network "*) cat "$state/local-networks.$3" 2> /dev/null || exit 1 ;;
  "write com.apple.network.local-network "*)
    key=$3; shift 4; for network in "$@"; do printf '    "%s",\n' "$network"; done > "$state/local-networks.$key" ;;
  *) basename "$(dirname "$(dirname "$2")")" ;;
  esac ;;
xcode-select) cat "$state/developer-dir" ;;
id)
  [ -f "$state/no-user" ] && { echo "id: $2: no such user" >&2; exit 1; }
  case "$1" in -u) echo 502 ;; -g) echo 20 ;; esac ;;
pfctl)
  case "$*" in
  "-a com.apple/symphony.desktop -s rules") cat "$state/pf-rules" 2> /dev/null ;;
  "-s info") cat "$state/pf-info" 2> /dev/null || echo "Status: Disabled for 0 days" ;;
  -a*-f*)
    printf '%s\n' "pass out quick on lo0 all no state" \
      "block return out quick proto tcp all user = 502" \
      "block return out quick proto udp all user = 502" > "$state/pf-rules" ;;
  -E) echo "Status: Enabled for 0 days 00:00:01" > "$state/pf-info" ;;
  esac ;;
esac
exit 0
`

type provisioningFixture struct {
	driver *Driver
	root   string
	state  string
}

func newProvisioningFixture(t *testing.T) *provisioningFixture {
	t.Helper()
	root := t.TempDir()
	state := filepath.Join(root, "s")
	bin := filepath.Join(root, "bin")
	for _, dir := range []string{state, bin} {
		if err := os.MkdirAll(dir, 0o755); err != nil {
			t.Fatal(err)
		}
	}
	tools := Tools{}
	for name, field := range map[string]*string{
		"DevToolsSecurity": &tools.DevToolsSecurity, "automationmodetool": &tools.Automationmodetool, "mise": &tools.Mise,
		"tar": &tools.Tar, "xcodebuild": &tools.Xcodebuild, "chown": &tools.Chown, "chmod": &tools.Chmod,
		"codesign": &tools.Codesign, "security": &tools.Security, "openssl": &tools.Openssl, "csreq": &tools.Csreq,
		"sqlite3": &tools.Sqlite3, "defaults": &tools.Defaults, "xcode-select": &tools.XcodeSelect, "pfctl": &tools.Pfctl,
		"dscl":   &tools.Dscl,
		"id":     &tools.ID,
		"npm":    new(string),
		"swift":  &tools.Swift,
		"swiftc": new(string),
	} {
		path := filepath.Join(bin, name)
		if err := os.WriteFile(path, []byte(fakeProvisioningTool), 0o755); err != nil {
			t.Fatal(err)
		}
		*field = path
	}
	// Xcode 27: no Xcode Helper beside the developer folder.
	developer := filepath.Join(root, "Xcode.app", "Contents", "Developer")
	_ = os.MkdirAll(developer, 0o755)
	_ = os.WriteFile(filepath.Join(state, "developer-dir"), []byte(developer+"\n"), 0o644)
	// Made with the user, as createhomedir does, before anything is written in it.
	if err := os.MkdirAll(filepath.Join(root, "Users", DesktopUser, "Library"), 0o700); err != nil {
		t.Fatal(err)
	}
	driver := &Driver{
		Fchown:     recordedIn(filepath.Join(state, "argv")),
		Tools:      tools,
		MiseShared: filepath.Join(root, "mise"),
		HomeRoot:   filepath.Join(root, "Users"),
		GrantsFile: filepath.Join(root, "db", "grants.json"),
		ProvisioningPaths: DesktopProvisioningPaths{
			WebDriverAgentRoot:   filepath.Join(root, "wda-mac"),
			SystemKeychain:       filepath.Join(root, "System.keychain"),
			TCCDatabase:          filepath.Join(root, "TCC.db"),
			SymphonyFolder:       filepath.Join(root, "symphony"),
			PfRulesFile:          filepath.Join(root, "pf.anchors", "symphony.desktop"),
			PfLaunchDaemon:       filepath.Join(root, "LaunchDaemons", "com.symphony.desktop-pf.plist"),
			DisplaySettingsFile:  filepath.Join(root, "displays.plist"),
			GuestAgentProgram:    filepath.Join(root, "homebrew", "bin", "tart-guest-agent"),
			GuestAgentDaemon:     filepath.Join(root, "LaunchDaemons", "com.symphony.tart-guest-rpc.plist"),
			GuestAgentSessionJob: filepath.Join(root, "LaunchAgents", "org.cirruslabs.tart-guest-agent.plist"),
		},
	}
	return &provisioningFixture{driver: driver, root: root, state: state}
}

func (f *provisioningFixture) argv() []string {
	data, _ := os.ReadFile(filepath.Join(f.state, "argv"))
	return strings.Split(strings.TrimSpace(string(data)), "\n")
}

func (f *provisioningFixture) set(name, content string) {
	_ = os.WriteFile(filepath.Join(f.state, name), []byte(content), 0o644)
}

func (f *provisioningFixture) provision(t *testing.T) (string, error) {
	t.Helper()
	var progress bytes.Buffer
	err := f.driver.ProvisionDesktop(context.Background(), &progress)
	return progress.String(), err
}

func TestABareHostVMIsProvisionedForDesktopSessionsAndASecondRunChangesNothing(t *testing.T) {
	f := newProvisioningFixture(t)
	f.set("devtools", "Developer mode is currently disabled.")
	f.set("automation", "Automation Mode is disabled. Enabling it REQUIRES user authentication.")
	progress, err := f.provision(t)
	if err != nil {
		t.Fatalf("%v\n%s", err, progress)
	}
	build := filepath.Join(f.driver.ProvisioningPaths.WebDriverAgentRoot, appiumMac2DriverVersion)
	runner := filepath.Join(build, "Build", "Products", "Debug", "WebDriverAgentRunner-Runner.app")
	argv := f.argv()
	for _, want := range []string{
		"DevToolsSecurity -enable",
		"mise install node@22",
		"chmod -R go+rX " + f.driver.MiseShared,
		"automationmodetool enable-automationmode-without-authentication",
		"npm pack --silent appium-mac2-driver@5.3.0",
		"chown -R root:wheel " + build,
		"chmod -R go+rX " + build,
		"codesign --force --deep --sign 0123ABCD --keychain " + f.driver.ProvisioningPaths.SystemKeychain + " --preserve-metadata=identifier,entitlements " + runner,
		"swiftc -O -o ",
		"codesign --force --sign 0123ABCD --keychain " + f.driver.ProvisioningPaths.SystemKeychain + " ",
		"csreq -r- -b",
		"pfctl -a com.apple/symphony.desktop -f " + f.driver.ProvisioningPaths.PfRulesFile,
		"pfctl -E",
		"defaults write com.apple.network.local-network AllowedEthernetLocalNetworkAddresses -array 10.0.0.0/8 ",
		"defaults write com.apple.network.local-network AllowedWiFiLocalNetworkAddresses -array 10.0.0.0/8 ",
	} {
		if count(argv, want) == 0 {
			t.Fatalf("no %q in\n%s", want, strings.Join(argv, "\n"))
		}
	}
	if count(argv, "xcodebuild build-for-testing -quiet -project ") != 1 || count(argv, "security -i") != 1 {
		t.Fatalf("one build and one certificate import:\n%s", strings.Join(argv, "\n"))
	}
	for _, scratch := range []string{filepath.Join(build, "Build", "Intermediates.noindex"), filepath.Join(build, "Index.noindex")} {
		if _, err := os.Stat(scratch); !os.IsNotExist(err) {
			t.Fatalf("the build's scratch %s is kept", scratch)
		}
	}
	csreqInput, _ := os.ReadFile(filepath.Join(f.state, "csreq-stdin"))
	if !strings.Contains(string(csreqInput), "identifier \"WebDriverAgentRunner-Runner.app\" and certificate leaf = H\"0a1b\"\n") {
		t.Fatalf("csreq read %q", csreqInput)
	}
	inserts, _ := os.ReadFile(filepath.Join(f.state, "tcc-inserts"))
	for _, service := range []string{"kTCCServiceAccessibility", "kTCCServiceScreenCapture"} {
		for _, app := range []string{"WebDriverAgentRunner-Runner.app", inputHelperName} {
			if !strings.Contains(string(inserts), "VALUES ('"+service+"', '"+app+"', 0, 2, 4, 1, X'fade0c', 0,") {
				t.Fatalf("no %s grant pinned to %s's requirement:\n%s", service, app, inserts)
			}
		}
	}
	helper := filepath.Join(f.driver.ProvisioningPaths.SymphonyFolder, inputHelperName, "Contents")
	if program, err := os.ReadFile(filepath.Join(helper, "MacOS", "SymphonyInput")); err != nil || string(program) != "built" {
		t.Fatalf("the input helper's program: %v", err)
	}
	if info, err := os.ReadFile(filepath.Join(helper, "Info.plist")); err != nil || !strings.Contains(string(info), "<string>"+inputHelperBundleID+"</string>") {
		t.Fatalf("the input helper's Info.plist: %v %s", err, info)
	}
	if got := f.driver.grants(); !reflect.DeepEqual(got, []string{"accessibility", "automation-mode", "screen-capture"}) {
		t.Fatalf("the agent offers %v", got)
	}
	rules, _ := os.ReadFile(f.driver.ProvisioningPaths.PfRulesFile)
	if string(rules) != "pass out quick on lo0 all no state\n"+
		"block return out quick proto { tcp udp } from any to any user symphony-desktop\n" {
		t.Fatalf("pf rules %q", rules)
	}
	daemon, _ := os.ReadFile(f.driver.ProvisioningPaths.PfLaunchDaemon)
	if !strings.Contains(string(daemon), "<string>"+f.driver.Tools.Pfctl+" -a com.apple/symphony.desktop -f "+f.driver.ProvisioningPaths.PfRulesFile+" &amp;&amp; "+f.driver.Tools.Pfctl+" -E</string>") ||
		!strings.Contains(string(daemon), "<key>RunAtLoad</key><true/>") {
		t.Fatalf("pf daemon %s", daemon)
	}
	for _, path := range []string{f.driver.GrantsFile, f.driver.ProvisioningPaths.PfRulesFile, f.driver.ProvisioningPaths.PfLaunchDaemon} {
		if info, _ := os.Stat(path); info.Mode().Perm() != 0o644 {
			t.Fatalf("%s mode %v", path, info.Mode())
		}
	}
	for _, line := range []string{"installed: developer mode", "installed: Node 22 (mise shared)", "installed: Automation Mode without authentication",
		"installed: WebDriverAgentMac 5.3.0 at " + build, "installed: code-signing certificate \"Symphony WebDriverAgent signing\" in the System keychain"} {
		if !strings.Contains(progress, line+"\n") {
			t.Fatalf("no %q in\n%s", line, progress)
		}
	}

	// Again, on a host that has it all: nothing is installed, built, signed or granted again.
	_ = os.Remove(filepath.Join(f.state, "argv"))
	f.set("tcc-granted", "1\n")
	progress, err = f.provision(t)
	if err != nil {
		t.Fatalf("again: %v", err)
	}
	argv = f.argv()
	for _, again := range []string{"DevToolsSecurity -enable", "mise", "automationmodetool enable", "npm", "xcodebuild", "codesign --force", "security -i", "openssl", "swiftc"} {
		if count(argv, again) != 0 {
			t.Fatalf("%q again:\n%s", again, strings.Join(argv, "\n"))
		}
	}
	for _, skipped := range []string{"skipped: symphony-desktop network (pf), loopback only (in place)\n", "skipped: no prompt for local networks (set)\n",
		"skipped: grants accessibility, screen-capture, automation-mode in " + f.driver.GrantsFile + " (recorded)\n"} {
		if !strings.Contains(progress, skipped) {
			t.Fatalf("no %q in\n%s", skipped, progress)
		}
	}
	if strings.Contains(progress, "installed: ") || count(argv, "pfctl -a com.apple/symphony.desktop -f") != 0 || count(argv, "pfctl -E") != 0 {
		t.Fatalf("installed again:\n%s\n%s", progress, strings.Join(argv, "\n"))
	}
	if count(argv, "sqlite3 "+f.driver.ProvisioningPaths.TCCDatabase+" INSERT") != 0 || !strings.Contains(progress, "skipped: WebDriverAgentMac 5.3.0 (built at "+build+")") {
		t.Fatalf("again:\n%s\n%s", strings.Join(argv, "\n"), progress)
	}
}

// The size the image saved for the display goes, once; a machine the agent did not make keeps its own.
func TestTheDisplayTakesTheVMsOwnSize(t *testing.T) {
	f := newProvisioningFixture(t)
	saved := f.driver.ProvisioningPaths.DisplaySettingsFile
	f.driver.UseExistingDesktopUser("person")
	_ = os.WriteFile(saved, []byte("1024x768"), 0o644)
	if progress, err := f.provision(t); err != nil || !strings.Contains(progress, "skipped: display at the VM's own size (the machine's own setting)\n") {
		t.Fatalf("%v\n%s", err, progress)
	}
	if _, err := os.Stat(saved); err != nil {
		t.Fatalf("a person's display setting: %v", err)
	}

	f = newProvisioningFixture(t)
	saved = f.driver.ProvisioningPaths.DisplaySettingsFile
	_ = os.WriteFile(saved, []byte("1024x768"), 0o644)
	if progress, err := f.provision(t); err != nil || !strings.Contains(progress, "installed: display at the VM's own size\n") {
		t.Fatalf("%v\n%s", err, progress)
	}
	if _, err := os.Stat(saved); !os.IsNotExist(err) {
		t.Fatalf("the image's saved size is still there: %v", err)
	}
	if progress, err := f.provision(t); err != nil || !strings.Contains(progress, "skipped: display at the VM's own size (no size saved)\n") {
		t.Fatalf("again: %v\n%s", err, progress)
	}
}

// A new VM's desktop is ready for pictures before its first login: macOS finds its own record that it
// asked about SSH's screenshots, and a plain dark grey wallpaper. A person's desktop is left.
func TestTheDesktopIsReadyForPicturesBeforeTheFirstLogin(t *testing.T) {
	f := newProvisioningFixture(t)
	f.set("no-ssh-grant", "")
	progress, err := f.provision(t)
	if err != nil {
		t.Fatalf("%v\n%s", err, progress)
	}
	home := filepath.Join(f.driver.HomeRoot, DesktopUser)
	symphonyFolder := f.driver.ProvisioningPaths.SymphonyFolder
	configuration := base64.StdEncoding.EncodeToString([]byte(`<?xml version="1.0" encoding="UTF-8"?><plist version="1.0"><dict><key>type</key><string>imageFile</string>` +
		"<key>url</key><dict><key>relative</key><string>file://" + filepath.Join(symphonyFolder, "desktop.png") + "</string></dict></dict></plist>"))
	for relative, want := range map[string]string{
		screenCaptureApprovalsFile: "<key>/usr/libexec/sshd-keygen-wrapper</key>",
		wallpaperStore:             configuration,
	} {
		file := filepath.Join(home, relative)
		if kept, err := os.ReadFile(file); err != nil || !strings.Contains(string(kept), want) {
			t.Fatalf("%v: %s", err, kept)
		}
		if info, _ := os.Stat(file); info.Mode().Perm() != 0o600 {
			t.Fatalf("%s mode %v", file, info.Mode())
		}
		for path := file; path != filepath.Join(home, "Library"); path = filepath.Dir(path) {
			given := path
			if path == file {
				// Given away before it takes its name.
				given += ".next"
			}
			if count(f.argv(), "fchown 502:20 "+given) == 0 {
				t.Fatalf("%s is not the desktop user's:\n%s", path, strings.Join(f.argv(), "\n"))
			}
		}
	}
	if _, err := os.Stat(filepath.Join(symphonyFolder, screenshotsMarker)); err != nil {
		t.Fatal(err)
	}
	picture, err := os.Open(filepath.Join(symphonyFolder, "desktop.png"))
	if err != nil {
		t.Fatal(err)
	}
	defer picture.Close()
	decoded, err := png.Decode(picture)
	if err != nil || color.NRGBAModel.Convert(decoded.At(1, 1)) != wallpaperColor {
		t.Fatalf("wallpaper: %v", err)
	}
	inserts, _ := os.ReadFile(filepath.Join(f.state, "tcc-inserts"))
	if !strings.Contains(string(inserts), "VALUES ('kTCCServiceScreenCapture', '/usr/libexec/sshd-keygen-wrapper', 1, 2,") {
		t.Fatalf("an image that does not grant SSH the screen:\n%s", inserts)
	}

	again, err := f.provision(t)
	for _, skipped := range []string{"skipped: screenshots over SSH without a prompt (set)\n", "skipped: plain dark grey wallpaper (set)\n"} {
		if err != nil || !strings.Contains(again, skipped) {
			t.Fatalf("again: %v\n%s", err, again)
		}
	}

	for name, leave := range map[string]func(*provisioningFixture){
		"named":    func(f *provisioningFixture) { f.driver.UseExistingDesktopUser("person") },
		"not ours": func(f *provisioningFixture) { f.set("not-ours", "") },
	} {
		f = newProvisioningFixture(t)
		if err := os.RemoveAll(f.driver.HomeRoot); err != nil {
			t.Fatal(err)
		}
		leave(f)
		progress, err := f.provision(t)
		if err != nil || strings.Count(progress, "(the desktop user is not Symphony's)\n") != 2 {
			t.Fatalf("%s: %v\n%s", name, err, progress)
		}
		if _, err := os.Stat(f.driver.HomeRoot); !os.IsNotExist(err) {
			t.Fatalf("%s: a person's home was written in: %v", name, err)
		}
	}
}

func TestXcodeHelperGetsTheGrantsWhereXcodeHasOne(t *testing.T) {
	f := newProvisioningFixture(t)
	helper := filepath.Join(f.root, "Xcode.app", "Contents", "Applications", "Xcode Helper.app")
	_ = os.MkdirAll(helper, 0o755)
	if _, err := f.provision(t); err != nil {
		t.Fatal(err)
	}
	inserts, _ := os.ReadFile(filepath.Join(f.state, "tcc-inserts"))
	for _, client := range []string{"WebDriverAgentRunner-Runner.app", "Xcode Helper.app"} {
		for _, service := range []string{"kTCCServiceAccessibility", "kTCCServiceScreenCapture"} {
			if !strings.Contains(string(inserts), "VALUES ('"+service+"', '"+client+"',") {
				t.Fatalf("no %s for %s:\n%s", service, client, inserts)
			}
		}
	}
}

// Every step that fails ends the provisioning with its step, its command, its exit status and what
// the command said; the steps after it do not run.
func TestAFailedStepNamesTheStepTheCommandItsStatusAndItsOutput(t *testing.T) {
	for _, failure := range []struct {
		tool, arguments, step, command string
		setup                          func(*provisioningFixture)
	}{
		{"DevToolsSecurity", "-enable", "developer mode", "DevToolsSecurity -enable", func(f *provisioningFixture) {
			f.set("devtools", "Developer mode is currently disabled.")
		}},
		{"mise", "install", "Node 22", "mise install node@22", nil},
		{"automationmodetool", "enable", "Automation Mode", "automationmodetool enable-automationmode-without-authentication", func(f *provisioningFixture) {
			f.set("automation", "Enabling Automation Mode requires user authentication.")
		}},
		{"npm", "pack", "WebDriverAgentMac 5.3.0", "npm pack --silent appium-mac2-driver@5.3.0", nil},
		{"tar", "-xzf", "WebDriverAgentMac 5.3.0", "tar -xzf ", nil},
		{"xcodebuild", "build-for-testing", "WebDriverAgentMac 5.3.0", "xcodebuild build-for-testing -quiet -project ", nil},
		{"openssl", "req", "WebDriverAgentMac signature", "openssl req -x509", nil},
		{"security", "-i", "WebDriverAgentMac signature", "security -i", nil},
		{"codesign", "--force", "WebDriverAgentMac signature", "codesign --force --deep --sign 0123ABCD", nil},
		{"xcode-select", "-p", "TCC grants", "xcode-select -p", nil},
		{"csreq", "-r-", "TCC grants", "csreq -r- -b ", nil},
		{"sqlite3", "", "TCC grants", "sqlite3 ", nil},
		{"pfctl", "-a", "desktop network (pf)", "pfctl -a com.apple/symphony.desktop -f ", nil},
		{"pfctl", "-E", "desktop network (pf)", "pfctl -E", nil},
	} {
		t.Run(failure.tool+" "+failure.arguments, func(t *testing.T) {
			f := newProvisioningFixture(t)
			if failure.setup != nil {
				failure.setup(f)
			}
			f.set("fail."+failure.tool, failure.arguments)
			_, err := f.provision(t)
			if err == nil {
				t.Fatal("provisioned")
			}
			message := err.Error()
			if !regexp.MustCompile(`\Aprovisioning the desktop: `+regexp.QuoteMeta(failure.step)+`: `+regexp.QuoteMeta(f.root)+`/\S*/`+regexp.QuoteMeta(failure.command)).MatchString(message) ||
				!strings.Contains(message, " exited with status 3; stderr: boom from "+failure.tool+"; stdout: half done") {
				t.Fatalf("%s", message)
			}
			if _, err := os.Stat(f.driver.GrantsFile); !os.IsNotExist(err) {
				t.Fatal("the grants file was written after a step failed")
			}
		})
	}
}

// The certificate's one-time password is on no command line (ps shows those), nor in an error: the
// pkcs12 export reads it on its standard input, and security's import too, in the command its
// interactive mode reads there.
func TestTheCertificatesOneTimePasswordIsOnNoCommandLine(t *testing.T) {
	f := newProvisioningFixture(t)
	if _, err := f.provision(t); err != nil {
		t.Fatal(err)
	}
	password := regexp.MustCompile(`[0-9a-f]{48}`)
	if password.MatchString(strings.Join(f.argv(), "\n")) || count(f.argv(), "openssl pkcs12 -export ") != 1 ||
		!strings.Contains(strings.Join(f.argv(), "\n"), " -passout stdin") {
		t.Fatalf("argv:\n%s", strings.Join(f.argv(), "\n"))
	}
	exported, _ := os.ReadFile(filepath.Join(f.state, "openssl-stdin"))
	imported, _ := os.ReadFile(filepath.Join(f.state, "security-stdin"))
	given := password.FindString(string(exported))
	if given == "" || string(exported) != given+"\n" ||
		!regexp.MustCompile(`\Aimport "[^"]+/identity\.p12" -k "`+regexp.QuoteMeta(f.driver.ProvisioningPaths.SystemKeychain)+`" -P "`+given+`" -T "[^"]+/codesign"\n\z`).Match(imported) {
		t.Fatalf("export's stdin %q, import's stdin %q", exported, imported)
	}

	f = newProvisioningFixture(t)
	f.set("fail.security", "-i")
	_, err := f.provision(t)
	if err == nil || password.MatchString(err.Error()) {
		t.Fatalf("%v", err)
	}
}

func TestAutomationModeStillAskingForAPasswordFailsTheProvisioning(t *testing.T) {
	f := newProvisioningFixture(t)
	f.set("automation", "Enabling Automation Mode requires user authentication.")
	f.set("automation-stuck", "")
	_, err := f.provision(t)
	if err == nil || !strings.Contains(err.Error(), "provisioning the desktop: Automation Mode: ") ||
		!strings.Contains(err.Error(), "still asks for authentication after ") ||
		!strings.Contains(err.Error(), "requires user authentication") {
		t.Fatalf("%v", err)
	}
}

func TestAToolThatIsNotThereSaysItDidNotRun(t *testing.T) {
	f := newProvisioningFixture(t)
	f.driver.Tools.Pfctl = filepath.Join(f.root, "bin", "no-pfctl")
	_, err := f.provision(t)
	if err == nil || !strings.Contains(err.Error(), "provisioning the desktop: desktop network (pf): "+f.driver.Tools.Pfctl+" -a ") ||
		!strings.Contains(err.Error(), " did not run: ") {
		t.Fatalf("%v", err)
	}
}

func TestTheGrantsFileKeepsOtherGrantsAndReadsAsTheAgentReadsIt(t *testing.T) {
	f := newProvisioningFixture(t)
	_ = os.MkdirAll(filepath.Dir(f.driver.GrantsFile), 0o755)
	_ = os.WriteFile(f.driver.GrantsFile, []byte(`{"camera":true,"accessibility":{"unknown":"SIP"},"screen-capture":false}`), 0o644)
	var progress bytes.Buffer
	if err := f.driver.writeGrantsFile(context.Background(), &progress); err != nil {
		t.Fatal(err)
	}
	data, _ := os.ReadFile(f.driver.GrantsFile)
	var recorded map[string]any
	if err := json.Unmarshal(data, &recorded); err != nil {
		t.Fatal(err)
	}
	if !reflect.DeepEqual(recorded, map[string]any{"camera": true, "accessibility": true, "screen-capture": true, "automation-mode": true}) {
		t.Fatalf("%s", data)
	}
	if got := f.driver.grants(); !reflect.DeepEqual(got, []string{"accessibility", "automation-mode", "camera", "screen-capture"}) {
		t.Fatalf("the agent offers %v", got)
	}
}

func TestTheSharedNodeIsTheNewestOfItsLine(t *testing.T) {
	f := newProvisioningFixture(t)
	for _, version := range []string{"22.9.0", "22.11.0", "23.1.0"} {
		bin := filepath.Join(f.driver.MiseShared, "installs", "node", version, "bin")
		_ = os.MkdirAll(bin, 0o755)
		_ = os.WriteFile(filepath.Join(bin, "node"), nil, 0o755)
	}
	if got := f.driver.findSharedNodeBin(); got != filepath.Join(f.driver.MiseShared, "installs", "node", "22.11.0", "bin") {
		t.Fatalf("%s", got)
	}
}

// The WebDriverAgentMac built here is the one the adapter's Mac2 driver pins, at the path the
// adapter reads it from.
func TestWebDriverAgentIsBuiltFromTheMac2DriverTheAdapterPinsWhereTheAdapterReadsIt(t *testing.T) {
	adapter := filepath.Join("..", "..", "..", "..", "adapters", "macos-appium")
	data, err := os.ReadFile(filepath.Join(adapter, "package.json"))
	if err != nil {
		t.Fatal(err)
	}
	var manifest struct {
		Dependencies map[string]string `json:"dependencies"`
	}
	if err := json.Unmarshal(data, &manifest); err != nil {
		t.Fatal(err)
	}
	if pinned := manifest.Dependencies["appium-mac2-driver"]; pinned != appiumMac2DriverVersion {
		t.Fatalf("the adapter pins appium-mac2-driver %q, the agent builds WebDriverAgentMac from %q", pinned, appiumMac2DriverVersion)
	}
	host, err := os.ReadFile(filepath.Join(adapter, "lib", "host.mjs"))
	if err != nil {
		t.Fatal(err)
	}
	built := filepath.Join(DefaultDesktopProvisioningPaths().WebDriverAgentRoot, appiumMac2DriverVersion)
	if !strings.Contains(string(host), `export const WDA_ROOT = "`+built+`";`) {
		t.Fatalf("adapters/macos-appium/lib/host.mjs reads WebDriverAgentMac elsewhere than %s", built)
	}
	if New(nil, nil, "", nil).ProvisioningPaths != DefaultDesktopProvisioningPaths() {
		t.Fatal("the driver provisions elsewhere than macOS's places")
	}
}

// The grants file is one path for every reader and writer: the agent (New's GrantsFile, which it
// writes in provision-desktop and offers from), the adapter (host.mjs's GRANTS_FILE, read in each
// session), the CI VM's provisioning (provision.sh) and the CI jobs that drive the adapter, which check it.
func TestTheGrantsFileIsOnePathForTheAgentTheAdapterTheCIVMsProvisioningAndItsJob(t *testing.T) {
	repository := filepath.Join("..", "..", "..", "..")
	grantsFile := New(nil, nil, "", nil).GrantsFile
	for _, pinned := range []struct{ file, text string }{
		{"adapters/macos-appium/lib/host.mjs", `export const GRANTS_FILE = "` + grantsFile + `";`},
		{"scripts/qa-vm/provision.sh", "grants_file=" + grantsFile + "\n"},
		{"scripts/ci/mac-ui-adapter.sh", `require('` + grantsFile + `')`},
	} {
		data, err := os.ReadFile(filepath.Join(repository, pinned.file))
		if err != nil {
			t.Fatal(err)
		}
		if !strings.Contains(string(data), pinned.text) {
			t.Errorf("%s does not read the grants file at %s (no %q)", pinned.file, grantsFile, pinned.text)
		}
	}
}

// macOSSystemFolders are the folders macOS itself has, where the agent's own folders start.
var macOSSystemFolders = map[string]bool{"/": true, "/var": true, "/var/db": true}

// getAgentPrivateFolders are the folders the agent makes root's alone (0700): its sandboxes' state
// folder and each folder above it it makes too (rootDir's MkdirAll), up to the first of macOS's.
func getAgentPrivateFolders(d *Driver) []string {
	var private []string
	for folder := filepath.Clean(d.StateRoot); !macOSSystemFolders[folder]; folder = filepath.Dir(folder) {
		private = append(private, folder)
	}
	return private
}

// isUnderAny is whether path is one of folders or inside one.
func isUnderAny(path string, folders []string) bool {
	for _, folder := range folders {
		if path == folder || strings.HasPrefix(path, folder+"/") {
			return true
		}
	}
	return false
}

// What the desktop user (or a sandbox user) reads or writes is never under a folder the agent makes
// root's alone: no one but root passes through it. The grants file and the evidence were once under
// /var/db/symphony-agent, and the desktop user's adapter died on its first read and write.
func TestNothingTheDesktopUserReachesIsUnderAFolderTheAgentMakesPrivate(t *testing.T) {
	d := New(nil, nil, "", nil)
	private := getAgentPrivateFolders(d)
	if !reflect.DeepEqual(private, []string{"/var/db/symphony-agent/sandboxes", "/var/db/symphony-agent"}) {
		t.Fatalf("the agent's private folders: %v", private)
	}
	if !isUnderAny("/var/db/symphony-agent/grants.json", private) {
		t.Fatal("the grants file's old path is not seen as private")
	}
	for name, path := range map[string]string{
		"EvidenceRoot": d.EvidenceRoot, "GrantsFile": d.GrantsFile, "WebDriverAgentRoot": d.ProvisioningPaths.WebDriverAgentRoot,
		"MiseShared": d.MiseShared, "AdapterRoot": d.AdapterRoot,
	} {
		if !filepath.IsAbs(path) || isUnderAny(filepath.Clean(path), private) {
			t.Errorf("%s %q is under a folder the agent makes 0700 (%v): the desktop user cannot reach it", name, path, private)
		}
	}
}

// The desktop user's network is loaded again whenever any part of it is not as wanted: its rules
// file, its LaunchDaemon, the anchor's loaded rules, or pf itself.
func TestTheDesktopNetworkIsLoadedAgainOnlyWhenAPartOfItDrifted(t *testing.T) {
	for _, drift := range []struct {
		name   string
		change func(*provisioningFixture)
	}{
		{"rules file edited", func(f *provisioningFixture) {
			_ = os.WriteFile(f.driver.ProvisioningPaths.PfRulesFile, []byte("pass out all\n"), 0o644)
		}},
		{"rules file not readable by all", func(f *provisioningFixture) { _ = os.Chmod(f.driver.ProvisioningPaths.PfRulesFile, 0o600) }},
		{"daemon removed", func(f *provisioningFixture) { _ = os.Remove(f.driver.ProvisioningPaths.PfLaunchDaemon) }},
		{"anchor flushed", func(f *provisioningFixture) { f.set("pf-rules", "") }},
		{"anchor of another user", func(f *provisioningFixture) {
			f.set("pf-rules", "pass out quick on lo0 all no state\nblock return out quick proto tcp all user = 503\nblock return out quick proto udp all user = 503\n")
		}},
		{"anchor without its block", func(f *provisioningFixture) {
			f.set("pf-rules", "pass out quick on lo0 all no state\n")
		}},
		// The rules before this fix: a tcp pass keeping state, which broke every loopback server the
		// desktop user ran.
		{"anchor of the stateful rules", func(f *provisioningFixture) {
			f.set("pf-rules", "pass out quick on lo0 proto tcp all user = 502 flags S/SA keep state\n"+
				"pass out quick on lo0 proto udp all user = 502 keep state\n"+
				"block return out quick proto tcp all user = 502\nblock return out quick proto udp all user = 502\n")
		}},
		{"pf off", func(f *provisioningFixture) { f.set("pf-info", "Status: Disabled for 0 days") }},
		{"desktop user unknown", func(f *provisioningFixture) { f.set("no-user", "") }},
	} {
		t.Run(drift.name, func(t *testing.T) {
			f := newProvisioningFixture(t)
			var progress bytes.Buffer
			if err := f.driver.ensureDesktopNetwork(context.Background(), &progress); err != nil {
				t.Fatal(err)
			}
			progress.Reset()
			if err := f.driver.ensureDesktopNetwork(context.Background(), &progress); err != nil || progress.String() != "skipped: symphony-desktop network (pf), loopback only (in place)\n" {
				t.Fatalf("in place: %v %q", err, progress.String())
			}
			drift.change(f)
			_ = os.Remove(filepath.Join(f.state, "argv"))
			progress.Reset()
			if err := f.driver.ensureDesktopNetwork(context.Background(), &progress); err != nil || progress.String() != "installed: symphony-desktop network (pf), loopback only\n" {
				t.Fatalf("%v %q", err, progress.String())
			}
			if count(f.argv(), "pfctl -a com.apple/symphony.desktop -f "+f.driver.ProvisioningPaths.PfRulesFile) != 1 || count(f.argv(), "pfctl -E") != 1 ||
				!isFileInPlace(f.driver.ProvisioningPaths.PfRulesFile, getDesktopPfRules(DesktopUser), 0o644) ||
				!isFileInPlace(f.driver.ProvisioningPaths.PfLaunchDaemon, f.driver.getDesktopPfLaunchDaemon(), 0o644) {
				t.Fatalf("not loaded again:\n%s", strings.Join(f.argv(), "\n"))
			}
		})
	}
}

func TestAFailedPfQueryFailsTheDesktopNetwork(t *testing.T) {
	f := newProvisioningFixture(t)
	var progress bytes.Buffer
	if err := f.driver.ensureDesktopNetwork(context.Background(), &progress); err != nil {
		t.Fatal(err)
	}
	f.set("fail.pfctl", "-a com.apple/symphony.desktop -s rules")
	if err := f.driver.ensureDesktopNetwork(context.Background(), &progress); err == nil ||
		!strings.Contains(err.Error(), "pfctl -a com.apple/symphony.desktop -s rules exited with status 3; stderr: boom from pfctl") {
		t.Fatalf("%v", err)
	}
}

func TestTheGrantsFileIsLeftAsItIsWhenItHasEveryGrant(t *testing.T) {
	for _, existing := range []struct {
		content string
		skipped bool
	}{
		{`{"accessibility":true,"automation-mode":true,"camera":false,"screen-capture":true}`, true},
		{`{"accessibility":true,"automation-mode":true}`, false},
		{`{"accessibility":true,"automation-mode":true,"screen-capture":false}`, false},
		{`{"accessibility":true,"automation-mode":true,"screen-capture":{"unknown":"SIP"}}`, false},
		{`not json`, false},
		{`null`, false},
	} {
		f := newProvisioningFixture(t)
		_ = os.MkdirAll(filepath.Dir(f.driver.GrantsFile), 0o755)
		_ = os.WriteFile(f.driver.GrantsFile, []byte(existing.content), 0o644)
		var progress bytes.Buffer
		if err := f.driver.writeGrantsFile(context.Background(), &progress); err != nil {
			t.Fatal(err)
		}
		data, _ := os.ReadFile(f.driver.GrantsFile)
		if existing.skipped != strings.HasPrefix(progress.String(), "skipped: ") || existing.skipped != (string(data) == existing.content) {
			t.Fatalf("%s: %q, file %s", existing.content, progress.String(), data)
		}
		replaced := "replacing: " + f.driver.GrantsFile + ", which held no grants ("
		if (existing.content == "not json" || existing.content == "null") != strings.HasPrefix(progress.String(), replaced) {
			t.Fatalf("%s: %q", existing.content, progress.String())
		}
		if !reflect.DeepEqual(f.driver.grants()[:2], []string{"accessibility", "automation-mode"}) || !strings.Contains(string(data), `"screen-capture":true`) {
			t.Fatalf("%s: file %s", existing.content, data)
		}
	}
}
