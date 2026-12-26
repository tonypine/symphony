//go:build !windows

package macuser

import (
	"context"
	"crypto/sha256"
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"strings"
)

// SetUpVM gives a new macOS host VM what every one has, once, before it is any host's (`symphony-agent set-up`, run as
// root by the machine in the VM it keeps the copy of): nothing here is of one host, so it holds no token and no key of
// Symphony's. It is safe to run again, like ProvisionDesktop, whose steps are among its own:
//
//   - the Xcode the repository pins, at /Applications/Xcode_<version>.app beside the image's own, from the archive in
//     images, the machine's folder a person put it in;
//   - the tools CI and the agent run (setUpTools), from Homebrew;
//   - the agent's own Python, with Pillow (ensureAgentPython);
//   - the desktop user and what its sessions need (EnsureDesktopUser, ProvisionDesktop), less what a VM has of its own;
//   - no way in over the network that is not Symphony's: screen sharing off, and the image's administrator, whose
//     password everyone knows, with a random one that is kept nowhere;
//   - `tart exec` answered from boot, with no one logged in (ensureGuestAgentAtBoot): the machine provisions each VM
//     made of the copy through it, before anyone can log in.
//
// The machine keeps a copy of the VM as it is then, so it leaves no secret in it that another VM made of the copy would
// share: the desktop user's password goes, and its certificates are not made yet. Each VM makes its own when it becomes a
// host's (`desktop-user` and `provision-desktop`, ProvisionOwnDesktop).
func (d *Driver) SetUpVM(ctx context.Context, xcodeVersion, images string, progress io.Writer) error {
	return runSteps(ctx, []provisioningStep{
		{name: "Xcode " + xcodeVersion, run: func(ctx context.Context, progress io.Writer) error {
			return d.ensureXcode(ctx, xcodeVersion, images, progress)
		}},
		{name: "tools", run: d.ensureSetUpTools},
		{name: "the agent's Python", run: func(ctx context.Context, progress io.Writer) error {
			return d.ensureAgentPython(ctx, agentPythonDigest, agentPillowDigest, progress)
		}},
		{name: "desktop user", run: func(ctx context.Context, _ io.Writer) error {
			state, err := d.EnsureDesktopUser(ctx)
			return errors.Join(err, state.Unset)
		}},
		{name: "desktop", run: func(ctx context.Context, progress io.Writer) error {
			return d.provisionDesktop(ctx, progress, func(step provisioningStep) bool { return !step.own })
		}},
		{name: "screen sharing", run: d.ensureScreenSharingOff},
		{name: "tart exec at boot", run: d.ensureGuestAgentAtBoot},
		{name: "administrator's password", run: d.ensureAdministratorPassword},
		{name: "desktop user's password", run: d.forgetDesktopPassword},
	}, progress)
}

// ensureXcode unpacks the archive beside where the Xcode goes, so it is there whole or not at all. xip checks Apple's
// signature itself.
func (d *Driver) ensureXcode(ctx context.Context, version, images string, progress io.Writer) error {
	app := filepath.Join(d.ProvisioningPaths.ApplicationsFolder, "Xcode_"+version+".app")
	if _, err := os.Stat(app); err == nil {
		printSkipped(progress, "Xcode "+version, "at "+app)
		return nil
	}
	archives, _ := filepath.Glob(filepath.Join(images, "Xcode_"+version+"*.xip"))
	if len(archives) == 0 {
		return fmt.Errorf("no Xcode_%s*.xip in %s", version, images)
	}
	work, err := os.MkdirTemp(d.ProvisioningPaths.ApplicationsFolder, ".symphony-xcode")
	if err != nil {
		return err
	}
	defer os.RemoveAll(work)
	if _, err := runStepCommand(ctx, stepCommand{tool: d.Tools.Xip, args: []string{"--expand", archives[0]}, dir: work}); err != nil {
		return err
	}
	unpacked, _ := filepath.Glob(filepath.Join(work, "Xcode*.app"))
	if len(unpacked) != 1 {
		return fmt.Errorf("%s holds %d Xcodes", archives[0], len(unpacked))
	}
	developer := []string{"DEVELOPER_DIR=" + filepath.Join(unpacked[0], "Contents", "Developer")}
	for _, args := range [][]string{{"-license", "accept"}, {"-runFirstLaunch"}} {
		if _, err := runStepCommand(ctx, stepCommand{tool: d.Tools.Xcodebuild, args: args, env: developer}); err != nil {
			return err
		}
	}
	if err := os.Rename(unpacked[0], app); err != nil {
		return err
	}
	printInstalled(progress, "Xcode "+version+" at "+app)
	return nil
}

