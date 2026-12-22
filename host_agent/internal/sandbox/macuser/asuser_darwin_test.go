//go:build darwin

package macuser

import (
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
)

// asUserChild is set in the process TestAsUserHasTheUsersGroups starts: it is as-user itself.
const asUserChild = "SYMPHONY_TEST_AS_USER"

func TestMain(m *testing.M) {
	if os.Getenv(asUserChild) != "" {
		if err := ExecAsUser(strings.Fields(os.Getenv(asUserChild))); err != nil {
			os.Stderr.WriteString(err.Error() + "\n")
			os.Exit(1)
		}
	}
	os.Exit(m.Run())
}

// As root (a VM's agent), with a real user: as-user's program holds the groups the user is a member of, as after a login,
// not its primary group alone. _www (70) is in everyone (12), as every user is: a file only everyone's group may read
// it reads. With its group alone it could not, nor reach a task of the user's that Launch Services started
// (task_for_pid gives a task only to a process holding every group of the task's).
func TestAsUserHasTheUsersGroups(t *testing.T) {
	if os.Geteuid() != 0 {
		t.Skip("becoming another user needs root")
	}
	folder, err := os.MkdirTemp("/tmp", "as-user")
	if err != nil {
		t.Fatal(err)
	}
	defer os.RemoveAll(folder)
	file := filepath.Join(folder, "everyones")
	if err := os.Chmod(folder, 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(file, []byte("read\n"), 0o640); err != nil {
		t.Fatal(err)
	}
	if err := os.Chown(file, 0, 12); err != nil {
		t.Fatal(err)
	}
	command := exec.Command(os.Args[0])
	command.Env = append(os.Environ(), asUserChild+"=70 70 -- /bin/cat "+file)
	if output, err := command.CombinedOutput(); err != nil || string(output) != "read\n" {
		t.Fatalf("%v: %s", err, output)
	}
}
