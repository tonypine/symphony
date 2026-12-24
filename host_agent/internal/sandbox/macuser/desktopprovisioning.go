//go:build !windows

package macuser

import (
	"bytes"
	"context"
	"crypto/rand"
	"crypto/sha256"
	_ "embed"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"image"
	"image/color"
	"image/draw"
	"image/png"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"slices"
	"strconv"
	"strings"

	"github.com/tonypine/symphony/host_agent/internal/beneath"
)

// ProvisionDesktop gives a macOS host VM, once, at its provisioning (`symphony-agent
// provision-desktop`, run as root by the enrolment script right after `desktop-user`), what the
// desktop sessions of the macOS UI adapter (adapters/macos-appium) and the desktop jobs need beyond
// the desktop user. It is scripts/qa-vm/provision.sh's `--appium-mac2` part and its desktop network,
// in the agent, so a recreated host VM has them with no one running a script:
//
//   - the display at the size the VM was made with (tart's, 2560x1440): the image carries a saved
//     1024x768 (DisplaySettingsFile), which macOS keeps in place of the VM's. Without it the next
//     restart, the provisioning's own, takes the VM's;
//   - developer mode (DevToolsSecurity), already on in the image, checked;
//   - Node 22 in mise's shared installs (MiseShared), world-readable, where the agent finds the
//     adapter's Node (nodeBin);
//   - Automation Mode without authentication (automationmodetool), which XCTest runners need to
//     drive the desktop with no one there to type a password;
//   - WebDriverAgentMac built once, from the Mac2 driver the adapter pins
//     (appiumMac2DriverVersion), at <WebDriverAgentRoot>/<version>, root's and world-readable;
//   - the VM's own code-signing certificate (webDriverAgentCertificateName, self-signed, in the System
//     keychain) and WebDriverAgentMac signed with it, so its designated requirement names the
//     certificate, not one build;
//   - the input helper of a Watch window's "Control it yourself" (input.swift, InputHelperApp), built
//     and signed with that certificate;
//   - the Accessibility and Screen Recording grants in the system TCC database (SIP is off on these
//     VMs, so root writes it) for the runner, the input helper and Xcode Helper where Xcode has one,
//     each pinned to the app's own designated requirement;
//   - the desktop user's approval of screenshots over SSH (`symphony host screenshot`), so none raises a
//     prompt over the desktop;
//   - a plain dark grey wallpaper, so a picture of the screen holds the app and nothing else;
//   - no private network counted as a local one, so a program that connects to one raises no "find devices on local
//     networks" prompt over the desktop (macOS reads it at its start);
//   - the desktop user's pf anchor, which lets its TCP and UDP out only on the loopback (the egress
//     proxy's), loaded now and by a LaunchDaemon at every boot;
//   - last, GrantsFile with the grants given, which the agent offers as capabilities (grants).
//
// Each step is skipped when it is done already, and says on progress what it did or skipped. The
// first step that fails ends it: its error names the step, the command, its exit status and the
// tail of what the command said.
func (d *Driver) ProvisionDesktop(ctx context.Context, progress io.Writer) error {
	return d.provisionDesktop(ctx, progress, func(provisioningStep) bool { return true })
}

// ProvisionOwnDesktop is ProvisionDesktop in a VM made of a copy (SetUpVM), and the certificate its tests sign with:
// what each VM has of its own is made here.
func (d *Driver) ProvisionOwnDesktop(ctx context.Context, progress io.Writer) error {
	if err := d.ProvisionDesktop(ctx, progress); err != nil {
		return err
	}
	return runSteps(ctx, []provisioningStep{{name: "test certificate", run: d.ensureTestCertificate}}, progress)
}

func (d *Driver) provisionDesktop(ctx context.Context, progress io.Writer, wanted func(provisioningStep) bool) error {
	steps := slices.DeleteFunc([]provisioningStep{
		{"display size", d.ensureDisplaySize, false},
		{"developer mode", d.ensureDeveloperMode, false},
		{"Node " + provisionedNodeMajor, d.ensureSharedNode, false},
		{"Automation Mode", d.ensureAutomationMode, false},
		{"WebDriverAgentMac " + appiumMac2DriverVersion, d.ensureWebDriverAgentBuilt, false},
		{"WebDriverAgentMac signature", d.ensureWebDriverAgentSigned, true},
		// Signed with the same certificate, so its Accessibility grant names it.
		{"input helper", d.ensureInputHelper, true},
		// They name the certificate that signed it.
		{"TCC grants", d.ensureTCCGrants, true},
		{"screenshots over SSH", d.ensureScreenshotsOverSSH, false},
		{"wallpaper", d.ensureWallpaper, false},
		{"local networks", d.ensureNoLocalNetworkPrompt, false},
		{"desktop network (pf)", d.ensureDesktopNetwork, false},
		// Last: the grants it records are offered only once everything else is in place.
		{"grants file", d.writeGrantsFile, true},
	}, func(step provisioningStep) bool { return !wanted(step) })
	if err := runSteps(ctx, steps, progress); err != nil {
		return fmt.Errorf("provisioning the desktop: %w", err)
	}
	return nil
}

// provisioningStep is one step of a provisioning, skipped by itself when it is done already.
type provisioningStep struct {
	name string
	run  func(context.Context, io.Writer) error
	// own: it makes a secret of the VM, or needs one, so a copy that other VMs are made of goes without it.
	own bool
}

// runSteps runs each step in turn; the first that fails ends it, named.
func runSteps(ctx context.Context, steps []provisioningStep, progress io.Writer) error {
	for _, step := range steps {
		if err := step.run(ctx, progress); err != nil {
			return fmt.Errorf("%s: %w", step.name, err)
		}
	}
	return nil
}

// appiumMac2DriverVersion is the appium-mac2-driver adapters/macos-appium/package.json pins: the
// WebDriverAgentMac built here is its, and adapters/macos-appium/lib/host.mjs reads it from
// <WebDriverAgentRoot>/<this version>.
const appiumMac2DriverVersion = "5.3.0"

// provisionedNodeMajor is the Node release line the adapter's host gets in mise's shared installs.
const provisionedNodeMajor = "22"

// webDriverAgentCertificateName is the common name of the VM's own code-signing certificate.
const webDriverAgentCertificateName = "Symphony WebDriverAgent signing"

