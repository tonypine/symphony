//go:build !windows

package macuser

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"log"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"slices"
	"strconv"
	"strings"
	"sync"
	"syscall"
	"time"

	"github.com/tonypine/symphony/host_agent/internal/beneath"
	"github.com/tonypine/symphony/host_agent/internal/desktopstep"
	"github.com/tonypine/symphony/host_agent/internal/githubrunner"
	"github.com/tonypine/symphony/host_agent/internal/runnerrelease"
)

// githubPrefix starts the name of every account GitHub jobs run as; GitHubJobs ends no other user's processes.
const githubPrefix = "symphony-gh-"

// githubPfAnchor is those accounts' pf anchor. It goes by its name before the desktop user's, whose first rule passes the
// whole loopback, so its blocks hold for the desktop user during a job's step too.
const githubPfAnchor = "com.apple/symphony.accounts"

// The files of a runner, in a folder of root's under GitHubJobs.Root.
const (
	githubRecord = "runner.json"
	githubLock   = "lock"
	githubStatus = "status"
	githubLog    = "log"
)

// GitHubJobs runs a macOS host's GitHub jobs (githubrunner.Machine), each as an account of its repository and place, the
// lowest number no other runner of the host has: two jobs at once are never the same account. It is no administrator, has no
// password, and its home is its own. The account and its home are kept, for what the tools fetched; the
// job's work folder and its processes are not.
//
// There is no Seatbelt around a job: swift build and xcodebuild make their own, and macOS allows none inside another.
type GitHubJobs struct {
	Driver *Driver
	// Root holds a folder per runner, root's alone.
	Root     string
	Programs *runnerrelease.Cache
	Download runnerrelease.Download
	Log      *log.Logger
	// CheckFence shows, before each job, that the fence holds for its account (checkFence).
	CheckFence func(ctx context.Context, jobs *GitHubJobs, user account) error

	// starting is one at a time: two would take the same place.
	starting sync.Mutex

	mu sync.Mutex
	// desktops are the runners' desktop sockets (serveDesktop).
	desktops map[string]*http.Server

	// fencing is held while the rules change.
	fencing sync.Mutex
}

// NewGitHubJobs is driver's host's GitHub jobs, with the host's folders.
func NewGitHubJobs(driver *Driver, logger *log.Logger) *GitHubJobs {
	return &GitHubJobs{
		Driver:   driver,
		Root:     "/var/db/symphony-agent/github-runners",
		Programs: &runnerrelease.Cache{Root: "/opt/symphony/github-runner"},
		Download: runnerrelease.GitHubRunnerDownload(runnerrelease.GitHubRunnerReleases, http.DefaultClient, 0),
		Log:      logger,

		CheckFence: checkFence,
	}
}

// githubRunner is a runner's record: whose account and which place it has.
type githubRunner struct {
	Account string `json:"account"`
	Place   int    `json:"place"`
}

// Ready is githubrunner.Machine.
func (g *GitHubJobs) Ready(ctx context.Context) error {
	if isVM, err := g.Driver.run(ctx, g.Driver.Tools.Sysctl, "-n", "kern.hv_vmm_present"); err != nil || strings.TrimSpace(string(isVM)) != "1" {
		return errors.New("GitHub jobs run in a VM only")
	}
	if _, err := g.Driver.run(ctx, g.Driver.Tools.Xcodebuild, "-version"); err != nil {
		return errors.New("it has no working Xcode")
	}
	return nil
}

// Prepare fetches GitHub's runner program.
func (g *GitHubJobs) Prepare(ctx context.Context) error {
	_, err := g.program(ctx)
	return err
}

func (g *GitHubJobs) program(ctx context.Context) (string, error) {
	return g.Programs.FetchGitHubRunner(ctx, githubrunner.Version, runnerrelease.Platform(), githubrunner.MacDigest, g.Download)
}

