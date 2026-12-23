//go:build !windows

package macuser

import (
	"bytes"
	"context"
	"log"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

// openTheDesktop opens the desktop for ticket sy46's job, as a job holding the lock does, and answers
// what the agent logged.
func openTheDesktop(t *testing.T, f *fixture) string {
	t.Helper()
	var logged bytes.Buffer
	f.driver.Log = log.New(&logged, "", 0)
	home := f.driver.home("sy46")
	if err := os.MkdirAll(home, 0o755); err != nil {
		t.Fatal(err)
	}
	closeDesktop, err := f.driver.openDesktop("sy46", home)()
	if err != nil {
		t.Fatal(err)
	}
	closeDesktop()
	return logged.String()
}

func TestTheDesktopIsCheckedInItsUsersSessionBeforeItsWork(t *testing.T) {
	f := newFixture(t)

	openTheDesktop(t, f)

	want := "launchctl asuser 502 /opt/symphony/symphony-agent as-user 502 20 -- " + f.driver.Tools.Swift + " -"
	if !strings.Contains(f.read(t, "argv"), want) {
		t.Fatalf("no %q in\n%s", want, f.read(t, "argv"))
	}
	if f.read(t, "screen") != screenScript {
		t.Fatal("swift was not given the screen script")
	}
}

// A screen too small, or a check that could not be made, refuses the job with what the check said.
func TestADesktopThatFailsItsCheckRefusesTheJob(t *testing.T) {
	for _, refusal := range []struct{ exit, says, want string }{
		{"4", "1024x768, smaller than 2560x1440: recreate the host's VM", "the desktop's screen is too small: 1024x768"},
		{"1", "error: no such module 'AppKit'", "checking the desktop: exit status 1: error: no such module"},
	} {
		f := newFixture(t)
		f.write(t, "screen-fails", refusal.exit)
		f.write(t, "screen-says", refusal.says+"\n")

		_, err := f.driver.openDesktop("sy46", f.driver.home("sy46"))()
		if err == nil || !strings.Contains(err.Error(), refusal.want) {
			t.Fatalf("exit %s: %v, not %q", refusal.exit, err, refusal.want)
		}
	}
}

func TestAnExistingDesktopUserKeepsItsScreen(t *testing.T) {
	f := newFixture(t)
	f.driver.UseExistingDesktopUser("symphony-desktop")

	openTheDesktop(t, f)

	if !strings.Contains(f.read(t, "screen-env"), "SYMPHONY_DESKTOP_CHECK_ONLY=1") {
		t.Fatal("the size of a screen the agent did not make was checked, or what covers it was not")
	}
}

// A desktop that the lock screen, Setup Assistant or a system dialog covers refuses the job.
func TestACoveredDesktopRefusesTheJob(t *testing.T) {
	f := newFixture(t)
	f.write(t, "screen-fails", "3")
	f.write(t, "screen-says", "the desktop is covered by Setup Assistant\n")

	if _, err := f.driver.openDesktop("sy46", f.driver.home("sy46"))(); err == nil || !strings.Contains(err.Error(), "Setup Assistant") {
		t.Fatalf("a job on a covered desktop: %v", err)
	}
}

// A question macOS still asks over the desktop, which an earlier job left and nobody answers, is taken down
// before the job; one that stays refuses it.
func TestAQuestionLeftOverTheDesktopIsTakenDownBeforeTheJob(t *testing.T) {
	f := newFixture(t)
	f.write(t, "screen-fails", "5")
	f.write(t, "screen-says", "macOS asks a question over the desktop\n")

	logged := openTheDesktop(t, f)

	if !strings.Contains(f.read(t, "argv"), "pkill -x -U 502 UserNotificationCenter\n") || !strings.Contains(logged, "a question macOS asked over the desktop was taken down") {
		t.Fatalf("logged %q after\n%s", logged, f.read(t, "argv"))
	}

	f.write(t, "screen-fails", "5")
	f.write(t, "question-stays", "")
	if _, err := f.driver.openDesktop("sy46", f.driver.home("sy46"))(); err == nil || !strings.Contains(err.Error(), "the desktop is covered by a question") {
		t.Fatalf("a job under a question that stays: %v", err)
	}
}

func TestAScreenNoDesktopUserIsAtIsLeft(t *testing.T) {
	f := newFixture(t)
	f.write(t, "console", "admin\n")

	if _, err := f.driver.openDesktop("sy46", f.driver.home("sy46"))(); err == nil {
		t.Fatal("the desktop was opened to another user")
	}

	if strings.Contains(f.read(t, "argv"), "/swift -") {
		t.Fatal("another user's screen was set")
	}
}

// A person's picture of the desktop is taken as the desktop user, at it, and leaves nothing behind.
func TestAScreenshotIsTakenAsTheDesktopUser(t *testing.T) {
	f := newFixture(t)
	var picture bytes.Buffer
	if err := f.driver.Screenshot(context.Background(), &picture); err != nil || picture.String() != "picture" {
		t.Fatalf("picture %q, %v", picture.String(), err)
	}
	capture := ""
	for _, line := range f.argv(t) {
		if strings.Contains(line, "screencapture") {
			capture = line
		}
	}
	const want = "launchctl asuser 502 /opt/symphony/symphony-agent as-user 502 20 -- /usr/sbin/screencapture -x -t png "
	file, found := strings.CutPrefix(capture, want)
	if !found {
		t.Fatalf("capture = %s", capture)
	}
	if _, err := os.Stat(filepath.Dir(file)); !os.IsNotExist(err) {
		t.Fatalf("%s is left: %v", file, err)
	}

	// A second name of a file that is elsewhere is no picture.
	other := filepath.Join(t.TempDir(), "other")
	if err := os.WriteFile(other, []byte("not a picture"), 0o600); err != nil {
		t.Fatal(err)
	}
	picture.Reset()
	if err := os.Symlink(other, filepath.Join(f.state, "capture-links")); err != nil {
		t.Fatal(err)
	}
	if err := f.driver.Screenshot(context.Background(), &picture); err == nil || !strings.Contains(err.Error(), "desktop.png") || picture.Len() != 0 {
		t.Fatalf("picture %q, %v", picture.String(), err)
	}

	f.write(t, "capture-fails", "could not create image from display\n")
	picture.Reset()
	err := f.driver.Screenshot(context.Background(), &picture)
	if err == nil || !strings.Contains(err.Error(), "could not create image from display") || picture.Len() != 0 {
		t.Fatalf("picture %q, %v", picture.String(), err)
	}

	_ = os.Remove(filepath.Join(f.state, "argv"))
	f.write(t, "console", "admin\n")
	if err := f.driver.Screenshot(context.Background(), &picture); err == nil || !strings.Contains(err.Error(), "admin is at the desktop") || strings.Contains(f.read(t, "argv"), "screencapture") {
		t.Fatalf("another user's desktop: %v", err)
	}
}

// write writes one of the fake tools' state files; read reads one, "" when it is not there.
func (f *fixture) write(t *testing.T, name, text string) {
	t.Helper()
	if err := os.WriteFile(filepath.Join(f.state, name), []byte(text), 0o644); err != nil {
		t.Fatal(err)
	}
}

func (f *fixture) read(t *testing.T, name string) string {
	t.Helper()
	data, _ := os.ReadFile(filepath.Join(f.state, name))
	return string(data)
}
