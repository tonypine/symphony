package githubrunner

import (
	"context"
	"errors"
	"io"
	"log"
	"sync/atomic"
	"testing"
	"time"
)

// silentMachine is a fakeMachine whose list does not answer while silent is set, and that notes a wait for a runner's end
// that was given up.
type silentMachine struct {
	*fakeMachine
	silent, gaveUp atomic.Bool
}

func (m *silentMachine) List(ctx context.Context) ([]Found, error) {
	if m.silent.Load() {
		<-ctx.Done()
		return nil, ctx.Err()
	}
	return []Found{{ID: "job-1", Running: true}}, nil
}

func (m *silentMachine) AwaitEnd(ctx context.Context, _ string) error {
	<-ctx.Done()
	m.gaveUp.Store(true)
	return ctx.Err()
}

func TestAListOfRunnersThatDoesNotAnswerIsUnreadAndARunnersEndIsAwaitedPastIt(t *testing.T) {
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	machine := &silentMachine{fakeMachine: &fakeMachine{runners: map[string]Found{}}}
	runners := &Runners{Machine: machine, Log: log.New(io.Discard, "", 0)}

	asking, answered := context.WithCancel(ctx)
	if reported, err := runners.ReportedWithin(ctx, asking); err != nil || len(reported) != 1 {
		t.Fatalf("reported %v, %v", reported, err)
	}
	answered()
	time.Sleep(50 * time.Millisecond)
	if machine.gaveUp.Load() {
		t.Fatal("the runner's end is waited for no longer than its list")
	}

	machine.silent.Store(true)
	short, end := context.WithTimeout(ctx, 20*time.Millisecond)
	defer end()
	// Nil, not none: none would say every runner is gone.
	if reported, err := runners.ReportedWithin(ctx, short); reported != nil || !errors.Is(err, context.DeadlineExceeded) {
		t.Fatalf("reported %v, %v", reported, err)
	}
}
