//go:build darwin

package macuser

import (
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
)

// The test's own program is the agent's `as-user` too: a test runs it as another user.
func init() {
	if len(os.Args) > 1 && os.Args[1] == "as-user" {
		if err := ExecAsUser(os.Args[2:]); err != nil {
			os.Stderr.WriteString(err.Error() + "\n")
			os.Exit(1)
		}
	}
}

// As root (a VM's agent), with a real user: as-user enters the command's folder as the user, so a folder swapped for a
// link into a home the user may not enter (another sandbox's, closed) stops the command before it starts; a folder the
// user may enter is the command's own.
func TestAsUserEntersTheFolderAsTheUser(t *testing.T) {
	if os.Geteuid() != 0 {
		t.Skip("becoming another user needs root")
	}
	root, err := os.MkdirTemp("/tmp", "as-user-folder")
	if err != nil {
		t.Fatal(err)
	}
	// /tmp is a link on macOS, and pwd answers the folder it is really in.
	if root, err = filepath.EvalSymlinks(root); err != nil {
		t.Fatal(err)
	}
	defer os.RemoveAll(root)
	closed, open := filepath.Join(root, "closed"), filepath.Join(root, "open")
	for folder, mode := range map[string]os.FileMode{root: 0o755, closed: 0o700, open: 0o755} {
		if err := os.MkdirAll(folder, mode); err != nil {
			t.Fatal(err)
		}
		if err := os.Chmod(folder, mode); err != nil {
			t.Fatal(err)
		}
	}
	swapped := filepath.Join(root, "swapped")
	if err := os.Symlink(closed, swapped); err != nil {
		t.Fatal(err)
	}
	pwd := func(folder string) (string, error) {
		output, err := exec.Command(os.Args[0], "as-user", "70", "70", "--dir", folder, "--", "/bin/pwd").CombinedOutput()
		return strings.TrimSpace(string(output)), err
	}
	if output, err := pwd(swapped); err == nil || !strings.Contains(output, "permission denied") {
		t.Fatalf("started in %q: %v", output, err)
	}
	if output, err := pwd(open); err != nil || output != open {
		t.Fatalf("%q: %v", output, err)
	}
}