// DesktopProvisioningPaths are the places ProvisionDesktop writes and reads besides the driver's own.
type DesktopProvisioningPaths struct {
	// WebDriverAgentRoot holds a WebDriverAgentMac build per Mac2 driver version.
	WebDriverAgentRoot string
	// SystemKeychain holds the code-signing certificate.
	SystemKeychain string
	// TCCDatabase is the system TCC database.
	TCCDatabase string
	// PfRulesFile is the desktop user's pf anchor's rules, and PfLaunchDaemon the job that loads
	// them at boot.
	PfRulesFile    string
	PfLaunchDaemon string
	// SymphonyFolder holds the agent, the wallpaper's image and what `symphony host` looks for.
	SymphonyFolder string
	// DisplaySettingsFile is where macOS saves the size of each display it has shown.
	DisplaySettingsFile string
	// ApplicationsFolder holds the Xcodes, TestSigningFolder the VM's test certificate (vmsetup.go).
	ApplicationsFolder string
	TestSigningFolder  string
	// AgentToolsFolder holds the agent's own Python (vmsetup.go, ensureAgentPython).
	AgentToolsFolder string
	// GuestAgentProgram is the image's tart guest agent, which answers `tart exec`. GuestAgentDaemon is the job that
	// runs its RPC service as root from boot, and GuestAgentSessionJob the image's job that runs it in a user's session
	// (vmsetup.go, ensureGuestAgentAtBoot).
	GuestAgentProgram    string
	GuestAgentDaemon     string
	GuestAgentSessionJob string
}

// DefaultDesktopProvisioningPaths are macOS's places, the ones adapters/macos-appium reads.
func DefaultDesktopProvisioningPaths() DesktopProvisioningPaths {
	return DesktopProvisioningPaths{
		WebDriverAgentRoot:   "/opt/symphony/wda-mac",
		SystemKeychain:       "/Library/Keychains/System.keychain",
		TCCDatabase:          "/Library/Application Support/com.apple.TCC/TCC.db",
		SymphonyFolder:       "/opt/symphony",
		PfRulesFile:          "/etc/pf.anchors/symphony.desktop",
		PfLaunchDaemon:       "/Library/LaunchDaemons/com.symphony.desktop-pf.plist",
		DisplaySettingsFile:  "/Library/Preferences/com.apple.windowserver.displays.plist",
		ApplicationsFolder:   "/Applications",
		TestSigningFolder:    "/opt/symphony/test-signing",
		AgentToolsFolder:     agentToolsFolder,
		GuestAgentProgram:    "/opt/homebrew/bin/tart-guest-agent",
		GuestAgentDaemon:     "/Library/LaunchDaemons/com.symphony.tart-guest-rpc.plist",
		GuestAgentSessionJob: "/Library/LaunchAgents/org.cirruslabs.tart-guest-agent.plist",
	}
}

// desktopPfAnchor is the desktop user's pf anchor: the system's pf.conf evaluates com.apple/*.
const desktopPfAnchor = "com.apple/symphony.desktop"

// commandOutputTailSize is how much of a failed command's stderr (and of its stdout) its error
// keeps: the end, where a tool says why it stopped.
const commandOutputTailSize = 1500

// stepCommand is one command a provisioning step runs.
type stepCommand struct {
	tool  string
	args  []string
	env   []string
	dir   string
	stdin string
}

// stepCommandError is a provisioning command that failed: the command, its exit status (-1 when it
// did not start) and the tail of its stderr and stdout.
type stepCommandError struct {
	command    string
	exitStatus int
	stderr     string
	stdout     string
	err        error
}

func (e *stepCommandError) Error() string {
	message := fmt.Sprintf("%s exited with status %d", e.command, e.exitStatus)
	if e.exitStatus < 0 {
		message = fmt.Sprintf("%s did not run: %v", e.command, e.err)
	}
	if e.stderr != "" {
		message += "; stderr: " + e.stderr
	}
	if e.stdout != "" {
		message += "; stdout: " + e.stdout
	}
	if e.stderr == "" && e.stdout == "" && e.exitStatus >= 0 {
		message += "; it said nothing"
	}
	return message
}

func (e *stepCommandError) Unwrap() error { return e.err }

// getCommandLine is the command line as an error shows it.
func (c stepCommand) getCommandLine() string {
	return strings.Join(append([]string{c.tool}, c.args...), " ")
}

// runStepCommand runs command and answers its stdout; one that fails answers a stepCommandError.
func runStepCommand(ctx context.Context, command stepCommand) ([]byte, error) {
	process := exec.CommandContext(ctx, command.tool, command.args...)
	if command.env != nil {
		process.Env = append(os.Environ(), command.env...)
	}
	process.Dir = command.dir
	if command.stdin != "" {
		process.Stdin = strings.NewReader(command.stdin)
	}
	var stdout, stderr bytes.Buffer
	process.Stdout, process.Stderr = &stdout, &stderr
	if err := process.Run(); err != nil {
		return stdout.Bytes(), &stepCommandError{
			command:    command.getCommandLine(),
			exitStatus: exitCode(err),
			stderr:     getTail(stderr.String(), commandOutputTailSize),
			stdout:     getTail(stdout.String(), commandOutputTailSize),
			err:        err,
		}
	}
	return stdout.Bytes(), nil
}

// runStepCommandForCombinedOutput runs command for what it says on stdout and stderr together, whatever its
// exit status: a tool that answers a state there (automationmodetool, codesign -d).
func runStepCommandForCombinedOutput(ctx context.Context, command stepCommand) (string, error) {
	process := exec.CommandContext(ctx, command.tool, command.args...)
	output, err := process.CombinedOutput()
	var exit *exec.ExitError
	if err != nil && !errors.As(err, &exit) {
		return "", &stepCommandError{command: command.getCommandLine(), exitStatus: -1, err: err}
	}
	return string(output), nil
}

func getTail(text string, size int) string {
	text = strings.TrimSpace(text)
	if len(text) > size {
		return "..." + text[len(text)-size:]
	}
	return text
}

func printInstalled(progress io.Writer, what string) { fmt.Fprintf(progress, "installed: %s\n", what) }

func printSkipped(progress io.Writer, what, why string) {
	fmt.Fprintf(progress, "skipped: %s (%s)\n", what, why)
}

// ensureDisplaySize removes the display size the image saved: macOS then shows the display at the
// VM's own from the next restart. A desktop user the agent did not make is at a machine whose display
// is its owner's: it is left.
func (d *Driver) ensureDisplaySize(_ context.Context, progress io.Writer) error {
	const what = "display at the VM's own size"
	if d.existingDesktopUser {
		printSkipped(progress, what, "the machine's own setting")
		return nil
	}
	err := os.Remove(d.ProvisioningPaths.DisplaySettingsFile)
	if os.IsNotExist(err) {
		printSkipped(progress, what, "no size saved")
		return nil
	}
	if err != nil {
		return err
	}
	printInstalled(progress, what)
	return nil
}

