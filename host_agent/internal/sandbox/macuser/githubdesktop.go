//go:build !windows

package macuser

import (
	"context"
	"errors"
	"fmt"
	"io"
	"net/http"
	"os"
	"path/filepath"
	"strings"

	"github.com/tonypine/symphony/host_agent/internal/beneath"
	"github.com/tonypine/symphony/host_agent/internal/desktop"
	"github.com/tonypine/symphony/host_agent/internal/desktopstep"
	"github.com/tonypine/symphony/host_agent/internal/githubrunner"
	"github.com/tonypine/symphony/host_agent/internal/manifest"
)

// A GitHub job runs a step at the VM's desktop with symphony-desktop-step (package desktopstep), on a socket its account alone
// reaches: the command runs as the desktop's user, in the job's turn, and reaches the job's home only while it runs.

// The folders of a job's home that a step's command has for its own.
const (
	stepHome      = ".tmp/desktop-home"
	stepTemporary = ".tmp/desktop"
)

// serveDesktop has the agent listen on runner id's desktop socket, once.
func (g *GitHubJobs) serveDesktop(ctx context.Context, id string, user account) error {
	d := g.Driver
	g.mu.Lock()
	defer g.mu.Unlock()
	if g.desktops[id] != nil {
		return nil
	}
	if err := rootDir(d.ControlRoot, 0o755); err != nil {
		return err
	}
	if _, err := d.ownedDir(user, d.ControlRoot, id); err != nil {
		return err
	}
	listener, err := beneath.Listen(filepath.Join(d.control(id), desktopSocket), func(made string) error {
		_, err := d.run(ctx, d.Tools.Chown, "-h", user.owner(), made)
		return err
	})
	if err != nil {
		return err
	}
	server := &http.Server{Handler: desktopstep.Handler(g.stepRunner(id, user)), ReadHeaderTimeout: controlTimeout}
	if g.desktops == nil {
		g.desktops = map[string]*http.Server{}
	}
	g.desktops[id] = server
	go func() { _ = server.Serve(listener) }()
	return nil
}

func (g *GitHubJobs) stopDesktop(id string) error {
	g.mu.Lock()
	defer g.mu.Unlock()
	if server := g.desktops[id]; server != nil {
		server.Close()
		delete(g.desktops, id)
	}
	return os.RemoveAll(g.Driver.control(id))
}

// ServeDesktops has the jobs that an agent before this one started reach the desktop again.
func (g *GitHubJobs) ServeDesktops(ctx context.Context) {
	found, err := g.List(ctx)
	if err != nil {
		g.Log.Printf("the GitHub jobs could not be read: %v", err)
		return
	}
	records, _ := g.records()
	for _, runner := range found {
		if !runner.Running {
			continue
		}
		user, known, err := g.Driver.lookup(ctx, records[runner.ID].Account)
		if err == nil && known {
			err = g.serveDesktop(ctx, runner.ID, user)
		}
		if err != nil {
			g.Log.Printf("GitHub runner %s does not reach the desktop: %v", runner.ID, err)
		}
	}
}

func (g *GitHubJobs) stepRunner(id string, user account) desktopstep.Runner {
	return func(ctx context.Context, request desktopstep.Request, turned func(), output io.Writer) (int, error) {
		job, err := g.stepJob(ctx, user, request)
		if err != nil {
			return 0, err
		}
		job.Turn = manifest.DesktopTurn{Kind: manifest.DesktopTurnGitHubJob, RunnerID: id}
		job.Output = output
		sweep := job.Sweep
		job.Sweep = func() (func(), error) {
			turned()
			return sweep()
		}
		result, err := g.Driver.Desktop.Run(ctx, job)
		if errors.Is(err, desktop.ErrBusy) {
			return 0, desktopstep.ErrBusy
		}
		return result.Status, err
	}
}