// setUpTools are the Homebrew packages of a host VM: mise for the agent's runtimes and every repository's own tools,
// what Symphony's workflows call, and ImageMagick, for the agent to put many pictures on one sheet, as in the run image.
var setUpTools = []string{"mise", "shellcheck", "minisign", "socat", "jq", "xcodegen", "imagemagick"}

// setUpProgram is the program a package is there by: of its name, but for ImageMagick's.
func setUpProgram(tool string) string {
	if tool == "imagemagick" {
		return "montage"
	}
	return tool
}

func (d *Driver) ensureSetUpTools(ctx context.Context, progress io.Writer) error {
	programs := filepath.Dir(d.Tools.Brew)
	var missing []string
	for _, tool := range setUpTools {
		if _, err := os.Stat(filepath.Join(programs, setUpProgram(tool))); err != nil {
			missing = append(missing, tool)
		}
	}
	if len(missing) == 0 {
		printSkipped(progress, strings.Join(setUpTools, ", "), "in "+programs)
		return nil
	}
	// Homebrew refuses root: it runs as the user who owns it.
	owner, err := runStepCommand(ctx, stepCommand{tool: d.Tools.Stat, args: []string{"-f", "%Su", filepath.Dir(programs)}})
	if err != nil {
		return err
	}
	install := append([]string{"-u", strings.TrimSpace(string(owner)), "-H", "env", "HOMEBREW_NO_AUTO_UPDATE=1", "HOMEBREW_NO_INSTALL_CLEANUP=1",
		"HOMEBREW_NO_ENV_HINTS=1", d.Tools.Brew, "install", "--quiet"}, missing...)
	if _, err := runStepCommand(ctx, stepCommand{tool: d.Tools.Sudo, args: install}); err != nil {
		return err
	}
	printInstalled(progress, strings.Join(missing, ", "))
	return nil
}

// The agent's own Python, for the scripts it writes: the run image's version (images/run/Dockerfile), from
// python-build-standalone. It is in a folder only the agent's shell has on its PATH (SymphonyElixir.Runner.Runtimes),
// before /usr/bin, where Xcode's python3 is years older. Pillow is in it, from its wheel on PyPI, which is of one minor
// version of Python (agentPillowPython).
const (
	agentToolsFolder   = "/opt/symphony/agent-tools"
	agentPythonVersion = "3.15.3"
	agentPythonRelease = "20261215"
	agentPythonDigest  = "84b278fa787bc1df60ca98b94e717170ac663718e63e0babaa5777d152578646"
	agentPythonArchive = "https://github.com/astral-sh/python-build-standalone/releases/download/" + agentPythonRelease +
		"/cpython-" + agentPythonVersion + "+" + agentPythonRelease + "-aarch64-apple-darwin-install_only_stripped.tar.gz"
	agentPillowVersion = "13.0.0"
	agentPillowPython  = "cp315"
	agentPillowDigest  = "04a63720f79e22fd54d897c233a68314c50ca0603360f54ce2bd5db8f0f43782"
	agentPillowWheel   = "pillow-" + agentPillowVersion + "-" + agentPillowPython + "-" + agentPillowPython + "-macosx_11_0_arm64.whl"
	agentPillowURL     = "https://files.pythonhosted.org/packages/" + agentPillowPython + "/p/pillow/" + agentPillowWheel
)

