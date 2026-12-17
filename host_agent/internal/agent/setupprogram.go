package agent

import (
	"context"
	"errors"
	"fmt"
	"io/fs"
	"os"
	"sync"
	"time"

	"github.com/tonypine/symphony/host_agent/internal/installer"
	"github.com/tonypine/symphony/host_agent/internal/selfupdate"
)

// setupProgram is what the agent keeps of the installer's copy on the machine between passes.
type setupProgram struct {
	// replacing is held while the copy is looked at and replaced: one at a time.
	replacing sync.Mutex
	// next is when a copy that could not be replaced is tried again.
	next time.Time
	// seen is the copy last read, and digest its program's: it is read again once it changes.
	seen   fs.FileInfo
	digest string
}

// keepSetupProgram brings the installer's copy on this machine (SetupProgram), which Add/Remove Programs runs to
// uninstall, to the one Symphony serves (want, its program's SHA-256), beside the passes; one that could not be
// replaced is tried again after PrepareRetry. An old copy would erase the host VM without the questions a new one
// asks.
func (a *Agent) keepSetupProgram(ctx context.Context, want string) {
	setup := &a.machine.setup
	if a.SetupProgram == "" || want == "" || !setup.replacing.TryLock() {
		return
	}
	a.machine.work.Add(1)
	go func() {
		defer a.machine.work.Done()
		defer setup.replacing.Unlock()
		if time.Now().Before(setup.next) {
			return
		}
		if err := a.refreshSetupProgram(ctx, want); err != nil {
			setup.next = time.Now().Add(PrepareRetry)
			a.Log.Printf("the installed copy of the installer: %v; next try in %s", err, PrepareRetry)
		}
	}()
}

// refreshSetupProgram replaces the copy whose program is not want's. Nothing to do where the installer put none.
func (a *Agent) refreshSetupProgram(ctx context.Context, want string) error {
	setup := &a.machine.setup
	info, err := os.Stat(a.SetupProgram)
	if errors.Is(err, fs.ErrNotExist) {
		return nil
	}
	if err != nil {
		return err
	}
	if setup.seen == nil || setup.seen.Size() != info.Size() || !setup.seen.ModTime().Equal(info.ModTime()) {
		digest, err := installer.ProgramDigest(a.SetupProgram)
		if err != nil {
			return err
		}
		setup.seen, setup.digest = info, digest
	}
	if setup.digest == want {
		return nil
	}
	incoming := a.SetupProgram + ".new"
	defer os.Remove(incoming)
	if err := a.fetchSetupProgram(ctx, incoming, want); err != nil {
		return err
	}
	// A copy that runs (its window is open) can be renamed, not written over nor removed.
	aside := a.SetupProgram + ".old"
	_ = os.Remove(aside)
	if err := os.Rename(a.SetupProgram, aside); err != nil {
		return err
	}
	if err := os.Rename(incoming, a.SetupProgram); err != nil {
		return errors.Join(err, os.Rename(aside, a.SetupProgram))
	}
	_ = os.Remove(aside)
	return nil
}

// fetchSetupProgram downloads Symphony's installer to path: the program Symphony said, checked as the agent's own
// update is, with Symphony's address after it.
func (a *Agent) fetchSetupProgram(ctx context.Context, path, want string) error {
	file, err := os.OpenFile(path, os.O_CREATE|os.O_TRUNC|os.O_WRONLY, 0o755)
	if err != nil {
		return err
	}
	// On disk before it is renamed into place: a rename is not a flush of the file's data.
	if err := errors.Join(a.client.WindowsInstaller(ctx, file), file.Sync(), file.Close()); err != nil {
		return err
	}
	if _, err := installer.ReadAddress(path); err != nil {
		return err
	}
	got, err := installer.ProgramDigest(path)
	if err == nil && got != want {
		err = fmt.Errorf("%w (%s, not %s)", selfupdate.ErrDigestMismatch, got, want)
	}
	return err
}
