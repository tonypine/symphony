// symphony-agent runs on a machine Symphony hosts environments and runs on. Cloud-init installs it
// as a systemd service with the channel's address and an enrolment token in /etc/symphony-agent/;
// on a macOS host it is a launchd daemon, and runs no environments.
//
// On a Mac that runs Symphony it is the Mac's own machine (`-machine`): Symphony enrols it itself,
// with no pairing, writes its identity and address under its state folder and runs it as a launchd
// job of the person's session; it owns the Mac's host VM in tart (agent.RunMachine with tart.VM), and runs the Mac's GitHub
// jobs in a job VM of their repository's (jobvm.Machine). In a job VM, the agent's program copied to jobvm.JobStarter is
// the job starter each runner's launchd job runs (startJob).
//
// Under the name symphony-build, which a ticket's sandbox and a GitHub job have it by, it is the build store's command
// (package buildstore).
//
// On a Windows machine it is the symphony-agent service that symphony-agent-installer makes (a
// person downloads the installer from Symphony's /join page), with Symphony's address in
// C:\ProgramData\Symphony\agent\url: it waits for the pairing code a person types in the
// installer's window or on its setup page, pairs as a machine and owns the machine's host VM in
// Hyper-V (agent.RunMachine), and serves its status and setup pages on 127.0.0.1 only (the
// installer's window follows its progress on the status page). `symphony-agent tray` is the
// machine's tray icon, started at every login.
//
// `symphony-agent as-user <uid> <gid> -- <program> [arguments...]` is its own helper on macOS: it
// starts a sandbox's runner and the desktop jobs as their user (macuser.ExecAsUser).
// `symphony-agent desktop-user` makes a macOS host's desktop user and its auto-login
// (macuser.Driver.EnsureDesktopUser), as the agent does at every start: a Mac's host VM provisioning
// runs it before the VM's first restart. `symphony-agent provision-desktop` then gives that VM, once,
// what the macOS UI adapter's sessions and the desktop jobs need beyond the desktop user (Node 22,
// Automation Mode, WebDriverAgentMac signed with the VM's own certificate, its TCC grants and the
// grants file, the desktop user's pf anchor: macuser.Driver.ProvisionDesktop), and exits 1 with the
// failed step on stderr when one fails. `symphony-agent provision-operator -authorized-key <public
// key>` gives it, once, the user a person's SSH session opens as (macuser.Driver.ProvisionOperator),
// and fails the same way. `symphony-agent set-up` gives a new host VM, before all of these and before it is any host's,
// what every one of its platform has (setUp). `symphony-agent carry-host-command <session file>` is the person's end of
// `symphony host ssh <Linux host> -- <command>`, on the machine they type it on (hostcommandcli);
// `symphony-agent bound-host-command` is what the agent starts that command through on the host, which
// ends it at its time limit even with the agent dead (hostcommand.Bound). `symphony-agent read-usage` and `symphony-agent
// read-diagnostics` print, in a VM a Mac made, what it uses, reading by reading, and the diagnostics macOS wrote in it, for
// the Mac's agent (package vmusage).
package main

import (
	"context"
	"flag"
	"io"
	"log"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"time"

	"github.com/tonypine/symphony/host_agent/internal/agent"
	"github.com/tonypine/symphony/host_agent/internal/apply"
	"github.com/tonypine/symphony/host_agent/internal/capacity"
	"github.com/tonypine/symphony/host_agent/internal/channel"
	"github.com/tonypine/symphony/host_agent/internal/egress"
	"github.com/tonypine/symphony/host_agent/internal/hostcommand"
	"github.com/tonypine/symphony/host_agent/internal/hostcommandcli"
	"github.com/tonypine/symphony/host_agent/internal/hyperv"
	"github.com/tonypine/symphony/host_agent/internal/installer"
	"github.com/tonypine/symphony/host_agent/internal/jobvm"
	"github.com/tonypine/symphony/host_agent/internal/machine"
	"github.com/tonypine/symphony/host_agent/internal/packagecache"
	"github.com/tonypine/symphony/host_agent/internal/runnerrelease"
	"github.com/tonypine/symphony/host_agent/internal/sandbox/ticketvm"
	"github.com/tonypine/symphony/host_agent/internal/selfupdate"
	"github.com/tonypine/symphony/host_agent/internal/service"
	"github.com/tonypine/symphony/host_agent/internal/setup"
	"github.com/tonypine/symphony/host_agent/internal/status"
	"github.com/tonypine/symphony/host_agent/internal/tart"
	"github.com/tonypine/symphony/host_agent/internal/tray"
	"github.com/tonypine/symphony/host_agent/internal/trust"
	"github.com/tonypine/symphony/host_agent/internal/vmcheck"
	"github.com/tonypine/symphony/host_agent/internal/vmusage"
)

