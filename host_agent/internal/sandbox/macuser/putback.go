//go:build !windows

package macuser

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"time"

	"github.com/tonypine/symphony/host_agent/internal/uisession"
)

// What a pass's adapters change of the desktop itself (the desktop user's appearance) they put back when
// they close. One that was killed does not, so the host has the adapter put it back once the pass's
// sessions have ended (its bin/end-app: adapters/README.md), and at the agent's start, after a restart of
// the Mac too: which adapter is kept on disk from before it starts until the desktop is as it was.

// desktopAdapter is the adapter the last pass drove the desktop with, as it is kept on disk.
type desktopAdapter struct {
	Folder string          `json:"folder"`
	Target json.RawMessage `json:"target,omitempty"`
}

func (d *Driver) desktopAdapterFile() string {
	return filepath.Join(filepath.Dir(d.StateRoot), "desktop-adapter.json")
}

// rememberingAdapter keeps the pass's adapter on disk, once the desktop is the pass's, then runs open.
func (d *Driver) rememberingAdapter(folder string, target json.RawMessage, open func() (func(), error)) func() (func(), error) {
	return func() (func(), error) {
		kept, err := json.Marshal(desktopAdapter{Folder: folder, Target: target})
		if err == nil {
			err = os.WriteFile(d.desktopAdapterFile()+".new", kept, 0o600)
		}
		if err == nil {
			err = os.Rename(d.desktopAdapterFile()+".new", d.desktopAdapterFile())
		}
		if err != nil {
			return nil, fmt.Errorf("the pass's adapter could not be kept for the desktop's check: %w", err)
		}
		return open()
	}
}

// putDesktopBack has the adapter that last drove the desktop put back what it changed and left, as the
// desktop user in its session, and forgets that adapter once it says the desktop is as it was.
func (d *Driver) putDesktopBack(ctx context.Context) (unchecked string, err error) {
	kept, err := os.ReadFile(d.desktopAdapterFile())
	if errors.Is(err, os.ErrNotExist) {
		return "", nil
	}
	notKnown := func(why any) (string, error) {
		return fmt.Sprintf("whether the desktop is as the pass found it is not known: %v", why), nil
	}
	if err != nil {
		return notKnown(err)
	}
	var adapter desktopAdapter
	if err := json.Unmarshal(kept, &adapter); err != nil {
		return notKnown(fmt.Errorf("%s does not parse: %w", d.desktopAdapterFile(), err))
	}
	if filepath.Dir(adapter.Folder) != filepath.Clean(d.AdapterRoot) {
		return notKnown(fmt.Sprintf("%s is not an adapter in the cache", adapter.Folder))
	}
	endApp := filepath.Join(adapter.Folder, "bin", "end-app")
	if _, err := os.Stat(endApp); err != nil {
		return notKnown(fmt.Errorf("its adapter cannot look: %w", err))
	}
	answer, err := d.runEndApp(ctx, endApp, string(adapter.Target))
	if err != nil {
		return notKnown(err)
	}
	var ended struct {
		Closed bool   `json:"closed"`
		Detail string `json:"detail"`
	}
	if err := json.Unmarshal(answer, &ended); err != nil {
		return notKnown(fmt.Errorf("its adapter answered %q: %w", answer, err))
	}
	if !ended.Closed {
		return "", uisession.StillRunning{Programs: []string{"the desktop's settings"}, Detail: ended.Detail}
	}
	if err := os.Remove(d.desktopAdapterFile()); err != nil {
		d.Log.Printf("desktop: its last adapter could not be forgotten: %v", err)
	}
	return "", nil
}

// runEndApp runs the adapter's bin/end-app as its bin/adapter runs, as the desktop user in its session.
func (d *Driver) runEndApp(ctx context.Context, endApp, target string) ([]byte, error) {
	user, found, err := d.lookup(ctx, d.desktopUserName())
	if err != nil {
		return nil, err
	}
	if !found {
		return nil, fmt.Errorf("this host has no %s user", d.desktopUserName())
	}
	argv := append([]string{"asuser", user.uid}, d.AsUser...)
	argv = append(argv, user.uid, user.gid, "--", endApp, target)
	command := exec.CommandContext(ctx, d.Tools.Launchctl, argv...)
	command.Dir = filepath.Dir(filepath.Dir(endApp))
	command.Env = d.adapterEnvironment(filepath.Join(d.HomeRoot, d.desktopUserName()), "")
	command.WaitDelay = time.Second
	var said strings.Builder
	command.Stderr = &said
	answer, err := command.Output()
	if err != nil {
		return nil, fmt.Errorf("its adapter's bin/end-app: %w: %s", err, strings.TrimSpace(said.String()))
	}
	return answer, nil
}
