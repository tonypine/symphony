package installui

import (
	"context"
	"errors"
	"path/filepath"
	"reflect"
	"strings"
	"testing"
	"time"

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
	var asked []bool
	flow := &UninstallFlow{Uninstall: func(_ context.Context, withVM bool, report func(Event)) error {
		asked = append(asked, withVM)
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
	if !reflect.DeepEqual(asked, []bool{true, false}) {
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

// With the VM ticked the window names what its removal erases, and its button says so; what no one can
// say is named as not known.
func TestTheUninstallWindowNamesWhatTheVMsRemovalErases(t *testing.T) {
	holds := "symphony-host holds quatro-anos-app (5 containers). A recreate erases all of it, data included."
	for _, c := range []struct {
		snapshot        *status.Snapshot
		warning, action string
	}{
		{&status.Snapshot{VM: status.VM{Exists: true}, HostVM: &status.HostVM{RecreateErases: holds}}, holds, "Erase"},
		{&status.Snapshot{VM: status.VM{Exists: true}, HostVM: &status.HostVM{}}, "", "Remove"},
		{&status.Snapshot{}, "", "Remove"},
		{&status.Snapshot{VM: status.VM{Exists: true}}, unknownOnVM, "Erase"},
		{nil, unknownOnVM, "Erase"},
	} {
		flow := &UninstallFlow{Agent: func(context.Context) (*status.Snapshot, error) {
			if c.snapshot == nil {
				return nil, errors.New("the agent does not answer")
			}
			return c.snapshot, nil
		}}
		flow.LookAtHostVM(context.Background())
		if view := flow.View(true); view.Warning != c.warning || view.Action != c.action {
			t.Fatalf("%+v: %+v", c.snapshot, view)
		}
		if view := flow.View(false); view.Warning != "" || view.Action != "Remove" {
			t.Fatalf("not ticked: %+v", view)
		}
	}
}
