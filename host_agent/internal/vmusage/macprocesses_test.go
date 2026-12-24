package vmusage

import (
	"errors"
	"math"
	"strings"
	"testing"
	"time"

	"github.com/tonypine/symphony/host_agent/internal/manifest"
)

// Two samples as macOS's top prints them, the first's CPU use not known yet.
const topPrinted = `Processes: 5 total, 2 running, 3 sleeping, 40 threads
2026/12/24 09:00:00
Load Avg: 1.00, 1.00, 1.00
CPU usage: 9.9% user, 9.9% sys, 80.2% idle

PID    PPID  USER             %CPU MEM    COMMAND
300    1     root             0.0  51M    mds_stores
200    1     symphony-desktop 0.0  12M    job-starter
201    200   symphony-desktop 0.0  1G     swift-frontend
100    1     root             0.0  1024K  symphony-agent
1      0     root             0.0  20M    launchd
Processes: 5 total, 2 running, 3 sleeping, 40 threads
2026/12/24 09:00:05

PID    PPID  USER             %CPU MEM    COMMAND
300    1     root             120.0 51M+  mds_stores
200    1     symphony-desktop 0.0  12M    job-starter
201    200   symphony-desktop 200.0 1G-   swift frontend
100*   1     root             1.0  1024K  symphony-agent
1      0     root             0.0  20M    launchd
`

func topSample(t *testing.T) []process {
	t.Helper()
	var samples [][]process
	if err := readTop(strings.NewReader(topPrinted), func(sample []process) { samples = append(samples, sample) }); err != nil {
		t.Fatal(err)
	}
	if len(samples) != 1 || len(samples[0]) != 5 {
		t.Fatalf("samples %+v", samples)
	}
	return samples[0]
}

func TestTopsSecondSampleIsTheFirstRead(t *testing.T) {
	sample := topSample(t)
	if got, want := sample[2], (process{pid: 201, parent: 200, user: "symphony-desktop", program: "swift frontend", cpuCores: 2, memoryMB: 1024}); got != want {
		t.Fatalf("read %+v", got)
	}
	if sample[3].pid != 100 || sample[3].memoryMB != 1 || sample[3].cpuCores != 0.01 {
		t.Fatalf("read %+v", sample[3])
	}
	for _, row := range []string{"", "PID PPID USER %CPU MEM COMMAND", "1 0 root 0.0 N/A launchd", "1 0 root 0.0 - launchd"} {
		if one, ok := parseTopRow(strings.Fields(row)); ok {
			t.Errorf("%q is read as %+v", row, one)
		}
	}
}

// A sample as powermetrics prints it: the job's coalition with a task that ended, Spotlight's, and one top never saw.
const powermetricsPrinted = `<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
<key>is_delta</key><true/>
<key>elapsed_ns</key><integer>5000000000</integer>
<key>timestamp</key><date>2026-12-24T12:00:05Z</date>
<key>coalitions</key><array>
<dict><key>id</key><integer>7</integer><key>name</key><string>com.symphony.job.rnr_1</string><key>cputime_ns</key><integer>15000000000</integer>
<key>tasks</key><array>
<dict><key>pid</key><integer>201</integer><key>name</key><string>swift &amp; more</string><key>cputime_ns</key><integer>10000000000</integer></dict>
<dict><key>pid</key><integer>-1</integer><key>name</key><string>DEAD_TASKS_COALITION</string><key>cputime_ns</key><integer>5000000000</integer></dict>
</array></dict>
<dict><key>id</key><integer>8</integer><key>name</key><string>com.apple.metadata.mds</string><key>cputime_ns</key><integer>7500000000</integer>
<key>tasks</key><array><dict><key>pid</key><integer>300</integer><key>name</key><string>mds_stores</string><key>cputime_ns</key><integer>6500000000</integer></dict></array></dict>
<dict><key>id</key><integer>9</integer><key>name</key><string>com.apple.brief</string><key>cputime_ns</key><integer>0</integer><key>tasks</key><array/></dict>
</array>
</dict>
</plist>
`

func coalitionsRead(t *testing.T, printed string) [][]coalition {
	t.Helper()
	samples, _ := coalitionsAndUnread(t, printed)
	return samples
}

func coalitionsAndUnread(t *testing.T, printed string) ([][]coalition, []error) {
	t.Helper()
	var samples [][]coalition
	var unread []error
	err := readPowermetrics(strings.NewReader(printed), func(sample []coalition) { samples = append(samples, sample) }, func(err error) { unread = append(unread, err) })
	if err != nil {
		t.Fatal(err)
	}
	return samples, unread
}

