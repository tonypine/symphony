//go:build !windows

package macuser

import (
	"context"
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
//   - the desktop user and what its sessions need (EnsureDesktopUser, ProvisionDesktop), less what a VM has of its own;
//   - no way in over the network that is not Symphony's: screen sharing off, and the image's administrator, whose
//     password everyone knows, with a random one that is kept nowhere.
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
		{name: "desktop user", run: func(ctx context.Context, _ io.Writer) error {
			state, err := d.EnsureDesktopUser(ctx)
			return errors.Join(err, state.Unset)
		}},
		{name: "desktop", run: func(ctx context.Context, progress io.Writer) error {
			return d.provisionDesktop(ctx, progress, func(step provisioningStep) bool { return !step.own })
		}},
		{name: "screen sharing", run: d.ensureScreenSharingOff},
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

// setUpTools are the Homebrew packages of a host VM, each a program of the same name: mise for the agent's runtimes and
// every repository's own tools, and what Symphony's workflows call.
var setUpTools = []string{"mise", "shellcheck", "minisign", "socat", "jq", "xcodegen"}

func (d *Driver) ensureSetUpTools(ctx context.Context, progress io.Writer) error {
	programs := filepath.Dir(d.Tools.Brew)
	var missing []string
	for _, tool := range setUpTools {
		if _, err := os.Stat(filepath.Join(programs, tool)); err != nil {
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
