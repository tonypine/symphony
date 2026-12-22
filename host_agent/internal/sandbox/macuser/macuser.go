//go:build !windows

// Package macuser is the macOS host's sandbox driver. macOS has no containers: a ticket's sandbox is
// a user account, symphony-run-<ticket>, hidden, not an admin, with no password (it never logs in),
// whose home folder (0700) is the ticket's workspace. Each run's runner starts as that user in its
// own launchd domain (`launchctl asuser`), under a Seatbelt profile (`sandbox-exec -f`) that lets it
// read nothing outside its home and the system's tools, write nothing outside its home, reach the
// network only through its own egress proxy listener on the loopback, and listen only on its
// control socket. The CPU share is lowered with `taskpolicy -c utility` (a scheduling clamp, not a
// count of cores); macOS has no memory limit for a process tree, so the memory limit is not applied.
//
// An end-to-end test (xcodebuild test, XCUITest) needs the desktop, so it is a desktop job: the runner
// asks for it on the socket beside its control socket (POST /run/desktop), and the agent builds it
// as the sandbox's user under a profile like the runner's with the test services besides, then runs
// its tests as symphony-desktop (DesktopUser), the standard user logged in at the desktop that holds
// no secrets, outside any profile, one at a time under the host's desktop lock (package desktop,
// xcodebuildTestParts). With anyone else at the desktop the job is refused. A desktop app's UI
// session is asked for on the same socket and runs the same way, as a long-lived desktop session
// (uisessions.go).
//
// The runner is the release of the run's runner tree in the agent's runner cache (runnerrelease,
// RunnerRoot), fetched from Symphony, which every sandbox reads and none writes.
//
// A credential reaches the runner only in its environment: the agent starts `launchctl asuser`
// with exactly the run's variables, which pass from process to process (the agent's own `as-user`,
// taskpolicy, sandbox-exec) to the runner. None is on a command line or on disk.
package macuser

import (
	"bytes"
	"context"
	"crypto/rand"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log"
	"maps"
	"net"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"slices"
	"sort"
	"strconv"
	"strings"
	"sync"
	"syscall"
	"time"

	"github.com/tonypine/symphony/host_agent/internal/beneath"
	"github.com/tonypine/symphony/host_agent/internal/capacity"
	"github.com/tonypine/symphony/host_agent/internal/desktop"
	"github.com/tonypine/symphony/host_agent/internal/egress"
	"github.com/tonypine/symphony/host_agent/internal/heavy"
	"github.com/tonypine/symphony/host_agent/internal/manifest"
	"github.com/tonypine/symphony/host_agent/internal/runnerrelease"
	"github.com/tonypine/symphony/host_agent/internal/sandbox"
	"github.com/tonypine/symphony/host_agent/internal/sandbox/runtimecache"
	"github.com/tonypine/symphony/host_agent/internal/status"
	"github.com/tonypine/symphony/host_agent/internal/uisession"
)

// Tools are the system's tools the driver runs, by absolute path.
type Tools struct {
	Sysadminctl string
	Dscl        string
	ID          string
	Chown       string
	Chmod       string
	Stat        string
	Pkill       string
	// Lsof and Ps name the process holding a port, for a sandbox's runner (portholder.go).
	Lsof string
	Ps   string
	// Top says what each process uses of the memory (githubjobs.go).
	Top         string
	Launchctl   string
	Taskpolicy  string
	SandboxExec string
	Xcodebuild  string
	Swift       string
	// Defaults, Createhomedir and Dseditgroup keep the desktop user (desktopuser.go).
	Defaults      string
	Createhomedir string
	Dseditgroup   string
	// Ioreg says whether the desktop is locked (desktopready.go).
	Ioreg string
	// Mise is the host's mise, which runtime fills run (runtimes.go).
	Mise string
	// DevToolsSecurity, Automationmodetool, Tar, Openssl, Security, Codesign, Csreq, Sqlite3,
	// XcodeSelect and Pfctl provision the desktop (desktopprovisioning.go).
	DevToolsSecurity   string
	Automationmodetool string
	Tar                string
	Openssl            string
	Security           string
	Codesign           string
	Csreq              string
	Sqlite3            string
	XcodeSelect        string
	Pfctl              string
	// SSHKeygen, SSHKeyscan, Sshd, Visudo and Sudo provision the operator (operatoraccess.go).
	SSHKeygen  string
	SSHKeyscan string
	Sshd       string
	Visudo     string
	Sudo       string
	// Xip, Brew and Kickstart set a new host VM up (vmsetup.go); Swiftc and Plutil check it (vmchecks.go).
	Xip       string
	Brew      string
	Kickstart string
	Swiftc    string
	Plutil    string
	// Sysctl says whether the host is a VM (githubjobs.go).
	Sysctl string
}

// SystemTools are macOS's own.
func SystemTools() Tools {
	return Tools{
		Sysadminctl:   "/usr/sbin/sysadminctl",
		Dscl:          "/usr/bin/dscl",
		ID:            "/usr/bin/id",
		Chown:         "/usr/sbin/chown",
		Chmod:         "/bin/chmod",
		Stat:          "/usr/bin/stat",
		Pkill:         "/usr/bin/pkill",
		Lsof:          "/usr/sbin/lsof",
		Ps:            "/bin/ps",
		Top:           "/usr/bin/top",
		Launchctl:     "/bin/launchctl",
		Taskpolicy:    "/usr/sbin/taskpolicy",
		SandboxExec:   "/usr/bin/sandbox-exec",
		Xcodebuild:    xcodebuildPath,
		Swift:         "/usr/bin/swift",
		Defaults:      "/usr/bin/defaults",
		Createhomedir: "/usr/sbin/createhomedir",
		Dseditgroup:   "/usr/sbin/dseditgroup",
		Ioreg:         "/usr/sbin/ioreg",
		Mise:          "/opt/homebrew/bin/mise",

		DevToolsSecurity:   "/usr/sbin/DevToolsSecurity",
		Automationmodetool: "/usr/bin/automationmodetool",
		Tar:                "/usr/bin/tar",
		Openssl:            "/usr/bin/openssl",
		Security:           "/usr/bin/security",
		Codesign:           "/usr/bin/codesign",
		Csreq:              "/usr/bin/csreq",
		Sqlite3:            "/usr/bin/sqlite3",
		XcodeSelect:        "/usr/bin/xcode-select",
		Pfctl:              "/sbin/pfctl",

		SSHKeygen:  "/usr/bin/ssh-keygen",
		SSHKeyscan: "/usr/bin/ssh-keyscan",
		Sshd:       "/usr/sbin/sshd",
		Visudo:     "/usr/sbin/visudo",
		Sudo:       "/usr/bin/sudo",

		Xip:       "/usr/bin/xip",
		Brew:      "/opt/homebrew/bin/brew",
		Kickstart: "/System/Library/CoreServices/RemoteManagement/ARDAgent.app/Contents/Resources/kickstart",
		Swiftc:    "/usr/bin/swiftc",
		Plutil:    "/usr/bin/plutil",
		Sysctl:    "/usr/sbin/sysctl",
	}
}

// Driver makes the sandboxes as user accounts.
type Driver struct {
	Proxy   *egress.Proxy
	Desktop *desktop.Jobs
	Tools   Tools
	// AsUser is the agent's own `as-user` command (ExecAsUser): its executable, then "as-user".
	AsUser []string
	// HomeRoot holds the users' homes (/Users).
	HomeRoot string
	// ControlRoot holds a folder per ticket, the user's, with the runner's control socket and the
	// desktop jobs' socket in it, and beside it the ticket's Seatbelt profiles, root's: sandbox-exec
	// reads them as the user, and any user can reach this folder.
	ControlRoot string
	// StateRoot holds a folder per ticket, root's alone: the proxy's port and the runner's log.
	StateRoot string
	// TempRoot holds a folder per ticket, the user's alone, its runner's and its desktop jobs'
	// TMPDIR (temporary): short, so the Unix sockets made in it keep under sun_path's 104 bytes.
	TempRoot string
	// ProxyPorts are the loopback ports the sandboxes' egress listeners take theirs from: every
	// sandbox's profile refuses the rest of them, the other sandboxes' (listen).
	ProxyPorts PortRange
	// RunnerRoot is the agent's runner cache (runnerrelease.Cache): a release per tree,
	// <tree>/bin/symphony_runner in each.
	RunnerRoot string
	// MiseShared is mise's system shared folder (installs/, versions/), which the host's provisioning
	// and the runtime cache fill (runtimes.go), and MiseSystemConfig mise's system config folder.
	MiseShared       string
	MiseSystemConfig string
	// RuntimeRoot is the runtime cache's own folder, root's: the fills' kept folders (store/, read by
	// every sandbox) and the versions filled (filled/).
	RuntimeRoot string
	// AdapterRoot is the host's UI adapter cache, a folder per adapter and tree (adapters.go), read
	// from AdapterRegistry.
	AdapterRoot     string
	AdapterRegistry string
	// EvidenceRoot holds what the desktop sessions' adapters write, a folder per ticket and pass
	// (uisessions.go); every folder above it must be searchable by everyone.
	EvidenceRoot string
	// GrantsFile is the OS grants the host's provisioning gave the desktop sessions (Capabilities).
	GrantsFile string
	// DesktopStepRecord is where the record of a GitHub job's step at the desktop is kept (desktop.Sessions.StepRecordPath):
	// root's alone, and kept through a restart, which a LaunchAgent the step left outlives.
	DesktopStepRecord string
	// ProvisioningPaths are the places the host's provisioning of the desktop writes (ProvisionDesktop).
	ProvisioningPaths DesktopProvisioningPaths
	// OperatorPaths are the places the host's provisioning of the operator writes (ProvisionOperator).
	OperatorPaths OperatorPaths
	// AndroidSDK is the host's Android SDK, whose emulator an Android adapter starts (emulator.go);
	// Android reads whether the host offers it.
	AndroidSDK string
	Android    capacity.AndroidEmulatorProbe
	// DesktopProcesses lists the desktop user's processes, so a QA pass ends the ones left outside
	// its login session when it takes the desktop and gives it back (desktop.Sessions.Processes):
	// only for a desktop user the agent made, never an existing one (desktopuser.go).
	DesktopProcesses func(ctx context.Context) ([]desktop.Process, error)
	// Fchown gives an open file or folder to a user; os.File.Chown when unset.
	Fchown func(file *os.File, uid, gid int) error
	// HandOver gives a home's user what the desktop user made in it (handBack); beneath.Folder.HandOver when unset.
	HandOver func(home *beneath.Folder, from, uid, gid int, bound beneath.Bound) (beneath.HandedOver, error)
	// DialControl connects to a sandbox's control socket, answered by its user; sandbox.DialControl when unset.
	DialControl func(ctx context.Context, path string, user int) (net.Conn, error)
	// Signal sends a process a signal; syscall.Kill when unset.
	Signal func(pid int, signal syscall.Signal) error
	// LoginWindowPreferences is loginwindow's preferences domain, whose autoLoginUser is the user
	// macOS logs in at boot, and KcpasswordFile the password file that auto-login reads
	// (desktopuser.go).
	LoginWindowPreferences string
	KcpasswordFile         string
	// ScriptPath is the desktop scripts' PATH (desktopready.go); "" is macOS's own tools.
	ScriptPath string
	// CABundle is the system's roots and Symphony's own CA as one file every sandbox reads, when
	// Symphony serves hosts with its own CA (caBundleEnv); empty for the system's bundle.
	CABundle string
	Log      *log.Logger

	mu       sync.Mutex
	desktops map[string]*http.Server
	// runnerEnds is how each ticket's last runner ended (RunnerEnd), until its next one starts.
	runnerEnds map[string]sandbox.RunnerEnd
	// uiSessions is each ticket's server of UI sessions, as long as its desktop socket (serveDesktop).
	uiSessions map[string]*uisession.Server
	// passesChanged tells the agent to report (RunStart.Ended, as the last start gave it); nil, the next
	// heartbeat says it. unclosed are the passes ended for a gone runner that are not closed or not checked (unclosed.go).
	passesChanged func()
	unclosedMu    sync.Mutex
	unclosed      *uisession.Unclosed
	// runnerCleanups is closed once a ticket's runner that ended has had its user's processes
	// stopped: the ticket's next StartRunner waits for it.
	runnerCleanups map[string]chan struct{}
	desktopMu      sync.Mutex
	// desktopUser names the desktop user EnsureDesktopUser keeps in place of DesktopUser: a proof's
	// scratch account.
	desktopUser string
	// homeTurns are the homes' turns, each a chan struct{} of one (takeHome).
	homeTurns sync.Map
	// migrating are the homes' users whose migration this agent runs now (migrateHome).
	migrating sync.Map
	// closingHomes is CloseHomes's walk through the homes, on its own.
	closingHomes sync.WaitGroup
	// sweeps are the homes handed back in parts, by resolved path, opens how many times a job opened each, and sweeping
	// those a sweeper goes on with (handBack), all under sweepsMu; sweepers counts the sweepers.
	sweepsMu sync.Mutex
	sweeps   map[string]*sweep
	opens    map[string]int
	sweeping map[string]bool
	sweepers sync.WaitGroup
	// existingDesktopUser: desktopUser is a user to use as it is (UseExistingDesktopUser).
	existingDesktopUser bool

	adaptersMu      sync.Mutex
	androidMu       sync.Mutex
	androidSessions map[string]int
	desktopSessions *desktop.Sessions
	fetcher         *registryFetcher

	runtimesMu sync.Mutex
	runtimes   *runtimecache.Cache

	heavySteps heavy.Queue

	// portsMu keeps two sandboxes from taking the same proxy port at once (listen).
	portsMu sync.Mutex
	// usersMu keeps two users from being made at once (addUser): sysadminctl gives each the next
	// free id, so two made together may be given the same one.
	usersMu sync.Mutex

	// lastGrantsFileError is the last error reading GrantsFile was logged with (grants), so the same
	// error is logged once, not at every report.
	grantsMu            sync.Mutex
	lastGrantsFileError string
}

