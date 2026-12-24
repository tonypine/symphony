//go:build !windows

package macuser

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"os"
	"path/filepath"
	"slices"
	"sort"
	"strconv"
	"strings"
	"syscall"
	"time"

	"github.com/tonypine/symphony/host_agent/internal/capacity"
	"github.com/tonypine/symphony/host_agent/internal/desktop"
	"github.com/tonypine/symphony/host_agent/internal/heavy"
	"github.com/tonypine/symphony/host_agent/internal/manifest"
	"github.com/tonypine/symphony/host_agent/internal/uisession"
)

// A desktop app's UI session (uisession) runs on the desktop: the runner asks for it on the desktop
// socket, the one socket its profile reaches besides its control socket, and the agent runs the
// adapter as symphony-desktop in its desktop session, in a desktop session of its own
// (desktop.Sessions): under the desktop lock, held for the session's QA pass, and refused while
// anyone else is at the desktop. The adapter is no job of the sandbox's: it runs outside the profile,
// from the host's adapter cache, with an allow-listed environment that holds no secret, and binds
// its driver's server (Appium) to the loopback. Its evidence is written on the host, under
// EvidenceRoot/<ticket>/<pass>, and read back through the relay (uisession.EvidencePath). While the
// pass's sessions run, the desktop user holds the sandbox's home (openHome), as it does for a
// desktop job: the adapter reads the builds the run made there (ui_install) and the catalog app it
// launches.

// adapterEnvironment is all an adapter's environment: its PATH (the host's Node first, then the
// tools folders given), its user's HOME, LANG and UI_EVIDENCE_DIR. No proxy, no credential: the
// adapter drives a local app.
func (d *Driver) adapterEnvironment(home, evidence string, tools ...string) []string {
	path := strings.Join(append(tools, searchPath), ":")
	if bin, _ := d.nodeBin(); bin != "" {
		path = bin + ":" + path
	}
	return []string{"PATH=" + path, "HOME=" + home, "LANG=en_US.UTF-8", "UI_EVIDENCE_DIR=" + evidence}
}

// nodeBin is the bin folder of the newest Node in mise's shared installs, and its major; "" when
// the host has none. Versions are compared whole: a run's own Node may be an older one of the same major, which an
// adapter may not start on, and a folder named for a major alone may lead to that one.
func (d *Driver) nodeBin() (string, int) {
	installs, _ := filepath.Glob(filepath.Join(d.MiseShared, "installs", "node", "*", "bin", "node"))
	best, newest := "", []int(nil)
	for _, node := range installs {
		version := nodeVersion(filepath.Base(filepath.Dir(filepath.Dir(node))))
		if slices.Compare(version, newest) > 0 {
			best, newest = filepath.Dir(node), version
		}
	}
	if best == "" {
		return "", 0
	}
	return best, newest[0]
}

// nodeVersion is name's numbers ("22.12.0"), nil when it is no version.
func nodeVersion(name string) []int {
	var version []int
	for _, part := range strings.Split(strings.TrimPrefix(name, "v"), ".") {
		number, err := strconv.Atoi(part)
		if err != nil {
			return nil
		}
		version = append(version, number)
	}
	return version
}

// desktopLauncher runs one ticket's adapters as desktop sessions.
type desktopLauncher struct {
	driver *Driver
	ticket string
}