func (d *Driver) ensureDeveloperMode(ctx context.Context, progress io.Writer) error {
	status, err := runStepCommandForCombinedOutput(ctx, stepCommand{tool: d.Tools.DevToolsSecurity, args: []string{"-status"}})
	if err != nil {
		return err
	}
	// "Developer mode is currently enabled." or "... disabled.": "enabled" alone matches both.
	if strings.Contains(status, "currently enabled") {
		printSkipped(progress, "developer mode", "on")
		return nil
	}
	if _, err := runStepCommand(ctx, stepCommand{tool: d.Tools.DevToolsSecurity, args: []string{"-enable"}}); err != nil {
		return err
	}
	printInstalled(progress, "developer mode")
	return nil
}

// findSharedNodeBin is the bin folder of the newest Node of provisionedNodeMajor in mise's shared
// installs, "" when there is none.
func (d *Driver) findSharedNodeBin() string {
	found, _ := filepath.Glob(filepath.Join(d.MiseShared, "installs", "node", provisionedNodeMajor+".*", "bin", "node"))
	newest, newestVersion := "", ""
	for _, node := range found {
		version := filepath.Base(filepath.Dir(filepath.Dir(node)))
		if newest == "" || isNewerVersion(version, newestVersion) {
			newest, newestVersion = filepath.Dir(node), version
		}
	}
	return newest
}

// isNewerVersion says whether the dotted version a is after b, part by part as numbers.
func isNewerVersion(a, b string) bool {
	aParts, bParts := strings.Split(a, "."), strings.Split(b, ".")
	for i := 0; i < len(aParts) && i < len(bParts); i++ {
		var aNumber, bNumber int
		fmt.Sscan(aParts[i], &aNumber)
		fmt.Sscan(bParts[i], &bNumber)
		if aNumber != bNumber {
			return aNumber > bNumber
		}
	}
	return len(aParts) > len(bParts)
}

func (d *Driver) ensureSharedNode(ctx context.Context, progress io.Writer) error {
	what := "Node " + provisionedNodeMajor + " (mise shared)"
	if d.findSharedNodeBin() != "" {
		printSkipped(progress, what, "present")
		return nil
	}
	install := stepCommand{
		tool: d.Tools.Mise,
		args: []string{"install", "node@" + provisionedNodeMajor},
		env:  []string{"MISE_DATA_DIR=" + d.MiseShared, "MISE_CACHE_DIR=" + filepath.Join(d.MiseShared, "cache")},
	}
	if _, err := runStepCommand(ctx, install); err != nil {
		return err
	}
	if _, err := runStepCommand(ctx, stepCommand{tool: d.Tools.Chmod, args: []string{"-R", "go+rX", d.MiseShared}}); err != nil {
		return err
	}
	if d.findSharedNodeBin() == "" {
		return fmt.Errorf("mise installed no Node %s in %s", provisionedNodeMajor, filepath.Join(d.MiseShared, "installs", "node"))
	}
	printInstalled(progress, what)
	return nil
}

// isAutomationModeWithoutAuthentication says whether automationmodetool's answer says Automation Mode needs no
// password: it is on, or it needs no authentication to turn on. Some releases print the state in
// capitals, so the match ignores case.
var isAutomationModeWithoutAuthentication = regexp.MustCompile(`(?i)automation mode is enabled|does not require user authentication`).MatchString

func (d *Driver) ensureAutomationMode(ctx context.Context, progress io.Writer) error {
	query := stepCommand{tool: d.Tools.Automationmodetool}
	answer, err := runStepCommandForCombinedOutput(ctx, query)
	if err != nil {
		return err
	}
	if isAutomationModeWithoutAuthentication(answer) {
		printSkipped(progress, "Automation Mode without authentication", "on")
		return nil
	}
	enable := stepCommand{tool: d.Tools.Automationmodetool, args: []string{"enable-automationmode-without-authentication"}}
	if _, err := runStepCommand(ctx, enable); err != nil {
		return err
	}
	if answer, err = runStepCommandForCombinedOutput(ctx, query); err != nil {
		return err
	}
	if !isAutomationModeWithoutAuthentication(answer) {
		return fmt.Errorf("%s still asks for authentication after %s: %s", query.getCommandLine(), enable.getCommandLine(), getTail(answer, commandOutputTailSize))
	}
	printInstalled(progress, "Automation Mode without authentication")
	return nil
}

// getWebDriverAgentBuildFolder is the folder WebDriverAgentMac is built in (xcodebuild's derived data).
func (d *Driver) getWebDriverAgentBuildFolder() string {
	return filepath.Join(d.ProvisioningPaths.WebDriverAgentRoot, appiumMac2DriverVersion)
}

// getWebDriverAgentRunnerApp is the built runner app, the one the grants name.
func (d *Driver) getWebDriverAgentRunnerApp() string {
	return filepath.Join(d.getWebDriverAgentBuildFolder(), "Build", "Products", "Debug", "WebDriverAgentRunner-Runner.app")
}

// isWebDriverAgentBuilt: the runner and the test run file the adapter starts it from are there.
func (d *Driver) isWebDriverAgentBuilt() bool {
	if info, err := os.Stat(d.getWebDriverAgentRunnerApp()); err != nil || !info.IsDir() {
		return false
	}
	testRuns, _ := filepath.Glob(filepath.Join(d.getWebDriverAgentBuildFolder(), "Build", "Products", "*.xctestrun"))
	return len(testRuns) > 0
}

func (d *Driver) ensureWebDriverAgentBuilt(ctx context.Context, progress io.Writer) error {
	build := d.getWebDriverAgentBuildFolder()
	what := "WebDriverAgentMac " + appiumMac2DriverVersion
	if d.isWebDriverAgentBuilt() {
		printSkipped(progress, what, "built at "+build)
		return nil
	}
	nodeBin := d.findSharedNodeBin()
	if nodeBin == "" {
		return fmt.Errorf("no Node %s in %s to fetch appium-mac2-driver with", provisionedNodeMajor, d.MiseShared)
	}
	work, err := os.MkdirTemp("", "wda-mac")
	if err != nil {
		return err
	}
	defer os.RemoveAll(work)
	driverPackage := "appium-mac2-driver@" + appiumMac2DriverVersion
	pack := stepCommand{
		tool: filepath.Join(nodeBin, "npm"),
		args: []string{"pack", "--silent", driverPackage},
		// npm's cache is the work folder's: root's files never land in another user's home.
		env: []string{"PATH=" + nodeBin + ":/usr/bin:/bin:/usr/sbin:/sbin", "npm_config_cache=" + filepath.Join(work, "npm-cache")},
		dir: work,
	}
	commands := []stepCommand{
		pack,
		{tool: d.Tools.Tar, args: []string{"-xzf", filepath.Join(work, "appium-mac2-driver-"+appiumMac2DriverVersion+".tgz"), "-C", work}},
		// Built ad hoc, then signed with the VM's certificate (ensureWebDriverAgentSigned).
		{tool: d.Tools.Xcodebuild, args: []string{
			"build-for-testing", "-quiet",
			"-project", filepath.Join(work, "package", "WebDriverAgentMac", "WebDriverAgentMac.xcodeproj"),
			"-scheme", "WebDriverAgentRunner", "-destination", "platform=macOS", "-derivedDataPath", build,
			"CODE_SIGN_IDENTITY=-", "CODE_SIGN_STYLE=Manual", "DEVELOPMENT_TEAM=", "COMPILER_INDEX_STORE_ENABLE=NO",
		}},
	}
	if err := os.MkdirAll(build, 0o755); err != nil {
		return err
	}
	for _, command := range commands {
		if _, err := runStepCommand(ctx, command); err != nil {
			return err
		}
	}
	// The build's scratch, which the runner does not need.
	for _, scratch := range []string{filepath.Join(build, "Build", "Intermediates.noindex"), filepath.Join(build, "Index.noindex")} {
		if err := os.RemoveAll(scratch); err != nil {
			return err
		}
	}
	for _, command := range []stepCommand{
		{tool: d.Tools.Chown, args: []string{"-R", "root:wheel", build}},
		{tool: d.Tools.Chmod, args: []string{"-R", "go+rX", build}},
	} {
		if _, err := runStepCommand(ctx, command); err != nil {
			return err
		}
	}
	if !d.isWebDriverAgentBuilt() {
		return fmt.Errorf("xcodebuild left no WebDriverAgentRunner-Runner.app and .xctestrun under %s", filepath.Join(build, "Build", "Products"))
	}
	printInstalled(progress, what+" at "+build)
	return nil
}