// PortRange is First to Last, both in.
type PortRange struct {
	First int
	Last  int
}

func (r PortRange) holds(port int) bool { return port >= r.First && port <= r.Last }

// DefaultProxyPorts are the agent's: beside its status page (status.Address), below the ephemeral
// ports (49152 and up) the sandboxes' own servers take.
var DefaultProxyPorts = PortRange{First: 47200, Last: 47455}

// New is the driver with the host's folders.
func New(proxy *egress.Proxy, jobs *desktop.Jobs, agentExecutable string, logger *log.Logger) *Driver {
	return &Driver{
		Proxy:       proxy,
		Desktop:     jobs,
		Tools:       SystemTools(),
		AsUser:      []string{agentExecutable, "as-user"},
		HomeRoot:    "/Users",
		ControlRoot: "/var/run/symphony",
		StateRoot:   "/var/db/symphony-agent/sandboxes",
		TempRoot:    "/private/tmp/sy",
		ProxyPorts:  DefaultProxyPorts,
		RunnerRoot:  "/opt/symphony/runners",
		MiseShared:  "/usr/local/share/mise",
		// mise's own system folders: the sandboxes' mise reads them with no variable set.
		MiseSystemConfig: "/etc/mise",
		RuntimeRoot:      "/opt/symphony/runtimes",
		// The adapter cache and the evidence are root's, outside every sandbox's reach. The evidence
		// is not under /var/db/symphony-agent, root's alone (0700): the adapters that write it run as
		// the desktop or a sandbox user, who must pass through every folder above their own.
		AdapterRoot:            "/opt/symphony/adapters",
		AdapterRegistry:        adapterRegistry,
		EvidenceRoot:           "/var/db/symphony-ui-evidence",
		GrantsFile:             "/var/db/symphony-desktop-grants.json",
		DesktopStepRecord:      "/var/db/symphony-agent/desktop-step.json",
		ProvisioningPaths:      DefaultDesktopProvisioningPaths(),
		OperatorPaths:          DefaultOperatorPaths(),
		AndroidSDK:             DefaultAndroidSDK,
		Android:                androidEmulatorProbe(DefaultAndroidSDK),
		DesktopProcesses:       desktop.UserProcesses(DesktopUser),
		LoginWindowPreferences: "/Library/Preferences/com.apple.loginwindow",
		KcpasswordFile:         "/etc/kcpassword",
		Log:                    logger,
	}
}

var _ sandbox.Driver = (*Driver)(nil)
var _ sandbox.RunnerEnds = (*Driver)(nil)
var _ sandbox.HeavySteps = (*Driver)(nil)

// HeavySteps is sandbox.HeavySteps.
func (d *Driver) HeavySteps() *heavy.Queue { return &d.heavySteps }

// userPrefix starts every sandbox user's name; no other user is ever deleted.
const userPrefix = "symphony-run-"

// The files of a sandbox.
const (
	controlSocket = "control.sock"
	desktopSocket = "desktop.sock"
	proxyPortFile = "proxy-port"
	runnerLog     = "runner.log"
	// folderRights are what the sandbox user, and the desktop user while a desktop job of the
	// sandbox runs, have on a folder of the home.
	folderRights = "list,add_file,search,add_subdirectory,delete_child,readattr,writeattr,readextattr,writeextattr,readsecurity"
	// homeRights are what an earlier agent gave a home's user and the desktop user on the home and everything made in
	// it later: CloseHomes takes them back.
	homeRights = folderRights + ",file_inherit,directory_inherit"
	// fileRights are the desktop user's on a file of a home, by their folder names as chmod reads them: read, write,
	// append and the attributes, not execute. A file is run by its mode's bits, so a file made not executable (chmod
	// a-x) is not, as on any Mac; write stays, for a file of the job's a step writes (the runner's GITHUB_OUTPUT).
	fileRights     = "list,add_file,add_subdirectory,readattr,writeattr,readextattr,writeextattr,readsecurity"
	controlTimeout = 10 * time.Second
	searchPath     = "/usr/bin:/bin:/usr/sbin:/sbin:/opt/homebrew/bin:/usr/local/bin"
)

func userName(ticket string) string             { return userPrefix + ticket }
func (d *Driver) home(ticket string) string     { return filepath.Join(d.HomeRoot, userName(ticket)) }
func (d *Driver) control(ticket string) string  { return filepath.Join(d.ControlRoot, ticket) }
func (d *Driver) stateDir(ticket string) string { return filepath.Join(d.StateRoot, ticket) }

// temporary is the ticket's folder of TempRoot: a short hash of its name, so a long ticket name
// never makes its sockets' paths long.
func (d *Driver) temporary(ticket string) string {
	sum := sha256.Sum256([]byte(ticket))
	return filepath.Join(d.TempRoot, hex.EncodeToString(sum[:4]))
}

// profile is the path of one of the ticket's profiles: the runner's (kind "") or its desktop jobs'
// builds' (desktopBuildProfile: "@" is in no ticket name, so one ticket's names never match
// another's).
func (d *Driver) profile(ticket, kind string) string {
	return filepath.Join(d.ControlRoot, ticket+kind+".sb")
}

// desktopBuildProfile is the kind of the profile a desktop job's build runs under.
const desktopBuildProfile = "@desktop-build"

// account is a user's ids.
type account struct {
	name string
	uid  string
	gid  string
}

func (a account) owner() string { return a.uid + ":" + a.gid }

// Create fills the host's runtime cache with the runtimes of the run's manifest (runtimes.go),
// makes the ticket's user, its home (after the desktop user, desktopuser.go) and its folders, or
// finds them, and (again after the agent's
// restart) has the sandbox's proxy listener and desktop socket serve.
func (d *Driver) Create(ctx context.Context, spec sandbox.Spec) (sandbox.Sandbox, error) {
	ticket := spec.SandboxKey()
	if err := sandbox.CheckName(ticket); err != nil {
		return sandbox.Sandbox{}, err
	}
	box := sandbox.Sandbox{Key: ticket}
	// The run's runtimes are in the host's cache before its sandbox is made: the sandbox cannot
	// reach their download hosts.
	if err := d.fillRuntimes(ctx, spec.Manifest.Toolchain.Runtimes); err != nil {
		return box, err
	}
	user, found, err := d.lookup(ctx, userName(ticket))
	if err != nil {
		return box, err
	}
	if !found {
		if user, err = d.addAccount(ctx, userName(ticket), "Symphony run "+ticket, d.home(ticket)); err != nil {
			return box, err
		}
	}
	if user, err = d.ownGroup(ctx, user); err != nil {
		return box, err
	}
	home := d.home(ticket)
	made, err := d.ownedDir(user, d.HomeRoot, userName(ticket))
	if err != nil {
		return box, err
	}
	if made {
		// The home names the desktop user in an access entry, which chmod refuses for a user that
		// is not there.
		if _, err := d.EnsureDesktopUser(ctx); err != nil {
			return box, fmt.Errorf("the desktop user %s: %w", d.desktopUserName(), err)
		}
		if err := d.shareHome(ctx, home); err != nil {
			return box, err
		}
		if err := d.markMigrated(user.name); err != nil {
			return box, err
		}
	}
	// The desktop jobs' folders (desktopState): its HOME and TMPDIR are there before the first job,
	// which writes in them as soon as it starts.
	for _, steps := range [][]string{{".tmp"}, {desktopState}, {desktopState, desktopLibraryHome}, {desktopState, desktopTemporary}} {
		if _, err := d.ownedDir(user, d.HomeRoot, append([]string{userName(ticket)}, steps...)...); err != nil {
			return box, err
		}
	}
	if err := rootOwnedDir(d.TempRoot); err != nil {
		return box, err
	}
	if _, err := d.ownedDir(user, d.TempRoot, filepath.Base(d.temporary(ticket))); err != nil {
		return box, err
	}
	if err := rootDir(d.ControlRoot, 0o755); err != nil {
		return box, err
	}
	if _, err := d.ownedDir(user, d.ControlRoot, ticket); err != nil {
		return box, err
	}
	if err := rootDir(d.StateRoot, 0o700); err != nil {
		return box, err
	}
	if err := rootDir(d.stateDir(ticket), 0o700); err != nil {
		return box, err
	}
	port, err := d.listen(ticket, spec.Allowlist())
	if err != nil {
		return box, err
	}
	control, temporary := resolve(d.control(ticket)), resolve(d.temporary(ticket))
	profile, err := Render(Profile{
		Home:          resolve(home),
		Reads:         append(d.sandboxReads(), resolve("/var/folders"), control, temporary),
		Writes:        []string{resolve("/var/folders"), control, temporary},
		Sockets:       []string{temporary},
		Services:      runnerServices,
		ControlDir:    control,
		DesktopSocket: filepath.Join(control, desktopSocket),
		ProxyPort:     port,
		HostPorts:     d.hostPorts(port),
	})
	if err != nil {
		return box, err
	}
	if err := writeProfile(d.profile(ticket, ""), profile); err != nil {
		return box, err
	}
	if err := d.serveDesktop(ctx, ticket, user); err != nil {
		return box, fmt.Errorf("the desktop socket: %w", err)
	}
	return box, nil
}

// addAccount makes a user that is only ever started into (a ticket's, the runtime fills'): hidden,
// not an admin, no shell, no password.
func (d *Driver) addAccount(ctx context.Context, name, fullName, home string) (account, error) {
	if _, err := d.addUser(ctx, name, fullName, "-shell", "/usr/bin/false", "-home", home); err != nil {
		return account{}, err
	}
	record := "/Users/" + name
	if _, err := d.run(ctx, d.Tools.Dscl, ".", "-create", record, "IsHidden", "1"); err != nil {
		return account{}, err
	}
	// No way to authenticate as the user: it is only ever started into.
	_, _ = d.run(ctx, d.Tools.Dscl, ".", "-delete", record, "AuthenticationAuthority")
	if _, err := d.run(ctx, d.Tools.Dscl, ".", "-create", record, "Password", "*"); err != nil {
		return account{}, err
	}
	user, _, err := d.lookup(ctx, name)
	return user, err
}

// addUser makes the user name, full name fullName, with sysadminctl's other options, one user at a
// time (usersMu), and answers its ids. sysadminctl says why it made no user, as for a full name
// another user has, and still exits 0: the error says what it said.
//
// A record of the name with no user id, which a refused try leaves, is removed before and after
// (removeHalfMadeUser): left, sysadminctl refuses the name at every later try.
func (d *Driver) addUser(ctx context.Context, name, fullName string, options ...string) (account, error) {
	d.usersMu.Lock()
	defer d.usersMu.Unlock()
	if err := d.removeHalfMadeUser(ctx, name); err != nil {
		return account{}, err
	}
	args := append([]string{"-addUser", name, "-fullName", fullName}, options...)
	said, err := d.runSaying(ctx, d.Tools.Sysadminctl, args...)
	if err != nil {
		return account{}, err
	}
	user, found, err := d.lookup(ctx, name)
	if err == nil && !found {
		if said == "" {
			said = "nothing"
		}
		err = fmt.Errorf("user %s is not there after sysadminctl made it; sysadminctl said: %s", name, said)
		if removeErr := d.removeHalfMadeUser(ctx, name); removeErr != nil {
			err = fmt.Errorf("%w; the record it left could not be removed: %v", err, removeErr)
		}
	}
	return user, err
}

