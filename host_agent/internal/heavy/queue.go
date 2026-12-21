// Package heavy keeps the steps that load a whole machine (a build, a test run, an Android emulator, a GitHub job) to so
// many at once on the host, in the order they asked: a host takes more work than it can build at the same time.
package heavy

import (
	"context"
	"slices"
	"sync"
)

// Step is one that asks for its turn.
type Step struct {
	// Holder is whose step it is (a ticket's sandbox, a GitHub job): its steps at the same time share one turn, so a
	// step never waits for another of its own work.
	Holder string
	// Name is what the others waiting are told: "SY-12's build".
	Name string
	// AtOnce is a step that takes its turn without waiting, past the limit too: its holder holds something a step
	// with a turn may wait for (the host's desktop), so waiting could hold both for good.
	AtOnce bool
}

// Queue gives steps their turns. Its zero value has no limit.
type Queue struct {
	mu sync.Mutex
	// limit is the most steps at once, none when zero.
	limit   int
	running []*turn
	waiting []*turn
}

type turn struct {
	step Step
	// changed is told, without waiting for it, that the turn came or that others run now.
	changed chan struct{}
	granted bool
}

// SetLimit has at most limit steps run at once from now on, zero for any number. A lower one ends none that run.
func (q *Queue) SetLimit(limit int) {
	q.mu.Lock()
	defer q.mu.Unlock()
	if q.limit != limit {
		q.limit = limit
		q.advance()
	}
}

// Wait waits for step's turn until ctx ends, and answers the function that gives it back. waitingFor is told the steps
// that run meanwhile, at first and whenever they change; never when the turn is there at once.
func (q *Queue) Wait(ctx context.Context, step Step, waitingFor func(running []string)) (giveBack func(), err error) {
	asked := &turn{step: step, changed: make(chan struct{}, 1)}
	q.mu.Lock()
	q.waiting = append(q.waiting, asked)
	q.advance()
	granted, running := asked.granted, q.names()
	q.mu.Unlock()

	var once sync.Once
	leave := func() { once.Do(func() { q.leave(asked) }) }
	var told []string
	for !granted {
		if !slices.Equal(running, told) {
			told = running
			waitingFor(running)
		}
		select {
		case <-ctx.Done():
			leave()
			return nil, ctx.Err()
		case <-asked.changed:
		}
		q.mu.Lock()
		granted, running = asked.granted, q.names()
		q.mu.Unlock()
	}
	return leave, nil
}

func (q *Queue) leave(left *turn) {
	q.mu.Lock()
	defer q.mu.Unlock()
	isLeft := func(other *turn) bool { return other == left }
	q.running = slices.DeleteFunc(q.running, isLeft)
	q.waiting = slices.DeleteFunc(q.waiting, isLeft)
	q.advance()
}

// advance gives every turn there is, in order, and tells those still waiting. The caller holds mu.
func (q *Queue) advance() {
	for _, next := range slices.Clone(q.waiting) {
		if !next.step.AtOnce && !q.holds(next.step.Holder) && !q.hasRoom() {
			// The ones behind it wait too, but for a step of a holder that has its turn or may not wait.
			continue
		}
		next.granted = true
		q.waiting = slices.DeleteFunc(q.waiting, func(other *turn) bool { return other == next })
		q.running = append(q.running, next)
		tell(next)
	}
	for _, still := range q.waiting {
		tell(still)
	}
}

func tell(waiting *turn) {
	select {
	case waiting.changed <- struct{}{}:
	default:
	}
}

func (q *Queue) holds(holder string) bool {
	return slices.ContainsFunc(q.running, func(running *turn) bool { return running.step.Holder == holder })
}

func (q *Queue) hasRoom() bool {
	holders := map[string]bool{}
	for _, running := range q.running {
		holders[running.step.Holder] = true
	}
	return q.limit <= 0 || len(holders) < q.limit
}

// names are the steps that run, oldest first.
func (q *Queue) names() []string {
	names := make([]string, 0, len(q.running))
	for _, running := range q.running {
		names = append(names, running.step.Name)
	}
	return names
}
