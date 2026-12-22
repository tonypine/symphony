package installui

import (
	"context"
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"time"

	"golang.org/x/sys/windows"
	"golang.org/x/sys/windows/registry"
	"golang.org/x/sys/windows/svc"
	"golang.org/x/sys/windows/svc/mgr"

	"github.com/tonypine/symphony/host_agent/internal/console"
	"github.com/tonypine/symphony/host_agent/internal/hostvm"
	"github.com/tonypine/symphony/host_agent/internal/hyperv"
	"github.com/tonypine/symphony/host_agent/internal/installer"
)

// DefaultPaths is where the install script puts the agent, from Windows' known folders (never the
// environment, which the uninstall would delete under).
func DefaultPaths() (Paths, error) {
	folder := func(id *windows.KNOWNFOLDERID) (string, error) {
		path, err := windows.KnownFolderPath(id, 0)
		if err == nil && !filepath.IsAbs(path) {
			err = fmt.Errorf("Windows named a folder that is not a full path: %q", path)
		}
		return path, err
	}
	programFiles, err := folder(windows.FOLDERID_ProgramFiles)
	if err != nil {
		return Paths{}, err
	}
	programData, err := folder(windows.FOLDERID_ProgramData)
	if err != nil {
		return Paths{}, err
	}
	programs, err := folder(windows.FOLDERID_CommonPrograms)
	if err != nil {
		return Paths{}, err
	}
	return Paths{
		Program:  filepath.Join(programFiles, "Symphony"),
		Data:     filepath.Join(programData, "Symphony"),
		Shortcut: filepath.Join(programs, installer.ShortcutName),
	}, nil
}

// AgentInstalled is whether the agent's service exists, running or not. Any answer but "no such
// service" reads as installed: the window then waits for the agent rather than install it again.
func AgentInstalled() bool {
	manager, err := windows.OpenSCManager(nil, nil, windows.SC_MANAGER_CONNECT)
	if err != nil {
		return false
	}
	defer windows.CloseServiceHandle(manager)
	name, err := windows.UTF16PtrFromString(ServiceName)
	if err != nil {
		return false
	}
	service, err := windows.OpenService(manager, name, windows.SERVICE_QUERY_STATUS)
	if errors.Is(err, windows.ERROR_SERVICE_DOES_NOT_EXIST) {
		return false
	}
	if err == nil {
		windows.CloseServiceHandle(service)
	}
	return true
}

// InstallAsAdministrator is the elevated install: it puts the installer's own copy in the agent's
// folder, runs installer.Script hidden, telling events what it does, and adds the Add/Remove
// Programs entry.
func InstallAsAdministrator(ctx context.Context, self, address string, events *EventFile) error {
	fail := func(err error) error {
		events.Emit(Event{Kind: EventFailed, Text: err.Error()})
		return err
	}
	paths, err := DefaultPaths()
	if err != nil {
		return fail(err)
	}
	if err := os.MkdirAll(paths.Program, 0o755); err != nil {
		return fail(err)
	}
	setup := filepath.Join(paths.Program, installer.SetupProgram)
	if !strings.EqualFold(filepath.Clean(self), filepath.Clean(setup)) {
		if err := replaceFile(self, setup); err != nil {
			return fail(fmt.Errorf("copying the installer: %w", err))
		}
	}
	ca, err := installer.ReadCA(self)
	if err != nil {
		return fail(err)
	}
	script, err := installer.Script(address, ca)
	if err != nil {
		return fail(err)
	}
	command := exec.CommandContext(ctx, "powershell.exe", "-NoProfile", "-NonInteractive", "-WindowStyle", "Hidden", "-ExecutionPolicy", "Bypass", "-EncodedCommand", installer.EncodedCommand(script))
	console.HideWindow(command)
	output, input := io.Pipe()
	command.Stdout, command.Stderr = input, input
	if err := command.Start(); err != nil {
		return fail(err)
	}
	waited := make(chan error, 1)
	go func() {
		waited <- command.Wait()
		input.Close()
	}()
	failed := false
	others := Relay(output, func(event Event) {
		failed = failed || event.Kind == EventFailed
		events.Emit(event)
	})
	if err := <-waited; err != nil {
		if failed {
			return err
		}
		if len(others) > 0 {
			return fail(errors.New(others[len(others)-1]))
		}
		return fail(fmt.Errorf("the install script: %w", err))
	}
	if err := writeEntry(Entry(paths.Program, agentVersion(ctx, filepath.Join(paths.Program, AgentProgram)))); err != nil {
		return fail(fmt.Errorf("the Add/Remove Programs entry: %w", err))
	}
	events.Emit(Event{Kind: EventDone})
	return nil
}