// removeHalfMadeUser removes the record of the user name when it has no user id: one a refused
// sysadminctl left. A user with an id, or no record, is left as it is. dscl says a key a record has
// not on standard error and exits 0; it exits 56 for no record.
func (d *Driver) removeHalfMadeUser(ctx context.Context, name string) error {
	record := "/Users/" + name
	stdout, stderr, err := d.runBoth(ctx, d.Tools.Dscl, ".", "-read", record, "UniqueID")
	switch {
	case err != nil && exitCode(err) == 56:
		return nil
	case err != nil && !strings.Contains(err.Error(), "No such key"):
		return err
	case err == nil && strings.HasPrefix(strings.TrimSpace(string(stdout)), "UniqueID:"):
		return nil
	case err == nil && !strings.Contains(stderr, "No such key"):
		return fmt.Errorf("dscl read %s's UniqueID as %q: %s", name, strings.TrimSpace(string(stdout)), stderr)
	}
	_, err = d.run(ctx, d.Tools.Dscl, ".", "-delete", record)
	return err
}

// ownGroup makes the user's primary group a group of its own, named and numbered as the user, so a
// file another account's group may read is not the sandbox's to read (staff is every account's). A
// number another group has is refused: the sandbox is not made.
func (d *Driver) ownGroup(ctx context.Context, user account) (account, error) {
	if user.gid == user.uid {
		return user, nil
	}
	record := "/Groups/" + user.name
	if _, err := d.run(ctx, d.Tools.Dscl, ".", "-read", record, "PrimaryGroupID"); err != nil {
		taken, err := d.run(ctx, d.Tools.Dscl, ".", "-search", "/Groups", "PrimaryGroupID", user.uid)
		if err != nil {
			return user, err
		}
		if strings.TrimSpace(string(taken)) != "" {
			return user, fmt.Errorf("group %s is another group's: %s gets no group of its own", user.uid, user.name)
		}
		for _, attribute := range [][]string{{"PrimaryGroupID", user.uid}, {"RealName", user.name}, {"Password", "*"}} {
			if _, err := d.run(ctx, d.Tools.Dscl, append([]string{".", "-create", record}, attribute...)...); err != nil {
				return user, err
			}
		}
	}
	if _, err := d.run(ctx, d.Tools.Dscl, ".", "-create", "/Users/"+user.name, "PrimaryGroupID", user.uid); err != nil {
		return user, err
	}
	user.gid = user.uid
	return user, nil
}

// lookup is the user's ids, found false when there is no such user.
func (d *Driver) lookup(ctx context.Context, name string) (account, bool, error) {
	uid, err := d.run(ctx, d.Tools.ID, "-u", name)
	// An id that failed any other way, as one ended by ctx, did not say the user is gone.
	var failed *commandError
	if errors.As(err, &failed) && strings.Contains(failed.stderr, "no such user") {
		return account{}, false, nil
	}
	if err != nil {
		return account{}, false, err
	}
	gid, err := d.run(ctx, d.Tools.ID, "-g", name)
	if err != nil {
		return account{}, false, err
	}
	return account{name: name, uid: strings.TrimSpace(string(uid)), gid: strings.TrimSpace(string(gid))}, true, nil
}

// ownedDir opens root, a folder of root's, and each of steps in the one before, the last made (0700) when it is not
// there, and gives that one to user. A step that is a link is refused: a folder inside the user's home is the
// user's to swap (beneath).
func (d *Driver) ownedDir(user account, root string, steps ...string) (made bool, err error) {
	last := len(steps) - 1
	parent, err := beneath.Open(root, steps[:last]...)
	if err != nil {
		return false, err
	}
	defer parent.Close()
	folder, made, err := parent.Make(steps[last])
	if err != nil {
		return false, err
	}
	defer folder.Close()
	return made, d.own(folder.File(), user)
}

// own gives an open file or folder to user.
func (d *Driver) own(file *os.File, user account) error {
	uid, uidErr := strconv.Atoi(user.uid)
	gid, gidErr := strconv.Atoi(user.gid)
	if err := errors.Join(uidErr, gidErr); err != nil {
		return fmt.Errorf("the owner of %s: %w", file.Name(), err)
	}
	if d.Fchown != nil {
		return d.Fchown(file, uid, gid)
	}
	return file.Chown(uid, gid)
}

// shareHome lets everything made in the home carry the desktop user's rights (desktopInherited)
// without giving it the home itself: it reaches nothing in the home but while one of the home's
// desktop jobs runs (openHome). The home's own user has no entry: what it makes is its own, under
// plain modes, so a folder it makes read-only is read-only to it, as on any Mac. What the desktop
// user makes there is handed back to it when the job ends (handBack).
func (d *Driver) shareHome(ctx context.Context, home string) error {
	for _, entry := range d.desktopInherited() {
		if _, err := d.run(ctx, d.Tools.Chmod, "+a", entry, home); err != nil {
			return err
		}
	}
	return nil
}

// The desktop user's entries on a sandbox's home. desktopInherited stays: it is inherited by what
// is made in the home (only_inherit), and gives nothing on the home itself, so without the home's
// search right nothing in it is reached. desktopOpen is that right, the home's only, which the
// desktop user holds while one of the sandbox's desktop jobs runs, under the desktop lock.
//
// desktopInherited is two entries: a folder's rights for folders, and fileRights for files. The files' entry is
// inherited by folders too (directory_inherit), and gives them nothing the folders' does not, so it reaches the files
// at any depth.
func (d *Driver) desktopInherited() []string {
	user := "user:" + d.desktopUserName() + " allow "
	return []string{user + folderRights + ",directory_inherit,only_inherit", user + fileRights + ",file_inherit,directory_inherit,only_inherit"}
}

func (d *Driver) desktopOpen() string {
	return "user:" + d.desktopUserName() + " allow " + folderRights
}

// openHome answers how a desktop job or a QA pass of owner's takes owner's home, a sandbox's or a GitHub job's, and
// opens it to the desktop user. hold takes the home before the job waits for the desktop lock (desktop.Job.Home), so
// a home still held (its last job's hand-back, the agent's start: CloseHomes) keeps only that home's jobs waiting, and
// never the desktop. open runs once the job holds the desktop lock and the desktop user is still the one at the desktop;
// the close it answers takes the home back, at once, before the lock is given back. What hold answers runs once the job
// is over, the lock given back and the job answered: it gives the home's user what the desktop user made there
// (handBack), when open opened it, then gives the home up. The desktop user, without the home's search right by then,
// makes nothing more in it, and the home's next job waits at its hold until the hand-back is done, so no walk gives
// away what a desktop job is making.
func (d *Driver) openHome(owner, home string) (hold desktop.HomeHold, open func() (func(), error)) {
	var console, user account
	var opened bool
	hold = func(ctx context.Context) (func(), string, error) {
		release, err := d.takeHome(ctx, home)
		if err != nil {
			return nil, "", fmt.Errorf("the home of %s is still held (a hand-back, the agent's start): %w", owner, err)
		}
		return func() {
			defer release()
			if opened {
				if err := d.handBack(home, console, user); err != nil {
					d.Log.Printf("%s: what the desktop user made in the home is not all the home's user's: %v", owner, err)
				}
			}
		}, d.handBackNote(home), nil
	}
	open = func() (func(), error) {
		ctx, cancel := context.WithTimeout(context.Background(), controlTimeout)
		defer cancel()
		var err error
		if console, user, err = d.openFor(ctx, owner, home); err != nil {
			return nil, err
		}
		opened = true
		d.opened(home)
		return func() {
			ctx, cancel := context.WithTimeout(context.Background(), controlTimeout)
			defer cancel()
			if err := d.takeBackHome(ctx, home, d.desktopOpen()); err != nil {
				// A home the desktop user may still reach is not handed back: what it makes there would be
				// given away with the rest. The next take-back (the home's next job, the agent's start) hands back.
				opened = false
				d.Log.Printf("%s: the desktop user keeps the home after its desktop job, so it is not handed back: %v", owner, err)
			}
		}, nil
	}
	return hold, open
}

// openFor gives the desktop user home, the user named owner's, when the desktop user is still the one at the desktop,
// and answers both accounts.
func (d *Driver) openFor(ctx context.Context, owner, home string) (console, user account, err error) {
	console, found, err := d.consoleUser(ctx)
	if err != nil {
		return console, user, err
	} else if !found || console.name != d.desktopUserName() {
		return console, user, fmt.Errorf("%s left the desktop before the job ran", d.desktopUserName())
	}
	if user, found, err = d.lookup(ctx, owner); err != nil {
		return console, user, err
	} else if !found {
		return console, user, fmt.Errorf("the home's user %s is not there", owner)
	}
	_, err = d.run(ctx, d.Tools.Chmod, "+a", d.desktopOpen(), home)
	return console, user, err
}

// takeHome takes home's turn, waiting until ctx ends, and answers how to give it up: a home is held by one at a time,
// a desktop job or pass from its hold to the end of its hand-back (openHome), the agent's start (CloseHomes), or a GitHub
// job's account being readied (ensureAccount).
func (d *Driver) takeHome(ctx context.Context, home string) (release func(), err error) {
	turn, _ := d.homeTurns.LoadOrStore(resolve(home), make(chan struct{}, 1))
	select {
	case turn.(chan struct{}) <- struct{}{}:
		var once sync.Once
		return func() { once.Do(func() { <-turn.(chan struct{}) }) }, nil
	case <-ctx.Done():
		return nil, ctx.Err()
	}
}

// endingLeftovers is open whose close ends what the desktop user still runs before it closes, as a GitHub step's does
// (openStep): a process of the job's left running could make more in the home after its hand-back.
func (d *Driver) endingLeftovers(open func() (func(), error)) func() (func(), error) {
	return func() (func(), error) {
		close, err := open()
		if err != nil {
			return nil, err
		}
		return func() {
			if err := d.sessions().EndLeftovers(); err != nil {
				d.Log.Printf("what a desktop job left at the desktop: %v", err)
			}
			close()
		}, nil
	}
}

// The bound of a part of a hand-back: the names it looks at and the time it takes, at most. A home past it is handed back
// in parts (handBack), one at a time with the home's jobs, and the home's desktop jobs say so first in their output
// meanwhile (handBackNote).
var (
	handBackEntries = 2_000_000
	handBackWithin  = 5 * time.Minute
)

// sweep is a hand-back of a home in parts: where its next part goes on ("" the start), and how many times a job had
// opened the home when it began (openHome).
type sweep struct {
	next   string
	opened int
}

// handBack gives user, the home's, everything in home the desktop user made (beneath.Folder.HandOver): its desktop job
// has ended, and the home's user works on what it left as on its own. What the job ran is ended first (a GitHub step's
// close, a ticket's desktop job's close: endingLeftovers; a pass's end), and the desktop user has lost the home's search
// right, so nothing more is made in it meanwhile. Its caller holds the home (takeHome).
//
// A home its bound stops is handed back in parts: a sweeper goes on with the next part on its own, the home taken for
// each, so the home's jobs go between them, and the next part goes on where the last stopped. A sweep that reached the
// end while a job opened the home since it began goes over the whole home once more: what the job made before where the
// sweep had got to is not looked at otherwise. So a home is all handed back once its jobs stop.
func (d *Driver) handBack(home string, desktopUser, user account) error {
	done, err := d.handBackPart(home, desktopUser, user)
	if !done {
		d.sweepOn(home, desktopUser, user)
	}
	return err
}

// handBackPart is one part of home's sweep, its caller holding the home, and answers whether the sweep is done.
func (d *Driver) handBackPart(home string, desktopUser, user account) (done bool, err error) {
	from, fromErr := strconv.Atoi(desktopUser.uid)
	uid, uidErr := strconv.Atoi(user.uid)
	gid, gidErr := strconv.Atoi(user.gid)
	if err := errors.Join(fromErr, uidErr, gidErr); err != nil {
		return true, err
	}
	folder, err := beneath.Open(filepath.Dir(home), filepath.Base(home))
	if err != nil {
		return true, err
	}
	defer folder.Close()
	key := resolve(home)
	d.sweepsMu.Lock()
	if d.sweeps == nil {
		d.sweeps, d.opens, d.sweeping = map[string]*sweep{}, map[string]int{}, map[string]bool{}
	}
	part := d.sweeps[key]
	if part == nil {
		part = &sweep{opened: d.opens[key]}
		d.sweeps[key] = part
	}
	bound := beneath.Bound{Entries: handBackEntries, Until: time.Now().Add(handBackWithin), From: part.next}
	d.sweepsMu.Unlock()
	handOver := d.HandOver
	if handOver == nil {
		handOver = func(home *beneath.Folder, from, uid, gid int, bound beneath.Bound) (beneath.HandedOver, error) {
			return home.HandOver(from, uid, gid, bound)
		}
	}
	walk, err := handOver(folder, from, uid, gid, bound)
	d.sweepsMu.Lock()
	defer d.sweepsMu.Unlock()
	switch {
	case walk.Next != "":
		part.next = walk.Next
		return false, err
	case d.opens[key] != part.opened:
		part.next, part.opened = "", d.opens[key]
		return false, err
	}
	delete(d.sweeps, key)
	return true, err
}