// version is what the agent says it is: the start of its own program's SHA-256 (programVersion), so
// the same source is the same agent in every release. A build made to differ from its source's own
// (scripts/ci/linux-host-e2e.sh) is given a name instead: -ldflags "-X main.version=...".
var version string

// programVersion is the name a build was given, else the first 12 digits of its program's digest,
// which Symphony's agent_update events and logs name the build by; "unknown" for a program that could not be read.
func programVersion(name, digest string) string {
	if name != "" {
		return name
	}
	if len(digest) < 12 {
		return "unknown"
	}
	return digest[:12]
}

func main() {
	if filepath.Base(os.Args[0]) == jobStarterName {
		os.Exit(startJob(os.Args[1:], os.Stderr))
	}
	if filepath.Base(os.Args[0]) == buildCommandName {
		os.Exit(runBuild(os.Args[1:]))
	}
	if len(os.Args) > 1 && os.Args[1] == "as-user" {
		err := execAsUser(os.Args[2:])
		os.Stderr.WriteString(err.Error() + "\n")
		os.Exit(126)
	}
	if len(os.Args) > 1 && (os.Args[1] == ticketvm.ServeCommand || os.Args[1] == ticketvm.BridgeCommand) {
		run := serveTicketVM
		if os.Args[1] == ticketvm.BridgeCommand {
			run = bridgeTicketVM
		}
		if err := run(os.Args[2:]); err != nil {
			os.Stderr.WriteString(err.Error() + "\n")
			os.Exit(1)
		}
		return
	}
	if len(os.Args) > 1 && os.Args[1] == jobvm.CapabilitiesCommand {
		if err := printVMCapabilities(os.Stdout); err != nil {
			os.Stderr.WriteString(err.Error() + "\n")
			os.Exit(1)
		}
		return
	}
	if len(os.Args) > 1 && (os.Args[1] == vmusage.ReadCommand || os.Args[1] == vmusage.DiagnosticsCommand) {
		if err := printFromVM(os.Args[1], os.Stdout, os.Stderr); err != nil {
			os.Stderr.WriteString(err.Error() + "\n")
			os.Exit(1)
		}
		return
	}
	if len(os.Args) > 1 && os.Args[1] == "desktop-user" {
		if err := ensureDesktopUser(os.Args[2:]); err != nil {
			os.Exit(1)
		}
		return
	}
	if len(os.Args) > 1 && os.Args[1] == "provision-desktop" {
		if err := provisionDesktop(os.Args[2:], os.Stdout, os.Stderr); err != nil {
			os.Exit(1)
		}
		return
	}
	if len(os.Args) > 1 && os.Args[1] == "set-up" {
		if err := setUp(os.Args[2:], os.Stdout, os.Stderr); err != nil {
			os.Exit(1)
		}
		return
	}
	if len(os.Args) > 1 && os.Args[1] == "provision-operator" {
		if err := provisionOperator(os.Args[2:], os.Stdout, os.Stderr); err != nil {
			os.Exit(1)
		}
		return
	}
	if len(os.Args) > 1 && os.Args[1] == "screenshot" {
		if err := screenshot(os.Stdout, os.Stderr); err != nil {
			os.Exit(1)
		}
		return
	}
	if len(os.Args) > 2 && os.Args[1] == "carry-host-command" {
		os.Exit(carryHostCommand(os.Args[2]))
	}
	if len(os.Args) > 2 && os.Args[1] == "carry-vm-session" {
		os.Exit(carryVMSession(os.Args[2]))
	}
	if len(os.Args) > 1 && os.Args[1] == hostcommand.BoundSubcommand {
		os.Exit(hostcommand.Bound(os.Args[2:]))
	}
	if len(os.Args) > 1 && os.Args[1] == "tray" {
		if err := tray.Run(windowsLogPath()); err != nil {
			log.Fatal(err)
		}
		return
	}
	windows := runtime.GOOS == "windows"
	configDir := flag.String("config-dir", choose(windows, windowsData("agent"), "/etc/symphony-agent"), "where cloud-init (or the Windows installer) wrote url and, for a host, enrolment-token")
	stateDir := flag.String("state-dir", choose(windows, windowsData(`agent\state`), "/var/lib/symphony-agent"), "where the agent keeps its identity and projects")
	interval := flag.Duration("interval", 30*time.Second, "time between passes")
	maxSlots := flag.Int("max-slots", 4, "the most tickets' sandboxes the host takes at once")
	asMachine := flag.Bool("machine", windows, "run as a machine that owns a host VM: in Hyper-V on Windows, in tart on a Mac")
	vmDir := flag.String("vm-dir", windowsData(`agent\vm`), "a machine's host VM: on Windows its image, disks and cloud-init seed (locked down to SYSTEM and Administrators at every start); on a Mac its owner file and tart's log")
	tartPath := flag.String("tart", "/opt/homebrew/bin/tart", "the tart a Mac's machine runs its host VM with")
	vmImage := flag.String("vm-image", tart.Image, "the macOS image a Mac's host VM is cloned from")
	desktopUser := flag.String("desktop-user", "", "macOS: a user already logged in at the desktop that desktop jobs run as, used as it is: never made, its password, keychains and the auto-login never changed, its other processes never ended (else <config dir>/desktop-user, else the agent's own symphony-desktop)")
	logPath := flag.String("log", choose(windows, windowsLogPath(), ""), "a machine's log file (empty: standard error)")
	printVersion := flag.Bool("version", false, "print the version and exit")
	flag.Parse()
	// A command this build does not know never starts a second agent beside the one that runs.
	if flag.NArg() > 0 {
		os.Stderr.WriteString("unknown command: " + flag.Arg(0) + "\n")
		os.Exit(2)
	}

	version = programVersion(version, status.ExecutableDigest())
	if *printVersion {
		os.Stdout.WriteString(version + "\n")
		return
	}

	err := service.Run(func(ctx context.Context) error {
		if *asMachine {
			return runMachine(ctx, *configDir, *stateDir, *logPath, *interval, func(board *status.Board, logger *log.Logger) (agent.VM, agent.Fleet) {
				return machineVMs(*vmDir, *tartPath, *vmImage, board, logger)
			}, machineJobVMs(runtime.GOOS, *vmDir, *tartPath, *vmImage))
		}
		logger := log.New(os.Stderr, "", 0)
		executable, digest, onTrial := ownProgram(logger)
		symphonyTrust, err := trust.Load(*configDir)
		if err != nil {
			return err
		}
		proxy := egress.New(logger)
		defer proxy.Close()
		driver, runners := sandboxes(proxy, logger, sandboxOptions{
			DesktopUser: desktopUserOption(*desktopUser, *configDir),
			CABundle:    caBundle(logger, symphonyTrust, *configDir),
			StateDir:    *stateDir,
		})
		a := &agent.Agent{
			ConfigDir:       *configDir,
			StateDir:        *stateDir,
			Interval:        *interval,
			Version:         version,
			Hostname:        os.Hostname,
			Docker:          apply.Docker,
			Machine:         machine.New(),
			Sandboxes:       driver,
			Runners:         runners,
			MaxSlots:        *maxSlots,
			HostKind:        capacity.HostKind(runtime.GOOS),
			EnvironmentsOff: runtime.GOOS == "darwin",
			Usage:           usageMeter(runtime.GOOS, logger),
			Log:             logger,
			Executable:      executable,
			Digest:          digest,
			OnTrial:         onTrial,
			Trust:           symphonyTrust,
			GitHubJobs:      githubJobs(driver, logger),
			VMChecks:        &vmcheck.Checks{ConfigDir: *configDir, StateDir: *stateDir, Of: vmChecks(driver, executable), Logf: logger.Printf, Sleep: vmcheck.Sleep},
		}
		a.VMUsage = &vmusage.Recorder{WorkIDs: a.WorkIDs}
		if runtime.GOOS == "darwin" {
			a.FindDocker = func() (string, error) { return apply.FindMacDocker(desktopUserOption(*desktopUser, *configDir)) }
		}
		return a.Run(ctx)
	})
	if err != nil {
		log.Fatal(err)
	}
}

