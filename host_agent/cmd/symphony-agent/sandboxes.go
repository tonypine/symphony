//go:build !windows

package main

import (
	"context"
	"errors"
	"flag"
	"fmt"
	"io"
	"log"
	"os"
	"path/filepath"
	"runtime"
	"time"

	"github.com/tonypine/symphony/host_agent/internal/desktop"
	"github.com/tonypine/symphony/host_agent/internal/egress"
	"github.com/tonypine/symphony/host_agent/internal/githubrunner"
	"github.com/tonypine/symphony/host_agent/internal/hostvm"
	"github.com/tonypine/symphony/host_agent/internal/linuxsetup"
	"github.com/tonypine/symphony/host_agent/internal/packagecache"
	"github.com/tonypine/symphony/host_agent/internal/runnerrelease"
	"github.com/tonypine/symphony/host_agent/internal/sandbox"
	"github.com/tonypine/symphony/host_agent/internal/sandbox/docker"
	"github.com/tonypine/symphony/host_agent/internal/sandbox/macuser"
	"github.com/tonypine/symphony/host_agent/internal/vmcheck"
)

func execAsUser(args []string) error { return macuser.ExecAsUser(args) }

// ensureDesktopUser is `symphony-agent desktop-user [-config-dir dir] [-desktop-user name]`: the
// host VM's provisioning makes the desktop user and its auto-login with it before the VM's first
// restart, so the user is at the desktop from that boot on. With a desktop user named (the flag, or
// <config dir>/desktop-user), it only checks that user, as the agent does. A desktop setting that
// could not be set fails it, and so the provisioning: applied only at the agent's start, the settings
// race the first login, which opens Setup Assistant over the desktop.
func ensureDesktopUser(args []string) error {
	if runtime.GOOS != "darwin" {
		return errors.New("desktop-user runs on macOS only")
	}
	flags := flag.NewFlagSet("desktop-user", flag.ContinueOnError)
	configDir := flags.String("config-dir", "/etc/symphony-agent", "the agent's config folder, which may name the desktop user (desktop-user)")
	named := flags.String("desktop-user", "", "a user already logged in at the desktop, used as it is")
	if err := flags.Parse(args); err != nil {
		return err
	}
	logger := log.New(os.Stderr, "", 0)
	driver, err := desktopUserDriver(logger, desktopUserOption(*named, *configDir))
	if err != nil {
		logger.Print(err)
		return err
	}
	return provisionDesktopUser(logger, driver.DesktopUserName(), driver.EnsureDesktopUser)
}

// desktopUserDriver is the driver that makes the desktop user, or uses the one named existing. The
// user's settings are set by this program, run again as that user (as-user), so it takes its own path.
func desktopUserDriver(logger *log.Logger, existing string) (*macuser.Driver, error) {
	executable, err := os.Executable()
	if err != nil {
		return nil, fmt.Errorf("the agent's own path: %w", err)
	}
	driver := macuser.New(nil, nil, executable, logger)
	if existing != "" {
		driver.UseExistingDesktopUser(existing)
	}
	return driver, nil
}

// provisionDesktop is `symphony-agent provision-desktop [-config-dir dir] [-desktop-user name]`,
// run once as root by the host VM's provisioning right after desktop-user: what the macOS UI
// adapter's sessions and the desktop jobs need beyond the desktop user (macuser.ProvisionDesktop).
// It prints each step it did or skipped on stdout; the first step that fails ends it, and its
// error (the step, the command, its exit status and what the command said) goes to stderr.
func provisionDesktop(args []string, progress, failures io.Writer) error {
	if runtime.GOOS != "darwin" {
		err := errors.New("provision-desktop runs on macOS only")
		fmt.Fprintf(failures, "error: %v\n", err)
		return err
	}
	flags := flag.NewFlagSet("provision-desktop", flag.ContinueOnError)
	flags.SetOutput(failures)
	configDir := flags.String("config-dir", "/etc/symphony-agent", "the agent's config folder, which may name the desktop user (desktop-user)")
	named := flags.String("desktop-user", "", "a user already logged in at the desktop, used as it is")
	if err := flags.Parse(args); err != nil {
		return err
	}
	driver := macuser.New(nil, nil, "", log.New(failures, "", 0))
	if name := desktopUserOption(*named, *configDir); name != "" {
		driver.UseExistingDesktopUser(name)
	}
	provision := driver.ProvisionDesktop
	if vmcheck.IsSetUp(*configDir) {
		provision = driver.ProvisionOwnDesktop
	}
	return runProvisioning(desktopProvisioningTimeout, provision, progress, failures)
}