// sweepOn goes on with home's sweep on its own, one part at a time, each holding the home, until it is done; one at a
// time for a home.
func (d *Driver) sweepOn(home string, desktopUser, user account) {
	key := resolve(home)
	d.sweepsMu.Lock()
	if d.sweeping[key] {
		d.sweepsMu.Unlock()
		return
	}
	d.sweeping[key] = true
	d.sweepsMu.Unlock()
	d.sweepers.Add(1)
	go func() {
		defer d.sweepers.Done()
		for {
			release, _ := d.takeHome(context.Background(), home)
			d.sweepsMu.Lock()
			_, going := d.sweeps[key]
			if !going {
				// Done by a part a job's hand-back ran meanwhile.
				delete(d.sweeping, key)
			}
			d.sweepsMu.Unlock()
			if !going {
				release()
				return
			}
			done, err := d.handBackPart(home, desktopUser, user)
			release()
			if err != nil && !errors.Is(err, beneath.ErrBounded) {
				d.Log.Printf("%s: what the desktop user made in the home is not all the home's user's: %v", user.name, err)
			}
			if done {
				d.sweepsMu.Lock()
				delete(d.sweeping, key)
				d.sweepsMu.Unlock()
				return
			}
		}
	}()
}

// opened counts a desktop job's open of home: a sweep that began before it goes over the home once more (handBack).
func (d *Driver) opened(home string) {
	d.sweepsMu.Lock()
	defer d.sweepsMu.Unlock()
	if d.opens == nil {
		d.sweeps, d.opens, d.sweeping = map[string]*sweep{}, map[string]int{}, map[string]bool{}
	}
	d.opens[resolve(home)]++
}

// handBackNote is what a desktop job of home's says first in its output while the home is handed back in parts, ""
// when it is not.
func (d *Driver) handBackNote(home string) string {
	d.sweepsMu.Lock()
	defer d.sweepsMu.Unlock()
	if d.sweeps[resolve(home)] == nil {
		return ""
	}
	return fmt.Sprintf("symphony: what the desktop user made in this home is not all handed back to its user yet: it is "+
		"handed back in parts (each at most %d names, %s), between the home's jobs, until it is all", handBackEntries, handBackWithin)
}

// handBackAll is handBack for the home of the user named owner, the accounts looked up first: the agent's start, a
// GitHub job's start.
func (d *Driver) handBackAll(ctx context.Context, home, owner string) error {
	ctx, cancel := context.WithTimeout(ctx, controlTimeout)
	defer cancel()
	desktopUser, desktopFound, err := d.lookup(ctx, d.desktopUserName())
	if err != nil || !desktopFound {
		return err
	}
	user, found, err := d.lookup(ctx, owner)
	if err != nil || !found {
		return err
	}
	return d.handBack(home, desktopUser, user)
}

// takeBackHome removes entries, the desktop user's, from home, and gives the home desktopInherited again: chmod -a
// takes the rights it names from every entry of the user's that has them, desktopInherited's too, and what is made in the
// home after would not carry the desktop user's rights. chmod +a adds no entry the home has already.
func (d *Driver) takeBackHome(ctx context.Context, home string, entries ...string) error {
	var errs []error
	for _, entry := range entries {
		if _, err := d.run(ctx, d.Tools.Chmod, "-a", entry, home); err != nil && !noSuchEntry(err) {
			errs = append(errs, err)
		}
	}
	for _, entry := range d.desktopInherited() {
		if _, err := d.run(ctx, d.Tools.Chmod, "+a", entry, home); err != nil {
			errs = append(errs, err)
		}
	}
	return errors.Join(errs...)
}

// noSuchEntry is chmod -a's failure on a home without the entry, the one an earlier -a took it from too: nothing is left open.
func noSuchEntry(err error) bool {
	var failed *commandError
	return errors.As(err, &failed) && (strings.Contains(failed.stderr, "Entry not found") || strings.Contains(failed.stderr, "No ACL present"))
}

// CloseHomes takes back from the desktop user every home a desktop job had open when the agent last stopped (openHome),
// and the whole home sandboxes made before the job-only grant gave it, before it answers: the agent runs it at start,
// before it serves, and no job of another ticket's reaches a home left open. Then, on their own, a home beside the other,
// it hands back what a job the stop cut short made there and migrates the home once (migrateHome), each home held
// (takeHome) until it is done, so the agent serves at once. A desktop job or pass of a home not done yet waits for it
// at its hold, before the desktop lock (openHome), and a GitHub job of the home at its account's readying
// (ensureAccount), as long as each waits; the others run.
func (d *Driver) CloseHomes(ctx context.Context) {
	entries, err := os.ReadDir(d.HomeRoot)
	if err != nil {
		d.Log.Printf("sandboxes' homes: %v", err)
		return
	}
	for _, entry := range entries {
		if !entry.IsDir() || !strings.HasPrefix(entry.Name(), userPrefix) && !strings.HasPrefix(entry.Name(), githubPrefix) {
			continue
		}
		name, home := entry.Name(), filepath.Join(d.HomeRoot, entry.Name())
		release, err := d.takeHome(ctx, home)
		if err != nil {
			d.Log.Printf("%s: the home is not closed at the agent's start: %v", name, err)
			continue
		}
		// The home's user's own entry, which an earlier agent gave a ticket's home, goes too.
		takeBack, cancel := context.WithTimeout(context.Background(), controlTimeout)
		if err := d.takeBackHome(takeBack, home, d.desktopOpen(), "user:"+d.desktopUserName()+" allow "+homeRights,
			"user:"+name+" allow "+homeRights); err != nil {
			d.Log.Printf("%s: %v", name, err)
		}
		cancel()
		d.closingHomes.Add(1)
		go func() {
			defer d.closingHomes.Done()
			defer release()
			d.closeHome(name, home)
		}()
	}
}

// closeHome is the rest of CloseHomes for the home of the user named name, which its caller holds, the home taken back:
// what a desktop job the agent's stop cut short made there is handed back, then the home is migrated.
func (d *Driver) closeHome(name, home string) {
	if err := d.handBackAll(context.Background(), home, name); err != nil {
		d.Log.Printf("%s: what the desktop user made in the home is not all the home's user's: %v", name, err)
	}
	ctx, cancel := context.WithTimeout(context.Background(), controlTimeout)
	user, found, err := d.lookup(ctx, name)
	cancel()
	if err != nil {
		d.Log.Printf("%s: %v", name, err)
	} else if found {
		d.migrateHome(context.Background(), home, user)
	}
}

// migrateScript is run as a home's user, in it ($HOME), until it is done once (migrateHome). An earlier agent gave what
// is made in the home an entry of its user's ($1), which made a folder it made read-only writable to it all the same,
// and one of the desktop user's ($2), with execute on a file; both are inherited by what was made since, where a reset of
// the home's own entries does not reach. So, in everything in the home:
//   - the user's own entry goes;
//   - on a file, the desktop user's old entry loses execute (chmod -a takes the rights it names from each entry that has
//     them), which leaves it what a file is given now (fileRights). A file without it (a keychain, .ssh) gets none;
//   - on a folder with the old entry (search and file_inherit in one), the two entries of now ($3 folderRights with
//     directory_inherit, $4 fileRights inherited by files) come first, then the old one goes, by its place
//     (migrateFolders), as removing it by its rights would take the new one's too.
//
// So the desktop user never lacks a right meanwhile, and a run cut short is done again from where it was: what was
// migrated has nothing more to change. It follows no link and crosses no mount (find -x); what is not the user's to
// change (the agent's own) keeps its entries.
const migrateScript = `cd "$HOME" || exit 1
account="user:$1"; export desktop="user:$2" folder="$3" file="$4"
find -x . -mindepth 1 \( -type f -o -type d \) -exec chmod -h -a "$account allow $3" {} + 2> /dev/null
find -x . -mindepth 1 -type f -exec chmod -h -a "$desktop allow execute" {} + 2> /dev/null
find -x . -mindepth 1 -type d -exec /bin/sh -c "$5" migrate-folders {} +
exit 0`

// migrateFolders is migrateScript's for the folders it is given: those with the old entry get the two of now, then lose
// the old one, by its place in the folder's entries (ls -le numbers them).
const migrateFolders = `old() { ls -led -- "$1" 2> /dev/null | awk -v who=" $desktop inherited allow " 'index($0, who) && /search/ && /file_inherit/ { sub(/:.*/, ""); print $1; exit }'; }
for f; do
  [ -n "$(old "$f")" ] || continue
  chmod +a "$desktop allow $folder,directory_inherit" "$f" 2> /dev/null &&
    chmod +a "$desktop allow $file,file_inherit,directory_inherit,only_inherit" "$f" 2> /dev/null || continue
  while i=$(old "$f"); [ -n "$i" ]; do chmod -a# "$i" "$f" 2> /dev/null || break; done
done
exit 0`

// A migration's bound: migrateWithin a try, migrateTries tries, one at each start (and a GitHub job's account's
// readying) until one is done; past the last it is logged and not tried again.
var (
	migrateWithin = 15 * time.Minute
	migrateTries  = 3
)

// migrated is the folder of the homes that need no migration, root's alone: a home's user can neither mark its home
// migrated nor take the mark away. <name>.tries counts the tries that failed.
func (d *Driver) migrated() string { return filepath.Join(filepath.Dir(d.StateRoot), "migrated-homes") }

// markMigrated marks the home of the user named name migrated, with why: a home made by this agent needs no migration.
func (d *Driver) markMigrated(name string) error {
	if err := rootDir(d.migrated(), 0o700); err != nil {
		return err
	}
	return os.WriteFile(filepath.Join(d.migrated(), name), nil, 0o600)
}

// migrateHome runs migrateScript in home, as user, until a try is done: its caller holds the home (takeHome). As the
// user, not root: what it changes it could change itself, whatever a link in the home leads to. The script runs in a
// process group of its own, killed whole past migrateWithin.
//
// A run outlives the agent that started it when the agent stops (its own process group): its group is kept in
// <name>.pgid while it runs, and the next migration of the home kills what of that group still runs as the user, and
// counts it as a try that failed. It also holds <name>.lock, which the run's processes keep held while any lives: a run
// that still holds it (one whose group could not be killed) is left to end, and the migration is not tried meanwhile, nor
// counted. So two runs never change the same home's entries at once (chmod -a# takes an entry by its place).
func (d *Driver) migrateHome(ctx context.Context, home string, user account) {
	marker := filepath.Join(d.migrated(), user.name)
	if _, err := os.Stat(marker); err == nil {
		return
	}
	if err := rootDir(d.migrated(), 0o700); err != nil {
		d.Log.Printf("%s: the home's migration: %v", user.name, err)
		return
	}
	lock, err := os.OpenFile(marker+".lock", os.O_RDWR|os.O_CREATE, 0o600)
	if err != nil {
		d.Log.Printf("%s: the home's migration: %v", user.name, err)
		return
	}
	defer lock.Close()
	locked := func() bool { return syscall.Flock(int(lock.Fd()), syscall.LOCK_EX|syscall.LOCK_NB) == nil }
	if !locked() {
		if _, ours := d.migrating.Load(user.name); ours {
			d.Log.Printf("%s: the home's migration is not tried now: a run of it still holds its lock", user.name)
			return
		}
		// An earlier agent's run, which holds the lock while any of its processes lives.
		if d.endOrphanedMigration(user) && d.migrationFailed(user, "a run an earlier agent started did not end") {
			return
		}
		for range 50 {
			if locked() {
				break
			}
			time.Sleep(100 * time.Millisecond)
		}
		if !locked() {
			d.Log.Printf("%s: the home's migration is not tried now: a run of it still holds its lock", user.name)
			return
		}
	} else if d.endOrphanedMigration(user) && d.migrationFailed(user, "a run an earlier agent started did not end") {
		// An earlier agent's run that let the lock go (it ended, or its processes dropped it) did not end as done.
		return
	}
	d.migrating.Store(user.name, true)
	defer d.migrating.Delete(user.name)
	caller := ctx
	ctx, cancel := context.WithTimeout(ctx, migrateWithin)
	defer cancel()
	argv := append([]string{d.Tools.Launchctl, "asuser", user.uid}, d.AsUser...)
	argv = append(argv, user.uid, user.gid, "--", "/bin/sh", "-c", migrateScript, "migrate", user.name, d.desktopUserName(),
		folderRights, fileRights, migrateFolders)
	command := exec.CommandContext(ctx, argv[0], argv[1:]...)
	command.Dir, command.Env, command.WaitDelay = "/", []string{"HOME=" + home, "PATH=/usr/bin:/bin"}, time.Second
	command.SysProcAttr = &syscall.SysProcAttr{Setpgid: true}
	command.Cancel = func() error { return syscall.Kill(-command.Process.Pid, syscall.SIGKILL) }
	// The run's processes hold the lock with the agent, and alone once it is gone.
	command.ExtraFiles = []*os.File{lock}
	var said bytes.Buffer
	command.Stdout, command.Stderr = &said, &said
	if err = command.Start(); err == nil {
		if writeErr := os.WriteFile(marker+".pgid", []byte(strconv.Itoa(command.Process.Pid)+"\n"), 0o600); writeErr != nil {
			d.Log.Printf("%s: the migration's process group is not kept: %v", user.name, writeErr)
		}
		err = command.Wait()
		_ = os.Remove(marker + ".pgid")
	}
	if err == nil {
		if err := d.markMigrated(user.name); err != nil {
			d.Log.Printf("%s: the home could not be marked migrated: %v", user.name, err)
		}
		_ = os.Remove(marker + ".tries")
		return
	}
	if caller.Err() != nil {
		// Its caller ended first (a GitHub job's start that gave up): not a try of its own, done again at the next.
		d.Log.Printf("%s: the home's migration was cut short by its caller: %v", user.name, caller.Err())
		return
	}
	d.migrationFailed(user, fmt.Sprintf("%v: %s", err, strings.TrimSpace(said.String())))
}

