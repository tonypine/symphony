//go:build darwin || linux

package machine

import "testing"

func TestTheBootIsNamedTheSameUntilTheMachineRestarts(t *testing.T) {
	first := BootID()
	if len(first) != len("2b7f3c1a-0f6e-4c58-9a51-7d0f2f8f5b1e") {
		t.Fatalf("the boot's id is %q, not a UUID", first)
	}
	if again := BootID(); again != first {
		t.Fatalf("read twice in one boot: %q, then %q", first, again)
	}
}