// jobScript is run as the account: in a copy of GitHub's program of its own, which that writes its work and its own later version
// into, with nothing of the job before.
//
// The folder is made before what goes in it: what mkdir makes takes the home's inherited rights (shareHome), a clone may not.
// The job runs with umask 022: a link takes no inherited rights, only its mode, and a link of mode 0700 (umask 077) is one
// the desktop user cannot read, so a step at the desktop does not follow it to a tool the job installed (mise's
// installs/erlang/28 -> 28.5). The home itself (0700) keeps out every other account. A step's home has a Library/Preferences:
// where there is none macOS keeps no preference of the step's, a keychain search list (codesign) among them, and says nothing.
const jobScript = clearScript + ` && umask 022 && mkdir -p .tmp runner ` + stepHome + `/Library/Preferences ` + stepTemporary +
	` && cp -cR "$1/." runner && cd runner && exec ./run.sh`

const clearScript = `cd "$HOME" && umask 077 && { chmod -R u+rwX runner .tmp 2> /dev/null; rm -rf runner .tmp; }`

// keepScript is run as root around the job's launchctl: it holds the runner's lock (its descriptor 3) for as long as the job
// runs, so the runner is known to run by whatever agent looks, and keeps how it ended.
const keepScript = `status="$1"; shift; "$@" 3>&-; echo $? > "$status.new" && mv "$status.new" "$status"`

// Start is githubrunner.Machine.
func (g *GitHubJobs) Start(ctx context.Context, start githubrunner.Start) error {
	g.starting.Lock()
	defer g.starting.Unlock()
	program, err := g.program(ctx)
	if err != nil {
		return err
	}
	place, err := g.freePlace()
	if err != nil {
		return err
	}
	name := githubPrefix + start.Repository + "-" + strconv.Itoa(place)
	user, err := g.ensureAccount(ctx, name)
	if err != nil {
		return fmt.Errorf("the account %s: %w", name, err)
	}
	if err := g.fenceIn(ctx); err != nil {
		return fmt.Errorf("fencing it in: %w", err)
	}
	folder := g.folder(start.ID)
	if err := rootDir(g.Root, 0o700); err != nil {
		return err
	}
	if err := rootDir(folder, 0o700); err != nil {
		return err
	}
	record, _ := json.Marshal(githubRunner{Account: name, Place: place})
	if err := os.WriteFile(filepath.Join(folder, githubRecord), record, 0o600); err != nil {
		return err
	}
	if err := g.killProcesses(ctx, user); err != nil {
		return fmt.Errorf("ending what an earlier job left: %w", err)
	}
	// Now that nothing of the account runs: a rule pf takes and does not apply would let the job reach a ticket's app.
	if err := g.CheckFence(ctx, g, user); err != nil {
		return fmt.Errorf("the fence around it: %w", err)
	}
	if err := g.serveDesktop(ctx, start.ID, user); err != nil {
		return fmt.Errorf("its way to the desktop: %w", err)
	}
	programs, err := g.putStepProgram()
	if err != nil {
		return err
	}
	lock, err := os.OpenFile(filepath.Join(folder, githubLock), os.O_RDWR|os.O_CREATE, 0o600)
	if err != nil {
		return err
	}
	defer lock.Close()
	if err := syscall.Flock(int(lock.Fd()), syscall.LOCK_EX|syscall.LOCK_NB); err != nil {
		return fmt.Errorf("its lock: %w", err)
	}
	output, err := os.OpenFile(filepath.Join(folder, githubLog), os.O_WRONLY|os.O_CREATE|os.O_APPEND, 0o600)
	if err != nil {
		return err
	}
	defer output.Close()
	argv := append([]string{"-c", keepScript, "job", filepath.Join(folder, githubStatus)}, g.asUser(user, jobScript, program)...)
	home := g.home(name)
	// Not tied to ctx: the job outlives the command that started it, and the agent.
	command := exec.Command("/bin/sh", argv...)
	command.Dir = "/"
	command.Env = []string{
		"HOME=" + home, "USER=" + name, "LOGNAME=" + name, "SHELL=/bin/sh", "LANG=en_US.UTF-8", "TMPDIR=" + filepath.Join(home, ".tmp") + "/",
		desktopstep.SocketVariable + "=" + filepath.Join(g.Driver.control(start.ID), desktopSocket),
		"PATH=" + programs + ":/opt/homebrew/bin:/opt/homebrew/sbin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin",
		"RUNNER_TOOL_CACHE=" + filepath.Join(home, "tools"), "AGENT_TOOLSDIRECTORY=" + filepath.Join(home, "tools"),
		// GitHub's program reads it from here, and its jobs' steps do not inherit it. It stays in the program's starting
		// environment, which a process of the same account can read (ps -E): it registers the runner once, at the start,
		// and is worth nothing after.
		"ACTIONS_RUNNER_INPUT_JITCONFIG=" + start.Configuration,
	}
	command.Stdout, command.Stderr = output, output
	command.ExtraFiles = []*os.File{lock}
	command.SysProcAttr = &syscall.SysProcAttr{Setsid: true}
	if err := command.Start(); err != nil {
		return err
	}
	go func() { _ = command.Wait() }()
	return nil
}