func (d *Driver) ensureWebDriverAgentSigned(ctx context.Context, progress io.Writer) error {
	runner := d.getWebDriverAgentRunnerApp()
	signature, err := runStepCommandForCombinedOutput(ctx, stepCommand{tool: d.Tools.Codesign, args: []string{"-dvv", runner}})
	if err != nil {
		return err
	}
	if strings.Contains(signature, "Authority="+webDriverAgentCertificateName) {
		printSkipped(progress, "WebDriverAgentMac signature", webDriverAgentCertificateName)
		return nil
	}
	identity, err := d.ensureSigningIdentity(ctx, progress)
	if err != nil {
		return err
	}
	// Signed by the certificate's hash: a self-signed certificate is not trusted, which signing allows.
	sign := stepCommand{tool: d.Tools.Codesign, args: []string{
		"--force", "--deep", "--sign", identity, "--keychain", d.ProvisioningPaths.SystemKeychain,
		"--preserve-metadata=identifier,entitlements", runner,
	}}
	if _, err := runStepCommand(ctx, sign); err != nil {
		return err
	}
	printInstalled(progress, "WebDriverAgentMac signed with \""+webDriverAgentCertificateName+"\"")
	return nil
}

// inputScript is the input helper's source (input.swift), built once at the VM's setup (ensureInputHelper).
//
//go:embed input.swift
var inputScript string

// inputHelperName is the input helper's app in the Symphony folder, built at the VM's setup: an app, so the
// Accessibility grant names it by its bundle and its signature (getTCCClientAndRequirement).
const inputHelperName = "SymphonyInput.app"

// inputHelperBundleID is the input helper's bundle identifier.
const inputHelperBundleID = "dev.symphony.input"

func (d *Driver) inputHelperApp() string {
	return filepath.Join(d.ProvisioningPaths.SymphonyFolder, inputHelperName)
}

// ensureInputHelper builds the input helper (input.swift) into an app in the Symphony folder, root's and
// readable by all, and signs it with the VM's own certificate; a helper built from this source and signed so is
// kept. Its source's SHA-256 in the bundle says which source it was built from.
func (d *Driver) ensureInputHelper(ctx context.Context, progress io.Writer) error {
	app := d.inputHelperApp()
	sum := sha256.Sum256([]byte(inputScript))
	built := hex.EncodeToString(sum[:])
	stamp := filepath.Join(app, "Contents", "Resources", "source-sha256")
	if was, err := os.ReadFile(stamp); err == nil && strings.TrimSpace(string(was)) == built {
		signature, err := runStepCommandForCombinedOutput(ctx, stepCommand{tool: d.Tools.Codesign, args: []string{"-dvv", app}})
		if err == nil && strings.Contains(signature, "Authority="+webDriverAgentCertificateName) {
			printSkipped(progress, "input helper", "built and signed")
			return nil
		}
	}
	identity, err := d.ensureSigningIdentity(ctx, progress)
	if err != nil {
		return err
	}
	// Built beside where it goes, so it moves there whole.
	if err := os.MkdirAll(d.ProvisioningPaths.SymphonyFolder, 0o755); err != nil {
		return err
	}
	work, err := os.MkdirTemp(d.ProvisioningPaths.SymphonyFolder, ".input-helper")
	if err != nil {
		return err
	}
	defer os.RemoveAll(work)
	source := filepath.Join(work, "input.swift")
	if err := os.WriteFile(source, []byte(inputScript), 0o644); err != nil {
		return err
	}
	building := filepath.Join(work, inputHelperName)
	program := filepath.Join(building, "Contents", "MacOS", "SymphonyInput")
	if err := os.MkdirAll(filepath.Dir(program), 0o755); err != nil {
		return err
	}
	if err := os.MkdirAll(filepath.Join(building, "Contents", "Resources"), 0o755); err != nil {
		return err
	}
	swiftc := filepath.Join(filepath.Dir(d.Tools.Swift), "swiftc")
	if _, err := runStepCommand(ctx, stepCommand{tool: swiftc, args: []string{"-O", "-o", program, source}}); err != nil {
		return err
	}
	info := `<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>` + inputHelperBundleID + `</string>
<key>CFBundleName</key><string>SymphonyInput</string>
<key>CFBundleExecutable</key><string>SymphonyInput</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>LSUIElement</key><true/>
</dict></plist>
`
	if err := os.WriteFile(filepath.Join(building, "Contents", "Info.plist"), []byte(info), 0o644); err != nil {
		return err
	}
	if err := os.WriteFile(filepath.Join(building, "Contents", "Resources", "source-sha256"), []byte(built+"\n"), 0o644); err != nil {
		return err
	}
	sign := stepCommand{tool: d.Tools.Codesign, args: []string{"--force", "--sign", identity, "--keychain", d.ProvisioningPaths.SystemKeychain, building}}
	if _, err := runStepCommand(ctx, sign); err != nil {
		return err
	}
	if err := os.RemoveAll(app); err != nil {
		return err
	}
	if err := os.MkdirAll(filepath.Dir(app), 0o755); err != nil {
		return err
	}
	if err := os.Rename(building, app); err != nil {
		return err
	}
	printInstalled(progress, "input helper, signed with \""+webDriverAgentCertificateName+"\"")
	return nil
}