// Launch runs the adapter in folder, one of the host's adapter cache, as the desktop user, writing
// its evidence to session.EvidenceDir on the host (its pass's folder, made the desktop user's).
func (l desktopLauncher) Launch(ctx context.Context, folder string, session uisession.Request) (uisession.Process, error) {
	d := l.driver
	if parent := filepath.Dir(folder); parent != filepath.Clean(d.AdapterRoot) {
		return nil, fmt.Errorf("%s is not an adapter in the cache", folder)
	}
	lookupCtx, cancel := context.WithTimeout(ctx, controlTimeout)
	defer cancel()
	user, found, err := d.lookup(lookupCtx, d.desktopUserName())
	if err != nil {
		return nil, err
	}
	if !found {
		return nil, fmt.Errorf("this host has no %s user yet: the agent makes it at its start", d.desktopUserName())
	}
	if err := d.evidenceFolder(lookupCtx, session.EvidenceDir, user); err != nil {
		return nil, fmt.Errorf("the session's evidence folder: %w", err)
	}
	argv := append([]string{d.Tools.Launchctl, "asuser", user.uid}, d.AsUser...)
	// The adapter's folder is entered as the desktop user (asUserIn), as every desktop command's.
	argv = append(append(argv, asUserIn(user.uid, user.gid, folder)...), filepath.Join(folder, "bin", "adapter"))
	home := filepath.Join(d.HomeRoot, d.desktopUserName())
	stderr := &uisession.Tail{}
	stdio, err := d.sessions().Start(ctx, desktop.Session{
		Adapter: argv,
		Dir:     "/",
		Env:     d.adapterEnvironment(home, session.EvidenceDir),
		Pass:    l.ticket + "/" + session.PassID,
		Turn:    manifest.DesktopTurn{Kind: manifest.DesktopTurnQA, Sandbox: l.ticket},
		Open:    d.rememberingAdapter(folder, session.Target, d.openDesktop(d.owner(l.ticket), resolve(d.home(l.ticket)))),
		Stderr:  stderr,
	})
	if err != nil {
		return nil, err
	}
	return desktopProcess{stdio: stdio, stderr: stderr, sessions: d.sessions(), pass: l.ticket + "/" + session.PassID}, nil
}

// evidenceFolder makes a pass's evidence folder, user's alone, in its ticket's folder, root's,
// which no one else lists. It fails, naming the folder, when user cannot pass through a folder
// above it: the adapter would die on its first write.
func (d *Driver) evidenceFolder(ctx context.Context, folder string, user account) error {
	ticketFolder := filepath.Dir(folder)
	if filepath.Dir(ticketFolder) != filepath.Clean(d.EvidenceRoot) {
		return fmt.Errorf("%s is not a pass's evidence folder", folder)
	}
	for _, dir := range []string{d.EvidenceRoot, ticketFolder} {
		if err := rootDir(dir, 0o711); err != nil {
			return err
		}
	}
	if err := checkSearchable(ticketFolder, user); err != nil {
		return err
	}
	if err := os.Mkdir(folder, 0o700); err != nil && !errors.Is(err, os.ErrExist) {
		return err
	}
	_, err := d.run(ctx, d.Tools.Chown, "-h", user.owner(), folder)
	return err
}

// evidenceUsers are the users a ticket's adapters run as: the desktop's, for a macOS app, and the sandbox's own,
// for a website or an Android app.
func (d *Driver) evidenceUsers(ctx context.Context, ticket string) ([]int, error) {
	var users []int
	for _, name := range []string{d.desktopUserName(), d.owner(ticket)} {
		user, found, err := d.lookup(ctx, name)
		if err != nil {
			return nil, err
		}
		if !found {
			continue
		}
		uid, err := strconv.Atoi(user.uid)
		if err != nil {
			return nil, fmt.Errorf("the user %s: %w", name, err)
		}
		users = append(users, uid)
	}
	return users, nil
}

// checkSearchable fails, naming the first folder and its mode, when user cannot pass through
// folder or a folder above it, symbolic links resolved: by its mode's bits for its owner, its
// group (user's primary group only) or others. Root passes everywhere. An ACL granting search is
// not read: a folder that needs one is refused.
func checkSearchable(folder string, user account) error {
	if user.uid == "0" {
		return nil
	}
	resolved, err := filepath.EvalSymlinks(folder)
	if err != nil {
		return err
	}
	for dir := resolved; ; dir = filepath.Dir(dir) {
		info, err := os.Stat(dir)
		if err != nil {
			return err
		}
		if !searchableBy(info, user) {
			return fmt.Errorf("%s cannot reach its evidence folder: %s (mode %04o) is not searchable by it", user.name, dir, info.Mode().Perm())
		}
		if dir == filepath.Dir(dir) {
			return nil
		}
	}
}

