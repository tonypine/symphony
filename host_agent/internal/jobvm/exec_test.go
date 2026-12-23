package jobvm

import (
	"context"
	"testing"
)

// A program that prints more than OutputLimit fails, its error naming it, and Run keeps no more than the limit of what
// it printed. The first program prints three times the limit and ends by itself: were nothing limited, Run would answer
// all of it with no error, and the test fail there, before the program that never ends is run. That one shows that Run
// returns: its output is no longer read, so its next write ends it.
func TestAProgramThatPrintsWithoutEndIsStopped(t *testing.T) {
	said, err := Exec{}.Run(context.Background(), nil, "/bin/sh", "-c", "head -c 3145728 /dev/zero | tr '\\0' y")
	if err == nil || err.Error() != "sh -c head -c 3145728 /dev/zero | tr '\\0' y printed more than 1048576 bytes, and was stopped" || len(said) > OutputLimit {
		t.Fatalf("%d bytes, err = %v", len(said), err)
	}
	said, err = Exec{}.Run(context.Background(), nil, "/bin/sh", "-c", "yes")
	if err == nil || err.Error() != "sh -c yes printed more than 1048576 bytes, and was stopped" || len(said) > OutputLimit {
		t.Fatalf("%d bytes, err = %v", len(said), err)
	}
	if said, err := (Exec{}).Run(context.Background(), nil, "/bin/echo", "fine"); err != nil || said != "fine\n" {
		t.Fatalf("%q %v", said, err)
	}
}
