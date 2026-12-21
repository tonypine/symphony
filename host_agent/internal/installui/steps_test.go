package installui

import (
	"fmt"
	"strings"
	"testing"

	"github.com/tonypine/symphony/host_agent/internal/channel"
	"github.com/tonypine/symphony/host_agent/internal/hostvm"
	"github.com/tonypine/symphony/host_agent/internal/hyperv"
	"github.com/tonypine/symphony/host_agent/internal/status"
)

// shown is steps as "<id>:<state>[:<detail>]" joined by spaces.
func shown(steps []Step) string {
	parts := make([]string, len(steps))
	for i, step := range steps {
		parts[i] = step.ID + ":" + strings.ToLower(step.State.Word())
		if step.Detail != "" {
			parts[i] += ":" + step.Detail
		}
	}
	return strings.Join(parts, " ")
}

var chosen = channel.Settings{CPUCores: 4, MemoryGB: 8, DiskGB: 100}

func TestTheStepsFollowTheAgentFromInstallToTheHostVMReporting(t *testing.T) {
	cases := []struct {
		name  string
		local Local
		agent *status.Snapshot
		want  string
	}{
		{"nothing yet", Local{}, nil,
			"agent:pending enrolled:pending size:pending image:pending created:pending booting:pending reporting:pending"},
		{"installing", Local{Installing: true, InstallDoing: "Installing qemu-img"}, nil,
			"agent:working:Installing qemu-img enrolled:pending size:pending image:pending created:pending booting:pending reporting:pending"},
		{"install failed", Local{InstallError: "winget could not install qemu-img."}, nil,
			"agent:failed:winget could not install qemu-img. enrolled:pending size:pending image:pending created:pending booting:pending reporting:pending"},
		{"agent waits for the code", Local{}, &status.Snapshot{WaitingForPairing: true},
			"agent:done enrolled:your move:" + WaitingForCode + " size:pending image:pending created:pending booting:pending reporting:pending"},
		{"pairing", Local{Pairing: true}, &status.Snapshot{WaitingForPairing: true},
			"agent:done enrolled:working size:pending image:pending created:pending booting:pending reporting:pending"},
		{"pairing refused", Local{PairError: "This code has expired. Get a new one in Symphony."}, &status.Snapshot{WaitingForPairing: true},
			"agent:done enrolled:failed:This code has expired. Get a new one in Symphony. size:pending image:pending created:pending booting:pending reporting:pending"},
		{"no size yet", Local{}, &status.Snapshot{Settings: &channel.VMSettings{Suggested: chosen}},
			"agent:done enrolled:done size:your move:" + WaitingForSize + " image:pending created:pending booting:pending reporting:pending"},
		// A restarted agent that has not heard Symphony's settings yet asks the person nothing.
		{"settings not heard yet", Local{}, &status.Snapshot{},
			"agent:done enrolled:done size:working:" + SizeAsking + " image:pending created:pending booting:pending reporting:pending"},
		{"size chosen", Local{}, &status.Snapshot{Settings: &channel.VMSettings{Current: &chosen}},
			"agent:done enrolled:done size:done image:working created:pending booting:pending reporting:pending"},
		{"out of date", Local{AgentOutdated: true}, &status.Snapshot{VM: status.VM{Exists: true, State: "Running"}},
			"agent:your move:" + AgentOutOfDate + " enrolled:pending size:pending image:pending created:pending booting:pending reporting:pending"},
		{"updating", Local{Installing: true, Updating: true, InstallDoing: "Downloading the agent"}, &status.Snapshot{},
			"agent:working:" + AgentUpdating + ": Downloading the agent enrolled:pending size:pending image:pending created:pending booting:pending reporting:pending"},
		{"update failed", Local{AgentOutdated: true, InstallError: "The agent did not start."}, &status.Snapshot{},
			"agent:failed:The agent did not start. enrolled:pending size:pending image:pending created:pending booting:pending reporting:pending"},
		{"installed, not answering yet", Local{AgentInstalled: true}, nil,
			"agent:working:" + AgentStarting + " enrolled:pending size:pending image:pending created:pending booting:pending reporting:pending"},
		{"installed, not answering", Local{AgentInstalled: true, AgentSilent: true}, nil,
			"agent:failed:" + AgentNotAnswering + " enrolled:pending size:pending image:pending created:pending booting:pending reporting:pending"},
		{"installed, silent past the bound", Local{AgentInstalled: true, AgentSilent: true, AgentStuck: true}, nil,
			"agent:failed:" + AgentNotRunning + " enrolled:pending size:pending image:pending created:pending booting:pending reporting:pending"},
		{"stopped answering", Local{AgentInstalled: true, AgentSilent: true}, &status.Snapshot{Settings: &channel.VMSettings{Current: &chosen}, VM: status.VM{Exists: true, State: "Running"}},
			"agent:failed:" + AgentNotAnswering + " enrolled:done size:done image:done created:done booting:working reporting:pending"},
		{"a VM made for another pairing", Local{}, &status.Snapshot{Settings: &channel.VMSettings{Current: &chosen}, VM: status.VM{Exists: true, State: status.ForeignVM}},
			"agent:done enrolled:done size:done image:working created:pending booting:pending reporting:pending"},
		{"enrolling the VM", Local{}, &status.Snapshot{Settings: &channel.VMSettings{Current: &chosen}, VMStage: &status.VMStage{Name: hyperv.StagePrepare}},
			"agent:done enrolled:done size:done image:working created:pending booting:pending reporting:pending"},
		{"downloading", Local{}, &status.Snapshot{Settings: &channel.VMSettings{Current: &chosen}, VMStage: &status.VMStage{Name: hyperv.StageImage, Done: 300, Total: 700}},
			"agent:done enrolled:done size:done image:working:42% created:pending booting:pending reporting:pending"},
		{"downloading, size unknown", Local{}, &status.Snapshot{Settings: &channel.VMSettings{Current: &chosen}, VMStage: &status.VMStage{Name: hyperv.StageImage, Done: 300}},
			"agent:done enrolled:done size:done image:working created:pending booting:pending reporting:pending"},
		{"creating", Local{}, &status.Snapshot{Settings: &channel.VMSettings{Current: &chosen}, VMStage: &status.VMStage{Name: hyperv.StageCreate}},
			"agent:done enrolled:done size:done image:done created:working booting:pending reporting:pending"},
		{"booting", Local{}, &status.Snapshot{Settings: &channel.VMSettings{Current: &chosen}, VM: status.VM{Exists: true, State: "Running"}},
			"agent:done enrolled:done size:done image:done created:done booting:working reporting:pending"},
		{"off", Local{}, &status.Snapshot{Settings: &channel.VMSettings{Current: &chosen}, VM: status.VM{Exists: true, State: "Off"}},
			"agent:done enrolled:done size:done image:done created:done booting:working:VM Off reporting:pending"},
		{"guest answers", Local{}, &status.Snapshot{Settings: &channel.VMSettings{Current: &chosen}, VM: status.VM{Exists: true, State: "Running", GuestReachable: true}, HostVM: &status.HostVM{}},
			"agent:done enrolled:done size:done image:done created:done booting:done reporting:working"},
		// A report of the VM a recreate replaced, or of one before the agent started, is not this VM's.
		{"an earlier report", Local{}, &status.Snapshot{Settings: &channel.VMSettings{Current: &chosen}, VM: status.VM{Exists: true, State: "Running"}, HostVM: &status.HostVM{LastReportedAt: "2026-12-08T10:00:00Z"}},
			"agent:done enrolled:done size:done image:done created:done booting:working reporting:pending"},
		{"host reports", Local{}, &status.Snapshot{Settings: &channel.VMSettings{Current: &chosen}, VM: status.VM{Exists: true, State: "Running", GuestReachable: true}, HostVM: &status.HostVM{LastReportedAt: "2026-12-08T10:00:00Z"}, HostVMReported: true},
			"agent:done enrolled:done size:done image:done created:done booting:done reporting:done"},
		{"reported, then turned off", Local{}, &status.Snapshot{Settings: &channel.VMSettings{Current: &chosen}, VM: status.VM{Exists: true, State: "Off"}, HostVMReported: true},
			"agent:done enrolled:done size:done image:done created:done booting:working:VM Off reporting:pending"},
		{"reported, now restarting", Local{}, &status.Snapshot{Settings: &channel.VMSettings{Current: &chosen}, VM: status.VM{Exists: true, State: "Running"}, HostVM: &status.HostVM{Status: "Restarting host"}, HostVMReported: true},
			"agent:done enrolled:done size:done image:done created:done booting:done reporting:working:Restarting host"},
		{"the image failed", Local{}, &status.Snapshot{Settings: &channel.VMSettings{Current: &chosen}, VMError: "the cloud image: offline"},
			"agent:done enrolled:done size:done image:failed:the cloud image: offline created:pending booting:pending reporting:pending"},
		{"setting up", Local{}, &status.Snapshot{Settings: &channel.VMSettings{Current: &chosen}, VMStage: &status.VMStage{Name: hostvm.StageSetUp}},
			"agent:done enrolled:done size:done image:done created:working:Installing its programs: up to an hour, the first time only booting:pending reporting:pending"},
		{"creating failed", Local{}, &status.Snapshot{Settings: &channel.VMSettings{Current: &chosen}, VMStage: &status.VMStage{Name: hyperv.StageCreate}, VMError: "qemu-img could not convert the cloud image"},
			"agent:done enrolled:done size:done image:done created:failed:qemu-img could not convert the cloud image booting:pending reporting:pending"},
		// An existing VM answers for the settings, whatever Symphony has said of them yet.
		{"a VM from before", Local{}, &status.Snapshot{VM: status.VM{Exists: true, State: "Running"}},
			"agent:done enrolled:done size:done image:done created:done booting:working reporting:pending"},
	}
	for _, c := range cases {
		steps := Steps(c.local, c.agent)
		if got := shown(steps); got != c.want {
			t.Fatalf("%s:\n got %s\nwant %s", c.name, got, c.want)
		}
		if Joined(steps) != (c.name == "host reports") {
			t.Fatalf("%s: joined %v", c.name, Joined(steps))
		}
	}
	if Joined(nil) {
		t.Fatal("no steps is not joined")
	}
}

func TestEveryStateHasItsWord(t *testing.T) {
	for state, word := range map[State]string{Pending: "Pending", Waiting: "Your move", Running: "Working", Done: "Done", Failed: "Failed"} {
		if state.Word() != word {
			t.Fatal(fmt.Sprint(state, state.Word()))
		}
	}
}
