// Package download bounds a long download by its progress rather than by a timeout: a release of
// tens or hundreds of megabytes takes as long as it takes while bytes come, and is cancelled once
// none came for a while, so nothing waiting on it (the agent's command stream) waits forever.
package download

import (
	"context"
	"errors"
	"fmt"
	"io"
	"time"
)

// StallTimeout is how long a download may go without a byte before it is cancelled.
const StallTimeout = 60 * time.Second

// Guarded runs fetch with a context cancelled once fetch has not called moved for stall
// (StallTimeout when zero); fetch calls moved each time bytes come, which Progress does. A
// cancelled download's error says it stalled, naming what (such as "the runner download").
func Guarded(ctx context.Context, stall time.Duration, what string, fetch func(ctx context.Context, moved func()) error) error {
	if stall <= 0 {
		stall = StallTimeout
	}
	ctx, cancel := context.WithCancelCause(ctx)
	defer cancel(nil)
	stalled := fmt.Errorf("%s sent nothing for %s", what, stall)
	watchdog := time.AfterFunc(stall, func() { cancel(stalled) })
	defer watchdog.Stop()
	err := fetch(ctx, func() { watchdog.Reset(stall) })
	if cause := context.Cause(ctx); err != nil && cause != nil && !errors.Is(cause, context.Canceled) {
		return cause
	}
	return err
}

// Progress is a reader that calls Moved each time a read brings bytes.
type Progress struct {
	io.Reader
	Moved func()
}

func (p Progress) Read(buffer []byte) (int, error) {
	n, err := p.Reader.Read(buffer)
	if n > 0 {
		p.Moved()
	}
	return n, err
}