// provisionOperator is `symphony-agent provision-operator -authorized-key <public key>`, run once as
// root by the host VM's provisioning: the user a person's SSH session opens as, let in by that key
// only, and root through sudo, with the host's own SSH host keys and no login by password
// (macuser.ProvisionOperator). It prints and fails as provisionDesktop.
func provisionOperator(args []string, progress, failures io.Writer) error {
	if runtime.GOOS != "darwin" {
		err := errors.New("provision-operator runs on macOS only")
		fmt.Fprintf(failures, "error: %v\n", err)
		return err
	}
	flags := flag.NewFlagSet("provision-operator", flag.ContinueOnError)
	flags.SetOutput(failures)
	authorizedKey := flags.String("authorized-key", "", "Symphony's operator key: the public half, an ssh-ed25519 line")
	keepSSHSettings := flags.Bool("keep-ssh-settings", false, "keep this machine's SSH host keys and its other users' logins: for a machine Symphony did not make")
	if err := flags.Parse(args); err != nil {
		return err
	}
	driver := macuser.New(nil, nil, "", log.New(failures, "", 0))
	return runProvisioning(operatorProvisioningTimeout, func(ctx context.Context, progress io.Writer) error {
		return driver.ProvisionOperator(ctx, *authorizedKey, *keepSSHSettings, progress)
	}, progress, failures)
}

const (
	// desktopProvisioningTimeout bounds the whole provisioning: WebDriverAgentMac's build takes
	// several minutes, and Node's download is the network's.
	desktopProvisioningTimeout = 45 * time.Minute
	// operatorProvisioningTimeout bounds the operator's: every step is local.
	operatorProvisioningTimeout = 5 * time.Minute
)

// runProvisioning runs provision within timeout and writes its error, when it fails, to failures.
func runProvisioning(timeout time.Duration, provision func(context.Context, io.Writer) error, progress, failures io.Writer) error {
	ctx, cancel := context.WithTimeout(context.Background(), timeout)
	defer cancel()
	err := provision(ctx, progress)
	if err != nil {
		fmt.Fprintf(failures, "error: %v\n", err)
	}
	return err
}

// screenshot is `symphony-agent screenshot`, run as root: a PNG of the desktop on picture
// (macuser.Screenshot). `symphony host screenshot` runs it over SSH.
func screenshot(picture, failures io.Writer) error {
	driver, err := desktopUserDriver(log.New(failures, "", 0), "")
	if err == nil {
		ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
		defer cancel()
		err = driver.Screenshot(ctx, picture)
	}
	if err != nil {
		fmt.Fprintf(failures, "error: %v\n", err)
	}
	return err
}

// provisionDesktopUser ensures the desktop user name as a host VM's provisioning does: a setting that
// could not be set fails it.
func provisionDesktopUser(logger *log.Logger, name string, ensure func(context.Context) (macuser.DesktopState, error)) error {
	state, err := logDesktopUser(logger, name, ensure)
	return errors.Join(err, state.Unset)
}

// logDesktopUser ensures the desktop user name and says what it found and did.
func logDesktopUser(logger *log.Logger, name string, ensure func(context.Context) (macuser.DesktopState, error)) (macuser.DesktopState, error) {
	ctx, cancel := context.WithTimeout(context.Background(), time.Minute)
	defer cancel()
	state, err := ensure(ctx)
	switch {
	case err != nil:
		logger.Printf("the desktop user %s: %v", name, err)
	case state.NotDeveloper:
		logger.Printf("the desktop user %s is not in _developer: xcodebuild test may ask for authorization", name)
	}
	switch {
	case err != nil:
	case state.Locked:
		logger.Printf("the desktop user %s is at the desktop behind the lock screen: desktop jobs are refused until it is unlocked", name)
	case state.AtDesktop:
		logger.Printf("the desktop user %s is at the desktop", name)
	case state.Existing:
		logger.Printf("the desktop user %s, used as it is, is not at the desktop: desktop jobs are refused until a person logs it in", name)
	case state.NotOurs:
		logger.Printf("the desktop user %s was not made by the agent: its password, keychain and the auto-login are left as they are, and desktop jobs are refused until a person logs it in", name)
	default:
		logger.Printf("the desktop user %s logs in at the host's next restart (made %t, auto-login set %t): until then desktop jobs are refused", name, state.Made, state.AutoLoginSet)
	}
	return state, err
}

// setUpPlatform gives a new host VM what every one of its platform has.
func setUpPlatform(ctx context.Context, images string, withoutSysbox bool, progress io.Writer) error {
	if runtime.GOOS != "darwin" {
		return linuxsetup.SetUp{WithoutSysbox: withoutSysbox}.Run(ctx, progress)
	}
	driver, err := desktopUserDriver(log.New(progress, "", 0), "")
	if err != nil {
		return err
	}
	return driver.SetUpVM(ctx, hostvm.XcodeVersion, images, progress)
}

