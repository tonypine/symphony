//go:build !windows

package macuser

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/xml"
	"fmt"
	"go/ast"
	"go/parser"
	"go/token"
	"os"
	"os/exec"
	"path/filepath"
	"slices"
	"strings"
	"testing"

	hostagent "github.com/tonypine/symphony/host_agent"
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
	if !strings.Contains(f.seen(), "sudo -u brewer -H env ") || !strings.Contains(f.seen(), f.driver.Tools.Brew+" install --quiet shellcheck minisign socat xcodegen imagemagick") {
		t.Fatalf("argv\n%s", f.seen())
	}
	for _, tool := range setUpTools {
		_ = os.WriteFile(filepath.Join(programs, setUpProgram(tool)), nil, 0o755)
	}
	before := f.seen()
	if err := f.driver.ensureSetUpTools(context.Background(), &bytes.Buffer{}); err != nil || f.seen() != before {
		t.Fatalf("err = %v, argv\n%s", err, f.seen())
	}
}

// A Python or a Pillow that is not the pinned download's is not installed, nor a Python without Pillow, one of another
// version is replaced, and a second run does nothing.
func TestTheAgentsPythonIsInstalledWholeInItsOwnFolder(t *testing.T) {
	f, _ := newSetUpFixture(t)
	tools := filepath.Join(f.root, "agent-tools")
	f.driver.ProvisioningPaths.AgentToolsFolder = tools
	f.driver.Tools.Tar = "/usr/bin/tar"
	if _, err := os.Stat(f.driver.Tools.Tar); err != nil {
		f.driver.Tools.Tar = "/bin/tar"
	}
	// The stand-in says its versions, and records Pillow's install.
	python := func(folder, versions string) {
		bin := filepath.Join(folder, "python", "bin")
		if err := os.MkdirAll(bin, 0o755); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(filepath.Join(bin, "python3"), []byte("#!/bin/sh\ncase \"$*\" in *' pip '*) echo \"python3 $*\" >> '"+f.state+"/argv'; [ ! -f '"+f.state+"/fail.pip' ]; exit;; esac\necho "+versions+"\n"), 0o755); err != nil {
			t.Fatal(err)
		}
	}
	pinned := agentPythonVersion + " " + agentPillowVersion
	python(tools, agentPythonVersion+" 1.0")
	python(filepath.Join(f.root, "published"), pinned)
	archive := filepath.Join(f.state, "python.tar.gz")
	if said, err := exec.Command(f.driver.Tools.Tar, "-czf", archive, "-C", filepath.Join(f.root, "published"), "python").CombinedOutput(); err != nil {
		t.Fatalf("%s", said)
	}
	f.driver.Tools.Curl = filepath.Join(f.root, "bin", "curl")
	curl := `#!/bin/sh
state="$(dirname "$(dirname "$0")")/s"
echo "curl $*" >> "$state/argv"
while [ "$1" != -o ]; do shift; done
case "$2" in *.whl) echo wheel > "$2" ;; *) cp "$state/python.tar.gz" "$2" ;; esac
`
	if err := os.WriteFile(f.driver.Tools.Curl, []byte(curl), 0o755); err != nil {
		t.Fatal(err)
	}
	content, err := os.ReadFile(archive)
	if err != nil {
		t.Fatal(err)
	}
	digest := fmt.Sprintf("%x", sha256.Sum256(content))
	wheelDigest := fmt.Sprintf("%x", sha256.Sum256([]byte("wheel\n")))
	ensure := func(pythonDigest, pillowDigest string) error {
		return f.driver.ensureAgentPython(context.Background(), pythonDigest, pillowDigest, &bytes.Buffer{})
	}
	installed := func() string {
		said, _ := exec.Command(filepath.Join(tools, "python", "bin", "python3"), "--version").Output()
		return strings.TrimSpace(string(said))
	}

	old := installed()
	if err := ensure(agentPythonDigest, wheelDigest); err == nil || !strings.Contains(err.Error(), "has the SHA-256 "+digest) || installed() != old {
		t.Fatalf("err = %v, installed %s", err, installed())
	}
	if err := ensure(digest, agentPillowDigest); err == nil || !strings.Contains(err.Error(), "has the SHA-256 "+wheelDigest) || installed() != old {
		t.Fatalf("err = %v, installed %s", err, installed())
	}
	f.set("fail.pip", "")
	if err := ensure(digest, wheelDigest); err == nil || installed() != old {
		t.Fatalf("err = %v, installed %s", err, installed())
	}
	if err := os.Remove(filepath.Join(f.state, "fail.pip")); err != nil {
		t.Fatal(err)
	}
	if err := ensure(digest, wheelDigest); err != nil || installed() != pinned || !strings.Contains(f.seen(), agentPythonArchive) || !strings.Contains(f.seen(), agentPillowURL) {
		t.Fatalf("err = %v, installed %s, argv\n%s", err, installed(), f.seen())
	}
	before := f.seen()
	if err := ensure(digest, wheelDigest); err != nil || f.seen() != before {
		t.Fatalf("err = %v: a second run does nothing", err)
	}
	if entries, _ := os.ReadDir(tools); len(entries) != 1 {
		t.Fatalf("left %v", entries)
	}
}

