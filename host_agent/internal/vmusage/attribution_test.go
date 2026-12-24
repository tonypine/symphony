package vmusage

import (
	"fmt"
	"testing"

	"github.com/tonypine/symphony/host_agent/internal/manifest"
)

func TestWhoseUseAProcessIs(t *testing.T) {
	const agent = 500
	processes := []struct {
		process
		job   string
		whose owner
	}{
		// In a job VM: the runner's launchd job, what it started, and an app under test, which launchd starts.
		{process{pid: 10, parent: 1, user: "symphony-desktop", program: "/opt/symphony/job-starter"}, "", work},
		{process{pid: 11, parent: 10, user: "symphony-desktop", program: "/Applications/Xcode.app/Contents/Developer/usr/bin/xcodebuild"}, "", work},
		{process{pid: 12, parent: 1, user: "symphony-desktop", program: "/usr/bin/swift"}, "com.symphony.job.rnr_1", work},
		{process{pid: 13, parent: 1, user: "symphony-desktop", program: "/Users/symphony-desktop/build/App.app/Contents/MacOS/App"}, "", work},
		// What macOS starts for it.
		{process{pid: 20, parent: 1, user: "root", program: "/usr/libexec/testmanagerd"}, "", serving},
		{process{pid: 21, parent: 1, user: "_windowserver", program: "WindowServer"}, "", serving},
		{process{pid: 22, parent: 1, user: "symphony-desktop", program: "/Applications/Xcode_27.app/Contents/SharedFrameworks/XCBuild"}, "", serving},
		// A macOS host VM's sandbox, whoever started it.
		{process{pid: 30, parent: 1, user: "symphony-run-greet-1", program: "/bin/zsh"}, "", work},
		// The agent, what it starts as itself or as root, and what it starts as another user.
		{process{pid: agent, parent: 1, user: "root", program: "agent.test"}, "", serving},
		{process{pid: 41, parent: agent, user: "root", program: "/usr/bin/top"}, "", serving},
		{process{pid: 42, parent: agent, user: "someone", program: "/bin/zsh"}, "", work},
		// The VMs on the Mac that runs them, and Symphony's own app.
		{process{pid: 50, parent: 1, user: "tony", program: virtualMachine + "XPCServices/com.apple.Virtualization.VirtualMachine.xpc/com.apple.Virtualization.VirtualMachine"}, "", work},
		{process{pid: 51, parent: 1, user: "tony", program: "/Users/tony/Applications/Symphony.app/Contents/MacOS/SymphonyBar"}, "", serving},
		// Everything else, a name nobody foresaw among it.
		{process{pid: 60, parent: 1, user: "root", program: "/System/Library/Frameworks/CoreServices.framework/mds_stores"}, "", other},
		{process{pid: 61, parent: 60, user: "root", program: "new thing"}, "", other},
		// A parent that is its own ancestor ends the look.
		{process{pid: 70, parent: 71, user: "root", program: "loop"}, "", other},
		{process{pid: 71, parent: 70, user: "root", program: "loop"}, "", other},
	}
	whose := attribution{byPID: map[int]process{1: {pid: 1, user: "root", program: "/sbin/launchd"}}, jobs: map[int]string{}, agent: agent}
	for _, one := range processes {
		whose.byPID[one.pid], whose.jobs[one.pid] = one.process, one.job
	}
	for _, one := range processes {
		if got := whose.of(one.process); got != one.whose {
			t.Errorf("%s (%d) is %d, not %d", one.program, one.pid, got, one.whose)
		}
	}
}

func TestTheOthersThatUseMostAreNamed(t *testing.T) {
	var used tally
	for i := range 8 {
		used.add(other, fmt.Sprintf("busy-%d", i), float64(i)/10, 1)
		used.add(other, fmt.Sprintf("large-%d", i), 0, float64(100+i))
	}
	// Two processes of one name are one line.
	used.add(other, "busy-7", 1, 1)
	used.add(work, "xcodebuild", 3, 2000)
	reading := used.reading()
	names := []string{}
	for _, one := range reading.OtherMost {
		names = append(names, one.Name)
	}
	if got := fmt.Sprint(names); got != "[busy-7 busy-6 busy-5 busy-4 busy-3 large-7 large-6 large-5 large-4 large-3]" {
		t.Fatalf("named %s", got)
	}
	if first := reading.OtherMost[0]; first.Use != (manifest.Use{CPUCores: 1.7, MemoryMB: 2}) {
		t.Fatalf("busy-7 used %+v", first)
	}
	if reading.Work != (manifest.Use{CPUCores: 3, MemoryMB: 2000}) || reading.Other.CPUCores != 3.8 {
		t.Fatalf("reading %+v", reading)
	}
}