// endOrphanedMigration kills what still runs, as user, of the migration run whose group <name>.pgid keeps (one the agent
// that started it did not see end), and answers whether there was such a run. A process of the group that is not the
// user's (its number taken again since) is left alone.
func (d *Driver) endOrphanedMigration(user account) bool {
	kept := filepath.Join(d.migrated(), user.name+".pgid")
	data, err := os.ReadFile(kept)
	if err != nil {
		return false
	}
	defer os.Remove(kept)
	pgid, err := strconv.Atoi(strings.TrimSpace(string(data)))
	if err != nil || pgid <= 1 {
		return true
	}
	ctx, cancel := context.WithTimeout(context.Background(), controlTimeout)
	defer cancel()
	for range 50 {
		output, err := d.run(ctx, d.Tools.Ps, "-axo", "pid=,pgid=,uid=")
		if err != nil {
			d.Log.Printf("%s: the migration an earlier agent started could not be looked for: %v", user.name, err)
			return true
		}
		var running []int
		for _, line := range strings.Split(string(output), "\n") {
			fields := strings.Fields(line)
			if len(fields) == 3 && fields[1] == strconv.Itoa(pgid) && fields[2] == user.uid {
				if pid, err := strconv.Atoi(fields[0]); err == nil {
					running = append(running, pid)
				}
			}
		}
		if len(running) == 0 {
			return true
		}
		for _, pid := range running {
			_ = syscall.Kill(pid, syscall.SIGKILL)
		}
		time.Sleep(100 * time.Millisecond)
	}
	d.Log.Printf("%s: the migration an earlier agent started still runs after it was killed", user.name)
	return true
}

// migrationFailed counts a try of user's home's migration that failed, saying why, and answers whether it was the last:
// past migrateTries the home is marked migrated, what is left logged and not tried again.
func (d *Driver) migrationFailed(user account, why string) (last bool) {
	marker := filepath.Join(d.migrated(), user.name)
	tries := 1
	if kept, readErr := os.ReadFile(marker + ".tries"); readErr == nil {
		if before, convErr := strconv.Atoi(strings.TrimSpace(string(kept))); convErr == nil {
			tries = before + 1
		}
	}
	d.Log.Printf("%s: the home's entries of an earlier agent are not all migrated (try %d of %d): %s", user.name, tries, migrateTries, why)
	if tries >= migrateTries {
		d.Log.Printf("%s: the home's migration is not tried again after %d tries: what is left keeps an earlier agent's entries", user.name, tries)
		if err := d.markMigrated(user.name); err != nil {
			d.Log.Printf("%s: the home could not be marked migrated: %v", user.name, err)
		}
		_ = os.Remove(marker + ".tries")
		return true
	}
	if err := os.WriteFile(marker+".tries", []byte(strconv.Itoa(tries)+"\n"), 0o600); err != nil {
		d.Log.Printf("%s: the home's failed try could not be counted: %v", user.name, err)
	}
	return false
}

// consoleUser is the user logged in at the desktop, found false when no one is.
func (d *Driver) consoleUser(ctx context.Context) (account, bool, error) {
	output, err := d.run(ctx, d.Tools.Stat, "-f", "%Su", "/dev/console")
	if err != nil {
		return account{}, false, err
	}
	name := strings.TrimSpace(string(output))
	if name == "" || name == "root" || name == "loginwindow" || strings.HasPrefix(name, "_") {
		return account{}, false, nil
	}
	return d.lookup(ctx, name)
}

// rootDir makes dir, root's, with mode.
// writeProfile writes a profile, root's and readable by all, in place of whatever the path held: the
// folder is root's, so no one else can have put a link there.
func writeProfile(path, text string) error {
	if err := os.Remove(path); err != nil && !os.IsNotExist(err) {
		return err
	}
	file, err := os.OpenFile(path, os.O_WRONLY|os.O_CREATE|os.O_EXCL, 0o644)
	if err != nil {
		return err
	}
	if _, err := file.WriteString(text); err != nil {
		file.Close()
		return err
	}
	return file.Close()
}

// rootOwnedDir makes dir (0755) when it is not there; one there must be a folder of root's, not a
// link: dir may be in a folder anyone writes (/private/tmp), where another user could have made it
// first.
func rootOwnedDir(dir string) error {
	if err := os.Mkdir(dir, 0o755); err != nil && !os.IsExist(err) {
		return err
	}
	info, err := os.Lstat(dir)
	if err != nil {
		return err
	}
	if stat, ok := info.Sys().(*syscall.Stat_t); !info.IsDir() || !ok || int(stat.Uid) != os.Geteuid() {
		return fmt.Errorf("%s is not a folder of the agent's own: move it away", dir)
	}
	return os.Chmod(dir, 0o755)
}

func rootDir(dir string, mode os.FileMode) error {
	if err := os.MkdirAll(dir, mode); err != nil {
		return err
	}
	return os.Chmod(dir, mode)
}

// listen has the sandbox's own proxy listener serve its allowlist, on a port of ProxyPorts, the one
// it had before when it is still its own (its runner's profile and environment name it), and
// answers the port. A port another sandbox's state names is that sandbox's, even while the agent,
// just restarted, does not listen on it yet; a port something else holds is skipped.
func (d *Driver) listen(ticket string, allowlist []string) (int, error) {
	if d.ProxyPorts.First <= 0 || d.ProxyPorts.Last < d.ProxyPorts.First {
		return 0, fmt.Errorf("the sandbox's egress listener: no proxy port range (%d-%d)", d.ProxyPorts.First, d.ProxyPorts.Last)
	}
	d.portsMu.Lock()
	defer d.portsMu.Unlock()
	taken := d.takenProxyPorts(ticket)
	candidates := make([]int, 0, d.ProxyPorts.Last-d.ProxyPorts.First+2)
	before := d.proxyPort(ticket)
	if d.ProxyPorts.holds(before) && !taken[before] {
		candidates = append(candidates, before)
	} else if before > 0 && !taken[before] {
		// A port from before the range: its listener, if still open, goes.
		d.Proxy.CloseListener("127.0.0.1:" + strconv.Itoa(before))
	}
	for port := d.ProxyPorts.First; port <= d.ProxyPorts.Last; port++ {
		if !taken[port] {
			candidates = append(candidates, port)
		}
	}
	for _, port := range candidates {
		if _, err := d.Proxy.ListenAllowing("127.0.0.1:"+strconv.Itoa(port), allowlist); err != nil {
			continue
		}
		return port, os.WriteFile(filepath.Join(d.stateDir(ticket), proxyPortFile), []byte(strconv.Itoa(port)+"\n"), 0o600)
	}
	return 0, fmt.Errorf("the sandbox's egress listener: no free port in %d-%d", d.ProxyPorts.First, d.ProxyPorts.Last)
}

// takenProxyPorts are the proxy ports the other sandboxes' state names.
func (d *Driver) takenProxyPorts(ticket string) map[int]bool {
	taken := map[int]bool{}
	entries, _ := os.ReadDir(d.StateRoot)
	for _, entry := range entries {
		if entry.Name() != ticket {
			taken[d.proxyPort(entry.Name())] = true
		}
	}
	return taken
}

// hostPorts are the loopback ports a sandbox whose proxy listens on port does not reach: the
// system's, the agent's status page and the other sandboxes' proxies.
func (d *Driver) hostPorts(port int) []int {
	ports := append(slices.Clone(systemLoopbackPorts), statusPort())
	for other := d.ProxyPorts.First; other <= d.ProxyPorts.Last; other++ {
		if other != port {
			ports = append(ports, other)
		}
	}
	return ports
}

func statusPort() int {
	_, text, _ := net.SplitHostPort(status.Address)
	port, _ := strconv.Atoi(text)
	return port
}

// proxyPort is the sandbox's proxy port, 0 when it has none.
func (d *Driver) proxyPort(ticket string) int {
	text, err := os.ReadFile(filepath.Join(d.stateDir(ticket), proxyPortFile))
	if err != nil {
		return 0
	}
	port, _ := strconv.Atoi(strings.TrimSpace(string(text)))
	return port
}

// caBundle is the system's root certificates as one file, under /private/etc, which every sandbox
// reads. A tool that asks the Security framework for the roots instead needs securityd, which the
// profile does not reach (the keychains): OTP's public_key:cacerts_get/0 runs `security` and finds
// no certificate, so Mix and Hex cannot fetch. caBundleEnv names the file for what reads it from a
// variable: Mix and Hex (HEX_CACERTS_PATH), OpenSSL's tools and the runner itself, an OTP release,
// for its calls to Symphony (SSL_CERT_FILE). Node, Python's
// certifi and the system's curl carry or find their roots without securityd, so they need none.
//
// When Symphony serves hosts with its own CA, CABundle is the system's roots and that CA as one file
// (trust.Trust.WriteBundle, under /private/etc too), named in its place, and to Node and git as well
// (NODE_EXTRA_CA_CERTS, GIT_SSL_CAINFO): the runner's calls to Symphony trust it, and so does its
// clone and push over Symphony's git (/run-api/<run>/git). Apple's git reads its roots from the
// Security framework unless GIT_SSL_CAINFO names a file: it never reads SSL_CERT_FILE.
const caBundle = "/etc/ssl/cert.pem"

func (d *Driver) caBundleEnv() []string {
	if d.CABundle == "" {
		return []string{"HEX_CACERTS_PATH=" + caBundle, "SSL_CERT_FILE=" + caBundle}
	}
	return []string{"HEX_CACERTS_PATH=" + d.CABundle, "SSL_CERT_FILE=" + d.CABundle, "NODE_EXTRA_CA_CERTS=" + d.CABundle,
		"GIT_SSL_CAINFO=" + d.CABundle}
}

// proxyEnv sends what goes out of the machine to the sandbox's proxy, and what goes to the loopback
// (the sandbox's own servers: a QA app, a test's) straight there: the proxy serves only CONNECT to
// its allowlist.
func proxyEnv(port int) []string {
	proxy := "http://127.0.0.1:" + strconv.Itoa(port)
	return []string{"HTTPS_PROXY=" + proxy, "https_proxy=" + proxy, "HTTP_PROXY=" + proxy, "http_proxy=" + proxy,
		"NO_PROXY=" + loopbackHosts, "no_proxy=" + loopbackHosts}
}

// loopbackHosts are the loopback's names, NO_PROXY's.
const loopbackHosts = "localhost,127.0.0.1,::1"

// serveDesktop has the agent listen on the sandbox's desktop socket, once, and gives the socket to
// the user: its folder is the user's alone, so no other sandbox reaches it.
func (d *Driver) serveDesktop(ctx context.Context, ticket string, user account) error {
	d.mu.Lock()
	defer d.mu.Unlock()
	if d.desktops[ticket] != nil {
		return nil
	}
	socket := filepath.Join(d.control(ticket), desktopSocket)
	listener, err := beneath.Listen(socket, func(made string) error {
		_, err := d.run(ctx, d.Tools.Chown, "-h", user.owner(), made)
		return err
	})
	if err != nil {
		return err
	}
	server := &http.Server{Handler: d.desktopHandler(ticket), ReadHeaderTimeout: controlTimeout}
	if d.desktops == nil {
		d.desktops = map[string]*http.Server{}
	}
	d.desktops[ticket] = server
	go func() { _ = server.Serve(listener) }()
	return nil
}

