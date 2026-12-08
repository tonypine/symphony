package installui

import (
	"os"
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
}

func TestTheDefaultPathsAreTheScriptsOwn(t *testing.T) {
	paths := DefaultPaths()
	if !strings.HasSuffix(paths.Program, `\Symphony`) || !strings.HasSuffix(paths.Data, `\Symphony`) || !strings.HasSuffix(paths.Shortcut, `\Programs\Symphony agent.lnk`) {
		t.Fatalf("%+v", paths)
	}
}
