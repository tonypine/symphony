package githubrunner

import (
	"context"
	"encoding/json"
	"errors"
	"slices"
	"strings"
	"testing"

	"github.com/tonypine/symphony/host_agent/internal/commands"
)

// sharing is a machine whose runners share what outlives them, as a Mac's job VM: it is told of a runner whose job ran
// code that is not its repository's. did are its calls, in order.
type sharing struct {
	*fakeMachine
	did      []string
	distrust error
}

func (s *sharing) Distrust(_ context.Context, id string) error {
	s.did = append(s.did, "distrust "+id)
	return s.distrust
}

func (s *sharing) Remove(ctx context.Context, id string) error {
	s.did = append(s.did, "remove "+id)
	return s.fakeMachine.Remove(ctx, id)
}

func stopCommand(t *testing.T, fields map[string]any) commands.Command {
	t.Helper()
	data, err := json.Marshal(fields)
	if err != nil {
		t.Fatal(err)
	}
	return commands.Command{Type: StopType, Data: data}
}

// Symphony's stop says when the runner's job ran code that is not its repository's ("untrusted": true): a machine whose
// runners share a VM is told so before the runner is removed. A stop that does not say it, or says false, tells it
// nothing.
func TestAStopThatSaysUntrustedTellsTheMachineBeforeTheRemoval(t *testing.T) {
	runners, fake := newRunners()
	machine := &sharing{fakeMachine: fake}
	runners.Machine = machine
	for _, id := range []string{"rnr_1", "rnr_2", "rnr_3"} {
		fake.runners[id] = Found{ID: id, Running: true}
	}
	ctx := context.Background()
	if err := runners.Handle(ctx, stopCommand(t, map[string]any{"runner_id": "rnr_1", "untrusted": true})); err != nil {
		t.Fatal(err)
	}
	if err := runners.Handle(ctx, stopCommand(t, map[string]any{"runner_id": "rnr_2"})); err != nil {
		t.Fatal(err)
	}
	if err := runners.Handle(ctx, stopCommand(t, map[string]any{"runner_id": "rnr_3", "untrusted": false})); err != nil {
		t.Fatal(err)
	}
	if want := []string{"distrust rnr_1", "remove rnr_1", "remove rnr_2", "remove rnr_3"}; !slices.Equal(machine.did, want) {
		t.Fatalf("did %q, not %q", machine.did, want)
	}
}

// A machine that could not be told fails the stop, saying why, and the runner is removed all the same.
func TestAnUntrustedStopWhoseMachineCouldNotBeToldFailsAndStillRemoves(t *testing.T) {
	runners, fake := newRunners()
	machine := &sharing{fakeMachine: fake, distrust: errors.New("the record of the job VM could not be written")}
	runners.Machine = machine
	fake.runners["rnr_1"] = Found{ID: "rnr_1", Running: true}
	err := runners.Handle(context.Background(), stopCommand(t, map[string]any{"runner_id": "rnr_1", "untrusted": true}))
	if err == nil || !strings.Contains(err.Error(), "GitHub runner rnr_1 ran code that is not its repository's, and its machine could not be told: the record of the job VM could not be written") {
		t.Fatalf("err = %v", err)
	}
	if found, _ := fake.List(context.Background()); len(found) != 0 {
		t.Fatalf("not removed: %+v", found)
	}
}

// A runner that is still starting when the untrusted stop comes: the machine is told, and the start is left to remove
// what it made, as for any stop.
func TestAnUntrustedStopOfARunnerThatStartsTellsTheMachine(t *testing.T) {
	runners, fake := newRunners()
	machine := &sharing{fakeMachine: fake}
	runners.Machine = machine
	fake.wait = make(chan struct{})
	ctx := context.Background()
	if err := runners.Handle(ctx, command(StartType, "rnr_1", "web")); err != nil {
		t.Fatal(err)
	}
	if err := runners.Handle(ctx, stopCommand(t, map[string]any{"runner_id": "rnr_1", "untrusted": true})); err != nil {
		t.Fatal(err)
	}
	if !slices.Equal(machine.did, []string{"distrust rnr_1"}) {
		t.Fatalf("did %q", machine.did)
	}
	close(fake.wait)
	awaited(t, runners)
}

// A Linux host's machine shares nothing between runners: an untrusted stop is a stop.
func TestAnUntrustedStopOnAMachineThatSharesNothingIsAStop(t *testing.T) {
	runners, fake := newRunners()
	fake.runners["rnr_1"] = Found{ID: "rnr_1", Running: true}
	if _, shares := runners.Machine.(Distrusting); shares {
		t.Fatal("the test's plain machine shares")
	}
	if _, shares := any(&Containers{}).(Distrusting); shares {
		t.Fatal("a Linux host's containers are told of untrusted jobs: each runner's container is already its own")
	}
	if err := runners.Handle(context.Background(), stopCommand(t, map[string]any{"runner_id": "rnr_1", "untrusted": true})); err != nil {
		t.Fatal(err)
	}
	if found, _ := fake.List(context.Background()); len(found) != 0 {
		t.Fatalf("not removed: %+v", found)
	}
}