func (g *GitHubJobs) folder(id string) string { return filepath.Join(g.Root, id) }
func (g *GitHubJobs) home(name string) string { return filepath.Join(g.Driver.HomeRoot, name) }

// asUser is the command that runs script as user, in its launchd domain.
func (g *GitHubJobs) asUser(user account, script string, args ...string) []string {
	d := g.Driver
	argv := append([]string{d.Tools.Launchctl, "asuser", user.uid}, d.AsUser...)
	argv = append(argv, user.uid, user.gid, "--", d.Tools.Taskpolicy, "-c", "utility", "/bin/sh", "-c", script, "job")
	return append(argv, args...)
}

func (g *GitHubJobs) ensureAccount(ctx context.Context, name string) (account, error) {
	d := g.Driver
	user, found, err := d.lookup(ctx, name)
	if err != nil {
		return user, err
	}
	if !found {
		// Its own full name: sysadminctl makes no user whose full name another has.
		if user, err = d.addAccount(ctx, name, "GitHub jobs "+name, g.home(name)); err != nil {
			return user, err
		}
		if err := d.markMigrated(name); err != nil {
			return user, err
		}
	}
	if user, err = d.ownGroup(ctx, user); err != nil {
		return user, err
	}
	if _, err := d.ownedDir(user, d.HomeRoot, name); err != nil {
		return user, err
	}
	// The home may still be held, by the agent's start (CloseHomes) or the hand-back of the account's last desktop step:
	// the job waits for it, as long as its start may.
	state, release, err := d.takeHome(ctx, g.home(name))
	if err != nil {
		return user, fmt.Errorf("the account's home is still being closed: %w", err)
	}
	defer release()
	// Anew each time, as no job of the account runs now: an entry given twice would be there twice. An earlier agent
	// gave the account an entry of its own, which made a folder it made read-only writable to it all the same.
	if _, err := d.run(ctx, d.Tools.Chmod, "-N", g.home(name)); err != nil {
		return user, err
	}
	// No entry is left: the desktop user reaches the home no more.
	state.open = false
	if err := d.shareHome(ctx, g.home(name)); err != nil {
		return user, err
	}
	// What a step of an earlier job left that its close did not hand back (a process of the step that would not end).
	if err := d.handBackAll(ctx, g.home(name), state, name); err != nil {
		g.Log.Printf("%s: what the desktop user made in the home is not all the account's: %v", name, err)
	}
	// Once: what an earlier agent's jobs made in the home (the account's caches) carries that agent's entries.
	d.migrateHome(ctx, g.home(name), user)
	// sysadminctl makes a home others can look into.
	home, err := beneath.Open(d.HomeRoot, name)
	if err != nil {
		return user, err
	}
	defer home.Close()
	return user, home.File().Chmod(0o700)
}