func TestPowermetricsSamplesAreReadOneByOne(t *testing.T) {
	samples, unread := coalitionsAndUnread(t, powermetricsPrinted+"\x00"+powermetricsPrinted+"\x00<plist><dict></dict></plist>\x00<plist><dict><key>cut")
	if len(samples) != 2 || len(samples[1]) != 3 {
		t.Fatalf("samples %+v", samples)
	}
	// The one that says no coalition is told, for the log; the one that is cut is no sample yet.
	if len(unread) != 1 {
		t.Fatalf("unread %v", unread)
	}
	if job := samples[1][0]; job.name != "com.symphony.job.rnr_1" || job.cores != 3 || len(job.byPID) != 1 || job.byPID[201] != 2 {
		t.Fatalf("the job used %+v", job)
	}
}

func TestAPropertyListThatDoesNotReadIsAnError(t *testing.T) {
	for _, plist := range []string{"", "<plist>", "<plist><dict><key>a</key><integer>many</integer></dict></plist>", "<plist><array><dict><key>a</key>", "<plist><string>cut"} {
		if read, err := parsePropertyList([]byte(plist)); err == nil {
			t.Errorf("%q reads as %v", plist, read)
		}
	}
}

func noPath(int) (string, error) { return "", errors.New("the process ended") }

func TestWithoutRootTopSaysWhatEachUsed(t *testing.T) {
	macs := macProcesses{agent: 100, pathOf: noPath}
	reading := macs.reading(topSample(t), time.Now())
	if reading.Work != (manifest.Use{CPUCores: 2, MemoryMB: 1036}) || reading.Serving != (manifest.Use{CPUCores: 0.01, MemoryMB: 1}) || reading.Other != (manifest.Use{CPUCores: 1.2, MemoryMB: 71}) {
		t.Fatalf("reading %+v", reading)
	}
	if reading.OtherMost[0].Name != "mds_stores" {
		t.Fatalf("most %+v", reading.OtherMost)
	}
}

// powermetrics' figures take the place of top's, with what the ended processes of each launchd job used.
func TestWithRootTheEndedProcessesOfAJobAreItsOwn(t *testing.T) {
	now := time.Now()
	macs := macProcesses{agent: 100, pathOf: noPath}
	macs.keepCoalitions(coalitionsRead(t, powermetricsPrinted)[0], now)
	reading := macs.reading(topSample(t), now)
	if reading.Work != (manifest.Use{CPUCores: 3, MemoryMB: 1036}) || math.Abs(reading.Other.CPUCores-1.5) > 0.001 {
		t.Fatalf("reading %+v", reading)
	}
	if first := reading.OtherMost[0]; first.Name != "mds_stores" || first.CPUCores != 1.3 || reading.OtherMost[1].Name != "com.apple.metadata.mds" {
		t.Fatalf("most %+v", reading.OtherMost)
	}
	// Figures that came to an end are not said again.
	if late := macs.reading(topSample(t), now.Add(time.Minute)); late.Work.CPUCores != 2 {
		t.Fatalf("reading %+v", late)
	}
}

// What the system says of processes that came and went within the sample, with no group left, is nobody's: it is no
// work the reader can name, and no reason to say something else is busy.
func TestWhatEndedWithItsWholeGroupIsNobodys(t *testing.T) {
	now := time.Now()
	macs := macProcesses{agent: 100, pathOf: noPath}
	read := coalitionsRead(t, powermetricsPrinted)[0]
	macs.keepCoalitions(append(read, coalition{name: "DEAD_TASKS_COALITION", cores: 3.1, byPID: map[int]float64{}}), now)
	reading := macs.reading(topSample(t), now)
	if reading.Work.CPUCores != 3 || math.Abs(reading.Other.CPUCores-1.5) > 0.001 {
		t.Fatalf("reading %+v", reading)
	}
	for _, named := range reading.OtherMost {
		if named.Name == "DEAD_TASKS_COALITION" {
			t.Fatalf("most %+v", reading.OtherMost)
		}
	}
}

// A process's path is asked once, and again when another took its pid.
func TestAProcessIsNamedByItsPath(t *testing.T) {
	asked := 0
	macs := macProcesses{agent: 1, pathOf: func(int) (string, error) { asked++; return "/usr/libexec/keyboardservicesd", nil }}
	sample := []process{{pid: 9, parent: 1, user: "tony", program: "keyboardservices", cpuCores: 1}}
	for range 2 {
		if reading := macs.reading(sample, time.Now()); reading.OtherMost[0].Name != "keyboardservicesd" {
			t.Fatalf("most %+v", reading.OtherMost)
		}
	}
	sample[0].program = "another"
	macs.reading(sample, time.Now())
	if asked != 2 {
		t.Fatalf("asked %d times", asked)
	}
}