// findSigningIdentity is the SHA-1 of the VM's own code-signing identity, "" when there is none.
func (d *Driver) findSigningIdentity(ctx context.Context) (string, error) {
	output, err := runStepCommand(ctx, stepCommand{tool: d.Tools.Security, args: []string{"find-identity", "-p", "codesigning", d.ProvisioningPaths.SystemKeychain}})
	if err != nil {
		return "", err
	}
	quotedName := `"` + webDriverAgentCertificateName + `"`
	for _, line := range strings.Split(string(output), "\n") {
		if fields := strings.Fields(line); strings.Contains(line, quotedName) && len(fields) >= 2 {
			return fields[1], nil
		}
	}
	return "", nil
}

// ensureSigningIdentity makes the VM's own code-signing certificate, self-signed, in the System
// keychain when it has none, and answers its SHA-1.
func (d *Driver) ensureSigningIdentity(ctx context.Context, progress io.Writer) (string, error) {
	identity, err := d.findSigningIdentity(ctx)
	if err != nil || identity != "" {
		return identity, err
	}
	work, err := os.MkdirTemp("", "wda-signing")
	if err != nil {
		return "", err
	}
	defer os.RemoveAll(work)
	password, err := d.makeSigningIdentity(ctx, work, webDriverAgentCertificateName)
	if err != nil {
		return "", err
	}
	// The password is on no command line, where ps would show it: security reads the import command, in its interactive
	// mode (-i), on its standard input.
	if _, err := runStepCommand(ctx, stepCommand{tool: d.Tools.Security, args: []string{"-i"},
		stdin: fmt.Sprintf("import %q -k %q -P %q -T %q\n", filepath.Join(work, identityFile), d.ProvisioningPaths.SystemKeychain, password, d.Tools.Codesign)}); err != nil {
		return "", err
	}
	if identity, err = d.findSigningIdentity(ctx); err != nil {
		return "", err
	}
	if identity == "" {
		return "", fmt.Errorf("the code-signing certificate %q is not in %s after its import", webDriverAgentCertificateName, d.ProvisioningPaths.SystemKeychain)
	}
	printInstalled(progress, "code-signing certificate \""+webDriverAgentCertificateName+"\" in the System keychain")
	return identity, nil
}

// The files makeSigningIdentity leaves in its folder: the certificate, and it with its key.
const (
	certificateFile = "certificate.pem"
	identityFile    = "identity.p12"
)

// makeSigningIdentity makes a self-signed code-signing certificate called name in folder, and answers the password of
// its identityFile, made here and never printed nor on a command line.
func (d *Driver) makeSigningIdentity(ctx context.Context, folder, name string) (string, error) {
	config := "[req]\ndistinguished_name = name\nprompt = no\nx509_extensions = extensions\n" +
		"[name]\nCN = " + name + "\n" +
		"[extensions]\nbasicConstraints = critical, CA:false\nkeyUsage = critical, digitalSignature\nextendedKeyUsage = critical, codeSigning\n"
	if err := os.WriteFile(filepath.Join(folder, "certificate.cnf"), []byte(config), 0o600); err != nil {
		return "", err
	}
	random := make([]byte, 24)
	if _, err := rand.Read(random); err != nil {
		return "", err
	}
	password := hex.EncodeToString(random)
	key, certificate := filepath.Join(folder, "key.pem"), filepath.Join(folder, certificateFile)
	for _, command := range []stepCommand{
		{tool: d.Tools.Openssl, args: []string{"req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "3650",
			"-config", filepath.Join(folder, "certificate.cnf"), "-keyout", key, "-out", certificate}},
		{tool: d.Tools.Openssl, args: []string{"pkcs12", "-export", "-inkey", key, "-in", certificate, "-name", name,
			"-out", filepath.Join(folder, identityFile), "-passout", "stdin"}, stdin: password + "\n"},
	} {
		if _, err := runStepCommand(ctx, command); err != nil {
			return "", err
		}
	}
	return password, nil
}

// tccServices are the grants given in the TCC database, by grants file key.
var tccServices = []struct{ grant, service string }{
	{"accessibility", "kTCCServiceAccessibility"},
	{"screen-capture", "kTCCServiceScreenCapture"},
}

// getGrantedApps are the apps the TCC grants name: the runner, and Xcode Helper where Xcode has one
// (Xcode 27 has none: the runner's own grant is the one that counts there).
func (d *Driver) getGrantedApps(ctx context.Context) ([]string, error) {
	apps := []string{d.getWebDriverAgentRunnerApp()}
	if info, err := os.Stat(d.inputHelperApp()); err == nil && info.IsDir() {
		apps = append(apps, d.inputHelperApp())
	}
	developerDir, err := runStepCommand(ctx, stepCommand{tool: d.Tools.XcodeSelect, args: []string{"-p"}})
	if err != nil {
		return nil, err
	}
	helper := filepath.Join(strings.TrimSpace(string(developerDir)), "..", "Applications", "Xcode Helper.app")
	if info, err := os.Stat(helper); err == nil && info.IsDir() {
		apps = append(apps, filepath.Clean(helper))
	}
	return apps, nil
}

func (d *Driver) ensureTCCGrants(ctx context.Context, progress io.Writer) error {
	apps, err := d.getGrantedApps(ctx)
	if err != nil {
		return err
	}
	for _, app := range apps {
		client, csreqHex, err := d.getTCCClientAndRequirement(ctx, app)
		if err != nil {
			return err
		}
		for _, tcc := range tccServices {
			if err := d.ensureTCCGrant(ctx, progress, tcc.service, client, csreqHex); err != nil {
				return err
			}
		}
	}
	return nil
}

// getTCCClientAndRequirement is app's bundle identifier and its designated requirement compiled
// (csreq), as hex: what a TCC grant pinned to the app holds.
func (d *Driver) getTCCClientAndRequirement(ctx context.Context, app string) (string, string, error) {
	bundleID, err := runStepCommand(ctx, stepCommand{tool: d.Tools.Defaults, args: []string{"read", filepath.Join(app, "Contents", "Info"), "CFBundleIdentifier"}})
	if err != nil {
		return "", "", err
	}
	client := strings.TrimSpace(string(bundleID))
	readRequirement := stepCommand{tool: d.Tools.Codesign, args: []string{"-d", "-r-", app}}
	signature, err := runStepCommandForCombinedOutput(ctx, readRequirement)
	if err != nil {
		return "", "", err
	}
	var requirement string
	for _, line := range strings.Split(signature, "\n") {
		if found, ok := strings.CutPrefix(line, "designated => "); ok {
			requirement = strings.TrimSpace(found)
		}
	}
	if requirement == "" {
		return "", "", fmt.Errorf("%s names no designated requirement: %s", readRequirement.getCommandLine(), getTail(signature, commandOutputTailSize))
	}
	compiled, err := os.CreateTemp("", "csreq")
	if err != nil {
		return "", "", err
	}
	compiled.Close()
	defer os.Remove(compiled.Name())
	if _, err := runStepCommand(ctx, stepCommand{tool: d.Tools.Csreq, args: []string{"-r-", "-b", compiled.Name()}, stdin: requirement + "\n"}); err != nil {
		return "", "", err
	}
	data, err := os.ReadFile(compiled.Name())
	if err != nil {
		return "", "", err
	}
	if len(data) == 0 {
		return "", "", fmt.Errorf("csreq compiled an empty requirement for %s", app)
	}
	return client, hex.EncodeToString(data), nil
}

