package uisession

import (
	"context"
	"errors"
	"fmt"
	"path/filepath"
	"slices"
	"testing"
	"time"

	"github.com/tonypine/symphony/host_agent/internal/manifest"
)

func statesOf(passes []manifest.UnclosedPass) string {
	text := ""
	for _, pass := range passes {
		text += pass.PassID + " " + pass.State + " " + pass.Detail + "\n"
	}
	return text
}

// An app that comes back under another pid changes nothing a report must hurry for, and the report says the pid it
// has. Each state is said until a report took it; what still runs, as long as it does.
func TestAnUnclosedPassIsSaidByWhatChanges(t *testing.T) {
	changed := 0
	unclosed := &Unclosed{File: filepath.Join(t.TempDir(), "state", "unclosed.json"), Changed: func() { changed++ }}
	runs := func(pid int) UntoldEnd {
		return UntoldEnd{Pass: "run-1", Left: StillRunning{Programs: []string{"/QA"}, Detail: fmt.Sprintf("QA (pid %d) still running", pid)}}
	}
	for pid := 7; pid < 10; pid++ {
		unclosed.told(runs(pid))
		unclosed.Passes()
		unclosed.Reported()
	}
	if said := statesOf(unclosed.Passes()); said != "run-1 still_running QA (pid 9) still running\n" || changed != 1 {
		t.Fatalf("changed %d times, said %q", changed, said)
	}
	// Another agent reads what this one kept.
	if said := statesOf((&Unclosed{File: unclosed.File}).Passes()); said != "run-1 still_running QA (pid 7) still running\n" {
		t.Fatalf("kept %q", said)
	}
	unclosed.told(UntoldEnd{Pass: "run-1"})
	unclosed.told(UntoldEnd{Pass: "run-2"})
	unclosed.told(UntoldEnd{Pass: "run-3", Unchecked: "no one looked"})
	// A pass no report carried yet is not dropped by one that was on its way.
	unclosed.Reported()
	if said := statesOf(unclosed.Passes()); said != "run-1 gone the host looked again\nrun-3 not_checked no one looked\n" || changed != 3 {
		t.Fatalf("changed %d times, said %q", changed, said)
	}
	unclosed.Reported()
	if said := statesOf(unclosed.Passes()); said != "" {
		t.Fatalf("said again %q", said)
	}
}

// What holds the desktop names the pass that left it before the pass's end is told. The end told after says the
// same once more to no one, and takes the pass over: it is gone when the end says so.
func TestThePassThatHoldsTheDesktopIsSaidBeforeItsEnd(t *testing.T) {
	changed := 0
	held := error(StillRunning{Programs: []string{"/QA"}, Detail: "QA (pid 7) still running"})
	unclosed := &Unclosed{File: filepath.Join(t.TempDir(), "unclosed.json"), Changed: func() { changed++ }}
	unclosed.HoldsDesktop = func() (string, error) { return "run-1", held }
	said := func(want string) {
		t.Helper()
		if got := statesOf(unclosed.Passes()); got != want {
			t.Fatalf("said %q, not %q", got, want)
		}
		unclosed.Reported()
	}
	said("run-1 still_running QA (pid 7) still running\n")
	unclosed.told(UntoldEnd{Pass: "run-1", Left: held})
	said("run-1 still_running QA (pid 7) still running\n")
	if changed != 0 {
		t.Fatalf("a report was hurried %d times for what one had said", changed)
	}
	held = nil
	unclosed.DesktopChanged()
	said("run-1 still_running QA (pid 7) still running\n")
	unclosed.told(UntoldEnd{Pass: "run-1"})
	said("run-1 gone the host looked again\n")
	said("")

	// Nothing was seen to run: it is said as long as the desktop is held, by the pass's name.
	held = NotChecked{Why: "they could not be listed"}
	said("run-1 not_checked they could not be listed\n")
	said("run-1 not_checked they could not be listed\n")
	// The next sweep lists the app, and one after it finds it gone.
	held = StillRunning{Programs: []string{"/QA"}, Detail: "QA (pid 8) still running"}
	unclosed.DesktopChanged()
	said("run-1 still_running QA (pid 8) still running\n")
	held = nil
	unclosed.DesktopChanged()
	said("run-1 gone the host looked again\n")
	said("")
	// Or it lists nothing.
	held = NotChecked{Why: "they could not be listed"}
	said("run-1 not_checked they could not be listed\n")
	held = nil
	unclosed.DesktopChanged()
	said("run-1 gone the host looked again\n")
}

