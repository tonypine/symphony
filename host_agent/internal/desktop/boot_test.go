//go:build !windows

package desktop

import (
	"errors"
	"strings"
	"testing"
)

// The boot is the kernel's own id for it, which a clock step does not move: a UUID. One that cannot be read, or is not a UUID,
// refuses the step, as what it leaves could not be told from what a restart starts.
func TestABootIDThatCannotBeReadRefusesTheStep(t *testing.T) {
	if id, err := bootID(); err != nil || len(id) != 36 {
		t.Fatalf("this host's boot id %q, err = %v", id, err)
	}
	before := readBootID
	t.Cleanup(func() { readBootID = before })
	sessions, _ := stepSessions(t, &desktopProcesses{running: map[int]string{}}, nil)
	for _, failing := range []struct {
		read func() (string, error)
		want string
	}{
		{func() (string, error) { return "", errors.New("no such sysctl") }, "no such sysctl"},
		{func() (string, error) { return "1734480000.123456", nil }, `is not a UUID: "1734480000.123456"`},
		{func() (string, error) { return "A6C7FCE2-0000-4000-8000-00000000000G", nil }, "is not a UUID"},
	} {
		readBootID = failing.read
		if err := sessions.OpenStep(); err == nil || !strings.Contains(err.Error(), failing.want) {
			t.Fatalf("err = %v, want %q", err, failing.want)
		}
	}
	readBootID = func() (string, error) { return "a6c7fce2-0000-4000-8000-000000000001\n", nil }
	if err := sessions.OpenStep(); err != nil {
		t.Fatal(err)
	}
}