// ensureTCCGrant grants service to client in the system TCC database, pinned to csreqHex, unless it
// is granted with that requirement already.
func (d *Driver) ensureTCCGrant(ctx context.Context, progress io.Writer, service, client, csreqHex string) error {
	what := service + " for " + client
	query := fmt.Sprintf("SELECT 1 FROM access WHERE service = '%s' AND client = '%s' AND auth_value = 2 AND hex(csreq) = upper('%s')", service, client, csreqHex)
	granted, err := runStepCommand(ctx, stepCommand{tool: d.Tools.Sqlite3, args: []string{d.ProvisioningPaths.TCCDatabase, query}})
	if err != nil {
		return err
	}
	if strings.TrimSpace(string(granted)) == "1" {
		printSkipped(progress, what, "granted")
		return nil
	}
	grant := fmt.Sprintf("INSERT OR REPLACE INTO access (service, client, client_type, auth_value, auth_reason, auth_version, csreq, flags, last_modified) "+
		"VALUES ('%s', '%s', 0, 2, 4, 1, X'%s', 0, CAST(strftime('%%s', 'now') AS INTEGER))", service, client, csreqHex)
	if _, err := runStepCommand(ctx, stepCommand{tool: d.Tools.Sqlite3, args: []string{d.ProvisioningPaths.TCCDatabase, grant}}); err != nil {
		return err
	}
	printInstalled(progress, what)
	return nil
}

// sshScreenCaptureClient is who macOS takes for the one that captures the screen in an SSH session.
const sshScreenCaptureClient = "/usr/libexec/sshd-keygen-wrapper"

// screenCaptureApprovalsFile is where macOS (replayd) keeps, in a user's home, whom it has asked about
// capturing the screen without its window picker, and when it asks again.
const screenCaptureApprovalsFile = "Library/Group Containers/group.com.apple.replayd/ScreenCaptureApprovals.plist"

// screenCaptureApprovals says the SSH client was asked, and is not to be asked again before 2100.
const screenCaptureApprovals = `<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict><key>` + sshScreenCaptureClient + `</key><dict>
<key>kScreenCaptureApprovalLastAlerted</key><date>2100-01-01T00:00:00Z</date>
<key>kScreenCaptureApprovalLastUsed</key><date>2100-01-01T00:00:00Z</date>
<key>kScreenCapturePrivacyHintDate</key><date>2100-01-01T00:00:00Z</date>
<key>kScreenCapturePrivacyHintPolicy</key><integer>2592000</integer>
</dict></dict></plist>
`

// screenshotsMarker, in Symphony's folder, says this VM was provisioned with that approval: `symphony host
// screenshot` asks for it before it runs the agent's command (SymphonyElixir.HostSsh).
const screenshotsMarker = "screenshots-approved"

// ensureScreenshotsOverSSH lets `symphony host screenshot` capture the desktop with no prompt, which
// would stay over it and refuse every desktop job. SSH has the Screen Recording grant, and macOS's record
// of having asked the one thing more it asks, at a capture without its window picker. That is set before
// the desktop user's first login, as macOS reads it once a session.
func (d *Driver) ensureScreenshotsOverSSH(ctx context.Context, progress io.Writer) error {
	const what = "screenshots over SSH without a prompt"
	user, ours, err := d.agentMadeDesktopUser(ctx)
	if err != nil {
		return err
	}
	if !ours {
		printSkipped(progress, what, "the desktop user is not Symphony's")
		return nil
	}
	if err := d.ensureScreenCaptureGrantForSSH(ctx); err != nil {
		return err
	}
	made, err := d.ensureDesktopUserFile(ctx, user, screenCaptureApprovalsFile, screenCaptureApprovals)
	if err != nil {
		return err
	}
	marker := filepath.Join(d.ProvisioningPaths.SymphonyFolder, screenshotsMarker)
	if err := replaceFile(marker, nil, 0o644); err != nil {
		return err
	}
	if made {
		printInstalled(progress, what)
	} else {
		printSkipped(progress, what, "set")
	}
	return nil
}

// ensureScreenCaptureGrantForSSH grants SSH the screen, as the image does today. The client is a path
// (client_type 1) on the sealed system volume, so the grant pins no requirement.
func (d *Driver) ensureScreenCaptureGrantForSSH(ctx context.Context) error {
	query := fmt.Sprintf("SELECT 1 FROM access WHERE service = 'kTCCServiceScreenCapture' AND client = '%s' AND auth_value = 2", sshScreenCaptureClient)
	granted, err := runStepCommand(ctx, stepCommand{tool: d.Tools.Sqlite3, args: []string{d.ProvisioningPaths.TCCDatabase, query}})
	if err != nil || strings.TrimSpace(string(granted)) == "1" {
		return err
	}
	grant := fmt.Sprintf("INSERT OR REPLACE INTO access (service, client, client_type, auth_value, auth_reason, auth_version, flags, last_modified) "+
		"VALUES ('kTCCServiceScreenCapture', '%s', 1, 2, 4, 1, 0, CAST(strftime('%%s', 'now') AS INTEGER))", sshScreenCaptureClient)
	_, err = runStepCommand(ctx, stepCommand{tool: d.Tools.Sqlite3, args: []string{d.ProvisioningPaths.TCCDatabase, grant}})
	return err
}

// wallpaperImage, in Symphony's folder, is the desktop's plain dark grey, and wallpaperColor its colour:
// a picture of the screen then holds the app and nothing else (0.3 MB, against the 19 MB of macOS's own).
const wallpaperImage = "desktop.png"

var wallpaperColor = color.NRGBA{R: 0x2c, G: 0x2c, B: 0x2e, A: 0xff}

// wallpaperStore is where macOS keeps, in a user's home, the wallpaper of every display and space.
const wallpaperStore = "Library/Application Support/com.apple.wallpaper/Store/Index.plist"

