package installui

import (
	"bufio"
	"context"
	"errors"
	"io"
	"os"
	"strings"
	"time"
)

// Event is one thing the elevated install or uninstall tells the window. It goes as one line,
// "::<kind> <text>": the install script prints them among its other output (Relay keeps them), and
// the elevated installer appends them to a file the window reads (Tail).
type Event struct {
	Kind string
	Text string
}

// The kinds of Event.
const (
	// EventDoing: what the install does now, in a few words.
	EventDoing = "doing"
	// EventStep: the uninstall starts the step Text (an UninstallStep); the one before is done.
	EventStep = "step"
	// EventRestart: Windows must restart before Hyper-V runs.
	EventRestart = "restart"
	// EventFailed: the install or uninstall stopped; Text is why.
	EventFailed = "failed"
	// EventDone: the install or uninstall finished.
	EventDone = "done"
)

// eventPrefix starts an event's line.
const eventPrefix = "::"

// Line is event as one line, without its newline: a newline inside Text becomes a space.
func (e Event) Line() string {
	text := strings.Join(strings.Fields(e.Text), " ")
	if text == "" {
		return eventPrefix + e.Kind
	}
	return eventPrefix + e.Kind + " " + text
}

// ParseEvent is the event line is, if it is one.
func ParseEvent(line string) (Event, bool) {
	line = strings.TrimRight(line, "\r\n")
	if !strings.HasPrefix(line, eventPrefix) {
		return Event{}, false
	}
	kind, text, _ := strings.Cut(line[len(eventPrefix):], " ")
	switch kind {
	case EventDoing, EventStep, EventRestart, EventFailed, EventDone:
		return Event{Kind: kind, Text: strings.TrimSpace(text)}, true
	}
	return Event{}, false
}

// Relay sends emit each event among output's lines, and answers the last of its other lines (the
// output of what the script ran), which say why when the script failed without an event.
func Relay(output io.Reader, emit func(Event)) []string {
	const kept = 5
	var others []string
	scanner := bufio.NewScanner(output)
	scanner.Buffer(make([]byte, 64*1024), 1024*1024)
	for scanner.Scan() {
		if event, ok := ParseEvent(scanner.Text()); ok {
			emit(event)
			continue
		}
		if line := strings.TrimSpace(scanner.Text()); line != "" {
			others = append(others, line)
			if len(others) > kept {
				others = others[1:]
			}
		}
	}
	return others
}

// EventFile is the file the elevated installer appends its events to, one line each.
type EventFile struct {
	file *os.File
}

// OpenEventFile appends to the events file at path, made by the window.
func OpenEventFile(path string) (*EventFile, error) {
	file, err := os.OpenFile(path, os.O_WRONLY|os.O_APPEND|os.O_CREATE, 0o600)
	if err != nil {
		return nil, err
	}
	return &EventFile{file: file}, nil
}

// Emit appends event; an event that cannot be written is lost, as the window would see it.
func (f *EventFile) Emit(event Event) {
	_, _ = f.file.WriteString(event.Line() + "\n")
}

// Close closes the file.
func (f *EventFile) Close() error { return f.file.Close() }

// Tail reads the events appended to the file at Path since it last read: whole lines only.
type Tail struct {
	Path    string
	offset  int64
	partial string
}

// Read is the events appended since the last Read; a file not made yet holds none.
func (t *Tail) Read() ([]Event, error) {
	file, err := os.Open(t.Path)
	if errors.Is(err, os.ErrNotExist) {
		return nil, nil
	}
	if err != nil {
		return nil, err
	}
	defer file.Close()
	if _, err := file.Seek(t.offset, io.SeekStart); err != nil {
		return nil, err
	}
	data, err := io.ReadAll(file)
	if err != nil {
		return nil, err
	}
	t.offset += int64(len(data))
	lines := strings.Split(t.partial+string(data), "\n")
	t.partial = lines[len(lines)-1]
	var events []Event
	for _, line := range lines[:len(lines)-1] {
		if event, ok := ParseEvent(line); ok {
			events = append(events, event)
		}
	}
	return events, nil
}

// ErrStoppedEarly is an elevated install or uninstall that ended without saying it finished.
var ErrStoppedEarly = errors.New("The installer stopped before it finished.")

// Follow reads tail every every, telling report each event, until ended is closed (the elevated
// process exited), then once more: nil when it said it was done, its failure, or ErrStoppedEarly.
func Follow(ctx context.Context, tail *Tail, ended <-chan struct{}, every time.Duration, report func(Event)) error {
	var last Event
	read := func() {
		events, _ := tail.Read()
		for _, event := range events {
			last = event
			report(event)
		}
	}
	for {
		select {
		case <-ended:
			read()
			switch last.Kind {
			case EventDone:
				return nil
			case EventFailed:
				return errors.New(last.Text)
			}
			return ErrStoppedEarly
		case <-ctx.Done():
			return ctx.Err()
		case <-time.After(every):
			read()
		}
	}
}