// ensureAgentPython installs the agent's Python with Pillow in it, each download checked against its digest, whole or
// not at all, in place of one of another version of either.
func (d *Driver) ensureAgentPython(ctx context.Context, pythonDigest, pillowDigest string, progress io.Writer) error {
	versions := agentPythonVersion + " " + agentPillowVersion
	what, tools := "the agent's Python "+agentPythonVersion+" with Pillow "+agentPillowVersion, d.ProvisioningPaths.AgentToolsFolder
	folder := filepath.Join(tools, "python")
	version := stepCommand{tool: filepath.Join(folder, "bin", "python3"), args: []string{"-I", "-c",
		"import platform; import PIL; from PIL import Image; print(platform.python_version(), PIL.__version__)"}}
	if said, err := runStepCommand(ctx, version); err == nil && strings.TrimSpace(string(said)) == versions {
		printSkipped(progress, what, "at "+folder)
		return nil
	}
	if err := os.MkdirAll(tools, 0o755); err != nil {
		return err
	}
	work, err := os.MkdirTemp(tools, ".python")
	if err != nil {
		return err
	}
	defer os.RemoveAll(work)
	archive := filepath.Join(work, "python.tar.gz")
	if err := d.downloadPinned(ctx, agentPythonArchive, archive, pythonDigest); err != nil {
		return err
	}
	wheel := filepath.Join(work, agentPillowWheel)
	if err := d.downloadPinned(ctx, agentPillowURL, wheel, pillowDigest); err != nil {
		return err
	}
	if _, err := runStepCommand(ctx, stepCommand{tool: d.Tools.Tar, args: []string{"-xzf", archive, "-C", work, "--no-same-owner"}}); err != nil {
		return err
	}
	if _, err := runStepCommand(ctx, stepCommand{tool: filepath.Join(work, "python", "bin", "python3"), args: []string{"-I", "-m", "pip", "--isolated",
		"install", "--no-index", "--no-deps", "--no-cache-dir", "--root-user-action=ignore", wheel}}); err != nil {
		return err
	}
	if err := os.RemoveAll(folder); err != nil {
		return err
	}
	if err := os.Rename(filepath.Join(work, "python"), folder); err != nil {
		return err
	}
	if _, err := runStepCommand(ctx, version); err != nil {
		return err
	}
	printInstalled(progress, what+" at "+folder)
	return nil
}

// downloadPinned downloads url to path and refuses content that is not digest's.
func (d *Driver) downloadPinned(ctx context.Context, url, path, digest string) error {
	if _, err := runStepCommand(ctx, stepCommand{tool: d.Tools.Curl, args: []string{"-fsSL", "--retry", "5", "-o", path, url}}); err != nil {
		return err
	}
	content, err := os.ReadFile(path)
	if err != nil {
		return err
	}
	if got := fmt.Sprintf("%x", sha256.Sum256(content)); got != digest {
		return fmt.Errorf("%s has the SHA-256 %s, not %s", url, got, digest)
	}
	return nil
}

const testCertificateName = "Symphony test signing"

// ensureTestCertificate makes the certificate a test signs its builds with, in a folder every user reads: it is worth
// something in this VM only, where it is trusted, and for code signing only. macos_release/signing.py reads it.
func (d *Driver) ensureTestCertificate(ctx context.Context, progress io.Writer) error {
	folder := d.ProvisioningPaths.TestSigningFolder
	if _, err := os.Stat(folder); err == nil {
		printSkipped(progress, "test certificate", "in "+folder)
		return nil
	}
	if err := os.MkdirAll(filepath.Dir(folder), 0o755); err != nil {
		return err
	}
	work, err := os.MkdirTemp(filepath.Dir(folder), ".test-signing")
	if err != nil {
		return err
	}
	defer os.RemoveAll(work)
	password, err := d.makeSigningIdentity(ctx, work, testCertificateName)
	if err != nil {
		return err
	}
	for _, name := range []string{"key.pem", "certificate.cnf"} {
		if err := removeFile(filepath.Join(work, name)); err != nil {
			return err
		}
	}
	if err := os.WriteFile(filepath.Join(work, "password"), []byte(password), 0o644); err != nil {
		return err
	}
	if _, err := runStepCommand(ctx, stepCommand{tool: d.Tools.Security, args: []string{"add-trusted-cert", "-d", "-r", "trustRoot",
		"-p", "codeSign", "-k", d.ProvisioningPaths.SystemKeychain, filepath.Join(work, certificateFile)}}); err != nil {
		return err
	}
	if _, err := runStepCommand(ctx, stepCommand{tool: d.Tools.Chmod, args: []string{"-R", "go+rX", work}}); err != nil {
		return err
	}
	if err := os.Rename(work, folder); err != nil {
		return err
	}
	printInstalled(progress, "test certificate in "+folder)
	return nil
}

const screenSharingJob = "system/com.apple.screensharing"