// A pass told not to be checked, whose app a later sweep lists: it is gone once the desktop is free, and hides no
// other pass's hold after it.
func TestAPassNotCheckedWhoseAppIsListedLaterIsToldGone(t *testing.T) {
	var by string
	var held error
	unclosed := &Unclosed{File: filepath.Join(t.TempDir(), "unclosed.json"), HoldsDesktop: func() (string, error) { return by, held }}
	said := func(want string) {
		t.Helper()
		if got := statesOf(unclosed.Passes()); got != want {
			t.Fatalf("said %q, not %q", got, want)
		}
		unclosed.Reported()
	}
	unclosed.told(UntoldEnd{Pass: "run-1", Unchecked: "its sessions had not ended"})
	said("run-1 not_checked its sessions had not ended\n")
	by, held = "run-1", StillRunning{Programs: []string{"/QA"}, Detail: "QA (pid 7) still running"}
	said("run-1 still_running QA (pid 7) still running\n")
	// Another pass's app holds it by the time the change is told.
	by, held = "run-2", StillRunning{Programs: []string{"/QA"}, Detail: "QA (pid 9) still running"}
	if got := statesOf(unclosed.Passes()); got != "run-1 still_running QA (pid 7) still running\nrun-2 still_running QA (pid 9) still running\n" {
		t.Fatalf("said %q", got)
	}
	unclosed.DesktopChanged()
	said("run-1 gone the host looked again\nrun-2 still_running QA (pid 9) still running\n")
	said("run-2 still_running QA (pid 9) still running\n")
}

// failingLook is an adapter whose pass's processes cannot be listed at first.
type failingLook struct {
	Process
	looks int
}

func (f *failingLook) PassHold() string { return "the desktop" }
func (f *failingLook) AwaitPassEnd(context.Context) (string, error) {
	if f.looks++; f.looks < 3 {
		return "", NotChecked{Why: "they could not be listed"}
	}
	return "", nil
}

// A look that failed is taken again, and the pass is told gone by the first that knows.
func TestAPassWhoseLookFailedIsToldGoneByTheNextThatKnows(t *testing.T) {
	server := &Server{}
	server.startOfSession("run-1")(&failingLook{}, nil)
	var said []string
	unclosed := &Unclosed{File: filepath.Join(t.TempDir(), "unclosed.json"), Every: time.Millisecond}
	unclosed.Changed = func() { said = append(said, statesOf(unclosed.Passes())); unclosed.Reported() }
	unclosed.End(server, server.Untold())
	if want := []string{"run-1 not_checked they could not be listed\n", "run-1 gone the host looked again\n"}; !slices.Equal(said, want) {
		t.Fatalf("said %q", said)
	}
}

// A pass whose look ran out of time is told so once, and what it left once the host knows.
func TestAPassNotLookedAtInTimeIsToldOnceTheHostKnows(t *testing.T) {
	within := endWithin
	endWithin = 20 * time.Millisecond
	t.Cleanup(func() { endWithin = within })
	server := &Server{}
	ended := server.startOfSession("run-1")
	said := make(chan string, 10)
	unclosed := &Unclosed{File: filepath.Join(t.TempDir(), "unclosed.json"), Every: time.Millisecond}
	unclosed.Changed = func() { said <- statesOf(unclosed.Passes()) }
	done := make(chan struct{})
	go func() { unclosed.End(server, server.Untold()); close(done) }()
	if first := <-said; first != "run-1 not_checked a session of the pass had not ended: context deadline exceeded\n" {
		t.Fatal(first)
	}
	ended(nil, nil)
	<-done
	if last := <-said; last != "run-1 gone the host looked again\n" {
		t.Fatal(last)
	}
}

func TestTwoHoldsAreTheSameByTheirPrograms(t *testing.T) {
	qa := func(pid int) error {
		return fmt.Errorf("held: %w", StillRunning{Programs: []string{"/QA"}, Detail: fmt.Sprint("pid ", pid)})
	}
	other := StillRunning{Programs: []string{"/Other"}, Detail: "pid 7"}
	for name, test := range map[string]struct {
		one, two error
		same     bool
	}{
		"another pid":     {qa(7), qa(8), true},
		"another program": {qa(7), other, false},
		"one more":        {qa(7), errors.Join(qa(7), other), false},
		"nothing":         {nil, nil, true},
		"nothing now":     {qa(7), nil, false},
		"no program":      {errors.New("a"), errors.New("b"), false},
	} {
		if SameHold(test.one, test.two) != test.same {
			t.Errorf("%s", name)
		}
	}
}