// records are the host's runners by their ids.
func (g *GitHubJobs) records() (map[string]githubRunner, error) {
	entries, err := os.ReadDir(g.Root)
	if errors.Is(err, os.ErrNotExist) {
		return nil, nil
	}
	if err != nil {
		return nil, err
	}
	records := map[string]githubRunner{}
	for _, entry := range entries {
		var record githubRunner
		data, err := os.ReadFile(filepath.Join(g.folder(entry.Name()), githubRecord))
		if err == nil {
			err = json.Unmarshal(data, &record)
		}
		if err != nil {
			// A start cut short before its account was known: nothing of it ran.
			record = githubRunner{}
		}
		records[entry.Name()] = record
	}
	return records, nil
}

func (g *GitHubJobs) freePlace() (int, error) {
	records, err := g.records()
	if err != nil {
		return 0, err
	}
	taken := map[int]bool{}
	for _, record := range records {
		taken[record.Place] = true
	}
	place := 1
	for taken[place] {
		place++
	}
	return place, nil
}

// List is githubrunner.Machine.
func (g *GitHubJobs) List(context.Context) ([]githubrunner.Found, error) {
	records, err := g.records()
	if err != nil {
		return nil, err
	}
	found := []githubrunner.Found{}
	for id := range records {
		runner := githubrunner.Found{ID: id, Running: isLocked(filepath.Join(g.folder(id), githubLock))}
		printed, err := readPrinted(filepath.Join(g.folder(id), githubLog), runner.Running)
		runner.TookJob = printed.TookJob
		if !runner.Running {
			runner.Output = printed.Last()
			if err != nil {
				runner.Output += "What it printed could not be read: " + err.Error()
			}
			status, err := os.ReadFile(filepath.Join(g.folder(id), githubStatus))
			if err == nil {
				runner.Status, err = strconv.Atoi(strings.TrimSpace(string(status)))
			}
			_, lockErr := os.Stat(filepath.Join(g.folder(id), githubLock))
			switch {
			// No lock was ever taken: the start stopped (the agent started again) before the job ran.
			case err != nil && errors.Is(lockErr, os.ErrNotExist):
				runner.Status, runner.Why = 137, "Its start was cut short before its job ran."
			case err != nil:
				runner.Status, runner.Why = 137, "The VM started again in the middle of it."
			case runner.Status != 0:
				runner.Why = fmt.Sprintf("Its program ended with status %d.", runner.Status)
			}
		}
		found = append(found, runner)
	}
	return found, nil
}

func readPrinted(path string, isRunning bool) (*githubrunner.Printed, error) {
	log, err := os.Open(path)
	if errors.Is(err, os.ErrNotExist) {
		// Its start was cut short before it printed anything.
		return &githubrunner.Printed{}, nil
	}
	if err != nil {
		return &githubrunner.Printed{}, err
	}
	defer log.Close()
	return githubrunner.ReadPrinted(log, isRunning)
}

// AwaitEnd is githubrunner.Machine: the end of the process keepScript runs in frees the runner's lock.
func (g *GitHubJobs) AwaitEnd(ctx context.Context, id string) error {
	file, err := os.Open(filepath.Join(g.folder(id), githubLock))
	if err != nil {
		return err
	}
	freed := make(chan error, 1)
	go func() {
		defer file.Close()
		for {
			err := syscall.Flock(int(file.Fd()), syscall.LOCK_SH)
			if !errors.Is(err, syscall.EINTR) {
				freed <- err
				return
			}
		}
	}()
	select {
	case err := <-freed:
		return err
	case <-ctx.Done():
		return ctx.Err()
	}
}

// isLocked is whether the process keepScript runs in still holds the file's lock.
func isLocked(path string) bool {
	file, err := os.Open(path)
	if err != nil {
		return false
	}
	defer file.Close()
	return errors.Is(syscall.Flock(int(file.Fd()), syscall.LOCK_SH|syscall.LOCK_NB), syscall.EWOULDBLOCK)
}

