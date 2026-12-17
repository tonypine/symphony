package installui

import (
	"context"
	"errors"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
)

// The agent's data folder goes, but its vm folder (the host VM's disks) stays when the person kept
// the VM.
func TestRemovingAFolderKeepsTheEntryAsked(t *testing.T) {
	dir := filepath.Join(t.TempDir(), "agent")
	for _, name := range []string{`vm\disk.vhdx`, `state\identity.json`, "url"} {
		path := filepath.Join(dir, name)
		_ = os.MkdirAll(filepath.Dir(path), 0o755)
		_ = os.WriteFile(path, []byte("x"), 0o600)
	}
	if err := removePath(dir, "vm"); err != nil {
		t.Fatal(err)
	}
	entries, _ := os.ReadDir(dir)
	if len(entries) != 1 || entries[0].Name() != "vm" {
		t.Fatalf("left %v", entries)
	}
	if err := removePath(filepath.Join(dir, "missing"), "vm"); err != nil {
		t.Fatalf("a missing folder: %v", err)
	}
	if err := removePath(dir, ""); err != nil {
		t.Fatal(err)
	}
	if _, err := os.Stat(dir); !os.IsNotExist(err) {
		t.Fatalf("still there: %v", err)
	}
	if err := removePath("Symphony", ""); err == nil {
		t.Fatal("a path that is not a full one is refused")
	}
}

// A running installer copy (a Start menu window) is moved aside, and the new one written.
func TestReplacingARunningProgramMovesItAside(t *testing.T) {
	dir := t.TempDir()
	from, to := filepath.Join(dir, "new.exe"), filepath.Join(dir, "setup.exe")
	_ = os.WriteFile(from, []byte("new"), 0o755)
	ping, err := os.ReadFile(filepath.Join(os.Getenv("SystemRoot"), "System32", "PING.EXE"))
	if err != nil {
		t.Fatal(err)
	}
	_ = os.WriteFile(to, ping, 0o755)
	running := exec.Command(to, "-n", "30", "127.0.0.1")
	if err := running.Start(); err != nil {
		t.Fatal(err)
	}
	defer func() {
		_ = running.Process.Kill()
		_ = running.Wait()
	}()
	if err := copyFile(from, to); err == nil {
		t.Fatal("a running program cannot be written")
	}
	if err := replaceFile(from, to); err != nil {
		t.Fatal(err)
	}
	if data, _ := os.ReadFile(to); string(data) != "new" {
		t.Fatalf("to = %q", data)
	}
}

func TestTheDefaultPathsAreTheScriptsOwn(t *testing.T) {
	paths, err := DefaultPaths()
	if err != nil {
		t.Fatal(err)
	}
	if !filepath.IsAbs(paths.Program) || !strings.HasSuffix(paths.Program, `\Symphony`) || !strings.HasSuffix(paths.Data, `\Symphony`) || !strings.HasSuffix(paths.Shortcut, `\Programs\Symphony agent.lnk`) {
		t.Fatalf("%+v", paths)
	}
}

// The elevated uninstall asks Hyper-V before anything goes: with a VM the person was not shown, every file of the
// agent's and the window's reason are there after it.
func TestTheElevatedUninstallStopsAtAVMThePersonWasNotShown(t *testing.T) {
	defer func(previous func(context.Context, Paths) (bool, error)) { askHyperV = previous }(askHyperV)
	asked := 0
	askHyperV = func(context.Context, Paths) (bool, error) { asked++; return true, nil }
	path := filepath.Join(t.TempDir(), "events")
	events, err := OpenEventFile(path)
	if err != nil {
		t.Fatal(err)
	}
	if err := UninstallAsAdministrator(context.Background(), "setup.exe", RemoveNoVM, events); !errors.Is(err, errVMFound) || asked != 1 {
		t.Fatalf("err = %v, asked %d", err, asked)
	}
	events.Close()
	data, _ := os.ReadFile(path)
	if !strings.Contains(string(data), "after all") || strings.Contains(string(data), EventStep) {
		t.Fatalf("events: %s", data)
	}
}