// searchableBy answers whether user may pass through the folder info describes, by its mode.
func searchableBy(info os.FileInfo, user account) bool {
	mode := info.Mode().Perm()
	owner, group := fileOwner(info)
	switch {
	case owner == user.uid:
		return mode&0o100 != 0
	case group == user.gid:
		return mode&0o010 != 0
	default:
		return mode&0o001 != 0
	}
}

// fileOwner is the uid and gid of the file info describes.
func fileOwner(info os.FileInfo) (uid, gid string) {
	stat, ok := info.Sys().(*syscall.Stat_t)
	if !ok {
		return "", ""
	}
	return strconv.FormatUint(uint64(stat.Uid), 10), strconv.FormatUint(uint64(stat.Gid), 10)
}

// desktopProcess is an adapter's desktop session as the relay drives it, and its stderr's end.
type desktopProcess struct {
	stdio    io.ReadWriteCloser
	stderr   *uisession.Tail
	sessions *desktop.Sessions
	pass     string
}

// PassHold is the desktop, one for all the pass's sessions on it.
func (p desktopProcess) PassHold() string { return "the desktop of this host" }

// AwaitPassEnd waits until the pass's desktop sessions have ended and the desktop was given back.
func (p desktopProcess) AwaitPassEnd(ctx context.Context) (unchecked string, err error) {
	return p.sessions.AwaitEnd(ctx, p.pass)
}

func (p desktopProcess) Stdin() io.WriteCloser { return p.stdio }
func (p desktopProcess) Stdout() io.Reader     { return p.stdio }
func (p desktopProcess) Stop() error           { return p.stdio.Close() }
func (p desktopProcess) Stderr() string        { return p.stderr.String() }

func (p desktopProcess) Wait() error {
	if waiter, ok := p.stdio.(interface{ Wait() error }); ok {
		return waiter.Wait()
	}
	return errors.New("the desktop session cannot say how its adapter ended")
}

// sessions are the host's desktop sessions, under the desktop jobs' lock.
func (d *Driver) sessions() *desktop.Sessions {
	d.adaptersMu.Lock()
	defer d.adaptersMu.Unlock()
	if d.desktopSessions == nil {
		d.desktopSessions = &desktop.Sessions{
			Lock: d.Desktop.Lock, User: d.desktopUserName(), Console: d.consoleName, Processes: d.leftoverDesktopProcesses, Log: d.Log,
			RunFolders: []string{
				// The sandboxes' homes and the desktop user's own, and the temporary folders.
				filepath.Join(d.HomeRoot, userPrefix), filepath.Join(d.HomeRoot, d.desktopUserName()) + "/",
				d.TempRoot + "/", "/private/tmp/", "/private/var/folders/",
			},
			Launchd: desktopLaunchd{driver: d},
			PutBack: d.putDesktopBack,
		}
		// What holds the desktop is in the host's report (UnclosedPasses), which goes at once.
		d.Desktop.Lock.TurnsChanged = d.tellChanged
		d.Desktop.Lock.Changed = func() { d.unclosedPasses().DesktopChanged() }
	}
	return d.desktopSessions
}

// SweepDesktop ends, at the agent's start, what a pass or a desktop job left on the desktop when the
// agent before this one died, and says of the passes that agent had told what is so now.
func (d *Driver) SweepDesktop(ctx context.Context) {
	d.unclosedPasses().AgentStarted(d.sessions().SweepAtStart(ctx))
}

// consoleName is the name of the user at the desktop, "" when no one is.
func (d *Driver) consoleName(ctx context.Context) (string, error) {
	console, found, err := d.consoleUser(ctx)
	if err != nil || !found {
		return "", err
	}
	return console.name, nil
}

func (d *Driver) adapterFetcher() *registryFetcher {
	d.adaptersMu.Lock()
	defer d.adaptersMu.Unlock()
	if d.fetcher == nil {
		d.fetcher = &registryFetcher{registry: d.AdapterRegistry, root: d.AdapterRoot, client: http.DefaultClient}
	}
	return d.fetcher
}

