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
// whole loopback.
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

	// starting is one at a time: two would take the same place.
	starting sync.Mutex

	mu sync.Mutex
	// desktops are the runners' desktop sockets (serveDesktop).
	desktops map[string]*http.Server
}

// NewGitHubJobs is driver's host's GitHub jobs, with the host's folders.
func NewGitHubJobs(driver *Driver, logger *log.Logger) *GitHubJobs {
	return &GitHubJobs{
		Driver:   driver,
		Root:     "/var/db/symphony-agent/github-runners",
		Programs: &runnerrelease.Cache{Root: "/opt/symphony/github-runner"},
		Download: runnerrelease.GitHubRunnerDownload(runnerrelease.GitHubRunnerReleases, http.DefaultClient, 0),
		Log:      logger,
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
const jobScript = clearScript + ` && mkdir -p .tmp runner ` + stepHome + ` ` + stepTemporary + ` && cp -cR "$1/." runner && cd runner && exec ./run.sh`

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
	if err := g.fence(ctx); err != nil {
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
		// GitHub's program reads it from here and takes it out of what its jobs get.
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
		if user, err = d.addAccount(ctx, name, "GitHub jobs", g.home(name)); err != nil {
			return user, err
		}
	}
	if user, err = d.ownGroup(ctx, user); err != nil {
		return user, err
	}
	if _, err := d.ownedDir(user, d.HomeRoot, name); err != nil {
		return user, err
	}
	// Anew each time, as no job of the account runs now: an entry given twice would be there twice.
	if _, err := d.run(ctx, d.Tools.Chmod, "-N", g.home(name)); err != nil {
		return user, err
	}
	if err := d.shareHome(ctx, g.home(name), user); err != nil {
		return user, err
	}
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
		if !runner.Running {
			output := readFrom(filepath.Join(g.folder(id), githubLog), 0)
			runner.Output = output[max(0, len(output)-githubrunner.OutputBytes):]
			status, err := os.ReadFile(filepath.Join(g.folder(id), githubStatus))
			if err == nil {
				runner.Status, err = strconv.Atoi(strings.TrimSpace(string(status)))
			}
			switch {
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
			return fmt.Errorf("emptying the work folder of %s: %w: %s", record.Account, err, strings.TrimSpace(string(said)))
		}
	}
	return os.RemoveAll(g.folder(id))
}

func (g *GitHubJobs) killProcesses(ctx context.Context, user account) error {
	if !strings.HasPrefix(user.name, githubPrefix) || user.uid == "" || user.uid == "0" {
		return fmt.Errorf("%q is no account of GitHub jobs: its processes are never ended", user.name)
	}
	return g.Driver.killUserProcesses(ctx, user, "")
}

// fenceRules keep the accounts uids off the private networks and off what Symphony serves on the loopback (the ports first to
// last); the internet they reach.
func fenceRules(uids []string, ports ...PortRange) string {
	users := "user { " + strings.Join(uids, " ") + " }\n"
	rules := "block return out quick inet proto { tcp udp } from any to { 10.0.0.0/8 172.16.0.0/12 192.168.0.0/16 100.64.0.0/10 169.254.0.0/16 } " + users +
		"block return out quick inet6 proto { tcp udp } from any to { fc00::/7 fe80::/10 } " + users
	for _, port := range ports {
		rules += fmt.Sprintf("block return out quick inet proto tcp from any to 127.0.0.1 port %d:%d ", port.First, port.Last) + users
	}
	return rules
}

// fence loads the rules of every account of GitHub jobs the host has, at each start: pf forgets them when the VM starts.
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
	rules := fenceRules(uids, d.ProxyPorts, PortRange{First: statusPort(), Last: statusPort()})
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