func (d *Driver) stopDesktop(ticket string) {
	d.mu.Lock()
	defer d.mu.Unlock()
	if server := d.desktops[ticket]; server != nil {
		server.Close()
		delete(d.desktops, ticket)
		delete(d.uiSessions, ticket)
	}
}

// Close stops every desktop socket the driver serves.
func (d *Driver) Close() {
	d.mu.Lock()
	defer d.mu.Unlock()
	for ticket, server := range d.desktops {
		server.Close()
		delete(d.desktops, ticket)
	}
}

// DesktopUser is the account desktop jobs run as: a standard user that logs in at the desktop by
// itself and holds no secrets (the agent makes it, desktopuser.go). A job is refused while anyone
// else is at the desktop.
const DesktopUser = "symphony-desktop"

// A desktop job is only an end-to-end test: xcodebuild test on a project in the sandbox's repo, with the
// options an end-to-end test passes. No shell and no interpreter: a job never runs a line of its own, and
// no other tool. The host runs it in two parts (xcodebuildTestParts): the build, which runs the repo's build
// scripts, as the sandbox's user under its profile, then the tests, as the desktop user.
const xcodebuildPath = "/usr/bin/xcodebuild"

type xcodebuildOption struct {
	name  string
	value bool
	// build and test say which part (build-for-testing, test-without-building) passes it.
	build, test bool
}

// xcodebuildOptions are the options an end-to-end test passes, each with its value or not; a value may
// also follow the name after "=" or ":" (-only-testing:Tests/Class). -quiet is the build's alone: the
// tests print each test as it ends, which the run reads.
var xcodebuildOptions = []xcodebuildOption{
	{"-project", true, true, false}, {"-scheme", true, true, false}, {"-destination", true, true, true},
	{"-configuration", true, true, false}, {"-testPlan", true, true, false},
	{"-only-testing", true, false, true}, {"-skip-testing", true, false, true}, {"-quiet", false, true, false},
}

// desktopState is the folder of the sandbox's home where its desktop jobs keep what xcodebuild
// keeps in the desktop user's Library otherwise (derived data, package checkouts and caches): one
// ticket's jobs never read or seed another's.
const desktopState = ".symphony-desktop"

// desktopLibraryHome is the home, under desktopState, that Foundation takes for the job's
// (CFFIXED_USER_HOME): xcodebuild keeps SwiftPM's manifest cache, package collections and its HTTP
// cache in that home's Library, and no flag moves them. The simulators' device set is the
// simulator service's, so it stays the desktop user's.
const desktopLibraryHome = "home"

// desktopTemporary is the job's TMPDIR, under desktopState: the build's scripts and the tests write
// there, never in /tmp, which the profile does not write, nor in the desktop user's own.
const desktopTemporary = "tmp"

// xcodebuildTestParts is a desktop job's line as the host runs it. xcodebuild test cannot run under
// sandbox-exec: xcodebuild launches the test runner through Launch Services, suspended, and resumes
// it, which no profile allows, and a runner started from a sandboxed process does not load XCTest.
// So build is xcodebuild build-for-testing, which runs the repo's build scripts, under the sandbox's
// profile, as its user and before the desktop lock; and test is xcodebuild test-without-building on
// the run file (.xctestrun) that build made, run as the desktop user holding the lock, outside any
// profile, as the test bundle (the repo's code) always ran, kept to the sandbox's home by the
// desktop user's rights (openHome) and the network rules. runs starts the name of the run file
// test runs ("<scheme>_", "<scheme>_<test plan>_"; "" takes any).
type xcodebuildTestParts struct {
	build, test []string
	runs        string
}

// desktopCommand is argv as the job runs it from cwd (xcodebuildTestParts): xcodebuild by its absolute path,
// with the sandbox's own folders under home, or why it is not a desktop job's. The project must be
// in the sandbox's repo (under home, its links followed). A line that sets one of the sandbox's
// folders itself is refused, never quietly overridden.
func desktopCommand(argv []string, home, cwd string) (xcodebuildTestParts, error) {
	if len(argv) < 2 || !is(argv[0], xcodebuildPath) || argv[1] != "test" {
		return xcodebuildTestParts{}, fmt.Errorf("%q is not a command a desktop job runs (xcodebuild test -project <a project in the sandbox's repo>)", strings.Join(argv, " "))
	}
	state := func(folder string) string { return filepath.Join(home, desktopState, folder) }
	folders := []string{
		"-derivedDataPath", state("DerivedData"),
		"-clonedSourcePackagesDirPath", state("SourcePackages"),
		"-packageCachePath", state("PackageCache"),
	}
	if _, err := own(argv, 0, folders); err != nil {
		return xcodebuildTestParts{}, err
	}
	command := xcodebuildTestParts{build: []string{xcodebuildPath, "build-for-testing"}, test: []string{xcodebuildPath, "test-without-building"}}
	command.build, command.test = append(command.build, folders...), append(command.test, folders...)
	var projects []string
	var scheme, plan string
	destination := false
	for i := 2; i < len(argv); i++ {
		name, value, joined := optionWord(argv[i])
		option := slices.IndexFunc(xcodebuildOptions, func(o xcodebuildOption) bool { return o.name == name })
		words := argv[i : i+1]
		switch {
		case !strings.HasPrefix(argv[i], "-"):
			return xcodebuildTestParts{}, fmt.Errorf("%q is not a command a desktop job runs (xcodebuild test -project <a project in the sandbox's repo>)", strings.Join(argv, " "))
		case option < 0 || joined && !xcodebuildOptions[option].value:
			names := make([]string, 0, len(xcodebuildOptions))
			for _, o := range xcodebuildOptions {
				names = append(names, o.name)
			}
			return xcodebuildTestParts{}, fmt.Errorf("the desktop job passes xcodebuild %s, which an end-to-end test does not (%s)", name, strings.Join(names, ", "))
		case xcodebuildOptions[option].value && !joined:
			if i+1 >= len(argv) {
				return xcodebuildTestParts{}, fmt.Errorf("the desktop job's xcodebuild %s has no value", name)
			}
			i++
			value, words = argv[i], argv[i-1:i+1]
		}
		if xcodebuildOptions[option].build {
			command.build = append(command.build, words...)
		}
		if xcodebuildOptions[option].test {
			command.test = append(command.test, words...)
		}
		switch name {
		case "-project":
			projects = append(projects, value)
		case "-scheme":
			scheme = value
		case "-testPlan":
			plan = value
		case "-destination":
			destination = true
		}
	}
	// An end-to-end test runs on this Mac: test-without-building on a run file refuses to start without a
	// destination, which xcodebuild test would have taken from the scheme.
	if !destination {
		command.build = append(command.build, "-destination", "platform=macOS")
		command.test = append(command.test, "-destination", "platform=macOS")
	}
	switch len(projects) {
	case 0:
		return xcodebuildTestParts{}, errors.New("the desktop job names no -project: it runs xcodebuild test on a project in the sandbox's repo")
	case 1:
	default:
		return xcodebuildTestParts{}, errors.New("the desktop job names more than one -project")
	}
	project := projects[0]
	if !filepath.IsAbs(project) {
		project = filepath.Join(cwd, project)
	}
	if resolved, err := filepath.EvalSymlinks(project); err != nil || !strings.HasPrefix(resolved, home+"/") {
		return xcodebuildTestParts{}, fmt.Errorf("the desktop job's project %q is not in the sandbox's repo", projects[0])
	}
	if scheme != "" {
		command.runs = scheme + "_"
		if plan != "" {
			command.runs += plan + "_"
		}
	}
	return command, nil
}

// testRun is the run file (.xctestrun) an end-to-end test's build made in the home's derived data whose
// name starts with runs, the newest when several do (an earlier build's stay), as a path in the
// home.
func testRun(home, runs string) (string, error) {
	products := filepath.Join(home, desktopState, "DerivedData", "Build", "Products")
	entries, err := os.ReadDir(products)
	if err != nil {
		return "", fmt.Errorf("no build products in %s: %w", products, err)
	}
	var newest string
	var newestTime time.Time
	for _, entry := range entries {
		name := entry.Name()
		if !strings.HasSuffix(name, ".xctestrun") || !strings.HasPrefix(name, runs) || !entry.Type().IsRegular() {
			continue
		}
		if info, err := entry.Info(); err == nil && (newest == "" || info.ModTime().After(newestTime)) {
			newest, newestTime = name, info.ModTime()
		}
	}
	if newest == "" {
		return "", fmt.Errorf("no %s*.xctestrun in %s", runs, products)
	}
	// The folders are the sandbox's: one may be a link out of the home.
	run, err := filepath.EvalSymlinks(filepath.Join(products, newest))
	if err != nil || !strings.HasPrefix(run, home+"/") {
		return "", fmt.Errorf("%s is not in the sandbox's home", filepath.Join(products, newest))
	}
	return run, nil
}

// optionWord splits an xcodebuild word into the option's name and the value joined to it by "="
// or ":", if any.
func optionWord(word string) (name, value string, joined bool) {
	if at := strings.IndexAny(word, "=:"); at > 0 {
		return word[:at], word[at+1:], true
	}
	return word, "", false
}

func is(name, path string) bool { return name == path || name == filepath.Base(path) }

// own is argv with flags (name, value pairs) put in after its first at words, refused when argv
// sets one of them itself (as one word or as name=value).
func own(argv []string, at int, flags []string) ([]string, error) {
	for i := 0; i < len(flags); i += 2 {
		for _, word := range argv {
			if word == flags[i] || strings.HasPrefix(word, flags[i]+"=") {
				return nil, fmt.Errorf("the desktop job sets %s itself: the host sets it to a folder of the sandbox's own", flags[i])
			}
		}
	}
	return append(append(slices.Clone(argv[:at]), flags...), argv[at:]...), nil
}

// prepareDesktopJob makes a runner's request a job (xcodebuildTestParts) in a folder of the sandbox's home:
// its build as the sandbox's user under the sandbox's profile with the Mach services a build for
// the desktop reaches besides, and its tests as the desktop user (DesktopUser), with nothing of the
// desktop user's home. It is refused while anyone else is at the desktop: the jobs never run as an
// account that holds anything. The desktop user reaches the sandbox's home only while the tests run
// (openHome), so no other sandbox's home is ever open to it.
func (d *Driver) prepareDesktopJob(ticket string) desktop.Prepare {
	return func(request desktop.Request) (desktop.Job, error) {
		home := resolve(d.home(ticket))
		// The folder's links followed first: one inside the home may point anywhere.
		cwd, err := filepath.EvalSymlinks(request.Cwd)
		if err != nil || !filepath.IsAbs(request.Cwd) || (cwd != home && !strings.HasPrefix(cwd, home+"/")) {
			return desktop.Job{}, fmt.Errorf("the desktop job's folder %q is outside the sandbox's home", request.Cwd)
		}
		command, err := desktopCommand(request.Argv, home, cwd)
		if err != nil {
			return desktop.Job{}, err
		}
		ctx, cancel := context.WithTimeout(context.Background(), controlTimeout)
		defer cancel()
		console, found, err := d.consoleUser(ctx)
		if err != nil {
			return desktop.Job{}, err
		}
		if !found {
			return desktop.Job{}, errors.New("no one is logged in at the desktop")
		}
		if name := d.desktopUserName(); console.name != name {
			return desktop.Job{}, fmt.Errorf("the desktop belongs to %q, not %s: desktop jobs run only as %s", console.name, name, name)
		}
		user, found, err := d.lookup(ctx, userName(ticket))
		if err != nil {
			return desktop.Job{}, err
		}
		if !found {
			return desktop.Job{}, fmt.Errorf("sandbox %s has no user", ticket)
		}
		port := d.proxyPort(ticket)
		// Nothing of the desktop user's home: the job's derived data and packages are the sandbox's
		// own (desktopCommand), so no ticket reads another's outputs or seeds its build. Its HOME is
		// the one Foundation takes (CFFIXED_USER_HOME), so a tool that reads $HOME itself (git,
		// SwiftPM) finds a folder the profile allows, and its TMPDIR is beside it: both are made with
		// the home (Create), and the desktop user reaches them while the tests run (openHome).
		state := filepath.Join(home, desktopState)
		jobHome := filepath.Join(state, desktopLibraryHome)
		profile, err := Render(Profile{
			Home:      home,
			Reads:     append(d.sandboxReads(), resolve("/var/folders")),
			Writes:    []string{resolve("/var/folders")},
			Services:  append(slices.Clone(runnerServices), desktopServices...),
			ProxyPort: port,
			HostPorts: d.hostPorts(port),
		})
		if err != nil {
			return desktop.Job{}, err
		}
		profilePath := d.profile(ticket, desktopBuildProfile)
		if err := writeProfile(profilePath, profile); err != nil {
			return desktop.Job{}, err
		}
		env := func(account account) []string {
			env := append([]string{
				"HOME=" + jobHome, "USER=" + account.name, "LOGNAME=" + account.name, "PATH=" + searchPath, "LANG=en_US.UTF-8",
				"CFFIXED_USER_HOME=" + jobHome,
			}, temporaryEnv(filepath.Join(state, desktopTemporary))...)
			env = append(env, proxyEnv(port)...)
			return append(env, d.caBundleEnv()...)
		}
		build := append([]string{d.Tools.Launchctl, "asuser", user.uid}, d.AsUser...)
		build = append(build, user.uid, user.gid, "--", d.Tools.SandboxExec, "-f", profilePath)
		test := append([]string{d.Tools.Launchctl, "asuser", console.uid}, d.AsUser...)
		test = append(test, console.uid, console.gid, "--")
		hold, open := d.openDesktop(userName(ticket), home)
		return desktop.Job{
			Turn:  manifest.DesktopTurn{Kind: manifest.DesktopTurnEndToEndTest, Sandbox: ticket},
			Build: append(build, command.build...), BuildEnv: env(user),
			Argv: append(test, command.test...), Env: env(console),
			Built: func(argv []string) ([]string, error) {
				run, err := testRun(home, command.runs)
				if err != nil {
					return nil, err
				}
				return append(argv, "-xctestrun", run), nil
			},
			Dir: cwd, Timeout: request.TimeoutDuration(),
			Sweep: d.sessions().SweepForJob,
			Home:  hold, Open: d.endingLeftovers(open),
		}, nil
	}
}