// getWallpaperStore is the store that shows the image at path on every display and space.
func getWallpaperStore(path string) string {
	choice := func(provider, configuration string) string {
		return "<dict><key>Content</key><dict><key>Choices</key><array><dict><key>Configuration</key><data>" +
			base64.StdEncoding.EncodeToString([]byte(configuration)) + "</data><key>Files</key><array/><key>Provider</key><string>" + provider +
			"</string></dict></array><key>EncodedOptionValues</key><string>$null</string><key>Shuffle</key><string>$null</string></dict>" +
			"<key>LastSet</key><date>2026-01-01T00:00:00Z</date><key>LastUse</key><date>2026-01-01T00:00:00Z</date></dict>"
	}
	image := `<?xml version="1.0" encoding="UTF-8"?><plist version="1.0"><dict><key>type</key><string>imageFile</string>` +
		"<key>url</key><dict><key>relative</key><string>file://" + path + "</string></dict></dict></plist>"
	everywhere := "<dict><key>Desktop</key>" + choice("com.apple.wallpaper.choice.image", image) +
		"<key>Idle</key>" + choice("default", "") + "<key>Type</key><string>individual</string></dict>"
	return `<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict><key>AllSpacesAndDisplays</key>` + everywhere + "<key>SystemDefault</key>" + everywhere +
		"<key>Displays</key><dict/><key>Spaces</key><dict/></dict></plist>\n"
}

// ensureWallpaper gives the desktop user a plain dark grey desktop from its first login.
func (d *Driver) ensureWallpaper(ctx context.Context, progress io.Writer) error {
	const what = "plain dark grey wallpaper"
	user, ours, err := d.agentMadeDesktopUser(ctx)
	if err != nil {
		return err
	}
	if !ours {
		printSkipped(progress, what, "the desktop user is not Symphony's")
		return nil
	}
	picture := image.NewNRGBA(image.Rect(0, 0, 64, 64))
	draw.Draw(picture, picture.Bounds(), image.NewUniform(wallpaperColor), image.Point{}, draw.Src)
	var encoded bytes.Buffer
	if err := png.Encode(&encoded, picture); err != nil {
		return err
	}
	path := filepath.Join(d.ProvisioningPaths.SymphonyFolder, wallpaperImage)
	if err := replaceFile(path, encoded.Bytes(), 0o644); err != nil {
		return err
	}
	made, err := d.ensureDesktopUserFile(ctx, user, wallpaperStore, getWallpaperStore(path))
	if err != nil {
		return err
	}
	if made {
		printInstalled(progress, what)
	} else {
		printSkipped(progress, what, "set")
	}
	return nil
}

// localNetworkDomain is where macOS reads, at its start, the networks that are none of its "local networks" (Apple's
// TN3179, for machines no person answers prompts on), a key for each kind of interface.
const localNetworkDomain = "com.apple.network.local-network"

var (
	localNetworkKeys = []string{"AllowedEthernetLocalNetworkAddresses", "AllowedWiFiLocalNetworkAddresses"}
	// privateNetworks are the private and link-local ranges: what a VM's own network can be. macOS refuses the ranges
	// 224.0.0.0/4 and fc00::/7 here, and still asks when a program sends to many machines at once or looks up a name on
	// the network itself.
	privateNetworks = []string{"10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16", "169.254.0.0/16", "fe80::/10", "ff00::/8"}
)

// ensureNoLocalNetworkPrompt has macOS count no private network as a local one. A program of the desktop user's that
// reaches one, its own VM's address among them, otherwise raises a prompt over the desktop that no one is there to
// answer. What a VM may reach is not decided by it: that is its packet filter's and its fence's.
func (d *Driver) ensureNoLocalNetworkPrompt(ctx context.Context, progress io.Writer) error {
	const what = "no prompt for local networks"
	if d.existingDesktopUser {
		printSkipped(progress, what, "the machine's own setting")
		return nil
	}
	set := 0
	for _, key := range localNetworkKeys {
		said, err := runStepCommand(ctx, stepCommand{tool: d.Tools.Defaults, args: []string{"read", localNetworkDomain, key}})
		if err == nil && !slices.ContainsFunc(privateNetworks, func(network string) bool { return !strings.Contains(string(said), `"`+network+`"`) }) {
			continue
		}
		write := append([]string{"write", localNetworkDomain, key, "-array"}, privateNetworks...)
		if _, err := runStepCommand(ctx, stepCommand{tool: d.Tools.Defaults, args: write}); err != nil {
			return err
		}
		set++
	}
	if set == 0 {
		printSkipped(progress, what, "set")
	} else {
		printInstalled(progress, what)
	}
	return nil
}

// agentMadeDesktopUser is the desktop user, ours false when the agent did not make it: a person's, whose
// own settings are left.
func (d *Driver) agentMadeDesktopUser(ctx context.Context) (user account, ours bool, err error) {
	if d.existingDesktopUser {
		return account{}, false, nil
	}
	user, found, err := d.lookup(ctx, d.desktopUserName())
	if err == nil && !found {
		err = fmt.Errorf("there is no desktop user %s", d.desktopUserName())
	}
	if err != nil {
		return account{}, false, err
	}
	ours, err = d.madeByAgentUser(ctx, user.name)
	return user, ours, err
}

// ensureDesktopUserFile gives the desktop user the file at relative, in its Library, with its folders, and
// says whether it was made now. The home is that user's, so each folder is opened in the one before and
// through no link, and the file is read, written and given away in the open one.
func (d *Driver) ensureDesktopUserFile(ctx context.Context, user account, relative, content string) (made bool, err error) {
	steps := strings.Split(relative, "/")
	name := steps[len(steps)-1]
	folder, err := beneath.Open(d.HomeRoot, user.name)
	if err != nil {
		return false, err
	}
	defer func() { folder.Close() }()
	give := func(file *os.File) error { return d.own(file, user) }
	for _, step := range steps[:len(steps)-1] {
		next, isNew, err := folder.Make(step)
		if err != nil {
			return false, err
		}
		folder.Close()
		folder = next
		// Library is macOS's, unless it was made now. The others are given again each time, for a run that
		// was cut short before.
		if step == "Library" && !isNew {
			continue
		}
		if err := errors.Join(folder.File().Chmod(0o700), give(folder.File())); err != nil {
			return false, err
		}
	}
	kept, err := folder.Read(name, nil, int64(len(content)))
	made = err != nil || string(kept) != content
	if !made {
		// Not given to the user yet by a run that was cut short: written anew.
		uid, _ := strconv.Atoi(user.uid)
		if _, err := folder.Read(name, []int{uid}, int64(len(content))); err == nil {
			return false, nil
		}
	}
	return made, folder.Replace(name, []byte(content), give)
}

// provisionedGrants are the grants ProvisionDesktop gives: each step before the grants file gave
// its grant or failed.
var provisionedGrants = []string{"accessibility", "screen-capture", "automation-mode"}