// replaceFile copies from over to. A to that is running (a window opened from the Start menu)
// cannot be written but can be renamed: it is moved aside, removed when Windows next starts.
func replaceFile(from, to string) error {
	if err := copyFile(from, to); err == nil {
		return nil
	}
	aside := fmt.Sprintf("%s.%d.old", to, time.Now().UnixNano())
	if err := os.Rename(to, aside); err != nil {
		return err
	}
	if path, err := windows.UTF16PtrFromString(aside); err == nil {
		_ = windows.MoveFileEx(path, nil, windows.MOVEFILE_DELAY_UNTIL_REBOOT)
	}
	return copyFile(from, to)
}

func copyFile(from, to string) error {
	data, err := os.ReadFile(from)
	if err != nil {
		return err
	}
	return os.WriteFile(to, data, 0o755)
}

// agentVersion is what the agent at path says its version is; empty when it does not answer.
func agentVersion(ctx context.Context, path string) string {
	ctx, cancel := context.WithTimeout(ctx, 10*time.Second)
	defer cancel()
	command := exec.CommandContext(ctx, path, "-version")
	console.HideWindow(command)
	output, err := command.Output()
	if err != nil {
		return ""
	}
	return strings.TrimSpace(string(output))
}

func writeEntry(values []Value) error {
	key, _, err := registry.CreateKey(registry.LOCAL_MACHINE, UninstallKey, registry.SET_VALUE)
	if err != nil {
		return err
	}
	defer key.Close()
	for _, value := range values {
		if value.IsNumber {
			err = key.SetDWordValue(value.Name, value.Number)
		} else {
			err = key.SetStringValue(value.Name, value.Text)
		}
		if err != nil {
			return err
		}
	}
	return nil
}

// UninstallAsAdministrator is the elevated uninstall: Plan, step by step, then the installer's own
// copy at self (in the temporary folder) is removed when Windows next starts.
func UninstallAsAdministrator(ctx context.Context, self string, vm VMRemoval, events *EventFile) error {
	paths, err := DefaultPaths()
	if err != nil {
		events.Emit(Event{Kind: EventFailed, Text: err.Error()})
		return err
	}
	others, err := hostvm.Names(vmFolder(paths))
	if err == nil {
		err = refuseRemoval(vm, others, func() (bool, error) { return askHyperV(ctx, paths) })
	}
	if err != nil {
		events.Emit(Event{Kind: EventFailed, Text: err.Error()})
		return err
	}
	step := ""
	for _, removal := range Plan(paths, vm != KeepVM, others) {
		if removal.Step != step {
			step = removal.Step
			events.Emit(Event{Kind: EventStep, Text: step})
		}
		if err := remove(ctx, removal); err != nil {
			events.Emit(Event{Kind: EventFailed, Text: err.Error()})
			return err
		}
	}
	if from, err := windows.UTF16PtrFromString(self); err == nil {
		_ = windows.MoveFileEx(from, nil, windows.MOVEFILE_DELAY_UNTIL_REBOOT)
	}
	events.Emit(Event{Kind: EventDone})
	return nil
}

// askHyperV is hostVMThere, which a test answers for.
var askHyperV = hostVMThere

