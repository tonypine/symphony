//go:build !windows

package apply

import (
	"context"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"testing"
)

// ownToo lets the tests' own files stand for root's. Their folders above are the system's.
func ownToo(t *testing.T) (string, writers) {
	t.Helper()
	root, err := filepath.EvalSymlinks(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	top := "/" + strings.Split(root, "/")[1]
	return root, writers{adminFolder: top, isAdmin: func(uid uint32) bool { return int(uid) == os.Getuid() }}
}

// place writes a docker that leaves a mark when it runs.
func place(t *testing.T, path string) string {
	t.Helper()
	if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(path, []byte("#!/bin/sh\n/usr/bin/touch \"$0.ran\"\necho \"$@\"\n"), 0o755); err != nil {
		t.Fatal(err)
	}
	return path
}

// A ticket's run writes in its own home: a docker it plants there is never run as root, only said to be there.
func TestADockerPlantedInARunsHomeIsNeverRun(t *testing.T) {
	if os.Getuid() == 0 {
		t.Skip("root's own file is no run's")
	}
	root := t.TempDir()
	t.Setenv("PATH", filepath.Join(root, "none"))
	planted := place(t, filepath.Join(root, "Users", "symphony-run-sy-1", ".orbstack", "bin", "docker"))
	places := []string{filepath.Join(root, "Users", "*", ".orbstack", "bin", "docker")}
	path, err := findDocker(places, writers{adminFolder: homebrew, isAdmin: isAdmin})
	if path != "" || err == nil || !strings.Contains(err.Error(), planted) || !strings.Contains(err.Error(), "someone other than root can write") {
		t.Fatalf("path %q, err %v", path, err)
	}
	if _, err := os.Stat(planted + ".ran"); err == nil {
		t.Fatal("the planted docker ran")
	}
}

// The first docker no one else can write is run, on PATH or in the usual places; none anywhere is no error.
func TestAMacsDockerIsLookedForInTheUsualPlaces(t *testing.T) {
	root, allowed := ownToo(t)
	if runtime.GOOS == "linux" {
		t.Skip("a Linux /tmp is everyone's to write")
	}
	t.Setenv("PATH", filepath.Join(root, "bin"))
	places := []string{filepath.Join(root, "brew", "docker"), filepath.Join(root, "Users", "*", "docker")}
	if found, err := findDocker(places, allowed); found != "" || err != nil {
		t.Fatalf("found %q, %v", found, err)
	}
	open := place(t, filepath.Join(root, "brew", "docker"))
	if err := os.Chmod(filepath.Dir(open), 0o777); err != nil {
		t.Fatal(err)
	}
	if found, err := findDocker(places, allowed); found != "" || err == nil {
		t.Fatalf("found %q, %v", found, err)
	}
	later := place(t, filepath.Join(root, "Users", "tony", "docker"))
	if found, err := findDocker(places, allowed); found != later || err != nil {
		t.Fatalf("found %q, %v", found, err)
	}
	if output, err := DockerAt(later)(context.Background(), root, "ps"); err != nil || string(output) != "ps\n" {
		t.Fatalf("%s, %v", output, err)
	}
	onPath := place(t, filepath.Join(root, "bin", "docker"))
	if found, err := findDocker(places, allowed); found != onPath || err != nil {
		t.Fatalf("found %q, %v", found, err)
	}
}

// A link is followed step by step: one that leads through a folder someone else writes is refused, wherever it
// starts.
func TestALinkIsOnlyAsGoodAsWhereItLeads(t *testing.T) {
	root, allowed := ownToo(t)
	if runtime.GOOS == "linux" {
		t.Skip("a Linux /tmp is everyone's to write")
	}
	program := place(t, filepath.Join(root, "cellar", "docker"))
	link := filepath.Join(root, "bin", "docker")
	if err := os.MkdirAll(filepath.Dir(link), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink("../cellar/docker", link); err != nil {
		t.Fatal(err)
	}
	if found, err := allowed.resolve(link); found != program || err != nil {
		t.Fatalf("found %q, %v", found, err)
	}
	if err := os.Chmod(filepath.Dir(program), 0o777); err != nil {
		t.Fatal(err)
	}
	if found, err := allowed.resolve(link); err == nil {
		t.Fatalf("found %q through a folder anyone writes", found)
	}
	if err := os.Symlink("loop", filepath.Join(root, "bin", "loop")); err != nil {
		t.Fatal(err)
	}
	for _, path := range []string{"docker", filepath.Join(root, "bin", "loop"), filepath.Join(root, "bin"), filepath.Join(root, "none")} {
		if found, err := allowed.resolve(path); err == nil {
			t.Fatalf("%s: found %q", path, found)
		}
	}
}

func TestWhoMayWriteWhatRootRuns(t *testing.T) {
	const run, admin, staff = 601, 501, 20
	allowed := writers{adminFolder: homebrew, isAdmin: func(uid uint32) bool { return uid == admin }}
	for _, test := range []struct {
		path     string
		uid, gid uint32
		mode     os.FileMode
		want     bool
	}{
		{"/usr/bin/docker", 0, 0, 0o755, true},
		{"/usr/bin/docker", 0, 0, 0o775, true},
		{"/usr/bin/docker", 0, staff, 0o775, false},
		{"/usr/bin/docker", 0, 0, 0o757, false},
		{"/Applications", 0, adminGroup, 0o775, false},
		{"/Applications/Docker.app", admin, adminGroup, 0o755, false},
		{"/Users/symphony-run-sy-1", run, staff, 0o700, false},
		{"/opt/homebrew", admin, adminGroup, 0o775, true},
		{"/opt/homebrew/bin/docker", admin, adminGroup, 0o755, true},
		{"/opt/homebrew/bin/docker", run, adminGroup, 0o755, false},
		{"/opt/homebrew/bin/docker", admin, staff, 0o775, false},
		{"/opt/homebrew/bin/docker", admin, adminGroup, 0o777, false},
		{"/opt/homebrewed/docker", admin, adminGroup, 0o755, false},
	} {
		if got := allowed.only(test.path, test.uid, test.gid, test.mode); got != test.want {
			t.Errorf("%s %d:%d %o = %v", test.path, test.uid, test.gid, test.mode, got)
		}
	}
	// A ticket's desktop tests run as an administrator: Homebrew is not root's alone either.
	if (writers{isAdmin: allowed.isAdmin}).only("/opt/homebrew/bin/docker", admin, adminGroup, 0o755) {
		t.Error("Homebrew's docker is a ticket's to write")
	}
}

// The system's own programs pass as they are, with who really owns them.
func TestTheSystemsProgramIsRootsOwn(t *testing.T) {
	if found, err := (writers{}).resolve("/usr/bin/env"); err != nil || found == "" {
		t.Fatalf("found %q, %v", found, err)
	}
	if !isAdminNamed("no-such-user-at-all") {
		t.Error("a user not known may be an administrator")
	}
}
