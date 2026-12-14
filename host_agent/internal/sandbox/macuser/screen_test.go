//go:build !windows

package macuser

import (
	"bytes"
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

func TestTheScreenIsSetInTheDesktopUsersSessionBeforeItsWork(t *testing.T) {
	f := newFixture(t)
	f.write(t, "screen-says", "1024x768 is now 2560x1440\n")

	logged := openTheDesktop(t, f)

	want := "launchctl asuser 502 /opt/symphony/symphony-agent as-user 502 20 -- " + f.driver.Tools.Swift + " -"
	if !strings.Contains(f.read(t, "argv"), want) {
		t.Fatalf("no %q in\n%s", want, f.read(t, "argv"))
	}
	if f.read(t, "screen") != screenScript {
		t.Fatal("swift was not given the screen script")
	}
	if !strings.Contains(logged, "1024x768 is now 2560x1440") {
		t.Fatalf("the log says %q", logged)
	}
}

func TestAScreenThatCannotBeSetStopsNoJob(t *testing.T) {
	f := newFixture(t)
	f.write(t, "screen-fails", "")
	f.write(t, "screen-says", "1024x768, and the display offers no larger mode\n")

	if logged := openTheDesktop(t, f); !strings.Contains(logged, "could not be set") || !strings.Contains(logged, "no larger mode") {
		t.Fatalf("the log says %q", logged)
	}
}

func TestAnExistingDesktopUserKeepsItsScreen(t *testing.T) {
	f := newFixture(t)
	f.driver.UseExistingDesktopUser("symphony-desktop")

	openTheDesktop(t, f)

	if !strings.Contains(f.read(t, "screen-env"), "SYMPHONY_DESKTOP_CHECK_ONLY=1") {
		t.Fatal("the screen of a user the agent does not own was set, or what covers it not checked")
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
