package uisession

import (
	"errors"
	"fmt"
	"path/filepath"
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