// writeGrantsFile records provisionedGrants as true in GrantsFile, in the shape grants reads,
// keeping the file's other grants. A file that does not parse is replaced, and the progress says so.
func (d *Driver) writeGrantsFile(_ context.Context, progress io.Writer) error {
	recorded := map[string]json.RawMessage{}
	if data, err := os.ReadFile(d.GrantsFile); err == nil {
		if err := json.Unmarshal(data, &recorded); err != nil || recorded == nil {
			fmt.Fprintf(progress, "replacing: %s, which held no grants (%s)\n", d.GrantsFile, describeUnparsedGrants(err))
			recorded = map[string]json.RawMessage{}
		}
	} else if !os.IsNotExist(err) {
		return err
	}
	what := "grants " + strings.Join(provisionedGrants, ", ") + " in " + d.GrantsFile
	if hasGrants(recorded, provisionedGrants) {
		printSkipped(progress, what, "recorded")
		return nil
	}
	for _, grant := range provisionedGrants {
		recorded[grant] = json.RawMessage("true")
	}
	data, err := json.Marshal(recorded)
	if err != nil {
		return err
	}
	if err := replaceFile(d.GrantsFile, data, 0o644); err != nil {
		return err
	}
	printInstalled(progress, what)
	return nil
}

// describeUnparsedGrants says why a grants file held no grants: its JSON's error, or null.
func describeUnparsedGrants(err error) string {
	if err != nil {
		return err.Error()
	}
	return "it is null"
}

// hasGrants says whether recorded holds every one of grants as true.
func hasGrants(recorded map[string]json.RawMessage, grants []string) bool {
	for _, grant := range grants {
		if strings.TrimSpace(string(recorded[grant])) != "true" {
			return false
		}
	}
	return true
}

// replaceFile writes data to path through a file beside it renamed over it, so a reader
// never sees half of it, with its folder made when missing.
func replaceFile(path string, data []byte, mode os.FileMode) error {
	if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
		return err
	}
	next := path + ".next"
	if err := os.WriteFile(next, data, mode); err != nil {
		return err
	}
	if err := os.Chmod(next, mode); err != nil {
		return err
	}
	return os.Rename(next, path)
}

// getDesktopPfRules are the desktop user's anchor's rules: its TCP and UDP leave only on the
// loopback, where the agent's egress proxy listens; everything else it sends is refused at once.
//
// The loopback pass is every packet out on lo0, whoever sends it, with no state. A pass for tcp
// keeps state by default (flags S/SA keep state), which passes only connections the desktop user
// opens: the SYN-ACK a server it runs on the loopback (WebDriverAgentMac) answers with is a packet
// out of the desktop user too, but no SYN of its own, so it fell to the block and no one, not even
// the admin, could connect to that server. pf matches lo0 by interface, so nothing passed there
// leaves the Mac.
func getDesktopPfRules(user string) string {
	return "pass out quick on lo0 all no state\n" +
		"block return out quick proto { tcp udp } from any to any user " + user + "\n"
}

// getDesktopPfLaunchDaemon is the LaunchDaemon that loads the anchor and turns pf on at every boot.
func (d *Driver) getDesktopPfLaunchDaemon() string {
	return `<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>com.symphony.desktop-pf</string>
  <key>ProgramArguments</key>
  <array><string>/bin/sh</string><string>-c</string><string>` + d.Tools.Pfctl + ` -a ` + desktopPfAnchor + ` -f ` + d.ProvisioningPaths.PfRulesFile + ` &amp;&amp; ` + d.Tools.Pfctl + ` -E</string></array>
  <key>RunAtLoad</key><true/>
</dict>
</plist>
`
}

func (d *Driver) ensureDesktopNetwork(ctx context.Context, progress io.Writer) error {
	user := d.desktopUserName()
	what := user + " network (pf), loopback only"
	inPlace, err := d.isDesktopNetworkInPlace(ctx, user)
	if err != nil {
		return err
	}
	if inPlace {
		printSkipped(progress, what, "in place")
		return nil
	}
	if err := replaceFile(d.ProvisioningPaths.PfRulesFile, []byte(getDesktopPfRules(user)), 0o644); err != nil {
		return err
	}
	if err := replaceFile(d.ProvisioningPaths.PfLaunchDaemon, []byte(d.getDesktopPfLaunchDaemon()), 0o644); err != nil {
		return err
	}
	// Loaded now too, not only from the next boot.
	for _, command := range []stepCommand{
		{tool: d.Tools.Pfctl, args: []string{"-a", desktopPfAnchor, "-f", d.ProvisioningPaths.PfRulesFile}},
		{tool: d.Tools.Pfctl, args: []string{"-E"}},
	} {
		if _, err := runStepCommand(ctx, command); err != nil {
			return err
		}
	}
	printInstalled(progress, what)
	return nil
}

// isDesktopNetworkInPlace says whether the desktop user's network is as ProvisionDesktop leaves it:
// the anchor's rules file and its LaunchDaemon as wanted, the anchor loaded with the desktop user's
// rules (pfctl shows them with its uid: "user = 502"), and pf on.
func (d *Driver) isDesktopNetworkInPlace(ctx context.Context, user string) (bool, error) {
	if !isFileInPlace(d.ProvisioningPaths.PfRulesFile, getDesktopPfRules(user), 0o644) ||
		!isFileInPlace(d.ProvisioningPaths.PfLaunchDaemon, d.getDesktopPfLaunchDaemon(), 0o644) {
		return false, nil
	}
	desktopUser, found, err := d.lookup(ctx, user)
	if err != nil || !found {
		return false, err
	}
	loaded, err := runStepCommand(ctx, stepCommand{tool: d.Tools.Pfctl, args: []string{"-a", desktopPfAnchor, "-s", "rules"}})
	if err != nil {
		return false, err
	}
	if !areDesktopPfRulesLoaded(string(loaded), desktopUser.uid) {
		return false, nil
	}
	info, err := runStepCommand(ctx, stepCommand{tool: d.Tools.Pfctl, args: []string{"-s", "info"}})
	if err != nil {
		return false, err
	}
	return strings.Contains(string(info), "Status: Enabled"), nil
}

// areDesktopPfRulesLoaded says whether loaded, the anchor's rules as pfctl shows them, are exactly
// getDesktopPfRules for the desktop user (uid): pfctl prints one block per protocol, with the uid.
func areDesktopPfRulesLoaded(loaded, uid string) bool {
	var lines []string
	for _, line := range strings.Split(loaded, "\n") {
		if line = strings.TrimSpace(line); line != "" {
			lines = append(lines, line)
		}
	}
	return slices.Equal(lines, []string{
		"pass out quick on lo0 all no state",
		"block return out quick proto tcp all user = " + uid,
		"block return out quick proto udp all user = " + uid,
	})
}
