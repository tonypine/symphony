package installui

import (
	"context"
	"errors"
	"path/filepath"
	"reflect"
	"strings"
	"testing"
	"time"

	"github.com/tonypine/symphony/host_agent/internal/channel"
	"github.com/tonypine/symphony/host_agent/internal/status"
)

var paths = Paths{Program: "/pf/Symphony", Data: "/pd/Symphony", Shortcut: "/pd/Programs/Symphony agent.lnk"}

func TestAnUninstallLeavesTheHostVMAloneUnlessTicked(t *testing.T) {
	agent := []Removal{
		{Step: UninstallStepAgent, Kind: ActStopService, Target: "symphony-agent"},
		{Step: UninstallStepAgent, Kind: ActStopProcesses, Target: "symphony-agent.exe"},
		{Step: UninstallStepAgent, Kind: ActStopProcesses, Target: "symphony-agent-setup.exe"},
		{Step: UninstallStepAgent, Kind: ActDeleteRunValue, Target: "Symphony agent"},
	}
	files := []Removal{
		{Step: UninstallStepFiles, Kind: ActRemove, Target: paths.Program},
		{Step: UninstallStepFiles, Kind: ActRemove, Target: paths.Shortcut},
	}
	entry := Removal{Step: UninstallStepFiles, Kind: ActDeleteEntry, Target: UninstallKey}

	kept := append(append(append([]Removal{}, agent...), files...),
		Removal{Step: UninstallStepFiles, Kind: ActRemove, Target: filepath.Join(paths.Data, "agent"), Keep: "vm"},
		Removal{Step: UninstallStepFiles, Kind: ActRemove, Target: filepath.Join(paths.Data, "logs")},
		entry)
	if got := Plan(paths, false); !reflect.DeepEqual(got, kept) {
		t.Fatalf("kept VM:\n%+v", got)
	}
	removed := append(append(append(append([]Removal{}, agent...), Removal{Step: UninstallStepVM, Kind: ActRemoveVM, Target: "symphony-host"}), files...),
		Removal{Step: UninstallStepFiles, Kind: ActRemove, Target: paths.Data},
		entry)
	if got := Plan(paths, true); !reflect.DeepEqual(got, removed) {
		t.Fatalf("removed VM:\n%+v", got)
	}
}

func TestTheVMScriptRemovesOnlyWhatIsThere(t *testing.T) {
	script := RemoveVMScript("symphony-host", "Symphony host", "o'nat")
	for _, want := range []string{"if (Get-Command Get-VM -ErrorAction SilentlyContinue)", "Get-VM -Name 'symphony-host' -ErrorAction SilentlyContinue", "Remove-VM -VM $VM -Force", "Get-VMSwitch -Name 'Symphony host'", "Get-NetNat -Name 'o''nat'"} {
		if !strings.Contains(script, want) {
			t.Fatalf("missing %q in\n%s", want, script)
		}
	}
}

func TestTheUninstallStepsFollowItsEvents(t *testing.T) {
	cases := []struct {
		withVM bool
		events []Event
		want   string
	}{
		{false, nil, "agent:pending files:pending"},
		{true, nil, "agent:pending vm:pending files:pending"},
		{true, []Event{{Kind: EventStep, Text: UninstallStepAgent}, {Kind: EventStep, Text: UninstallStepVM}}, "agent:done vm:working files:pending"},
		{true, []Event{{Kind: EventStep, Text: UninstallStepAgent}, {Kind: EventStep, Text: UninstallStepVM}, {Kind: EventFailed, Text: "removing the host VM: in use"}}, "agent:done vm:failed:removing the host VM: in use files:pending"},
		{false, []Event{{Kind: EventFailed, Text: "Windows did not give the installer administrator rights."}}, "agent:failed:Windows did not give the installer administrator rights. files:pending"},
		{false, []Event{{Kind: EventStep, Text: UninstallStepAgent}, {Kind: EventStep, Text: UninstallStepFiles}, {Kind: EventDone}}, "agent:done files:done"},
	}
	for _, c := range cases {
		if got := shown(UninstallSteps(c.withVM, c.events)); got != c.want {
			t.Fatalf("%+v:\n got %s\nwant %s", c.events, got, c.want)
		}
	}
}

