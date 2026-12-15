//go:build !windows

package uisession

import (
	"errors"
	"io"
	"os"
	"os/exec"
	"testing"
	"time"
)

// What an adapter wrote last is read after its process ended, which exec.Cmd.StdoutPipe loses (its
// Wait closes the read end); the read end closes only a grace after the end.
func TestAnAdaptersLastOutputIsReadAfterItsProcessEnded(t *testing.T) {
	defer func(previous time.Duration) { OutputDrainGrace = previous }(OutputDrainGrace)
	OutputDrainGrace = 50 * time.Millisecond
	command := exec.Command("/bin/sh", "-c", `echo "the last answer"`)
	output, err := NewAdapterOutput(command)
	if err != nil {
		t.Fatal(err)
	}
	err = command.Start()
	output.Started(err)
	if err != nil {
		t.Fatal(err)
	}
	if err := command.Wait(); err != nil {
		t.Fatal(err)
	}
	output.Ended()
	if got, err := io.ReadAll(output.Reader()); err != nil || string(got) != "the last answer\n" {
		t.Fatalf("read %q, %v", got, err)
	}
	time.Sleep(4 * OutputDrainGrace)
	if _, err := output.read.Read(make([]byte, 1)); !errors.Is(err, os.ErrClosed) {
		t.Fatalf("the read end is open past the grace: %v", err)
	}
	if _, err := output.Reader().Read(make([]byte, 1)); err != io.EOF {
		t.Fatalf("a read the grace close ended: %v", err)
	}

	// A process the adapter started holds the write end: the last line, then EOF once the grace is over.
	held := exec.Command("/bin/sh", "-c", `sleep 5 & echo last`)
	output, err = NewAdapterOutput(held)
	if err != nil {
		t.Fatal(err)
	}
	err = held.Start()
	output.Started(err)
	if err != nil {
		t.Fatal(err)
	}
	if err := held.Wait(); err != nil {
		t.Fatal(err)
	}
	output.Ended()
	began := time.Now()
	if got, err := io.ReadAll(output.Reader()); err != nil || string(got) != "last\n" {
		t.Fatalf("held: read %q, %v", got, err)
	}
	if waited := time.Since(began); waited < OutputDrainGrace/2 || waited > 20*OutputDrainGrace {
		t.Fatalf("EOF after %s, the grace is %s", waited, OutputDrainGrace)
	}

	failed := exec.Command("/nonexistent/adapter")
	output, err = NewAdapterOutput(failed)
	if err != nil {
		t.Fatal(err)
	}
	err = failed.Start()
	output.Started(err)
	if err == nil {
		t.Fatal("started")
	}
	if _, err := output.Reader().Read(make([]byte, 1)); err == nil || err == io.EOF {
		t.Fatalf("a start that failed left the read end open: %v", err)
	}
}