// desktopHandler is what the desktop socket answers: desktop jobs (/run/desktop), UI sessions
// (uisession.Path, uisession.EvidencePath, uisession.EndPath), runtime fills (uisession.RuntimePath, runtimes.go),
// the holder of a port (PortHolderPath, portholder.go), the turns of heavy steps (heavy.Path) and whether a person held
// the desktop since a time (desktop.ControlledPath).
// The caller holds mu.
func (d *Driver) desktopHandler(ticket string) http.Handler {
	sessions := &uisession.Server{
		Fetcher:       d.adapterFetcher(),
		Launcher:      sessionLauncher{driver: d, ticket: ticket},
		EvidenceRoot:  filepath.Join(d.EvidenceRoot, ticket),
		EvidenceUsers: func(ctx context.Context) ([]int, error) { return d.evidenceUsers(ctx, ticket) },
		Runtimes:      runtimeFiller{driver: d},
		Log:           d.Log,
	}
	if d.uiSessions == nil {
		d.uiSessions = map[string]*uisession.Server{}
	}
	d.uiSessions[ticket] = sessions
	mux := http.NewServeMux()
	mux.Handle("/run/desktop", desktop.Handler(d.Desktop, d.prepareDesktopJob(ticket)))
	mux.Handle(uisession.Path, sessions)
	mux.Handle(uisession.EvidencePath, sessions)
	mux.Handle(uisession.EndPath, sessions)
	mux.Handle(uisession.RuntimePath, sessions)
	mux.HandleFunc(PortHolderPath, d.servePortHolder)
	mux.Handle(heavy.Path, heavy.Handler(&d.heavySteps, ticket))
	mux.Handle(desktop.ControlledPath, desktop.ControlledHandler(d.Desktop.Lock))
	return mux
}

// The capabilities a macOS host's sandboxes offer a run (capabilities.json, requires): its Xcode,
// its desktop user, its Node, each OS grant the desktop sessions need that the host's
// provisioning recorded (GrantsFile, scripts/qa-vm/provision.sh), and an Android emulator on
// Hypervisor.framework when the Mac supports it and its SDK has the emulator (emulator.go).
const (
	CapabilityXcode   = "xcode"
	CapabilityDesktop = "desktop"
	CapabilityNode    = "node"
	// grantSuffix names a grant's capability: "accessibility" is "accessibility-grant".
	grantSuffix = "-grant"
)

// Capabilities are what a macOS host offers a run beyond its kind. A grant is offered only once
// provisioning recorded it; one missing keeps the runs that need it off the host.
func (d *Driver) Capabilities() map[string]string {
	ctx, cancel := context.WithTimeout(context.Background(), controlTimeout)
	defer cancel()
	offered := d.installed(ctx)
	// The desktop is offered while the desktop user is at it, past the lock screen: a desktop job or
	// session is refused with anyone else there, no one, or the lock screen up. Nor while something a pass
	// left holds it: every one would be refused until it is gone.
	if d.Desktop.Lock.BlockedBy() != nil {
		// Said by UnclosedPasses.
	} else if console, found, err := d.consoleUser(ctx); err == nil && found && console.name == d.desktopUserName() {
		if locked, err := d.desktopLocked(ctx, console.uid); err == nil && !locked {
			offered[CapabilityDesktop] = d.desktopUserName()
		}
	}
	// One Android session at a time (emulator.go): none offered while a session holds the emulator.
	if emulator := d.Android.Offer("macos"); emulator != "" && d.androidHolder() == "" {
		offered[capacity.CapabilityAndroidEmulator] = emulator
	}
	return offered
}

// vmCapabilitiesTimeout bounds VMCapabilities: the first time Xcode runs after a boot it takes half a minute to answer.
const vmCapabilitiesTimeout = 5 * time.Minute

// VMCapabilities are what each ticket's VM cloned from this one offers a run: what is installed here, and the desktop,
// whose user is logged in at each boot. A VM in a VM can't be: no Android emulator.
func (d *Driver) VMCapabilities() (map[string]string, error) {
	ctx, cancel := context.WithTimeout(context.Background(), vmCapabilitiesTimeout)
	defer cancel()
	offered := d.installed(ctx)
	if ctx.Err() != nil {
		return nil, fmt.Errorf("Xcode did not say its version within %s", vmCapabilitiesTimeout)
	}
	offered[CapabilityDesktop] = d.desktopUserName()
	return offered, nil
}