// githubJobs is where a Linux host VM's GitHub jobs run, in containers; nil for any other. A macOS host VM runs none: the
// Mac's own agent runs a repository's macOS jobs in its job VM (package jobvm).
func githubJobs(driver sandbox.Driver, logger *log.Logger) githubrunner.Machine {
	switch driver := driver.(type) {
	case *docker.Driver:
		containers := &githubrunner.Containers{Firewall: driver.Firewall, AgentProgram: driver.AgentProgram}
		if err := containers.Clean(context.Background()); err != nil {
			logger.Printf("what a crash left of the GitHub jobs' disks stays: %v", err)
		}
		return containers
	}
	return nil
}

// vmChecks are what a new host VM passes before it takes work.
func vmChecks(driver sandbox.Driver, agentExecutable string) []vmcheck.Check {
	switch driver := driver.(type) {
	case *docker.Driver:
		return driver.VMChecks(agentExecutable)
	case *macuser.Driver:
		return driver.VMChecks()
	}
	return nil
}

// startingDriver is what the agent's start clears and makes on a macOS host (macuser.Driver).
type startingDriver interface {
	CloseHomes(ctx context.Context)
	SweepAndroidMarks(ctx context.Context)
	DesktopUserName() string
	EnsureDesktopUser(ctx context.Context) (macuser.DesktopState, error)
	SweepDesktop(ctx context.Context)
}

// desktopFreeWithin is how long the start waits for a desktop lock another program holds: a pass or a
// job that still lives keeps it, and is left alone.
const desktopFreeWithin = time.Second

// clearWhatAgentsLeft clears, before this agent serves anything, what the agent before it left. Startup
// is a trigger: a home a desktop job had open when the agent stopped is closed now, and an Android mark no
// session holds (none lives yet) is cleared before the first report. The desktop user desktop jobs and UI
// sessions run as is made, and logged in automatically at boot: a person may have changed either since the
// last start. Then, the user known to be the agent's or not, what a pass left on its desktop is ended
// before anyone is given it.
func clearWhatAgentsLeft(ctx context.Context, driver startingDriver, logger *log.Logger) {
	driver.CloseHomes(ctx)
	driver.SweepAndroidMarks(ctx)
	_, _ = logDesktopUser(logger, driver.DesktopUserName(), driver.EnsureDesktopUser)
	sweepCtx, cancel := context.WithTimeout(context.Background(), desktopFreeWithin)
	defer cancel()
	driver.SweepDesktop(sweepCtx)
}

// linuxPackageCache is a Linux host's package cache, beside its other caches. A Mac keeps it in the agent's state folder.
const linuxPackageCache = "/var/cache/symphony-packages"

// sandboxes is the sandbox driver of the host's kind, with the runner cache it starts runners from:
// Docker on Linux, a user per sandbox on macOS, none elsewhere.
func sandboxes(proxy *egress.Proxy, logger *log.Logger, options sandboxOptions) (sandbox.Driver, *runnerrelease.Cache) {
	switch runtime.GOOS {
	case "linux":
		driver := docker.New(proxy)
		driver.Log = logger
		driver.CABundle = options.CABundle
		if program, err := os.Executable(); err == nil {
			driver.AgentProgram = program
		} else {
			logger.Printf("sandboxes have no symphony-build: the agent's own path: %v", err)
		}
		driver.StateRoot = options.StateDir
		if err := docker.RemoveLockfileCaches(docker.LockfileCacheRoot); err != nil {
			logger.Printf("the per-lockfile caches of an older agent stay: %v", err)
		}
		proxy.Packages = packagecache.New(linuxPackageCache, logger)
		return driver, &runnerrelease.Cache{Root: driver.RunnerRoot}
	case "darwin":
		executable, err := os.Executable()
		if err != nil {
			logger.Printf("no sandboxes: the agent's own path: %v", err)
			return nil, nil
		}
		jobs := &desktop.Jobs{Lock: &desktop.Lock{Path: desktop.DefaultLockPath, Holder: "symphony-agent"}}
		// /var/run is emptied at boot: the lock file is made at start, so a QA pass, not root, finds it.
		if err := jobs.Lock.Ensure(); err != nil {
			logger.Printf("the desktop lock file: %v", err)
		}
		driver := macuser.New(proxy, jobs, executable, logger)
		driver.CABundle = options.CABundle
		proxy.Packages = packagecache.New(filepath.Join(options.StateDir, "packages"), logger)
		if options.DesktopUser != "" {
			driver.UseExistingDesktopUser(options.DesktopUser)
		}
		ctx, cancel := context.WithTimeout(context.Background(), time.Minute)
		defer cancel()
		clearWhatAgentsLeft(ctx, driver, logger)
		return driver, &runnerrelease.Cache{Root: driver.RunnerRoot}
	}
	return nil, nil
}