// Remove is githubrunner.Machine.
func (g *GitHubJobs) Remove(ctx context.Context, id string) error {
	records, err := g.records()
	if err != nil {
		return err
	}
	record, found := records[id]
	if !found {
		return nil
	}
	var user account
	if record.Account != "" {
		if user, found, err = g.Driver.lookup(ctx, record.Account); err != nil {
			return err
		}
	}
	if err := g.stopDesktop(id); err != nil {
		return err
	}
	if user.name != "" && found {
		if err := g.killProcesses(ctx, user); err != nil {
			return err
		}
		deadline := time.Now().Add(killedWithin)
		for isLocked(filepath.Join(g.folder(id), githubLock)) {
			if time.Now().After(deadline) {
				return fmt.Errorf("the job of %s still runs", record.Account)
			}
			time.Sleep(20 * time.Millisecond)
		}
		// As the account: its folders are its own to swap, and root follows none of them.
		argv := g.asUser(user, clearScript)
		clear := exec.CommandContext(ctx, argv[0], argv[1:]...)
		clear.Dir, clear.Env = "/", []string{"HOME=" + g.home(record.Account), "PATH=/usr/bin:/bin"}
		if said, err := clear.CombinedOutput(); err != nil {
			return fmt.Errorf("emptying the work folder of %s: %w", record.Account, emptyingFailure(ctx, err, string(said)))
		}
	}
	return os.RemoveAll(g.folder(id))
}

// emptyingFailure is why clearScript failed: what it said, or, when a signal ended it, whose that was. It has no time limit.
func emptyingFailure(ctx context.Context, err error, said string) error {
	if ctx.Err() != nil {
		return fmt.Errorf("cut short, as the agent stops: %w", err)
	}
	if exit := (*exec.ExitError)(nil); errors.As(err, &exit) && !exit.Exited() {
		return fmt.Errorf("something other than this removal ended it: %w: %s", err, strings.TrimSpace(said))
	}
	return fmt.Errorf("%w: %s", err, strings.TrimSpace(said))
}

func (g *GitHubJobs) killProcesses(ctx context.Context, user account) error {
	if !strings.HasPrefix(user.name, githubPrefix) || user.uid == "" || user.uid == "0" {
		return fmt.Errorf("%q is no account of GitHub jobs: its processes are never ended", user.name)
	}
	return g.Driver.endAccountProcesses(ctx, user)
}

// fenceRules keep the accounts uids off the private networks and off the loopback's ports first to last: what the agent
// serves there and the VM's own ways in. The internet they reach, and a server of their own on the loopback. desktop, when
// not "", is the desktop user, fenced as they are: a job's step runs the job's code as that user.
//
// What another account serves on the loopback is not kept from them: macOS pf can't tell on the loopback both who sends
// and who receives (its tag does not survive the way out and in). So a VM that takes GitHub jobs takes no ticket, whose
// apps under test serve there: Symphony refuses both on one Mac VM (VmLimits).
func fenceRules(uids []string, desktop string, ports ...PortRange) string {
	if desktop != "" {
		uids = append(slices.Clone(uids), desktop)
	}
	users := "user { " + strings.Join(uids, " ") + " }\n"
	rules := "block return out quick inet proto { tcp udp } from any to { 10.0.0.0/8 172.16.0.0/12 192.168.0.0/16 100.64.0.0/10 169.254.0.0/16 } " + users +
		"block return out quick inet6 proto { tcp udp } from any to { fc00::/7 fe80::/10 } " + users
	for _, port := range ports {
		rules += fmt.Sprintf("block return out quick proto { tcp udp } from any to { 127.0.0.0/8 ::1 } port %d:%d ", port.First, port.Last) + users
	}
	return rules
}

// vmWaysIn are the VM's own servers a person comes in by (macWaysIn), which take the desktop user's password: a job that
// reached them on the loopback could try it. A job's own adb server (5037) is its own: a Mac VM runs no emulator.
func vmWaysIn() []PortRange {
	ranges := make([]PortRange, len(macWaysIn))
	for at, port := range macWaysIn {
		ranges[at] = PortRange{First: port, Last: port}
	}
	return ranges
}

