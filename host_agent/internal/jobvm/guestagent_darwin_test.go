package jobvm

import (
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
)

// guestAgentScript, run by a real shell, replaces the file a Homebrew link names, keeps the link, and checks the version
// the new program says; a program that says another version fails it.
func TestTheGuestAgentScriptReplacesWhatTheLinkNames(t *testing.T) {
	for _, program := range []struct{ says, wantErr string }{
		{"tart-guest-agent version " + GuestAgentVersion, ""},
		{"tart-guest-agent version 0.14.1", "the guest agent at "},
	} {
		folder := t.TempDir()
		target := filepath.Join(folder, "Cellar", "tart-guest-agent", "0.14.1", "bin", "tart-guest-agent")
		if err := os.MkdirAll(filepath.Dir(target), 0o755); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(target, []byte("#!/bin/sh\necho 'tart-guest-agent version 0.14.1'\n"), 0o755); err != nil {
			t.Fatal(err)
		}
		link := filepath.Join(folder, "bin", "tart-guest-agent")
		if err := os.MkdirAll(filepath.Dir(link), 0o755); err != nil {
			t.Fatal(err)
		}
		if err := os.Symlink("../Cellar/tart-guest-agent/0.14.1/bin/tart-guest-agent", link); err != nil {
			t.Fatal(err)
		}
		run := exec.Command("/bin/sh", "-c", guestAgentScript, "guest-agent", link, GuestAgentVersion)
		run.Stdin = strings.NewReader("#!/bin/sh\necho '" + program.says + "'\n")
		said, err := run.CombinedOutput()
		if program.wantErr != "" {
			if err == nil || !strings.Contains(string(said), program.wantErr) || !strings.Contains(string(said), "0.14.1") {
				t.Fatalf("%v: %s", err, said)
			}
			continue
		}
		resolved, _ := filepath.EvalSymlinks(target)
		if err != nil || strings.TrimSpace(string(said)) != resolved {
			t.Fatalf("%v: %s", err, said)
		}
		if kept, err := os.Readlink(link); err != nil || kept != "../Cellar/tart-guest-agent/0.14.1/bin/tart-guest-agent" {
			t.Fatalf("the link is now %q %v", kept, err)
		}
		if info, err := os.Stat(target); err != nil || info.Mode().Perm() != 0o755 {
			t.Fatalf("%v %v", info, err)
		}
		if _, err := os.Stat(target + ".new"); !os.IsNotExist(err) {
			t.Fatal("the new program is left beside the old")
		}
	}
}
