// Package vmcheck has a new host VM show that it works before it takes any work: the checks of its platform run
// in the VM itself, once, after its first start as a host. A VM made before there were any holds no mark of a set-up
// and is never asked.
package vmcheck

import (
	"context"
	"errors"
	"fmt"
	"net"
	"os"
	"path/filepath"
	"runtime"
	"sync"
	"time"

	"github.com/tonypine/symphony/host_agent/internal/hostvm"
	"github.com/tonypine/symphony/host_agent/internal/manifest"
)

const (
	// markName is the file of the agent's config folder that says what the VM was set up with.
	markName = "set-up"
	// passedName is the file of the agent's state folder that says the checks passed.
	passedName = "checks-passed"

	// quietTries is how many times the checks fail before the VM says so: at its first start the desktop user is still
	// logging in, and Docker starting.
	quietTries = 3
	soonAgain  = 20 * time.Second
	again      = 5 * time.Minute
	// within bounds one check: building WebDriverAgentMac's test app and starting it is the longest.
	within = 5 * time.Minute

	screenPort = "127.0.0.1:5900"
)

// Check is one thing a VM has to do. Failing is what a person reads when it does not.
type Check struct {
	Failing string
	Run     func(context.Context) error
}

// Mark notes, at the end of a set-up, that the VM is one, with which version.
func Mark(configDir string) error {
	if err := os.MkdirAll(configDir, 0o755); err != nil {
		return err
	}
	return os.WriteFile(filepath.Join(configDir, markName), []byte(hostvm.SetUpVersion(runtime.GOOS)+"\n"), 0o644)
}

// Checks runs a VM's checks until they pass, and knows how it stands with them.
type Checks struct {
	ConfigDir, StateDir string
	Of                  []Check
	Logf                func(format string, args ...any)
	// Sleep waits between two tries, until ctx ends.
	Sleep func(ctx context.Context, wait time.Duration)

	mu     sync.Mutex
	failed string
}

// Report is how the VM stands with its checks; nil for a VM that has none to pass.
func (c *Checks) Report() *manifest.VMCheck {
	if !c.isAsked() {
		return nil
	}
	if c.hasPassed() {
		return &manifest.VMCheck{State: manifest.VMCheckPassed}
	}
	c.mu.Lock()
	defer c.mu.Unlock()
	if c.failed != "" {
		return &manifest.VMCheck{State: manifest.VMCheckFailed, Failed: c.failed}
	}
	return &manifest.VMCheck{State: manifest.VMCheckRunning}
}

// Run runs the checks until all pass or ctx ends, calling changed whenever Report answers otherwise.
func (c *Checks) Run(ctx context.Context, changed func()) {
	for try := 1; ctx.Err() == nil && c.isAsked() && !c.hasPassed(); try++ {
		failed := c.tryAll(ctx)
		if ctx.Err() != nil {
			return
		}
		if failed == "" {
			changed()
			return
		}
		wait := soonAgain
		if try >= quietTries {
			wait = again
			c.mu.Lock()
			isNew := c.failed != failed
			c.failed = failed
			c.mu.Unlock()
			if isNew {
				changed()
			}
		}
		c.Sleep(ctx, wait)
	}
}

// tryAll runs each check in turn and answers what the first that failed says, empty once all passed and that is kept.
func (c *Checks) tryAll(ctx context.Context) string {
	for _, check := range c.Of {
		checking, cancel := context.WithTimeout(ctx, within)
		err := check.Run(checking)
		cancel()
		if err != nil {
			c.Logf("the VM's check: %s: %v", check.Failing, err)
			return check.Failing
		}
	}
	if err := os.WriteFile(filepath.Join(c.StateDir, passedName), []byte(time.Now().UTC().Format(time.RFC3339)+"\n"), 0o600); err != nil {
		c.Logf("the VM's check: it passed, and that could not be kept: %v", err)
		return "The VM can't keep its own files"
	}
	c.Logf("the VM's check: passed")
	return ""
}

func (c *Checks) isAsked() bool { return IsSetUp(c.ConfigDir) }

// IsSetUp is whether the VM was set up (Mark), so made as a copy can be.
func IsSetUp(configDir string) bool { return isThere(filepath.Join(configDir, markName)) }

func (c *Checks) hasPassed() bool { return isThere(filepath.Join(c.StateDir, passedName)) }

func isThere(path string) bool {
	_, err := os.Stat(path)
	return err == nil
}

// Sleep waits for wait, or until ctx ends.
func Sleep(ctx context.Context, wait time.Duration) {
	select {
	case <-ctx.Done():
	case <-time.After(wait):
	}
}

// ScreenPortClosed checks that nobody can open the VM's screen over the network.
func ScreenPortClosed() Check { return portClosed(screenPort) }

func portClosed(address string) Check {
	return Check{Failing: "The screen can be opened over the network", Run: func(ctx context.Context) error {
		connection, err := (&net.Dialer{Timeout: 5 * time.Second}).DialContext(ctx, "tcp", address)
		if err != nil {
			return ctx.Err()
		}
		return errors.Join(fmt.Errorf("%s answers", address), connection.Close())
	}}
}
