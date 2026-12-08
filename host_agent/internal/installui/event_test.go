package installui

import (
	"context"
	"errors"
	"os"
	"path/filepath"
	"reflect"
	"strings"
	"testing"
	"time"
)

func TestAnEventIsOneLineBothWays(t *testing.T) {
	for _, event := range []Event{
		{Kind: EventDoing, Text: "Turning on Hyper-V"},
		{Kind: EventRestart},
		{Kind: EventStep, Text: UninstallStepVM},
		{Kind: EventFailed, Text: "winget could not install qemu-img."},
		{Kind: EventDone},
	} {
		parsed, ok := ParseEvent(event.Line() + "\r\n")
		if !ok || parsed != event {
			t.Fatalf("%+v: %+v %v", event, parsed, ok)
		}
	}
	if line := (Event{Kind: EventFailed, Text: "first\r\n  second"}).Line(); line != "::failed first second" {
		t.Fatalf("a newline in the text: %q", line)
	}
	for _, line := range []string{"", "Hyper-V", ":: doing x", "::unknown x", "doing x"} {
		if _, ok := ParseEvent(line); ok {
			t.Fatalf("%q is no event", line)
		}
	}
}

// The script's own output (PowerShell's, the programs it runs) is not the window's: Relay passes
// on the events and keeps the last other lines, the why of a failure no event named.
func TestRelayPassesOnTheEventsAndKeepsTheLastOtherLines(t *testing.T) {
	output := "::doing Turning on Hyper-V\nWARNING: restart\n\n::restart\n1\n2\n3\n4\n5\n6\n::doing Installing qemu-img\n"
	var events []Event
	others := Relay(strings.NewReader(output), func(event Event) { events = append(events, event) })
	want := []Event{{Kind: EventDoing, Text: "Turning on Hyper-V"}, {Kind: EventRestart}, {Kind: EventDoing, Text: "Installing qemu-img"}}
	if !reflect.DeepEqual(events, want) || !reflect.DeepEqual(others, []string{"2", "3", "4", "5", "6"}) {
		t.Fatalf("events %+v, others %v", events, others)
	}
}

func TestTheWindowReadsTheEventsAsTheyAreAppendedWholeLinesOnly(t *testing.T) {
	path := filepath.Join(t.TempDir(), "install.events")
	tail := &Tail{Path: path}
	if events, err := tail.Read(); err != nil || events != nil {
		t.Fatalf("no file yet: %v %v", events, err)
	}
	file, err := OpenEventFile(path)
	if err != nil {
		t.Fatal(err)
	}
	defer file.Close()
	file.Emit(Event{Kind: EventDoing, Text: "Downloading the agent"})
	raw, _ := os.OpenFile(path, os.O_WRONLY|os.O_APPEND, 0)
	_, _ = raw.WriteString("::fail")
	events, _ := tail.Read()
	if !reflect.DeepEqual(events, []Event{{Kind: EventDoing, Text: "Downloading the agent"}}) {
		t.Fatalf("events %+v", events)
	}
	_, _ = raw.WriteString("ed The agent did not start.\n")
	raw.Close()
	events, _ = tail.Read()
	if !reflect.DeepEqual(events, []Event{{Kind: EventFailed, Text: "The agent did not start."}}) {
		t.Fatalf("the line finished later: %+v", events)
	}
	if events, _ := tail.Read(); len(events) != 0 {
		t.Fatalf("read twice: %+v", events)
	}
}

func TestFollowEndsWithWhatTheElevatedStepSaidLast(t *testing.T) {
	run := func(lines ...Event) (error, []Event) {
		path := filepath.Join(t.TempDir(), "events")
		file, _ := OpenEventFile(path)
		ended := make(chan struct{})
		go func() {
			for _, line := range lines {
				file.Emit(line)
				time.Sleep(2 * time.Millisecond)
			}
			file.Close()
			close(ended)
		}()
		var seen []Event
		err := Follow(context.Background(), &Tail{Path: path}, ended, time.Millisecond, func(event Event) { seen = append(seen, event) })
		return err, seen
	}
	doing := Event{Kind: EventDoing, Text: "Starting the agent"}
	if err, seen := run(doing, Event{Kind: EventDone}); err != nil || len(seen) != 2 {
		t.Fatalf("done: %v %+v", err, seen)
	}
	if err, _ := run(doing, Event{Kind: EventFailed, Text: "The agent did not start."}); err == nil || err.Error() != "The agent did not start." {
		t.Fatalf("failed: %v", err)
	}
	if err, _ := run(doing); !errors.Is(err, ErrStoppedEarly) {
		t.Fatalf("stopped: %v", err)
	}
	ctx, cancel := context.WithCancel(context.Background())
	cancel()
	if err := Follow(ctx, &Tail{Path: filepath.Join(t.TempDir(), "none")}, make(chan struct{}), time.Hour, func(Event) {}); !errors.Is(err, context.Canceled) {
		t.Fatalf("cancelled: %v", err)
	}
}