// runnerScript copies the runtime cache's version lists ($1/versions) into the sandbox user's mise
// cache, mise's on a Mac (runtimes.go: mise then resolves the run's runtime versions to the ones the
// host installed, offline), and runs the runner with the rest of the arguments.
const runnerScript = `cache="$HOME/Library/Caches/mise"; mkdir -p "$cache" && cp -R "$1/versions/." "$cache/" 2>/dev/null; shift; exec "$@"`

// temporaryEnv is what makes folder a process's temporary folder: TMPDIR, and for zsh, which a Mac's
// agent shell is, TMPPREFIX: zsh writes a here-document, a here-string and an =(...) beside that
// prefix, /tmp/zsh unless it is set, whatever TMPDIR says, and no profile lets /tmp be written.
func temporaryEnv(folder string) []string {
	return []string{"TMPDIR=" + folder, "TMPPREFIX=" + filepath.Join(folder, "zsh")}
}

// StartRunner writes the spec into the home, the user's alone, and starts the runner of
// start.RunnerTree on it as the user under the profile, in the background, with start.Env and the
// sandbox's own variables only, its release's bin/, then that of the Claude Code of
// start.ClaudeCodeVersion (read from the same root-owned cache), first on the PATH, once the
// runtime cache's version lists are in the user's mise cache (runnerScript).
func (d *Driver) StartRunner(ctx context.Context, box sandbox.Sandbox, start sandbox.RunStart) error {
	ticket := box.Key
	if err := sandbox.CheckName(ticket); err != nil {
		return err
	}
	if err := runnerrelease.CheckTree(start.RunnerTree); err != nil {
		return err
	}
	if err := runnerrelease.CheckClaudeCodeVersion(start.ClaudeCodeVersion); err != nil {
		return err
	}
	runnerBin := filepath.Join(d.RunnerRoot, start.RunnerTree, "bin")
	claudeBin := filepath.Join(d.RunnerRoot, runnerrelease.ClaudeCodeFolder(start.ClaudeCodeVersion), "bin")
	names := make([]string, 0, len(start.Env))
	for name := range start.Env {
		if !sandbox.IsVariableName(name) {
			return fmt.Errorf("%q is not a variable name", name)
		}
		names = append(names, name)
	}
	sort.Strings(names)
	user, found, err := d.lookup(ctx, userName(ticket))
	if err != nil {
		return err
	}
	if !found {
		return fmt.Errorf("sandbox %s has no user", ticket)
	}
	if err := d.clearLeftovers(ctx, ticket, user); err != nil {
		return fmt.Errorf("stopping what an earlier runner left: %w", err)
	}
	home := d.home(ticket)
	specPath, err := d.writeSpec(ticket, user, start.Spec)
	if err != nil {
		return fmt.Errorf("writing the spec: %w", err)
	}
	logPath := filepath.Join(d.stateDir(ticket), runnerLog)
	output, err := os.OpenFile(logPath, os.O_WRONLY|os.O_CREATE|os.O_APPEND, 0o600)
	if err != nil {
		return err
	}
	// Where this runner's output starts in the log, which every runner of the ticket appends to.
	var logStart int64
	if info, err := output.Stat(); err == nil {
		logStart = info.Size()
	}
	d.forgetRunnerEnd(ticket)
	argv := append([]string{"asuser", user.uid}, d.AsUser...)
	argv = append(argv, user.uid, user.gid, "--",
		d.Tools.Taskpolicy, "-c", "utility",
		d.Tools.SandboxExec, "-f", d.profile(ticket, ""),
		"/bin/sh", "-c", runnerScript, "runner", d.MiseShared,
		filepath.Join(runnerBin, "symphony_runner"), "start", "--spec", specPath,
		"--control", filepath.Join(d.control(ticket), controlSocket))
	env := append([]string{
		"HOME=" + home, "USER=" + user.name, "LOGNAME=" + user.name, "SHELL=/bin/sh", "PATH=" + runnerBin + ":" + claudeBin + ":" + searchPath,
		"LANG=en_US.UTF-8",
		// The version is Symphony's pin: Claude Code's own updater stays off.
		"DISABLE_AUTOUPDATER=1",
	}, temporaryEnv(d.temporary(ticket))...)
	env = append(env, proxyEnv(d.proxyPort(ticket))...)
	env = append(env, d.caBundleEnv()...)
	for _, name := range names {
		env = append(env, name+"="+start.Env[name])
	}
	// Not tied to ctx: the runner outlives the command that started it.
	command := exec.Command(d.Tools.Launchctl, argv...)
	command.Dir, command.Env = home, env
	command.Stdout, command.Stderr = output, output
	command.SysProcAttr = &syscall.SysProcAttr{Setsid: true}
	if err := command.Start(); err != nil {
		output.Close()
		return fmt.Errorf("starting the runner: %w", err)
	}
	cleaned := d.startCleanup(ticket)
	d.mu.Lock()
	sessions := d.uiSessions[ticket]
	d.passesChanged = start.Ended
	d.mu.Unlock()
	go func() {
		err := command.Wait()
		output.Close()
		status := "exit status 0"
		if err != nil {
			status = err.Error()
		}
		d.Log.Printf("sandbox %s: the runner ended (%s)", ticket, status)
		// What the runner left (an app environment's server it had no time to stop) goes before its
		// end is told, so the ticket's next run finds the user's processes and ports gone.
		stopCtx, cancel := context.WithTimeout(context.Background(), controlTimeout)
		if err := d.stopUserProcesses(stopCtx, ticket, user); err != nil {
			d.Log.Printf("sandbox %s: stopping what the runner left: %v", ticket, err)
		}
		cancel()
		end := sandbox.RunnerEnd{Status: status, Output: sandbox.OutputTail(readFrom(logPath, logStart), start.Env)}
		d.mu.Lock()
		if d.runnerEnds == nil {
			d.runnerEnds = map[string]sandbox.RunnerEnd{}
		}
		d.runnerEnds[ticket] = end
		d.mu.Unlock()
		d.endCleanup(ticket, cleaned)
		if start.Ended != nil {
			start.Ended()
		}
		d.unclosedPasses().End(sessions, sessions.Untold())
	}()
	return nil
}

// RunnerEnd is how the ticket's last runner ended: its exit status and the end of what it printed
// into its log since it started. False while it runs, and for a runner this agent did not start.
func (d *Driver) RunnerEnd(box sandbox.Sandbox) (sandbox.RunnerEnd, bool) {
	d.mu.Lock()
	defer d.mu.Unlock()
	end, ended := d.runnerEnds[box.Key]
	return end, ended
}

func (d *Driver) forgetRunnerEnd(ticket string) {
	d.mu.Lock()
	defer d.mu.Unlock()
	delete(d.runnerEnds, ticket)
}

// startCleanup marks the ticket's runner as one whose end has its user's processes stopped: a
// later StartRunner waits on the channel until endCleanup closes it.
func (d *Driver) startCleanup(ticket string) chan struct{} {
	d.mu.Lock()
	defer d.mu.Unlock()
	if d.runnerCleanups == nil {
		d.runnerCleanups = map[string]chan struct{}{}
	}
	cleaned := make(chan struct{})
	d.runnerCleanups[ticket] = cleaned
	return cleaned
}

func (d *Driver) endCleanup(ticket string, cleaned chan struct{}) {
	d.mu.Lock()
	defer d.mu.Unlock()
	close(cleaned)
	if d.runnerCleanups[ticket] == cleaned {
		delete(d.runnerCleanups, ticket)
	}
}

// clearLeftovers readies the sandbox for a new runner: it waits for the end of the ticket's last
// runner to be cleaned up, then, when no runner answers on the control socket (as Health decides),
// stops every process its user still runs, which a runner that died left. A live runner (one this
// agent did not start, as after the agent's own update) is never touched.
func (d *Driver) clearLeftovers(ctx context.Context, ticket string, user account) error {
	d.mu.Lock()
	cleaned := d.runnerCleanups[ticket]
	d.mu.Unlock()
	if cleaned != nil {
		select {
		case <-cleaned:
		case <-ctx.Done():
			return ctx.Err()
		}
	}
	if connection, err := d.dialControl(ctx, ticket, user); err == nil {
		connection.Close()
		return nil
	}
	return d.stopUserProcesses(ctx, ticket, user)
}

// stopUserProcesses ends every process of the ticket's sandbox user, and only that user's: what
// its runner left, such as a QA pass's app server. It fails while one still runs. An
// Android mark no live session holds goes with them, as the emulator it marked does.
func (d *Driver) stopUserProcesses(ctx context.Context, ticket string, user account) error {
	if user.name != userName(ticket) || user.uid == "" || user.uid == "0" {
		return fmt.Errorf("%q is not sandbox %s's user: its processes are never stopped", user.name, ticket)
	}
	if err := d.endAccountProcesses(ctx, user); err != nil {
		return err
	}
	d.androidMu.Lock()
	defer d.androidMu.Unlock()
	if d.androidSessions[ticket] == 0 {
		_ = os.Remove(d.androidMark(ticket))
	}
	return nil
}

// killedWithin is how long a process has to be gone once it was sent KILL.
var killedWithin = 5 * time.Second

// endAccountProcesses ends every process of user, and what would start them again. Its launchd domains go first: a job of
// its own there (launchctl submit, KeepAlive) would start its program again under another pid. Then its processes are stopped,
// so none forks, and killed, by uid, again until ps lists none: a child forked meanwhile is the next round's. Its error names
// each process still running past killedWithin, with why a domain could not be booted out (one the user has not is none).
func (d *Driver) endAccountProcesses(ctx context.Context, user account) error {
	var bootouts []error
	for _, domain := range []string{"gui/" + user.uid, "user/" + user.uid} {
		if said, err := d.run(ctx, d.Tools.Launchctl, "bootout", domain); err != nil {
			bootouts = append(bootouts, fmt.Errorf("launchctl bootout %s: %w: %s", domain, err, strings.TrimSpace(string(said))))
		}
	}
	deadline := time.Now().Add(killedWithin)
	for {
		for _, signal := range []string{"-STOP", "-KILL"} {
			// pkill answers 1 when nothing matched.
			if _, err := d.run(ctx, d.Tools.Pkill, signal, "-U", user.uid); err != nil && exitCode(err) != 1 {
				return err
			}
		}
		running, err := d.userProcesses(ctx, user, "")
		if err != nil {
			return err
		}
		if len(running) == 0 {
			return nil
		}
		if !time.Now().Before(deadline) {
			still := make([]string, 0, len(running))
			for pid, command := range running {
				still = append(still, "pid "+pid+" ("+command+")")
			}
			sort.Strings(still)
			detail := fmt.Sprintf("%s of %s still running %s after SIGKILL", strings.Join(still, ", "), user.name, killedWithin)
			if len(bootouts) > 0 {
				detail += "; " + errors.Join(bootouts...).Error()
			}
			return uisession.StillRunning{Programs: slices.Collect(maps.Values(running)), Detail: detail}
		}
		time.Sleep(20 * time.Millisecond)
	}
}

