//go:build !windows

package macuser

import (
	"context"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strconv"
	"strings"

	"github.com/tonypine/symphony/host_agent/internal/beneath"
	"github.com/tonypine/symphony/host_agent/internal/desktop"
)

// desktopLaunchd is the desktop user's launchd, asked with launchctl: its gui domain, whose jobs go by their labels, and its
// user domain, whose go by "user/<uid>/<label>" (a step may load a job there too).
type desktopLaunchd struct{ driver *Driver }

// uid is the desktop user's.
func (l desktopLaunchd) uid(ctx context.Context) (string, error) {
	user, found, err := l.driver.lookup(ctx, l.driver.desktopUserName())
	if err != nil {
		return "", err
	}
	if !found {
		return "", errors.New("this host has no " + l.driver.desktopUserName() + " user")
	}
	return user.uid, nil
}

// target is the service label names, in its domain.
func (l desktopLaunchd) target(ctx context.Context, label string) (string, error) {
	if strings.HasPrefix(label, "user/") {
		return label, nil
	}
	uid, err := l.uid(ctx)
	if err != nil {
		return "", err
	}
	return "gui/" + uid + "/" + label, nil
}

// Labels reads both domains' services.
func (l desktopLaunchd) Labels(ctx context.Context) ([]string, error) {
	uid, err := l.uid(ctx)
	if err != nil {
		return nil, err
	}
	var labels []string
	for _, domain := range []string{"gui/" + uid, "user/" + uid} {
		out, err := l.driver.run(ctx, l.driver.Tools.Launchctl, "print", domain)
		if err != nil {
			return nil, err
		}
		services := servicesOf(string(out))
		if services == nil {
			return nil, errors.New("launchctl print " + domain + " lists no services")
		}
		for _, service := range services {
			if strings.HasPrefix(domain, "user/") {
				labels = append(labels, domain+"/"+service.label)
			} else {
				labels = append(labels, service.label)
			}
		}
	}
	return labels, nil
}

// launchdService is a job a domain lists, and its process, 0 when it runs none.
type launchdService struct {
	pid   int
	label string
}

// servicesOf are the jobs `launchctl print <domain>` lists: one a line, the pid first and the label last. nil
// when it lists none.
func servicesOf(domain string) []launchdService {
	_, listed, found := strings.Cut(domain, "\n\tservices = {\n")
	if !found {
		return nil
	}
	listed, _, _ = strings.Cut(listed, "\n\t}")
	services := []launchdService{}
	for _, line := range strings.Split(listed, "\n") {
		if fields := strings.Fields(line); len(fields) >= 3 {
			pid, _ := strconv.Atoi(fields[0])
			services = append(services, launchdService{pid: pid, label: fields[len(fields)-1]})
		}
	}
	return services
}

func (l desktopLaunchd) Describe(ctx context.Context, label string) (desktop.LaunchdJob, bool, error) {
	target, err := l.target(ctx, label)
	if err != nil {
		return desktop.LaunchdJob{}, false, err
	}
	out, err := l.driver.run(ctx, l.driver.Tools.Launchctl, "print", target)
	if exitCode(err) == launchdNoSuchJob {
		return desktop.LaunchdJob{}, false, nil
	}
	if err != nil {
		return desktop.LaunchdJob{}, false, err
	}
	return describedJob(label, string(out)), true, nil
}

// describedJob is label's job as `launchctl print <domain>/<label>` describes it: its top-level lines "path = ",
// "program = " and "pid = ", and the blocks "arguments = {" and "environment = {", one entry a line. The environment the job
// inherits from the session ("inherited environment") and launchd's defaults are not the job's own, and a login changes them.
func describedJob(label, described string) desktop.LaunchdJob {
	job := desktop.LaunchdJob{Label: label}
	var block *[]string
	for _, line := range strings.Split(described, "\n") {
		if block != nil {
			if line == "\t}" {
				block = nil
			} else if entry, found := strings.CutPrefix(line, "\t\t"); found {
				*block = append(*block, entry)
			}
			continue
		}
		switch {
		case line == "\targuments = {":
			block = &job.Arguments
		case line == "\tenvironment = {":
			block = &job.Environment
		case strings.HasPrefix(line, "\tpath = "):
			job.Path = strings.TrimPrefix(line, "\tpath = ")
		case strings.HasPrefix(line, "\tprogram = "):
			job.Program = strings.TrimPrefix(line, "\tprogram = ")
		case strings.HasPrefix(line, "\tpid = "):
			job.PID, _ = strconv.Atoi(strings.TrimPrefix(line, "\tpid = "))
		}
	}
	return job
}

// launchdNoSuchJob is launchctl's exit status for a job that is not loaded ("Could not find service").
const launchdNoSuchJob = 113

// removeBeneath removes names from the folder steps lead to under root, through no link: the folders on the way are
// a user's to swap. A folder or a name that is not there is no error.
func removeBeneath(root string, steps []string, names ...string) error {
	folder, err := beneath.Open(root, steps...)
	if errors.Is(err, os.ErrNotExist) {
		return nil
	}
	if err != nil {
		return err
	}
	defer folder.Close()
	for _, name := range names {
		if err := folder.Remove(name); err != nil {
			return err
		}
	}
	return nil
}

// Unload stops the job, and removes the plist an app put into the desktop user's LaunchAgents, which would
// load it again at the next login.
func (l desktopLaunchd) Unload(ctx context.Context, job desktop.LaunchdJob) error {
	target, err := l.target(ctx, job.Label)
	if err != nil {
		return err
	}
	if _, err := l.driver.run(ctx, l.driver.Tools.Launchctl, "bootout", target); err != nil && exitCode(err) != launchdNoSuchJob {
		return err
	}
	steps := []string{l.driver.desktopUserName(), "Library", "LaunchAgents"}
	if filepath.Dir(job.Path) != filepath.Join(append([]string{l.driver.HomeRoot}, steps...)...) {
		return nil
	}
	return removeBeneath(l.driver.HomeRoot, steps, filepath.Base(job.Path))
}

// Load bootstraps the job's plist into the desktop user's domain the job's label names.
func (l desktopLaunchd) Load(ctx context.Context, job desktop.LaunchdJob) error {
	uid, err := l.uid(ctx)
	if err != nil {
		return err
	}
	domain := "gui/" + uid
	if strings.HasPrefix(job.Label, "user/") {
		domain = "user/" + uid
	}
	said, err := l.driver.runSaying(ctx, l.driver.Tools.Launchctl, "bootstrap", domain, job.Path)
	if err != nil {
		return fmt.Errorf("launchctl bootstrap %s %s: %w: %s", domain, job.Path, err, said)
	}
	return nil
}