// stepJob is request as the host runs it. The environment is what the step named and no more: a job's secrets are the job's.
func (g *GitHubJobs) stepJob(ctx context.Context, user account, request desktopstep.Request) (desktop.Job, error) {
	d := g.Driver
	home := resolve(g.home(user.name))
	dir, err := filepath.EvalSymlinks(request.Dir)
	if err != nil || !filepath.IsAbs(request.Dir) || !strings.HasPrefix(dir, home+"/") {
		return desktop.Job{}, fmt.Errorf("the step's folder %q is outside the job's home", request.Dir)
	}
	console, found, err := d.consoleUser(ctx)
	if err != nil {
		return desktop.Job{}, err
	}
	if !found || console.name != d.desktopUserName() {
		return desktop.Job{}, fmt.Errorf("%s is not logged in at the desktop", d.desktopUserName())
	}
	environment := append([]string{
		"HOME=" + filepath.Join(home, stepHome), "CFFIXED_USER_HOME=" + filepath.Join(home, stepHome),
		"USER=" + console.name, "LOGNAME=" + console.name, "LANG=en_US.UTF-8", "PATH=" + searchPath,
	}, temporaryEnv(filepath.Join(home, stepTemporary))...)
	for name, value := range request.Environment {
		environment = append(environment, name+"="+value)
	}
	// The folder is entered as the desktop user (asUserIn), not by root: by the time the step starts, the job may have
	// swapped a folder on its path for a link into another job's home, which the desktop user cannot enter.
	argv := append([]string{d.Tools.Launchctl, "asuser", console.uid}, d.AsUser...)
	argv = append(append(argv, asUserIn(console.uid, console.gid, dir)...), "/usr/bin/env", "--")
	hold, open := g.openStep(user, console, home)
	return desktop.Job{
		Argv: append(argv, request.Argv...), Dir: "/", Env: environment, Timeout: request.Limit(), Wait: request.Wait(),
		Sweep: d.sessions().SweepForJob, Home: hold, Open: open,
	}, nil
}

// openStep opens the desktop to a step of user's. The desktop user is in the jobs' fence (fence), loaded again here as it
// has to be now, and what it runs is recorded (desktop.Sessions.OpenStep). Its close ends whatever the step left, wherever
// its program is, before the job's home is closed: nothing of the job's code outlives the step with the desktop user's reach,
// into another repository's step. What will not end keeps the desktop, named, until it is gone.
func (g *GitHubJobs) openStep(user, desktopUser account, home string) (desktop.HomeHold, func() (func(), error)) {
	hold, open := g.Driver.openDesktop(user.name, home)
	return hold, func() (func(), error) {
		ctx, cancel := context.WithTimeout(context.Background(), controlTimeout)
		defer cancel()
		if err := g.fenceIn(ctx); err != nil {
			return nil, fmt.Errorf("fencing the step in: %w", err)
		}
		if err := g.Driver.sessions().OpenStep(); err != nil {
			return nil, fmt.Errorf("what the step leaves could not be ended: %w", err)
		}
		closeHome, err := open()
		if err != nil {
			return nil, err
		}
		return func() {
			if err := g.Driver.sessions().EndLeftovers(); err != nil {
				g.Log.Printf("what a step of %s left at the desktop, as %s: %v", user.name, desktopUser.name, err)
			}
			closeHome()
		}, nil
	}
}

// putStepProgram puts symphony-desktop-step, the agent's own program, in a folder every job has on its PATH.
func (g *GitHubJobs) putStepProgram() (folder string, err error) {
	folder = filepath.Join(g.Programs.Root, "bin")
	if err := os.MkdirAll(folder, 0o755); err != nil {
		return "", err
	}
	program := filepath.Join(folder, desktopstep.Program)
	text := "#!/bin/sh\nexec '" + g.Driver.AsUser[0] + "' " + desktopstep.Subcommand + " \"$@\"\n"
	if there, err := os.ReadFile(program); err == nil && string(there) == text {
		return folder, nil
	}
	if err := os.WriteFile(program+".new", []byte(text), 0o755); err != nil {
		return "", err
	}
	return folder, os.Rename(program+".new", program)
}

var _ githubrunner.Machine = (*GitHubJobs)(nil)