// sandboxOptions are what the agent's options and config folder give the sandbox driver.
type sandboxOptions struct {
	// DesktopUser is a user already at the desktop that desktop jobs run as, as it is; empty for
	// the agent's own (macuser.DesktopUser).
	DesktopUser string
	// CABundle is the system's roots and Symphony's own CA as one file; empty for none.
	CABundle string
	// StateDir is the agent's state folder, where a Docker host keeps its unclosed passes.
	StateDir string
}

// desktopUserOption is the desktop user the agent is told to use as it is: the -desktop-user flag,
// else <configDir>/desktop-user, else none.
func desktopUserOption(flagged, configDir string) string {
	if name := strings.TrimSpace(flagged); name != "" {
		return name
	}
	data, err := os.ReadFile(filepath.Join(configDir, "desktop-user"))
	if err != nil {
		return ""
	}
	return strings.TrimSpace(string(data))
}

// caBundle writes, when Symphony serves hosts with its own CA, the bundle every sandbox trusts
// (trust.BundleFile in the config folder) and answers its path; "" when there is no CA. One that
// cannot be written is logged: the sandboxes then trust the system's roots only.
func caBundle(logger *log.Logger, symphonyTrust *trust.Trust, configDir string) string {
	path, err := symphonyTrust.WriteBundle(filepath.Join(configDir, trust.BundleFile), trust.SystemBundles)
	if err != nil {
		logger.Printf("the sandboxes' CA bundle: %v; a sandbox's runner cannot verify Symphony's certificate", err)
	}
	return path
}