func TestTheUninstallWindowRunsOnceAndRetriesAFailure(t *testing.T) {
	release := make(chan error)
	var asked []VMRemoval
	flow := &UninstallFlow{Agent: noAnswer, Uninstall: func(_ context.Context, vm VMRemoval, report func(Event)) error {
		asked = append(asked, vm)
		report(Event{Kind: EventStep, Text: UninstallStepAgent})
		err := <-release
		if err == nil {
			report(Event{Kind: EventDone})
		}
		return err
	}}
	view := flow.View(false)
	if view.Action != "Remove" || !view.ChoiceOpen || !view.CanClose || len(view.Steps) != 2 {
		t.Fatalf("before: %+v", view)
	}
	if view := flow.View(true); len(view.Steps) != 3 {
		t.Fatalf("ticked: %+v", view)
	}
	ctx := context.Background()
	flow.Start(ctx, true)
	flow.Start(ctx, true)
	view = flow.View(false)
	if view.CanClose || view.ChoiceOpen || view.Action != "" || len(view.Steps) != 3 {
		t.Fatalf("running: %+v", view)
	}
	release <- errors.New("Windows did not give the installer administrator rights.")
	view = waitUninstall(t, flow, func(v UninstallView) bool { return v.Action == "Retry" })
	if !view.CanClose || !view.ChoiceOpen || view.Steps[0].State != Failed {
		t.Fatalf("failed: %+v", view)
	}
	flow.Start(ctx, false)
	release <- nil
	view = waitUninstall(t, flow, func(v UninstallView) bool { return v.Removed })
	if view.Action != "" || !view.CanClose || shown(view.Steps) != "agent:done files:done" {
		t.Fatalf("removed: %+v", view)
	}
	if !reflect.DeepEqual(asked, []VMRemoval{EraseVM, KeepVM}) {
		t.Fatalf("asked %v", asked)
	}
}

func waitUninstall(t *testing.T, flow *UninstallFlow, done func(UninstallView) bool) UninstallView {
	t.Helper()
	deadline := time.Now().Add(2 * time.Second)
	for {
		if view := flow.View(false); done(view) {
			return view
		}
		if time.Now().After(deadline) {
			t.Fatalf("never: %+v", flow.View(false))
		}
		time.Sleep(time.Millisecond)
	}
}

func noAnswer(context.Context) (*status.Snapshot, error) {
	return nil, errors.New("the agent does not answer")
}

// With the VM ticked the window says what its removal deletes, and its button says Erase, unless the VM is
// said to hold nothing: what nobody said is not known, from the moment the window opens.
func TestTheUninstallWindowSaysWhatTheVMsRemovalDeletes(t *testing.T) {
	holds := "Everything on this VM is deleted, data included:\nquatro-anos-app: 5 containers"
	there := status.VM{Looked: true, Exists: true, State: "Running"}
	said := func(holds, message string, reachable bool) *status.Snapshot {
		return &status.Snapshot{SymphonyReachable: reachable, VM: there, HostVM: &status.HostVM{Recreate: &channel.Erasure{Holds: holds, Message: message}}}
	}
	for name, c := range map[string]struct {
		snapshot        *status.Snapshot
		removal         VMRemoval
		warning, action string
	}{
		"it holds something":                    {said("something", holds, true), EraseVM, holds, "Erase"},
		"Symphony said so and is gone":          {said("something", holds, false), EraseVM, holds, "Erase"},
		"nothing on it":                         {said("nothing", "Sandboxes of tickets are deleted.", true), RemoveEmptyVM, "Sandboxes of tickets are deleted.", "Remove"},
		"nothing on it, once":                   {said("nothing", "", false), EraseVM, unknownOnVM, "Erase"},
		"not known":                             {said("unknown", unknownOnVM, true), EraseVM, unknownOnVM, "Erase"},
		"an older Symphony":                     {&status.Snapshot{SymphonyReachable: true, VM: there, HostVM: &status.HostVM{}}, EraseVM, unknownOnVM, "Erase"},
		"another pairing's":                     {&status.Snapshot{SymphonyReachable: true, VM: status.VM{Looked: true, Exists: true, State: status.ForeignVM}}, EraseVM, unknownOnVM, "Erase"},
		"a disk of one":                         {&status.Snapshot{VM: status.VM{Looked: true, LeftDisk: true}}, EraseVM, unknownOnVM, "Erase"},
		"no VM, said by Hyper-V":                {&status.Snapshot{VM: status.VM{Looked: true}}, RemoveNoVM, "", "Remove"},
		"Hyper-V not asked yet, or not telling": {&status.Snapshot{WaitingForPairing: true}, EraseVM, unknownOnVM, "Erase"},
		"an agent that does not answer":         {nil, EraseVM, unknownOnVM, "Erase"},
	} {
		var asked []VMRemoval
		flow := &UninstallFlow{
			Agent: func(ctx context.Context) (*status.Snapshot, error) {
				if c.snapshot == nil {
					return noAnswer(ctx)
				}
				return c.snapshot, nil
			},
			Uninstall: func(_ context.Context, vm VMRemoval, _ func(Event)) error {
				asked = append(asked, vm)
				return errors.New("a file is held")
			},
		}
		if view := flow.View(true); view.Warning != unknownOnVM || view.Action != "Erase" {
			t.Fatalf("%s: before anyone answered: %+v", name, view)
		}
		flow.LookAtHostVM(context.Background())
		if view := flow.View(true); view.Warning != c.warning || view.Action != c.action {
			t.Fatalf("%s: %+v", name, view)
		}
		if view := flow.View(false); view.Warning != "" || view.Action != "Remove" {
			t.Fatalf("%s: not ticked: %+v", name, view)
		}
		flow.Start(context.Background(), true)
		view := waitUninstall(t, flow, func(v UninstallView) bool { return v.Action == "Retry" })
		if len(asked) != 1 || asked[0] != c.removal || view.Warning != "" {
			t.Fatalf("%s: asked %v, %+v", name, asked, view)
		}
		// The warning is there on a retry too.
		if view := flow.View(true); c.removal == EraseVM && (view.Action != "Erase" || view.Warning != c.warning) {
			t.Fatalf("%s: on a retry: %+v", name, view)
		}
	}
}

