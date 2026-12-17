//go:build !windows

package macuser

import (
	"context"
	"fmt"
	"net"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"
	"time"

	"github.com/tonypine/symphony/host_agent/internal/desktop"
	"github.com/tonypine/symphony/host_agent/internal/sandbox"
)

// outside is a folder with the files named in it, and how to check that none was touched.
func outside(t *testing.T, names ...string) (string, func()) {
	t.Helper()
	folder := t.TempDir()
	for _, name := range names {
		if err := os.WriteFile(filepath.Join(folder, name), []byte(name), 0o600); err != nil {
			t.Fatal(err)
		}
	}
	return folder, func() {
		t.Helper()
		left, _ := os.ReadDir(folder)
		if len(left) != len(names) {
			t.Errorf("the folder outside holds %v, not %v", left, names)
		}
	}
}

func link(t *testing.T, target, path string) {
	t.Helper()
	if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.RemoveAll(path); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(target, path); err != nil {
		t.Fatal(err)
	}
}

// A folder of the home swapped for a link while the sandbox is made: nothing is made or given away behind it.
func TestAHomesFolderSwappedWhileItIsMadeGivesNothingElseAway(t *testing.T) {
	f := newFixture(t)
	elsewhere, untouched := outside(t)
	state := filepath.Join(f.driver.HomeRoot, user, desktopState)
	record, swapped := f.driver.Fchown, false
	f.driver.Fchown = func(file *os.File, uid, gid int) error {
		if file.Name() == state && !swapped {
			swapped = true
			link(t, elsewhere, state)
		}
		if info, err := file.Stat(); err == nil {
			if target, err := os.Stat(elsewhere); err == nil && os.SameFile(info, target) {
				t.Error("the folder outside was given away")
			}
		}
		return record(file, uid, gid)
	}
	_, err := f.driver.Create(context.Background(), spec(t))
	if !swapped || err == nil || !strings.Contains(err.Error(), "is not a folder") {
		t.Fatalf("swapped %v, err = %v", swapped, err)
	}
	untouched()
}

// The spec is given away as the file that was written, whatever its name leads to by then.
func TestASpecSwappedWhileItIsWrittenGivesNothingElseAway(t *testing.T) {
	f := newFixture(t)
	elsewhere, untouched := outside(t, "file")
	other := filepath.Join(elsewhere, "file")
	if err := os.MkdirAll(filepath.Join(f.driver.HomeRoot, user), 0o700); err != nil {
		t.Fatal(err)
	}
	given := false
	f.driver.Fchown = func(file *os.File, _, _ int) error {
		if err := os.Remove(file.Name()); err != nil {
			return err
		}
		if err := os.Link(other, file.Name()); err != nil {
			return err
		}
		mine, err := file.Stat()
		if err != nil {
			return err
		}
		theirs, err := os.Stat(other)
		if err != nil {
			return err
		}
		given = true
		if os.SameFile(mine, theirs) {
			t.Error("the file outside was given away")
		}
		return nil
	}
	if _, err := f.driver.writeSpec(ticket, account{name: user, uid: "501", gid: "501"}, []byte("{}")); err != nil || !given {
		t.Fatalf("given %v, err = %v", given, err)
	}
	if argv := f.argv(t); count(argv, "chown") != 0 {
		t.Fatalf("given away by its path: %v", argv)
	}
	untouched()
	link(t, elsewhere, filepath.Join(f.driver.HomeRoot, user))
	if _, err := f.driver.writeSpec(ticket, account{name: user, uid: "501", gid: "501"}, []byte("{}")); err == nil {
		t.Fatal("a spec was written through a link")
	}
	untouched()
}

// What is removed from the desktop user's Library is removed from that Library alone.
func TestALinkedLibraryLosesNothingBehindIt(t *testing.T) {
	for _, linked := range []string{"Library", "Library/LaunchAgents", "Library/Keychains"} {
		f := newFixture(t)
		library, untouched := outside(t, "a.plist", "login.keychain-db")
		home := filepath.Join(f.driver.HomeRoot, DesktopUser)
		target := library
		if linked == "Library" {
			target = t.TempDir()
			link(t, library, filepath.Join(target, "LaunchAgents"))
			link(t, library, filepath.Join(target, "Keychains"))
		}
		link(t, target, filepath.Join(home, linked))
		launchdDomain(t, f, map[string]string{})
		err := desktopLaunchd{driver: f.driver}.Unload(context.Background(), desktop.LaunchdJob{Label: "a", Path: filepath.Join(home, "Library", "LaunchAgents", "a.plist")})
		if linked != "Library/Keychains" && err == nil {
			t.Errorf("%s: a plist was removed through a link", linked)
		}
		if err := removeLoginKeychain(home); linked != "Library/LaunchAgents" && err == nil {
			t.Errorf("%s: a keychain was removed through a link", linked)
		}
		untouched()
	}
}