// hostVMThere asks Hyper-V whether there is a host VM, and looks for a disk of one.
func hostVMThere(ctx context.Context, paths Paths) (bool, error) {
	vm := hyperv.New(vmFolder(paths), hyperv.PowerShell{})
	output, err := vm.Run.Run(ctx, FindVMScript(vm.Name, filepath.Join(vm.Dir, vm.Name+".vhdx")))
	return strings.TrimSpace(output) != "none", err
}

// vmFolder is where the machine's agent keeps its host VMs.
func vmFolder(paths Paths) string { return filepath.Join(paths.Data, "agent", "vm") }

func remove(ctx context.Context, removal Removal) error {
	switch removal.Kind {
	case ActStopService:
		return removeService(removal.Target)
	case ActStopProcesses:
		command := exec.CommandContext(ctx, "taskkill.exe", "/F", "/IM", removal.Target)
		console.HideWindow(command)
		// None running is no failure.
		_ = command.Run()
		return nil
	case ActDeleteRunValue:
		key, err := registry.OpenKey(registry.LOCAL_MACHINE, `Software\Microsoft\Windows\CurrentVersion\Run`, registry.SET_VALUE)
		if err != nil {
			return nil
		}
		defer key.Close()
		if err := key.DeleteValue(removal.Target); err != nil && !errors.Is(err, registry.ErrNotExist) {
			return err
		}
		return nil
	case ActRemoveVM:
		script := RemoveVMScript(removal.Target, "", "")
		if first := hyperv.New("", nil); removal.Target == first.Name {
			script = RemoveVMScript(first.Name, first.Switch, first.NAT)
		}
		if _, err := (hyperv.PowerShell{}).Run(ctx, script); err != nil {
			return fmt.Errorf("removing the host VM: %w", err)
		}
		return nil
	case ActRemove:
		return removePath(removal.Target, removal.Keep)
	case ActDeleteEntry:
		if err := registry.DeleteKey(registry.LOCAL_MACHINE, removal.Target); err != nil && !errors.Is(err, registry.ErrNotExist) {
			return err
		}
		return nil
	}
	return fmt.Errorf("no such removal: %s", removal.Kind)
}

// removeService stops the service name and deletes it; none is no failure.
func removeService(name string) error {
	manager, err := mgr.Connect()
	if err != nil {
		return fmt.Errorf("the service manager: %w", err)
	}
	defer manager.Disconnect()
	service, err := manager.OpenService(name)
	if err != nil {
		return nil
	}
	defer service.Close()
	if status, err := service.Query(); err == nil && status.State != svc.Stopped {
		_, _ = service.Control(svc.Stop)
		for deadline := time.Now().Add(30 * time.Second); time.Now().Before(deadline); time.Sleep(500 * time.Millisecond) {
			if status, err := service.Query(); err != nil || status.State == svc.Stopped {
				break
			}
		}
	}
	if err := service.Delete(); err != nil {
		return fmt.Errorf("deleting the %s service: %w", name, err)
	}
	return nil
}

// removePath removes path, all of it or all but its entry keep, trying a few times while a
// stopped process lets go of its files. A path that is not a full one is refused: it would be
// removed under whatever folder the process runs in.
func removePath(path, keep string) error {
	if !filepath.IsAbs(path) {
		return fmt.Errorf("refusing to remove %q: not a full path", path)
	}
	var err error
	for try := 0; try < 5; try++ {
		if err = removeOnce(path, keep); err == nil {
			return nil
		}
		time.Sleep(time.Second)
	}
	return err
}

func removeOnce(path, keep string) error {
	if keep == "" {
		return os.RemoveAll(path)
	}
	entries, err := os.ReadDir(path)
	if errors.Is(err, os.ErrNotExist) {
		return nil
	}
	if err != nil {
		return err
	}
	for _, entry := range entries {
		if strings.EqualFold(entry.Name(), keep) {
			continue
		}
		if err := os.RemoveAll(filepath.Join(path, entry.Name())); err != nil {
			return err
		}
	}
	return nil
}