// A run has one Python for its scripts, in one folder, whatever it runs on.
func TestTheAgentsPythonIsTheRunImages(t *testing.T) {
	dockerfile, err := os.ReadFile("../../../../images/run/Dockerfile")
	if err != nil {
		t.Fatal(err)
	}
	for _, fact := range []string{"ARG PYTHON_VERSION=" + agentPythonVersion + "\n", "ARG PYTHON_RELEASE=" + agentPythonRelease + "\n",
		"ARG PILLOW_VERSION=" + agentPillowVersion + "\n", "ARG PILLOW_PYTHON=" + agentPillowPython + "\n", " install -y --no-install-recommends imagemagick;", "-C " + agentToolsFolder + " "} {
		if !strings.Contains(string(dockerfile), fact) {
			t.Errorf("the run image has no %q", fact)
		}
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

// The copy is made by a set-up the image's administrator was logged in for, and has nobody log in at its next boot: tart exec
// answers it all the same, from a job of root's, or the machine never reaches a VM made of it (trial 3, 2026-12-18).
func TestTartExecIsAnsweredFromBootWithNoOneLoggedIn(t *testing.T) {
	f, _ := newSetUpFixture(t)
	paths := f.driver.ProvisioningPaths
	if err := f.driver.ensureGuestAgentAtBoot(context.Background(), &bytes.Buffer{}); err == nil || !strings.Contains(err.Error(), "no tart guest agent at "+paths.GuestAgentProgram) {
		t.Fatalf("err = %v", err)
	}
	if err := os.MkdirAll(filepath.Dir(paths.GuestAgentProgram), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(paths.GuestAgentProgram, nil, 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.MkdirAll(filepath.Dir(paths.GuestAgentSessionJob), 0o755); err != nil {
		t.Fatal(err)
	}
	// The image's own job runs the whole agent, its RPC service among it.
	if err := os.WriteFile(paths.GuestAgentSessionJob, []byte("<string>--run-agent</string>"), 0o644); err != nil {
		t.Fatal(err)
	}
	var progress bytes.Buffer
	for range 2 {
		if err := f.driver.ensureGuestAgentAtBoot(context.Background(), &progress); err != nil {
			t.Fatal(err)
		}
	}
	daemon, _ := os.ReadFile(paths.GuestAgentDaemon)
	session, _ := os.ReadFile(paths.GuestAgentSessionJob)
	if !strings.Contains(string(daemon), "<string>"+paths.GuestAgentProgram+"</string><string>--run-rpc</string>") ||
		!strings.Contains(string(daemon), "<key>RunAtLoad</key><true/>") || strings.Contains(string(daemon), "UserName") {
		t.Fatalf("daemon\n%s", daemon)
	}
	// One RPC service only: two would take the same port, and the session's would fail.
	if !strings.Contains(string(session), "<string>--run-vdagent</string>") || strings.Contains(string(session), "--run-rpc") || strings.Contains(string(session), "--run-agent") {
		t.Fatalf("session job\n%s", session)
	}
	if info, _ := os.Stat(paths.GuestAgentDaemon); info.Mode().Perm() != 0o644 {
		t.Fatalf("mode %v", info.Mode())
	}
	for _, plist := range []string{paths.GuestAgentDaemon, paths.GuestAgentSessionJob} {
		checkPlist(t, plist)
	}
	if !strings.Contains(progress.String(), "tart exec answered from boot") {
		t.Fatalf("progress %q", progress.String())
	}
}

// checkPlist reads the property list at path as XML, and as macOS does where its plutil is.
func checkPlist(t *testing.T, path string) {
	t.Helper()
	text, err := os.ReadFile(path)
	if err != nil {
		t.Fatal(err)
	}
	var plist struct {
		XMLName xml.Name `xml:"plist"`
		Dict    struct {
			Keys []string `xml:"key"`
		} `xml:"dict"`
	}
	if err := xml.Unmarshal(text, &plist); err != nil || !slices.Contains(plist.Dict.Keys, "Label") || !slices.Contains(plist.Dict.Keys, "ProgramArguments") {
		t.Fatalf("%s: keys %v, err = %v\n%s", path, plist.Dict.Keys, err, text)
	}
	const plutil = "/usr/bin/plutil"
	if _, err := os.Stat(plutil); err != nil {
		return
	}
	if said, err := exec.Command(plutil, "-lint", path).CombinedOutput(); err != nil {
		t.Fatalf("%s: %s", path, said)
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

// The copy is what every VM is made of: no secret of it may be in two.
func TestTheSetUpLeavesNoSecretInTheCopy(t *testing.T) {
	f, _ := newSetUpFixture(t)
	f.driver.KcpasswordFile = filepath.Join(f.root, "kcpassword")
	if err := os.WriteFile(f.driver.KcpasswordFile, nil, 0o600); err != nil {
		t.Fatal(err)
	}
	if err := f.driver.forgetDesktopPassword(context.Background(), &bytes.Buffer{}); err != nil {
		t.Fatal(err)
	}
	if _, err := os.Stat(f.driver.KcpasswordFile); !os.IsNotExist(err) {
		t.Fatalf("err = %v: the password is still there", err)
	}
	var names []string
	_ = f.driver.provisionDesktop(context.Background(), &bytes.Buffer{}, func(step provisioningStep) bool {
		if step.own {
			names = append(names, step.name)
		}
		return false
	})
	if strings.Join(names, ", ") != "WebDriverAgentMac signature, input helper, TCC grants, grants file" {
		t.Fatalf("a VM's own steps: %v", names)
	}
}

// setUpPlumbing are the files the set-up's code calls into that run programs or read accounts, and install nothing.
var setUpPlumbing = []string{"macuser.go", "operatoraccess.go", "launchdjobs.go"}

// Every function the set-up reaches is in a file whose source names its version, or a change of it would leave the copies
// of the old one in use.
func TestTheSetUpsSourcesHoldAllItRuns(t *testing.T) {
	packages, err := parser.ParseDir(token.NewFileSet(), ".", func(file os.FileInfo) bool { return !strings.HasSuffix(file.Name(), "_test.go") }, 0)
	if err != nil {
		t.Fatal(err)
	}
	files, bodies := map[string]string{}, map[string]*ast.FuncDecl{}
	for path, file := range packages["macuser"].Files {
		for _, declared := range file.Decls {
			if function, ok := declared.(*ast.FuncDecl); ok {
				files[function.Name.Name], bodies[function.Name.Name] = filepath.Base(path), function
			}
		}
	}
	reached, next := map[string]bool{"SetUpVM": true}, []string{"SetUpVM"}
	for len(next) > 0 {
		name := next[0]
		next = next[1:]
		if slices.Contains(setUpPlumbing, files[name]) {
			continue
		}
		if _, err := hostagent.MacSetUp.ReadFile("internal/sandbox/macuser/" + files[name]); err != nil {
			t.Errorf("%s runs in the set-up and %s is not among its sources", name, files[name])
		}
		ast.Inspect(bodies[name], func(node ast.Node) bool {
			used := ""
			switch node := node.(type) {
			case *ast.SelectorExpr:
				if driver, ok := node.X.(*ast.Ident); ok && driver.Name == "d" {
					used = node.Sel.Name
				}
			case *ast.CallExpr:
				if function, ok := node.Fun.(*ast.Ident); ok {
					used = function.Name
				}
			}
			if bodies[used] != nil && !reached[used] {
				reached[used], next = true, append(next, used)
			}
			return true
		})
	}
	if !reached["ensureWebDriverAgentBuilt"] || !reached["setAutoLogin"] {
		t.Fatal("the set-up's steps were not followed")
	}
}