// What another user than the sandbox's listens on is told nothing.
func TestNothingIsSaidToAnotherUsersSocket(t *testing.T) {
	f := newFixture(t)
	box, err := f.driver.Create(context.Background(), spec(t))
	if err != nil {
		t.Fatal(err)
	}
	lines := listen(t, f)
	asked := 0
	f.driver.DialControl = func(ctx context.Context, path string, user int) (net.Conn, error) {
		asked = user
		return sandbox.DialControl(ctx, path, os.Getuid()+1)
	}
	if err := f.driver.Deliver(context.Background(), box, sandbox.ControlMessage{Type: sandbox.ControlStop}); err == nil || !strings.Contains(err.Error(), "not by its sandbox's") {
		t.Fatalf("err = %v", err)
	}
	if asked != 501 {
		t.Fatalf("asked for user %d, not for the sandbox's", asked)
	}
	select {
	case line := <-lines:
		t.Fatalf("told %s", line)
	case <-time.After(200 * time.Millisecond):
	}
}

// The desktop user's settings are written in that user's own Library, or not at all.
func TestALinkedLibraryGetsNoSettingsBehindIt(t *testing.T) {
	for _, linked := range []string{"Library", "Library/Application Support", "Library/Application Support/com.apple.wallpaper/Store"} {
		f := newFixture(t)
		elsewhere, untouched := outside(t, "Index.plist")
		home := filepath.Join(f.driver.HomeRoot, DesktopUser)
		link(t, elsewhere, filepath.Join(home, linked))
		if _, err := f.driver.ensureDesktopUserFile(context.Background(), account{name: DesktopUser, uid: "502", gid: "20"}, wallpaperStore, "settings"); err == nil || !strings.Contains(err.Error(), "is not a folder") {
			t.Fatalf("%s: err = %v", linked, err)
		}
		untouched()
		if kept, _ := os.ReadFile(filepath.Join(elsewhere, "Index.plist")); string(kept) != "Index.plist" {
			t.Fatalf("%s: the file outside holds %q", linked, kept)
		}
	}
}

// idFailsAfter has the host's answer to who a user is fail once it was given answers times.
func idFailsAfter(t *testing.T, f *fixture, answers int) {
	t.Helper()
	counted := filepath.Join(t.TempDir(), "asked")
	script := fmt.Sprintf("#!/bin/sh\necho >> %[1]q\nif [ $(wc -l < %[1]q) -gt %[2]d ]; then echo 'directory service: timed out' >&2; exit 1; fi\nexec %[3]q \"$@\"\n", counted, answers, f.driver.Tools.ID)
	tool := filepath.Join(t.TempDir(), "id")
	if err := os.WriteFile(tool, []byte(script), 0o755); err != nil {
		t.Fatal(err)
	}
	f.driver.Tools.ID = tool
}

// A host that can't say who the sandbox's user is says nothing of its runner: one that runs is never taken for
// one that is gone, and never killed for it.
func TestALiveRunnerIsNotTakenForGoneWhenItsUserCanNotBeLookedUp(t *testing.T) {
	ctx := context.Background()
	f := newFixture(t)
	box, err := f.driver.Create(ctx, spec(t))
	if err != nil {
		t.Fatal(err)
	}
	listen(t, f)
	owner, _, err := f.driver.lookup(ctx, user)
	if err != nil {
		t.Fatal(err)
	}
	id := f.driver.Tools.ID

	// One lookup is two questions, the user and its group.
	idFailsAfter(t, f, 2)
	if state, err := f.driver.Health(ctx, box); err != nil || state != sandbox.StateRunning {
		t.Fatalf("health %q, %v", state, err)
	}
	f.resetArgv()
	if err := f.driver.clearLeftovers(ctx, ticket, owner); err != nil {
		t.Fatal(err)
	}
	for _, line := range f.argv(t) {
		if strings.HasPrefix(line, "pkill") {
			t.Fatalf("a live runner was killed: %s", line)
		}
	}
	for doing, do := range map[string]func() error{
		"health":  func() error { _, err := f.driver.Health(ctx, box); return err },
		"stop":    func() error { return f.driver.Stop(ctx, box) },
		"deliver": func() error { return f.driver.Deliver(ctx, box, sandbox.ControlMessage{Type: sandbox.ControlStop}) },
	} {
		if err := do(); err == nil || !strings.Contains(err.Error(), "directory service") {
			t.Errorf("%s: %v", doing, err)
		}
	}
	f.driver.Tools.ID = id
}

// A pass may look at a macOS app as the desktop user and at a website as the sandbox's: what each wrote is read
// back, whichever came last.
func TestAPassesEvidenceIsOfEveryUserItsAdaptersRunAs(t *testing.T) {
	ctx := context.Background()
	f := newFixture(t)
	if users, err := f.driver.evidenceUsers(ctx, ticket); err != nil || !slices.Equal(users, []int{502}) {
		t.Fatalf("before the sandbox's user is made: %v, %v", users, err)
	}
	if _, err := f.driver.Create(ctx, spec(t)); err != nil {
		t.Fatal(err)
	}
	if users, err := f.driver.evidenceUsers(ctx, ticket); err != nil || !slices.Equal(users, []int{502, 501}) {
		t.Fatalf("users %v, %v", users, err)
	}
	idFailsAfter(t, f, 2)
	if users, err := f.driver.evidenceUsers(ctx, ticket); err == nil {
		t.Fatalf("users %v of a host that can't say", users)
	}
}
