//go:build !windows

package macuser

import (
	"bytes"
	"context"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

// fakeSetUpTool stands in for what the set-up runs beside ProvisionDesktop's tools, recorded in the same argv.
const fakeSetUpTool = `#!/bin/sh
state="$(dirname "$(dirname "$0")")/s"
tool=$(basename "$0")
printf '%s %s\n' "$tool" "$*" >> "$state/argv"
if [ -f "$state/fail.$tool" ]; then echo "boom from $tool" >&2; exit 3; fi
case "$tool" in
xip) mkdir -p Xcode.app/Contents/Developer ;;
xcodebuild) echo "xcodebuild in $DEVELOPER_DIR" >> "$state/argv" ;;
stat) echo brewer ;;
openssl)
  while [ $# -gt 0 ]; do case "$1" in -out) touch "$2" ;; -keyout) echo key > "$2" ;; esac; shift; done
  cat > /dev/null ;;
dscl)
  if [ "$2" = -authonly ]; then [ ! -f "$state/random" ]; exit $?; fi
  cat > "$state/dscl-stdin"; [ -f "$state/stuck" ] || touch "$state/random" ;;
esac
exit 0
`

// newSetUpFixture is a VM just cloned from the image, and the machine's images folder.
func newSetUpFixture(t *testing.T) (*provisioningFixture, string) {
	t.Helper()
	f := newProvisioningFixture(t)
	tools := &f.driver.Tools
	for name, field := range map[string]*string{
		"xip": &tools.Xip, "xcodebuild": &tools.Xcodebuild, "stat": &tools.Stat, "sudo": &tools.Sudo, "openssl": &tools.Openssl,
		"security": &tools.Security, "kickstart": &tools.Kickstart, "launchctl": &tools.Launchctl, "dscl": &tools.Dscl, "chmod": &tools.Chmod,
	} {
		*field = filepath.Join(f.root, "bin", name)
		if err := os.WriteFile(*field, []byte(fakeSetUpTool), 0o755); err != nil {
			t.Fatal(err)
		}
	}
	tools.Brew = filepath.Join(f.root, "homebrew", "bin", "brew")
	f.driver.ProvisioningPaths.ApplicationsFolder = filepath.Join(f.root, "Applications")
	f.driver.ProvisioningPaths.TestSigningFolder = filepath.Join(f.root, "symphony", "test-signing")
	images := filepath.Join(f.root, "images")
	for _, folder := range []string{images, f.driver.ProvisioningPaths.ApplicationsFolder, filepath.Dir(tools.Brew)} {
		if err := os.MkdirAll(folder, 0o755); err != nil {
			t.Fatal(err)
		}
	}
	return f, images
}

func (f *provisioningFixture) seen() string { return strings.Join(f.argv(), "\n") }

func TestTheXcodeIsUnpackedWholeOrNotAtAll(t *testing.T) {
	f, images := newSetUpFixture(t)
	ensure := func() error { return f.driver.ensureXcode(context.Background(), "26.6", images, &bytes.Buffer{}) }
	if err := ensure(); err == nil || !strings.Contains(err.Error(), "no Xcode_26.6*.xip in "+images) {
		t.Fatalf("err = %v", err)
	}
	archive := filepath.Join(images, "Xcode_26.6_Apple_silicon.xip")
	if err := os.WriteFile(archive, nil, 0o600); err != nil {
		t.Fatal(err)
	}
	app := filepath.Join(f.driver.ProvisioningPaths.ApplicationsFolder, "Xcode_26.6.app")
	f.set("fail.xcodebuild", "")
	if err := ensure(); err == nil {
		t.Fatal("a licence that is not accepted is no Xcode")
	}
	if entries, _ := os.ReadDir(filepath.Dir(app)); len(entries) != 0 {
		t.Fatalf("left %v", entries)
	}
	if err := os.Remove(filepath.Join(f.state, "fail.xcodebuild")); err != nil {
		t.Fatal(err)
	}
	if err := ensure(); err != nil {
		t.Fatal(err)
	}
	if _, err := os.Stat(filepath.Join(app, "Contents", "Developer")); err != nil {
		t.Fatal(err)
	}
	for _, want := range []string{"xip --expand " + archive, "xcodebuild -license accept", "xcodebuild -runFirstLaunch", "Xcode.app/Contents/Developer"} {
		if !strings.Contains(f.seen(), want) {
			t.Fatalf("missing %q in\n%s", want, f.seen())
		}
	}
	before := f.seen()
	if err := ensure(); err != nil || f.seen() != before {
		t.Fatalf("err = %v: a second run does nothing", err)
	}
}

func TestOnlyTheMissingToolsAreInstalledAsHomebrewsOwner(t *testing.T) {
	f, _ := newSetUpFixture(t)
	programs := filepath.Dir(f.driver.Tools.Brew)
	for _, tool := range []string{"mise", "jq"} {
		if err := os.WriteFile(filepath.Join(programs, tool), nil, 0o755); err != nil {
			t.Fatal(err)
		}
	}
	if err := f.driver.ensureSetUpTools(context.Background(), &bytes.Buffer{}); err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(f.seen(), "sudo -u brewer -H env ") || !strings.Contains(f.seen(), f.driver.Tools.Brew+" install --quiet shellcheck minisign socat xcodegen") {
		t.Fatalf("argv\n%s", f.seen())
	}
	for _, tool := range setUpTools {
		_ = os.WriteFile(filepath.Join(programs, tool), nil, 0o755)
	}
	before := f.seen()
	if err := f.driver.ensureSetUpTools(context.Background(), &bytes.Buffer{}); err != nil || f.seen() != before {
		t.Fatalf("err = %v, argv\n%s", err, f.seen())
	}
}

// Any user of the VM signs with it; the key is in no other file, and a certificate that is not trusted is not there.
func TestTheTestCertificateIsTrustedAndReadable(t *testing.T) {
	f, _ := newSetUpFixture(t)
	folder := f.driver.ProvisioningPaths.TestSigningFolder
	ensure := func() error { return f.driver.ensureTestCertificate(context.Background(), &bytes.Buffer{}) }
	f.set("fail.security", "")
	if err := ensure(); err == nil {
		t.Fatal("not trusted, and no error")
	}
	if entries, _ := os.ReadDir(filepath.Dir(folder)); len(entries) != 0 {
		t.Fatalf("left %v", entries)
	}
	if err := os.Remove(filepath.Join(f.state, "fail.security")); err != nil {
		t.Fatal(err)
	}
	if err := ensure(); err != nil {
		t.Fatal(err)
	}
	var names []string
	entries, _ := os.ReadDir(folder)
	for _, entry := range entries {
		names = append(names, entry.Name())
	}
	if strings.Join(names, " ") != "certificate.pem identity.p12 password" {
		t.Fatalf("files %v", names)
	}
	if !strings.Contains(f.seen(), "security add-trusted-cert -d -r trustRoot -p codeSign -k "+f.driver.ProvisioningPaths.SystemKeychain) {
		t.Fatalf("argv\n%s", f.seen())
	}
	before := f.seen()
	if err := ensure(); err != nil || f.seen() != before {
		t.Fatalf("err = %v: a second run makes no other", err)
	}
}

func TestScreenSharingIsTurnedOffNowAndAtEveryStart(t *testing.T) {
	f, _ := newSetUpFixture(t)
	if err := f.driver.ensureScreenSharingOff(context.Background(), &bytes.Buffer{}); err != nil {
		t.Fatal(err)
	}
	for _, want := range []string{"kickstart -deactivate -configure -access -off", "launchctl disable system/com.apple.screensharing", "launchctl bootout system/com.apple.screensharing"} {
		if !strings.Contains(f.seen(), want) {
			t.Fatalf("missing %q in\n%s", want, f.seen())
		}
	}
	f.set("fail.kickstart", "")
	if f.driver.ensureScreenSharingOff(context.Background(), &bytes.Buffer{}) == nil {
		t.Fatal("screen sharing left on, and no error")
	}
}

func TestTheImagesPasswordIsReplacedByOneNobodyKnows(t *testing.T) {
	f, _ := newSetUpFixture(t)
	var progress bytes.Buffer
	if err := f.driver.ensureAdministratorPassword(context.Background(), &progress); err != nil {
		t.Fatal(err)
	}
	stdin, _ := os.ReadFile(filepath.Join(f.state, "dscl-stdin"))
	fields := strings.Fields(strings.SplitN(string(stdin), "\n", 2)[0])
	if len(fields) != 4 || fields[1] != "/Users/admin" || fields[2] != "admin" || len(fields[3]) != desktopPasswordLength {
		t.Fatalf("stdin %q", stdin)
	}
	if strings.Contains(f.seen(), fields[3]) || strings.Contains(progress.String(), fields[3]) {
		t.Fatal("the password is said somewhere")
	}
	if err := f.driver.ensureAdministratorPassword(context.Background(), &progress); err != nil || !strings.Contains(progress.String(), "skipped") {
		t.Fatalf("err = %v, %s", err, progress.String())
	}

	stuck, _ := newSetUpFixture(t)
	stuck.set("stuck", "")
	if err := stuck.driver.ensureAdministratorPassword(context.Background(), &progress); err == nil || !strings.Contains(err.Error(), "still opens") {
		t.Fatalf("err = %v", err)
	}
}

// The Xcode comes first: what is missing is said before half an hour of the rest.
func TestTheSetUpNamesTheStepThatFails(t *testing.T) {
	f, images := newSetUpFixture(t)
	err := f.driver.SetUpVM(context.Background(), "26.6", images, &bytes.Buffer{})
	if err == nil || !strings.HasPrefix(err.Error(), "Xcode 26.6: ") || f.seen() != "" {
		t.Fatalf("err = %v, argv %q", err, f.seen())
	}
}