// MacosVersion is the version of the macOS that runs, as "26.2".
func (d *Driver) MacosVersion() (string, error) {
	ctx, cancel := context.WithTimeout(context.Background(), vmCapabilitiesTimeout)
	defer cancel()
	output, err := d.run(ctx, d.Tools.SwVers, "-productVersion")
	if err != nil {
		return "", fmt.Errorf("macOS did not say its version: %w", err)
	}
	return strings.TrimSpace(string(output)), nil
}

// installed are the capabilities that come with what is installed: Xcode, Node and the grants of the screen.
func (d *Driver) installed(ctx context.Context) map[string]string {
	offered := map[string]string{}
	if output, err := d.run(ctx, d.Tools.Xcodebuild, "-version"); err == nil {
		if version, found := strings.CutPrefix(strings.SplitN(string(output), "\n", 2)[0], "Xcode "); found {
			offered[CapabilityXcode] = strings.TrimSpace(version)
		}
	}
	if _, major := d.nodeBin(); major > 0 {
		offered[CapabilityNode] = strconv.Itoa(major)
	}
	for _, grant := range d.grants() {
		offered[grant+grantSuffix] = "true"
	}
	return offered
}

// grants are the OS grants provisioning recorded as given in GrantsFile: {"accessibility": true,
// "screen-capture": {"unknown": "<why>"}, ...}. A grant recorded false, or unknown because
// provisioning could not read the TCC database, is not offered. No file is no grant; a file that
// does not read or parse offers none either, and is logged (logGrantsFileError).
func (d *Driver) grants() []string {
	data, err := os.ReadFile(d.GrantsFile)
	if errors.Is(err, os.ErrNotExist) {
		d.logGrantsFileError(nil)
		return nil
	}
	if err != nil {
		d.logGrantsFileError(err)
		return nil
	}
	var recorded map[string]json.RawMessage
	if err := json.Unmarshal(data, &recorded); err != nil {
		d.logGrantsFileError(fmt.Errorf("%s does not parse: %w", d.GrantsFile, err))
		return nil
	}
	d.logGrantsFileError(nil)
	var granted []string
	for grant, state := range recorded {
		if string(state) == "true" && validGrant(grant) {
			granted = append(granted, grant)
		}
	}
	sort.Strings(granted)
	return granted
}

// logGrantsFileError logs err, why the grants file offers no grant, unless it is the error logged
// last; nil (the file read, or is not there) forgets it, so the same error logs again if it comes back.
func (d *Driver) logGrantsFileError(err error) {
	text := ""
	if err != nil {
		text = err.Error()
	}
	d.grantsMu.Lock()
	defer d.grantsMu.Unlock()
	if text == d.lastGrantsFileError {
		return
	}
	d.lastGrantsFileError = text
	if err != nil && d.Log != nil {
		d.Log.Printf("desktop grants: none offered: %v", err)
	}
}

func validGrant(grant string) bool {
	if grant == "" || len(grant) > 64 {
		return false
	}
	for place, character := range grant {
		letter := character >= 'a' && character <= 'z'
		if !letter && (place == 0 || (character != '-' && (character < '0' || character > '9'))) {
			return false
		}
	}
	return true
}

// HasAdapter says the folder of adapter at tree is in the host's adapter cache (sandbox.AdapterFetcher).
func (d *Driver) HasAdapter(adapter, tree string) bool {
	_, err := os.Stat(filepath.Join(d.AdapterRoot, adapter+"-"+tree, "bin", "adapter"))
	return err == nil
}

// FetchAdapter unpacks the folder of adapter at tree from its artifact's darwin/arm64 image into the
// host's adapter cache, as a UI session's start does (sandbox.AdapterFetcher): a run's commands use
// its browser.
func (d *Driver) FetchAdapter(ctx context.Context, adapter, tree, _ string) error {
	_, err := d.adapterFetcher().Fetch(ctx, adapter, tree)
	return err
}
