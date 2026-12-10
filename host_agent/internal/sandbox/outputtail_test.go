package sandbox

import (
	"fmt"
	"strings"
	"testing"
)

func TestOutputTailIsTheLastLinesBoundedWithSecretsNamed(t *testing.T) {
	var lines []string
	for line := 1; line <= 60; line++ {
		lines = append(lines, fmt.Sprintf("line %d", line))
	}
	tail := OutputTail(strings.Join(lines, "\n")+"\n", nil)
	if got := strings.Split(tail, "\n"); len(got) != RunnerEndLines || got[0] != "line 21" || got[len(got)-1] != "line 60" {
		t.Fatalf("tail %q", tail)
	}
	// Long lines: whole lines from the end, within the bytes.
	long := strings.Repeat("x", 1500)
	if tail := OutputTail(strings.Join([]string{"first " + long, "second " + long, "third " + long}, "\n"), nil); tail != "second "+long+"\nthird "+long {
		t.Fatalf("long lines: %d bytes", len(tail))
	}
	// One line past the bytes: its end.
	if tail := OutputTail(strings.Repeat("y", RunnerEndBytes+10)+"end", nil); len(tail) != RunnerEndBytes || !strings.HasSuffix(tail, "end") {
		t.Fatalf("one long line: %d bytes", len(tail))
	}
	// A variable's value is replaced by its name; a short one could be any text and is kept.
	secrets := map[string]string{"SYMPHONY_RUN_TOKEN": "rt-value-secret", "SHORT": "abc"}
	if tail := OutputTail("sent rt-value-secret to abc\n", secrets); tail != "sent [SYMPHONY_RUN_TOKEN] to abc" {
		t.Fatalf("secrets: %q", tail)
	}
	if tail := OutputTail("", nil); tail != "" {
		t.Fatalf("empty: %q", tail)
	}
}
