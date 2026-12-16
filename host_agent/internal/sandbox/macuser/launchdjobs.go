//go:build !windows

package macuser

import (
	"context"
	"errors"
	"os"
	"path/filepath"
	"strings"

	"github.com/tonypine/symphony/host_agent/internal/desktop"
)

// desktopLaunchd is the desktop user's launchd, its gui domain, asked with launchctl.
type desktopLaunchd struct{ driver *Driver }

// domain is the desktop user's, "" when the user is not there.
func (l desktopLaunchd) domain(ctx context.Context) (string, error) {
	user, found, err := l.driver.lookup(ctx, l.driver.desktopUserName())
	if err != nil {
		return "", err
	}
	if !found {
		return "", errors.New("this host has no " + l.driver.desktopUserName() + " user")
	}
	return "gui/" + user.uid, nil
}

// Labels reads the domain's services: between "services = {" and its closing brace, one a line, the label last.
func (l desktopLaunchd) Labels(ctx context.Context) ([]string, error) {
	domain, err := l.domain(ctx)
	if err != nil {
		return nil, err
	}
	out, err := l.driver.run(ctx, l.driver.Tools.Launchctl, "print", domain)
	if err != nil {
		return nil, err
	}
	_, services, found := strings.Cut(string(out), "\n\tservices = {\n")
	if !found {
		return nil, errors.New("launchctl print " + domain + " lists no services")
	}
	services, _, _ = strings.Cut(services, "\n\t}")
	var labels []string
	for _, line := range strings.Split(services, "\n") {
		if fields := strings.Fields(line); len(fields) >= 3 {
			labels = append(labels, fields[len(fields)-1])
		}
	}
	return labels, nil
}

func (l desktopLaunchd) Describe(ctx context.Context, label string) (desktop.LaunchdJob, bool, error) {
	domain, err := l.domain(ctx)
	if err != nil {
		return desktop.LaunchdJob{}, false, err
	}
	out, err := l.driver.run(ctx, l.driver.Tools.Launchctl, "print", domain+"/"+label)
	if exitCode(err) == launchdNoSuchJob {
		return desktop.LaunchdJob{}, false, nil
	}
	if err != nil {
		return desktop.LaunchdJob{}, false, err
	}
	job := desktop.LaunchdJob{Label: label}
	for _, line := range strings.Split(string(out), "\n") {
		if path, found := strings.CutPrefix(line, "\tpath = "); found {
			job.Path = path
		}
		if program, found := strings.CutPrefix(line, "\tprogram = "); found {
			job.Program = program
		}
	}
	return job, true, nil
}

// launchdNoSuchJob is launchctl's exit status for a job that is not loaded ("Could not find service").
const launchdNoSuchJob = 113

// Unload stops the job, and removes the plist an app put into the desktop user's LaunchAgents, which would
// load it again at the next login.
func (l desktopLaunchd) Unload(ctx context.Context, job desktop.LaunchdJob) error {
	domain, err := l.domain(ctx)
	if err != nil {
		return err
	}
	if _, err := l.driver.run(ctx, l.driver.Tools.Launchctl, "bootout", domain+"/"+job.Label); err != nil && exitCode(err) != launchdNoSuchJob {
		return err
	}
	if filepath.Dir(job.Path) != filepath.Join(l.driver.HomeRoot, l.driver.desktopUserName(), "Library", "LaunchAgents") {
		return nil
	}
	if err := os.Remove(job.Path); err != nil && !errors.Is(err, os.ErrNotExist) {
		return err
	}
	return nil
}