// machineVMs are the first host VM a machine owns and those beside it: in tart on a Mac, in Hyper-V elsewhere (Windows). The
// steps of making it, and the image's bytes as they download, are on the board: the installer's
// window shows them. A Mac's provisioning output goes to logger.
func machineVMs(vmDir, tartPath, image string, board *status.Board, logger *log.Logger) (agent.VM, agent.Fleet) {
	if runtime.GOOS == "darwin" {
		vm := tart.New(vmDir, tartPath)
		vm.Image = image
		vm.Stage = board.AtVMStage
		vm.Log = logger
		return vm, tart.Fleet{First: vm}
	}
	vm := hyperv.New(vmDir, hyperv.PowerShell{Path: "powershell.exe"})
	vm.Stage = board.AtVMStage
	vm.Log = logger
	vm.Fetch = hyperv.DownloadReporting(func(done, total int64) { board.AtVMStage(hyperv.StageImage, done, total) })
	return vm, hyperv.Fleet{First: vm, Fetch: hyperv.Download}
}

// machineJobVMs are a Mac machine's job VMs (package jobvm), sized as Symphony last said (Agent.JobVMSettings); nil on
// any other system, whose machine runs no GitHub jobs.
func machineJobVMs(system, vmDir, tartPath, image string) func(func() *channel.JobVMSettings, *log.Logger) *jobvm.Machine {
	if system != "darwin" {
		return nil
	}
	return func(said func() *channel.JobVMSettings, logger *log.Logger) *jobvm.Machine {
		jobs := jobvm.New(vmDir, tartPath, image, logger)
		jobs.Settings = func() jobvm.Settings { return jobVMSettings(said()) }
		return jobs
	}
}

// jobVMSettings are what Symphony said of the job VM as package jobvm takes them: jobvm.DefaultSettings for what it
// left out.
func jobVMSettings(said *channel.JobVMSettings) jobvm.Settings {
	if said == nil {
		return jobvm.DefaultSettings
	}
	return jobvm.Settings{CPUs: said.CPU, MemoryMB: said.MemoryMB, Slots: said.Slots, CacheGB: said.CacheGB}
}

// runMachine is a machine's agent: it owns the host VMs makeVMs makes, and the job VMs makeJobs makes when it is not
// nil, with tickets' VMs beside them (ticketVMs), logs to logPath and to its status board, and serves the status and setup pages on the loopback only.
func runMachine(ctx context.Context, configDir, stateDir, logPath string, interval time.Duration, makeVMs func(*status.Board, *log.Logger) (agent.VM, agent.Fleet),
	makeJobs func(func() *channel.JobVMSettings, *log.Logger) *jobvm.Machine) error {
	board := status.NewBoard(version)
	var output io.Writer = os.Stderr
	if logPath != "" {
		file, err := openLog(logPath)
		if err != nil {
			return err
		}
		defer file.Close()
		output = file
	}
	logger := log.New(io.MultiWriter(output, board), "", log.LstdFlags)
	lockDownAgentFolders(ctx, logger, configDir, stateDir)
	executable, digest, onTrial := ownProgram(logger)
	vm, fleet := makeVMs(board, logger)
	a := &agent.Agent{
		ConfigDir:  configDir,
		StateDir:   stateDir,
		Interval:   interval,
		Version:    version,
		Hostname:   os.Hostname,
		Machine:    machine.New(),
		Kind:       "machine",
		VM:         vm,
		Fleet:      fleet,
		Board:      board,
		Log:        logger,
		Executable: executable,
		Digest:     digest,
		OnTrial:    onTrial,
	}
	a.VMUsage = &vmusage.Recorder{WorkIDs: a.WorkIDs}
	if makeJobs != nil {
		jobs := makeJobs(a.JobVMSettings, logger)
		jobs.Usage = vmusage.NewFollower(a.VMUsage, logger)
		a.GitHubJobs, jobs.Changed = jobs, a.WakeUp
		symphonyTrust, err := trust.Load(configDir)
		if err != nil {
			return err
		}
		proxy := egress.New(logger)
		defer proxy.Close()
		proxy.Packages = packagecache.New(filepath.Join(stateDir, "packages"), logger)
		a.Trust, a.HostKind = symphonyTrust, capacity.HostKind("darwin")
		a.Runners = &runnerrelease.Cache{Root: filepath.Join(stateDir, "runner-releases")}
		a.Sandboxes = ticketVMs(jobs, a.TicketVMSettings, a.WakeUp, proxy, a.Runners.Root, executable, caBundle(logger, symphonyTrust, configDir), logger)
	}
	if runtime.GOOS == "windows" && executable != "" {
		a.SetupProgram = filepath.Join(filepath.Dir(executable), installer.SetupProgram)
	}
	board.Setup = setup.Page{Machine: a, Address: status.Address}.Handler()
	go func() {
		if err := board.Serve(ctx, status.Address); err != nil {
			logger.Printf("status page: %v", err)
		}
	}()
	return a.Run(ctx)
}