// killUserProcesses kills those of user's processes whose command starts with prefix, and checks they are
// gone: its error names each that still runs. One that started since is another process and is not waited for.
func (d *Driver) killUserProcesses(ctx context.Context, user account, prefix string) error {
	before, err := d.userProcesses(ctx, user, prefix)
	if err != nil {
		return err
	}
	// pkill answers 1 when nothing matched.
	if _, err := d.run(ctx, d.Tools.Pkill, "-KILL", "-U", user.uid, "-f", prefix); err != nil && exitCode(err) != 1 {
		return err
	}
	deadline := time.Now().Add(killedWithin)
	for len(before) > 0 {
		running, err := d.userProcesses(ctx, user, prefix)
		if err != nil {
			return err
		}
		var still []string
		for pid, command := range before {
			if running[pid] == command {
				still = append(still, "pid "+pid+" ("+command+")")
			} else {
				delete(before, pid)
			}
		}
		if len(still) == 0 {
			return nil
		}
		if !time.Now().Before(deadline) {
			sort.Strings(still)
			return uisession.StillRunning{
				Programs: slices.Collect(maps.Values(before)),
				Detail:   fmt.Sprintf("%s of %s still running %s after SIGKILL", strings.Join(still, ", "), user.name, killedWithin),
			}
		}
		time.Sleep(100 * time.Millisecond)
	}
	return nil
}

// userProcesses are user's live processes, pid to command, those whose command starts with prefix.
// One that ended and waits for its parent (a zombie) runs nothing and is left out.
func (d *Driver) userProcesses(ctx context.Context, user account, prefix string) (map[string]string, error) {
	out, err := d.processList(ctx, user, "-ww", "pid=,stat=,command=")
	if err != nil {
		return nil, uisession.NotChecked{Why: err.Error()}
	}
	processes := map[string]string{}
	for _, line := range strings.Split(string(out), "\n") {
		fields := strings.Fields(line)
		if len(fields) < 3 || strings.HasPrefix(fields[1], "Z") {
			continue
		}
		if command := strings.Join(fields[2:], " "); strings.HasPrefix(command, prefix) {
			processes[fields[0]] = command
		}
	}
	return processes, nil
}

// readFrom is the file's text from offset on, its last 64 KB at most; "" when it cannot be read.
func readFrom(path string, offset int64) string {
	file, err := os.Open(path)
	if err != nil {
		return ""
	}
	defer file.Close()
	if info, err := file.Stat(); err == nil && info.Size()-offset > 64<<10 {
		offset = info.Size() - 64<<10
	}
	if _, err := file.Seek(offset, io.SeekStart); err != nil {
		return ""
	}
	text, _ := io.ReadAll(file)
	return string(text)
}

// writeSpec writes spec into a new file of the home, readable by the user alone; a name already
// there (a link the user made) is refused, never followed.
func (d *Driver) writeSpec(ticket string, user account, spec []byte) (string, error) {
	random := make([]byte, 8)
	if _, err := rand.Read(random); err != nil {
		return "", err
	}
	home, err := beneath.Open(d.HomeRoot, userName(ticket))
	if err != nil {
		return "", err
	}
	defer home.Close()
	name := ".symphony-spec-" + hex.EncodeToString(random) + ".json"
	file, err := home.Create(name)
	if err != nil {
		return "", err
	}
	_, err = file.Write(spec)
	if err == nil {
		err = d.own(file, user)
	}
	if err = errors.Join(err, file.Close()); err != nil {
		return "", errors.Join(err, home.Remove(name))
	}
	return filepath.Join(d.home(ticket), name), nil
}

// Deliver writes message as one line of JSON to the runner's control socket.
func (d *Driver) Deliver(ctx context.Context, box sandbox.Sandbox, message sandbox.ControlMessage) error {
	if err := sandbox.CheckName(box.Key); err != nil {
		return err
	}
	user, err := d.runner(ctx, box.Key)
	if err != nil {
		return err
	}
	connection, err := d.dialControl(ctx, box.Key, user)
	if err != nil {
		return err
	}
	return write(connection, message)
}

// runner is the ticket's user, who answers on its control socket.
func (d *Driver) runner(ctx context.Context, ticket string) (account, error) {
	ctx, cancel := context.WithTimeout(ctx, controlTimeout)
	defer cancel()
	user, found, err := d.lookup(ctx, userName(ticket))
	if err == nil && !found {
		err = fmt.Errorf("sandbox %s has no user", ticket)
	}
	return user, err
}

// dialControl connects to the ticket's control socket, answered by user, the ticket's. Its error means that no
// runner answers.
func (d *Driver) dialControl(ctx context.Context, ticket string, user account) (net.Conn, error) {
	ctx, cancel := context.WithTimeout(ctx, controlTimeout)
	defer cancel()
	uid, err := strconv.Atoi(user.uid)
	if err != nil {
		return nil, fmt.Errorf("the user of sandbox %s: %w", ticket, err)
	}
	dial := d.DialControl
	if dial == nil {
		dial = sandbox.DialControl
	}
	return dial(ctx, filepath.Join(d.control(ticket), controlSocket), uid)
}

func write(connection net.Conn, message sandbox.ControlMessage) error {
	defer connection.Close()
	line, err := json.Marshal(message)
	if err != nil {
		return err
	}
	_ = connection.SetWriteDeadline(time.Now().Add(controlTimeout))
	_, err = connection.Write(append(line, '\n'))
	return err
}

// Stop tells the runner to stop; the user and its home stay. With no runner listening there is
// nothing to stop.
func (d *Driver) Stop(ctx context.Context, box sandbox.Sandbox) error {
	if err := sandbox.CheckName(box.Key); err != nil {
		return err
	}
	user, found, err := d.lookup(ctx, userName(box.Key))
	if err != nil || !found {
		return err
	}
	connection, err := d.dialControl(ctx, box.Key, user)
	if err != nil {
		return nil
	}
	return write(connection, sandbox.ControlMessage{Type: sandbox.ControlStop})
}

// Remove tells the runner to cancel, stops the user's processes, deletes the user, its home and
// its folders and its UI sessions' evidence, and closes its proxy listener and desktop socket.
func (d *Driver) Remove(ctx context.Context, box sandbox.Sandbox) error {
	ticket := box.Key
	if err := sandbox.CheckName(ticket); err != nil {
		return err
	}
	if user, err := d.runner(ctx, ticket); err == nil {
		if connection, err := d.dialControl(ctx, ticket, user); err == nil {
			_ = write(connection, sandbox.ControlMessage{Type: sandbox.ControlCancel})
		}
	}
	d.mu.Lock()
	sessions := d.uiSessions[ticket]
	d.mu.Unlock()
	d.stopDesktop(ticket)
	if port := d.proxyPort(ticket); port > 0 {
		d.Proxy.CloseListener("127.0.0.1:" + strconv.Itoa(port))
	}
	user, found, err := d.lookup(ctx, userName(ticket))
	if err != nil {
		return err
	}
	if found {
		if err := d.stopUserProcesses(ctx, ticket, user); err != nil {
			return err
		}
		// Its sessions' connections went with it. The runner's own end does the same, for one this agent
		// started; an agent started since ends them here.
		go d.unclosedPasses().End(sessions, sessions.Untold())
		if err := d.deleteUser(ctx, user.name); err != nil {
			return err
		}
	}
	// Even when its user is gone: a removal cut short leaves the group.
	if err := d.deleteGroup(ctx, userName(ticket)); err != nil {
		return err
	}
	profiles, _ := filepath.Glob(d.profile(ticket, "@*"))
	paths := []string{d.home(ticket), d.control(ticket), d.stateDir(ticket), d.temporary(ticket), d.profile(ticket, "")}
	if d.EvidenceRoot != "" {
		paths = append(paths, filepath.Join(d.EvidenceRoot, ticket))
	}
	for _, path := range append(paths, profiles...) {
		if err := os.RemoveAll(path); err != nil {
			return err
		}
	}
	return nil
}

// checkSandboxName refuses the name of a user or group that is not a sandbox's.
func checkSandboxName(name string) error {
	ticket, isSandbox := strings.CutPrefix(name, userPrefix)
	if !isSandbox || sandbox.CheckName(ticket) != nil {
		return fmt.Errorf("%q is not a sandbox's: it is never deleted", name)
	}
	return nil
}

// deleteUser deletes a sandbox's user, and refuses any other.
func (d *Driver) deleteUser(ctx context.Context, name string) error {
	if err := checkSandboxName(name); err != nil {
		return err
	}
	_, err := d.run(ctx, d.Tools.Sysadminctl, "-deleteUser", name)
	return err
}

// deleteGroup deletes a sandbox's group, when there is one, and refuses any other.
func (d *Driver) deleteGroup(ctx context.Context, name string) error {
	if err := checkSandboxName(name); err != nil {
		return err
	}
	if _, err := d.run(ctx, d.Tools.Dscl, ".", "-read", "/Groups/"+name, "PrimaryGroupID"); err != nil {
		return nil
	}
	_, err := d.run(ctx, d.Tools.Dscl, ".", "-delete", "/Groups/"+name)
	return err
}

// Health is missing without the user, running when a runner listens on its control socket, else
// idle. A user does not stop: no sandbox here is ever stopped.
func (d *Driver) Health(ctx context.Context, box sandbox.Sandbox) (sandbox.State, error) {
	if err := sandbox.CheckName(box.Key); err != nil {
		return "", err
	}
	user, found, err := d.lookup(ctx, userName(box.Key))
	if err != nil {
		return "", err
	}
	if !found {
		return sandbox.StateMissing, nil
	}
	connection, err := d.dialControl(ctx, box.Key, user)
	if err != nil {
		return sandbox.StateIdle, nil
	}
	connection.Close()
	return sandbox.StateRunning, nil
}

// commandError is a tool that failed, with what it said on stderr.
type commandError struct {
	tool   string
	err    error
	stderr string
}

func (e *commandError) Error() string { return fmt.Sprintf("%s: %v: %s", e.tool, e.err, e.stderr) }
func (e *commandError) Unwrap() error { return e.err }

func exitCode(err error) int {
	var exit *exec.ExitError
	if errors.As(err, &exit) {
		return exit.ExitCode()
	}
	return -1
}

// processList is ps's list of user's processes, in columns. ps refuses a uid that no account has: a user that
// is gone runs nothing, as its processes are ended before it is deleted.
func (d *Driver) processList(ctx context.Context, user account, flags, columns string) ([]byte, error) {
	out, err := d.run(ctx, d.Tools.Ps, flags, "-U", user.uid, "-o", columns)
	if err == nil || saysNothingRuns(err) {
		return out, nil
	}
	_, found, lookupErr := d.lookup(ctx, user.name)
	if lookupErr == nil && !found {
		return nil, nil
	}
	return nil, fmt.Errorf("listing the processes of %s: %w", user.name, errors.Join(err, lookupErr))
}

// saysNothingRuns: ps answered 1 and nothing more, as it does for a user without processes. It answers 1 for a
// call it refuses too, saying why: then no one looked.
func saysNothingRuns(err error) bool {
	var failed *commandError
	return exitCode(err) == 1 && errors.As(err, &failed) && failed.stderr == ""
}

// run runs tool with args and answers its standard output. The error names the tool only: a
// command line is not logged.
func (d *Driver) run(ctx context.Context, tool string, args ...string) ([]byte, error) {
	stdout, _, err := d.runBoth(ctx, tool, args...)
	return stdout, err
}

// runSaying is run for a tool that says why it did nothing even when it succeeds: it answers all
// the tool printed, standard output then standard error.
func (d *Driver) runSaying(ctx context.Context, tool string, args ...string) (string, error) {
	stdout, stderr, err := d.runBoth(ctx, tool, args...)
	return strings.TrimSpace(strings.TrimSpace(string(stdout)) + "\n" + stderr), err
}

// runBoth is run answering standard error too.
func (d *Driver) runBoth(ctx context.Context, tool string, args ...string) ([]byte, string, error) {
	command := exec.CommandContext(ctx, tool, args...)
	var stdout, stderr bytes.Buffer
	command.Stdout, command.Stderr = &stdout, &stderr
	err := command.Run()
	said := strings.TrimSpace(stderr.String())
	if err != nil {
		return stdout.Bytes(), said, &commandError{tool: filepath.Base(tool), err: err, stderr: said}
	}
	return stdout.Bytes(), said, nil
}
