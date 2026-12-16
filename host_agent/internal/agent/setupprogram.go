package agent

import (
	"context"
	"errors"
	"fmt"
	"os"
	"strings"

	"github.com/tonypine/symphony/host_agent/internal/installer"
)

// refreshSetupProgram replaces the installer's copy on this machine (SetupProgram), which Add/Remove Programs
// runs to uninstall, with the one Symphony serves: once for each build of the agent, since the two are built
// together and the agent updates itself. An old copy would erase the host VM without the questions a new one
// asks. Nothing to do where the installer put no copy.
func (a *Agent) refreshSetupProgram(ctx context.Context) error {
	if a.SetupProgram == "" || a.Digest == "" {
		return nil
	}
	if _, err := os.Stat(a.SetupProgram); errors.Is(err, os.ErrNotExist) {
		return nil
	}
	build := a.SetupProgram + ".build"
	if of, _ := os.ReadFile(build); strings.TrimSpace(string(of)) == a.Digest {
		return nil
	}
	incoming := a.SetupProgram + ".new"
	defer os.Remove(incoming)
	if err := a.fetchSetupProgram(ctx, incoming); err != nil {
		return fmt.Errorf("the installed copy of the installer stays as it was: %w", err)
	}
	// A copy that runs (its window is open) can be renamed, not written over nor removed.
	aside := a.SetupProgram + ".old"
	_ = os.Remove(aside)
	if err := os.Rename(a.SetupProgram, aside); err != nil {
		return fmt.Errorf("the installed copy of the installer stays as it was: %w", err)
	}
	if err := os.Rename(incoming, a.SetupProgram); err != nil {
		return errors.Join(fmt.Errorf("replacing the installed copy of the installer: %w", err), os.Rename(aside, a.SetupProgram))
	}
	_ = os.Remove(aside)
	return os.WriteFile(build, []byte(a.Digest+"\n"), 0o600)
}

// fetchSetupProgram downloads Symphony's installer to path: whole, it ends with Symphony's address.
func (a *Agent) fetchSetupProgram(ctx context.Context, path string) error {
	file, err := os.OpenFile(path, os.O_CREATE|os.O_TRUNC|os.O_WRONLY, 0o755)
	if err != nil {
		return err
	}
	if err := errors.Join(a.client.WindowsInstaller(ctx, file), file.Close()); err != nil {
		return err
	}
	_, err = installer.ReadAddress(path)
	return err
}