// ensureScreenSharingOff turns the image's screen sharing off, now and at every start.
func (d *Driver) ensureScreenSharingOff(ctx context.Context, progress io.Writer) error {
	for _, command := range []stepCommand{
		{tool: d.Tools.Kickstart, args: []string{"-deactivate", "-configure", "-access", "-off"}},
		{tool: d.Tools.Launchctl, args: []string{"disable", screenSharingJob}},
	} {
		if _, err := runStepCommand(ctx, command); err != nil {
			return err
		}
	}
	// One that is not loaded has nothing to stop: the VM's check sees whether the port is closed.
	_, _ = runStepCommand(ctx, stepCommand{tool: d.Tools.Launchctl, args: []string{"bootout", screenSharingJob}})
	printInstalled(progress, "screen sharing off")
	return nil
}

// forgetDesktopPassword removes the one copy of the desktop user's password, so each VM sets another (EnsureDesktopUser).
func (d *Driver) forgetDesktopPassword(_ context.Context, progress io.Writer) error {
	if err := removeFile(d.KcpasswordFile); err != nil {
		return err
	}
	printInstalled(progress, "no password of the desktop user")
	return nil
}

// ensureGuestAgentAtBoot has the tart guest agent's RPC service, which answers `tart exec`, run as root from boot, and the
// image's job in a user's session run only the rest (the clipboard), which would otherwise take the same port. The image
// runs both in the session of the user logged in, the image's administrator, logged in by itself. Once the set-up
// has given the administrator a password nobody knows and forgotten the desktop user's, nobody logs in at the copy's
// next boot until the VM's own provisioning sets the desktop user's (`desktop-user`), and that provisioning reaches the
// VM through `tart exec`.
func (d *Driver) ensureGuestAgentAtBoot(_ context.Context, progress io.Writer) error {
	paths := d.ProvisioningPaths
	if info, err := os.Stat(paths.GuestAgentProgram); err != nil || info.IsDir() {
		return fmt.Errorf("no tart guest agent at %s: the machine could not reach a VM made of this one", paths.GuestAgentProgram)
	}
	for path, job := range map[string]string{
		paths.GuestAgentDaemon:     guestAgentJob("com.symphony.tart-guest-rpc", paths.GuestAgentProgram, "--run-rpc", "/var/empty"),
		paths.GuestAgentSessionJob: guestAgentJob("org.cirruslabs.tart-guest-agent", paths.GuestAgentProgram, "--run-vdagent", ""),
	} {
		if err := replaceFile(path, []byte(job), 0o644); err != nil {
			return err
		}
	}
	printInstalled(progress, "tart exec answered from boot, as root")
	return nil
}

// guestAgentJob is a launchd job that runs the tart guest agent's part named by part, kept alive, in folder when given.
func guestAgentJob(label, program, part, folder string) string {
	workingDirectory := ""
	if folder != "" {
		workingDirectory = "  <key>WorkingDirectory</key><string>" + folder + "</string>\n"
	}
	return `<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>` + label + `</string>
  <key>ProgramArguments</key>
  <array><string>` + program + `</string><string>` + part + `</string></array>
  <key>EnvironmentVariables</key>
  <dict><key>PATH</key><string>/bin:/usr/bin:/usr/sbin:/usr/local/bin:/opt/homebrew/bin</string></dict>
` + workingDirectory + `  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><true/>
  <key>StandardOutPath</key><string>/tmp/` + label + `.log</string>
  <key>StandardErrorPath</key><string>/tmp/` + label + `.log</string>
</dict>
</plist>
`
}

// The administrator the cirruslabs images come with, and its password, which they publish.
const (
	imageAdministrator = "admin"
	imagePassword      = "admin"
)

func (d *Driver) ensureAdministratorPassword(ctx context.Context, progress io.Writer) error {
	if !d.opensWithImagePassword(ctx) {
		printSkipped(progress, "administrator's password", "not the image's")
		return nil
	}
	password, err := randomPassword()
	if err != nil {
		return err
	}
	// The old one too, so the account's right to unlock the disk goes with it.
	if err := d.setPassword(ctx, imageAdministrator, imagePassword+" "+password); err != nil {
		return err
	}
	if d.opensWithImagePassword(ctx) {
		return errors.New("the image's password still opens the administrator's account")
	}
	printInstalled(progress, "administrator's password, random")
	return nil
}

func (d *Driver) opensWithImagePassword(ctx context.Context) bool {
	_, err := runStepCommand(ctx, stepCommand{tool: d.Tools.Dscl, args: []string{".", "-authonly", imageAdministrator, imagePassword}})
	return err == nil
}
