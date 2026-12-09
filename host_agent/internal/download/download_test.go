package download

import (
	"bytes"
	"context"
	"errors"
	"io"
	"strings"
	"testing"
	"time"
)

func TestGuardedCancelsADownloadThatStalls(t *testing.T) {
	err := Guarded(context.Background(), 30*time.Millisecond, "the test download", func(ctx context.Context, moved func()) error {
		moved()
		<-ctx.Done()
		return ctx.Err()
	})
	if err == nil || !strings.Contains(err.Error(), "the test download sent nothing for 30ms") {
		t.Fatalf("err = %v, want the stall named", err)
	}
}

func TestGuardedLetsASlowDownloadThatMovesFinish(t *testing.T) {
	var out bytes.Buffer
	err := Guarded(context.Background(), 40*time.Millisecond, "the test download", func(ctx context.Context, moved func()) error {
		for i := 0; i < 5; i++ {
			select {
			case <-ctx.Done():
				return ctx.Err()
			case <-time.After(20 * time.Millisecond):
			}
			if _, err := io.Copy(&out, Progress{strings.NewReader("x"), moved}); err != nil {
				return err
			}
		}
		return nil
	})
	if err != nil || out.String() != "xxxxx" {
		t.Fatalf("err = %v, out = %q", err, out.String())
	}
}

func TestGuardedKeepsTheDownloadsOwnError(t *testing.T) {
	refused := errors.New("404")
	if err := Guarded(context.Background(), 0, "the test download", func(context.Context, func()) error { return refused }); !errors.Is(err, refused) {
		t.Fatalf("err = %v", err)
	}
	ctx, cancel := context.WithCancel(context.Background())
	cancel()
	if err := Guarded(ctx, time.Second, "the test download", func(ctx context.Context, _ func()) error { return ctx.Err() }); !errors.Is(err, context.Canceled) {
		t.Fatalf("err = %v, want the caller's cancel", err)
	}
}
