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
// (task_for_pid gives a task only to a process holding every group of the task's). And only those groups: neither _www
// nor a GitHub job's account (one is there once a job ran) reads a file only staff (20), admin (80) or _developer (204)
// may read.
func TestAsUserHasTheUsersGroups(t *testing.T) {
	if os.Geteuid() != 0 {
		t.Skip("becoming another user needs root")
	}
	folder, err := os.MkdirTemp("/tmp", "as-user")
	if err != nil {
		t.Fatal(err)
	}
	defer os.RemoveAll(folder)
	if err := os.Chmod(folder, 0o755); err != nil {
		t.Fatal(err)
	}
	groupFile := func(name string, gid int) string {
		file := filepath.Join(folder, name)
		if err := os.WriteFile(file, []byte("read\n"), 0o640); err != nil {
			t.Fatal(err)
		}
		if err := os.Chown(file, 0, gid); err != nil {
			t.Fatal(err)
		}
		return file
	}
	cat := func(ids, file string) (string, error) {
		command := exec.Command(os.Args[0])
		command.Env = append(os.Environ(), asUserChild+"="+ids+" -- /bin/cat "+file)
		output, err := command.CombinedOutput()
		return string(output), err
	}
	if output, err := cat("70 70", groupFile("everyones", 12)); err != nil || output != "read\n" {
		t.Fatalf("%v: %s", err, output)
	}
	users := []string{"70 70"}
	if account, err := exec.Command("/usr/bin/id", "-u", githubPrefix+"symphony-1").Output(); err == nil {
		group, _ := exec.Command("/usr/bin/id", "-g", githubPrefix+"symphony-1").Output()
		users = append(users, strings.TrimSpace(string(account))+" "+strings.TrimSpace(string(group)))
	}
	for name, gid := range map[string]int{"staff": 20, "admin": 80, "_developer": 204} {
		file := groupFile(name+"s", gid)
		for _, ids := range users {
			if output, err := cat(ids, file); err == nil || !strings.Contains(output, "Permission denied") {
				t.Errorf("%s reads what only %s may: %v: %s", ids, name, err, output)
			}
		}
	}
	t.Logf("as %v", users)
}