// The person confirms what the window shows: when the VM holds something else by the time they press, the
// window shows that and waits for them again.
func TestTheUninstallWindowAsksAgainWhenTheVMHoldsSomethingElse(t *testing.T) {
	snapshot := &status.Snapshot{SymphonyReachable: true, VM: status.VM{Looked: true, Exists: true}, HostVM: &status.HostVM{Recreate: &channel.Erasure{Holds: "nothing"}}}
	ran := 0
	flow := &UninstallFlow{
		Agent:     func(context.Context) (*status.Snapshot, error) { return snapshot, nil },
		Uninstall: func(context.Context, VMRemoval, func(Event)) error { ran++; return nil },
	}
	flow.LookAtHostVM(context.Background())
	snapshot = &status.Snapshot{VM: snapshot.VM, HostVM: &status.HostVM{Recreate: &channel.Erasure{Holds: "something", Message: "a site"}}}
	flow.Start(context.Background(), true)
	waitUninstall(t, flow, func(UninstallView) bool {
		view := flow.View(true)
		return view.Action == "Erase" && view.Warning == "a site"
	})
	if ran != 0 {
		t.Fatal("it ran on what the person never saw")
	}
	flow.Start(context.Background(), true)
	waitUninstall(t, flow, func(v UninstallView) bool { return v.Removed })
}

// The elevated uninstall asks Hyper-V itself: a window that showed no VM removes none.
func TestAVMThePersonWasNotShownIsNotRemoved(t *testing.T) {
	for _, c := range []struct {
		vm    VMRemoval
		there bool
		err   error
		want  string
	}{
		{RemoveNoVM, true, nil, "there is a host VM on this machine after all"},
		{RemoveNoVM, false, errors.New("access denied"), "nothing was removed: access denied"},
		{RemoveNoVM, false, nil, ""},
		{EraseVM, true, nil, ""},
		{RemoveEmptyVM, true, nil, ""},
		{KeepVM, true, nil, ""},
	} {
		err := refuseRemoval(c.vm, func() (bool, error) { return c.there, c.err })
		if (err == nil) != (c.want == "") || err != nil && !strings.Contains(err.Error(), c.want) {
			t.Fatalf("%+v: %v", c, err)
		}
	}
	script := FindVMScript("symphony-host", `C:\d\symphony-host.vhdx`)
	if !strings.Contains(script, "$_.Name -eq 'symphony-host'") || !strings.Contains(script, `Test-Path -LiteralPath 'C:\d\symphony-host.vhdx'`) || strings.Contains(script, "Get-VM -Name") {
		t.Fatal(script)
	}
}

// What was said of the VM stays shown while the agent no longer answers; an uninstall that found a VM the window
// had shown as absent leaves the window not knowing.
func TestTheUninstallWindowForgetsNothingItWasToldAndUnlearnsWhatWasWrong(t *testing.T) {
	site := &status.Snapshot{VM: status.VM{Looked: true, Exists: true}, HostVM: &status.HostVM{Recreate: &channel.Erasure{Holds: "something", Message: "a site"}}}
	answers := true
	flow := &UninstallFlow{Agent: func(ctx context.Context) (*status.Snapshot, error) {
		if answers {
			return site, nil
		}
		return noAnswer(ctx)
	}}
	flow.LookAtHostVM(context.Background())
	answers = false
	flow.LookAtHostVM(context.Background())
	if view := flow.View(true); view.Warning != "a site" {
		t.Fatalf("%+v", view)
	}

	flow = &UninstallFlow{
		Agent: func(context.Context) (*status.Snapshot, error) {
			return &status.Snapshot{VM: status.VM{Looked: true}}, nil
		},
		Uninstall: func(context.Context, VMRemoval, func(Event)) error { return errVMFound },
	}
	flow.LookAtHostVM(context.Background())
	flow.Start(context.Background(), true)
	waitUninstall(t, flow, func(v UninstallView) bool { return v.Action == "Retry" })
	if view := flow.View(true); view.Warning != unknownOnVM || view.Action != "Erase" {
		t.Fatalf("%+v", view)
	}
}
