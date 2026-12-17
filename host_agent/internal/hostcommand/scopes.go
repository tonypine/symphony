package hostcommand

import (
	"context"
	"log"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"time"
)

// Scopes runs each command in a systemd scope of its own, beside the agent's service and not in it.
// One the kernel kills for memory then takes no one with it (systemd stops a service that loses a
// process so), and what a command left running in the background outlives the agent's restarts.
//
// systemd no longer ends a command with the agent, so Dir holds the name of each one's scope while it
// runs: an agent that died with a command running ends it when it starts (EndLeftovers), and one that
// never starts again leaves it to its bound (Bound), which also takes the name away when the command ends.
type Scopes struct {
	Dir        string
	SystemdRun string
	Systemctl  string
}

var unitSafe = regexp.MustCompile(`^[A-Za-z0-9_]+$`)

// SystemdScopes are the scopes of a host run by systemd, with the running commands kept in dir; nil on
// any other host, whose commands are the agent's own children.
func SystemdScopes(dir string) *Scopes {
	if info, err := os.Stat("/run/systemd/system"); err != nil || !info.IsDir() {
		return nil
	}
	systemdRun, err := exec.LookPath("systemd-run")
	if err != nil {
		return nil
	}
	systemctl, err := exec.LookPath("systemctl")
	if err != nil {
		return nil
	}
	return &Scopes{Dir: dir, SystemdRun: systemdRun, Systemctl: systemctl}
}

// command is program run in session sessionID's scope: systemd-run makes the scope and becomes the
// program, so its process, streams and exit status are the command's. nil when systemd makes none now,
// which is tried first with a scope that does nothing. The scope is described by its session: systemd
// logs the description, which is else the program's whole command line.
func (s *Scopes) command(ctx context.Context, sessionID string, program []string) *exec.Cmd {
	if s == nil || !unitSafe.MatchString(sessionID) {
		return nil
	}
	// systemd 254 and later would put variables of their own in the command's text.
	for _, literal := range [][]string{{"--expand-environment=no"}, nil} {
		scope := append([]string{"--scope", "--quiet", "--collect"}, literal...)
		ctx, cancel := context.WithTimeout(ctx, 10*time.Second)
		err := exec.CommandContext(ctx, s.SystemdRun, append(scope, "--", "true")...).Run()
		cancel()
		if err == nil {
			scope = append(scope, "--description=Symphony host command "+sessionID, "--unit="+unit(sessionID), "--")
			return exec.Command(s.SystemdRun, append(scope, program...)...)
		}
	}
	return nil
}

func unit(sessionID string) string { return "symphony-host-command-" + sessionID + ".scope" }

// running is the file that is there while the session's command runs.
func (s *Scopes) running(sessionID string) string { return filepath.Join(s.Dir, sessionID) }

// keep notes that the session's command runs in its scope; the returned function that it no longer does.
func (s *Scopes) keep(sessionID string) (func(), error) {
	if err := os.MkdirAll(s.Dir, 0o700); err != nil {
		return nil, err
	}
	path := s.running(sessionID)
	if err := os.WriteFile(path, nil, 0o600); err != nil {
		return nil, err
	}
	return func() { _ = os.Remove(path) }, nil
}

// end ends all that is in the session's scope, what left the command's process group too. nil scopes, a
// scope that was never made and one that is gone have nothing to end.
func (s *Scopes) end(ctx context.Context, sessionID string) error {
	if s == nil || !unitSafe.MatchString(sessionID) {
		return nil
	}
	ctx, cancel := context.WithTimeout(ctx, 10*time.Second)
	defer cancel()
	return exec.CommandContext(ctx, s.Systemctl, "kill", "--signal=SIGKILL", unit(sessionID)).Run()
}

// EndLeftovers ends the commands that ran when the agent before this one died.
func (s *Scopes) EndLeftovers(ctx context.Context, logger *log.Logger) {
	if s == nil {
		return
	}
	entries, _ := os.ReadDir(s.Dir)
	for _, entry := range entries {
		if !unitSafe.MatchString(entry.Name()) {
			continue
		}
		err := s.end(ctx, entry.Name())
		// A scope that is gone already is refused too: there is nothing to end.
		logger.Printf("host command %s was running when the agent died: ended (%v)", entry.Name(), err)
		_ = os.Remove(s.running(entry.Name()))
	}
}