// lockDownAgentFolders asserts, at every start of a Windows machine's agent, what the installer
// set: its config and state folders (its credential) readable by SYSTEM and Administrators only.
// One that fails is logged, and the agent goes on: it stays reachable to be mended.
func lockDownAgentFolders(ctx context.Context, logger *log.Logger, folders ...string) {
	if runtime.GOOS != "windows" {
		return
	}
	for _, folder := range folders {
		if err := hyperv.LockDownFolder(ctx, hyperv.PowerShell{Path: "powershell.exe"}, folder, "the agent's folder"); err != nil {
			logger.Printf("%s: %v", folder, err)
		}
	}
}

// ownProgram is the agent's own program and its SHA-256, read at start: an agent.update swaps the
// file later. A new build on trial counts this start (selfupdate.Settle); one that started
// selfupdate.MaxStarts times without ending its trial is rolled back, and the agent exits for its
// supervisor to start the old program again.
func ownProgram(logger *log.Logger) (executable, digest string, onTrial bool) {
	executable, err := os.Executable()
	if err != nil {
		logger.Printf("the agent's own program: %v; the agent cannot update itself", err)
		return "", "", false
	}
	digest = status.ExecutableDigest()
	start, err := selfupdate.Settle(executable)
	if err != nil {
		logger.Printf("agent.update: %v", err)
	}
	switch start {
	case selfupdate.RolledBack:
		logger.Printf("agent.update outcome=rolled_back: the new build started %d times without reporting; the old program is back", selfupdate.MaxStarts)
		os.Exit(selfupdate.ExitCode)
	case selfupdate.Trial:
		logger.Printf("agent.update: build %s on trial until Symphony takes its report and its command stream hears Symphony", digest)
	}
	return executable, digest, start == selfupdate.Trial
}

// openLog appends to the log at path, starting it afresh (the old one kept beside it as .1) past
// 10 MB.
func openLog(path string) (*os.File, error) {
	if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
		return nil, err
	}
	if info, err := os.Stat(path); err == nil && info.Size() > 10<<20 {
		_ = os.Rename(path, path+".1")
	}
	return os.OpenFile(path, os.O_CREATE|os.O_APPEND|os.O_WRONLY, 0o644)
}

// windowsData is a folder under C:\ProgramData\Symphony.
func windowsData(name string) string {
	root := os.Getenv("ProgramData")
	if root == "" {
		root = `C:\ProgramData`
	}
	return root + `\Symphony\` + name
}

func windowsLogPath() string { return windowsData(`logs\agent.log`) }

func choose(condition bool, yes, no string) string {
	if condition {
		return yes
	}
	return no
}

// carryHostCommand is the person's end of a command on a Linux host, for the session in the file at path
// (hostcommandcli): its exit status.
func carryHostCommand(path string) int {
	session, err := hostcommandcli.ReadSession(path)
	if err != nil {
		os.Stderr.WriteString("symphony: " + err.Error() + "\n")
		return hostcommandcli.StatusLost
	}
	status, why := hostcommandcli.Carry(context.Background(), session, os.Stdin, os.Stdout, os.Stderr)
	if why != "" {
		os.Stderr.WriteString(why + "\n")
	}
	return status
}