// fence loads the rules of every account of GitHub jobs the host has, at each start and at the agent's (FenceAtStart): pf
// forgets them when the VM starts. A host with none loads nothing.
//
// Once the VM has one, the desktop user is fenced with them for good, not only while a step has the desktop: what a step
// left that a sweep could not end (steps.go in package desktop) stays fenced too. A Mac VM that takes GitHub jobs takes no
// ticket (VmLimits), so nothing of a ticket's runs as that user there; what it loses is the agent's status page, which
// the tray reads, and the agent's proxy.
func (g *GitHubJobs) fence(ctx context.Context) error {
	d := g.Driver
	homes, err := os.ReadDir(d.HomeRoot)
	if err != nil {
		return err
	}
	var uids []string
	for _, home := range homes {
		if !strings.HasPrefix(home.Name(), githubPrefix) {
			continue
		}
		user, found, err := d.lookup(ctx, home.Name())
		if err != nil {
			return err
		}
		if found {
			uids = append(uids, user.uid)
		}
	}
	if len(uids) == 0 {
		// No account to fence: a VM that never took a GitHub job.
		return nil
	}
	var desktop string
	user, found, err := d.lookup(ctx, d.desktopUserName())
	if err != nil {
		return err
	}
	if found {
		desktop = user.uid
	}
	rules := fenceRules(uids, desktop, append([]PortRange{d.ProxyPorts, {First: statusPort(), Last: statusPort()}}, vmWaysIn()...)...)
	if _, err := runStepCommand(ctx, stepCommand{tool: d.Tools.Pfctl, args: []string{"-a", githubPfAnchor, "-f", "-"}, stdin: rules}); err != nil {
		return err
	}
	info, err := runStepCommand(ctx, stepCommand{tool: d.Tools.Pfctl, args: []string{"-s", "info"}})
	if err != nil || strings.Contains(string(info), "Status: Enabled") {
		return err
	}
	_, err = runStepCommand(ctx, stepCommand{tool: d.Tools.Pfctl, args: []string{"-E"}})
	return err
}

// UsedMB is githubrunner.Metered: what the processes of each runner's account use, compressed memory too.
func (g *GitHubJobs) UsedMB(ctx context.Context) (map[string]int, error) {
	records, err := g.records()
	if err != nil {
		return nil, err
	}
	printed, err := g.Driver.run(ctx, g.Driver.Tools.Top, "-l", "1", "-stats", "pid,uid,mem")
	if err != nil {
		return nil, err
	}
	byUID := readUsedKB(string(printed))
	used := map[string]int{}
	for id, record := range records {
		user, found, err := g.Driver.lookup(ctx, record.Account)
		if err != nil {
			return nil, err
		}
		if found {
			used[id] = byUID[user.uid] >> 10
		}
	}
	return used, nil
}

// readUsedKB adds up, by user, the lines `<pid> <uid> <memory>` of top, whose memory is "5216K", "44M" or "1G", with a + or
// a - after it once it changed.
func readUsedKB(printed string) map[string]int {
	used := map[string]int{}
	for _, line := range strings.Split(printed, "\n") {
		fields := strings.Fields(line)
		if len(fields) != 3 {
			continue
		}
		if _, err := strconv.Atoi(fields[0]); err != nil {
			continue
		}
		memory := strings.TrimRight(fields[2], "+-")
		if memory == "" {
			continue
		}
		amount, err := strconv.Atoi(memory[:len(memory)-1])
		shift, known := map[byte]int{'B': -10, 'K': 0, 'M': 10, 'G': 20}[memory[len(memory)-1]]
		if err != nil || !known {
			continue
		}
		if shift < 0 {
			amount, shift = amount>>10, 0
		}
		used[fields[1]] += amount << shift
	}
	return used
}

var _ githubrunner.Metered = (*GitHubJobs)(nil)
