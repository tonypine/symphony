package vmusage

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/tonypine/symphony/host_agent/internal/machine"
	"github.com/tonypine/symphony/host_agent/internal/manifest"
)

var jobVM = VM{Name: "symphony-job-greet", Kind: manifest.MacosVMForJobs}

var nine = time.Date(2026, 12, 24, 9, 0, 0, 0, time.UTC)

func whole(cores float64) Reading {
	return Reading{Cores: 4, MemoryMB: 8192, Whole: &manifest.WholeReading{CPUCores: &cores}}
}

func processes() Reading {
	return Reading{Cores: 4, MemoryMB: 8192, Processes: &manifest.ProcessReading{Work: manifest.Use{CPUCores: 1}}}
}

func reported(recorder *Recorder, now time.Time) ([]manifest.UsageMinute, Sent) {
	var report manifest.Report
	sent := recorder.Report(&report, now)
	return report.UsageMinutes, sent
}

func TestAMinuteIsReportedOnceItIsOverUntilSymphonyTookIt(t *testing.T) {
	at := map[string][]string{"": {"run-1"}}
	recorder := &Recorder{WorkIDs: func(vm VM) []string { return at[vm.Name] }}
	recorder.Take(VM{}, whole(1), nine.Add(2*time.Second))
	at[""] = []string{"run-1", "run-2"}
	recorder.Take(VM{}, processes(), nine.Add(5*time.Second))
	if minutes, _ := reported(recorder, nine.Add(30*time.Second)); len(minutes) != 0 {
		t.Fatalf("reported %+v before it is over", minutes)
	}
	recorder.Take(VM{}, whole(2), nine.Add(61*time.Second))
	minutes, sent := reported(recorder, nine.Add(70*time.Second))
	if len(minutes) != 1 || minutes[0].Minute != "2026-12-24T09:00:00Z" || minutes[0].SecondsAgo != 70 || fmt.Sprint(minutes[0].WorkIDs) != "[run-1 run-2]" ||
		minutes[0].Cores != 4 || minutes[0].Whole[0].Second != 2 || minutes[0].Processes[0].Second != 5 {
		t.Fatalf("reported %+v", minutes)
	}
	// Not taken, it is said again, with one more that came.
	recorder.Take(VM{}, whole(3), nine.Add(121*time.Second))
	again, _ := reported(recorder, nine.Add(130*time.Second))
	if len(again) != 2 || again[0].SecondsAgo != 130 {
		t.Fatalf("reported %+v", again)
	}
	recorder.Accepted(sent)
	if left, _ := reported(recorder, nine.Add(130*time.Second)); len(left) != 1 || left[0].Minute != "2026-12-24T09:01:00Z" {
		t.Fatalf("reported %+v", left)
	}
}

func TestAnOutageKeepsTheLastMinutesOfEachVMAndReportsAFewAtATime(t *testing.T) {
	recorder := &Recorder{}
	recorder.Take(jobVM, whole(1), nine)
	recorder.End(jobVM)
	recorder.End(jobVM)
	for i := range maxMinutes + 11 {
		recorder.Take(VM{}, whole(1), nine.Add(time.Duration(i)*time.Minute))
	}
	seen := 0
	for {
		minutes, sent := reported(recorder, nine.Add(24*time.Hour))
		if len(minutes) == 0 {
			break
		}
		if len(minutes) > maxReported {
			t.Fatalf("a report holds %d minutes", len(minutes))
		}
		if seen == 0 && (minutes[0].VM != "symphony-job-greet" || minutes[1].Minute != "2026-12-24T09:10:00Z") {
			t.Fatalf("the oldest are %+v", minutes[:2])
		}
		seen += len(minutes)
		recorder.Accepted(sent)
	}
	if seen != maxMinutes+1 {
		t.Fatalf("kept %d minutes", seen)
	}
}

func TestDiagnosticsAreReportedUntilSymphonyTookThem(t *testing.T) {
	recorder := &Recorder{}
	printed := `[{"name":"mds_2026-12-24-090000_job.diag","text":"CPU limit"},{"name":"../../etc/passwd","text":"x"},{"name":"a.txt","text":"x"}]`
	if err := recorder.KeepDiagnostics("symphony-job-greet", printed); err != nil {
		t.Fatal(err)
	}
	if err := recorder.KeepDiagnostics("symphony-job-greet", "no JSON"); err == nil {
		t.Fatal("what does not read is no error")
	}
	var report manifest.Report
	sent := recorder.Report(&report, nine)
	if want := []manifest.VMDiagnostic{{VM: "symphony-job-greet", Name: "mds_2026-12-24-090000_job.diag", Text: "CPU limit"}}; fmt.Sprint(report.VMDiagnostics) != fmt.Sprint(want) {
		t.Fatalf("reported %+v", report.VMDiagnostics)
	}
	recorder.Accepted(sent)
	report = manifest.Report{}
	if recorder.Report(&report, nine); len(report.VMDiagnostics) != 0 {
		t.Fatalf("reported %+v again", report.VMDiagnostics)
	}
}

func TestAVMIsReadByOneReaderUntilItIsLeft(t *testing.T) {
	var logged syncBuffer
	recorder := &Recorder{}
	follower := NewFollower(recorder, log.New(&logged, "", 0))
	follower.StartAgainAfter = time.Millisecond
	var mu sync.Mutex
	var commands []string
	follower.Stream = func(ctx context.Context, read func(io.Reader) error, program string, arguments ...string) error {
		mu.Lock()
		commands = append(commands, program+" "+strings.Join(arguments, " "))
		started := len(commands)
		mu.Unlock()
		if started < 3 {
			return errors.New("the guest does not answer")
		}
		long := strings.Repeat("n", 200)
		many := strings.Repeat(`{"name":"`+long+`","cpu_cores":1,"memory_mb":1},`, 30)
		printed := "not JSON\n{}\n" + `{"cores":8,"memory_mb":6144,"whole":{"second":999,"cpu_cores":2}}` + "\n" +
			`{"cores":8,"memory_mb":6144,"processes":{"second":0,"other_most":[` + strings.TrimSuffix(many, ",") + `]}}` + "\n"
		_ = read(strings.NewReader(printed))
		<-ctx.Done()
		return ctx.Err()
	}
	follower.Follow(jobVM, "tart", "exec", "symphony-job-greet", ReadCommand)
	follower.Follow(jobVM, "tart", "exec", "symphony-job-greet", ReadCommand)
	waitFor(t, func() bool {
		recorder.mu.Lock()
		defer recorder.mu.Unlock()
		open := recorder.open[jobVM]
		return open != nil && len(open.said.Processes) > 0 || len(recorder.over) > 0
	})
	follower.Leave(jobVM)
	follower.Leave(jobVM)
	minutes, _ := reported(recorder, time.Now())
	last := minutes[len(minutes)-1]
	if minutes[0].VM != "symphony-job-greet" || minutes[0].Kind != "job" || last.Cores != 8 || len(last.Processes) != 1 || len(last.Processes[0].OtherMost) != maxNamed || len(last.Processes[0].OtherMost[0].Name) != maxName {
		t.Fatalf("reported %+v", minutes)
	}
	if whole := minutes[0].Whole; len(whole) != 1 || whole[0].Second > 59 {
		t.Fatalf("the VM said when it was read: %+v", whole)
	}
	if len(commands) != 3 || commands[0] != "tart exec symphony-job-greet read-usage" || strings.Count(logged.String(), "the guest does not answer") != 1 {
		t.Fatalf("started %q, logged %s", commands, logged.String())
	}
}

func TestAProgramIsStoppedWithItsReadingAndSaysWhyItEnded(t *testing.T) {
	err := Run(context.Background(), func(output io.Reader) error {
		_, _ = output.Read(make([]byte, 1))
		return errors.New("a line is too long")
	}, "/bin/sh", "-c", "echo no display >&2; echo a; exec sleep 60")
	if err == nil || !strings.Contains(err.Error(), "a line is too long") || !strings.Contains(err.Error(), "it said: no display") {
		t.Fatalf("ended with %v", err)
	}
	if err := Run(context.Background(), func(io.Reader) error { return nil }, "/no/such/program"); err == nil {
		t.Fatal("a program that is not there ran")
	}
}

func TestAWholeReadingSaysOnlyWhatWasRead(t *testing.T) {
	before := machine.Counters{CPU: machine.CPUTimes{Idle: 100, Total: 200}, CPUKnown: true, SwappedOutBytes: 1 << 20, SwapKnown: true}
	now := machine.Counters{
		CPU: machine.CPUTimes{Idle: 125, Total: 300}, CPUKnown: true, MemoryBytes: 8 << 30, MemoryUsedBytes: 3 << 30, MemoryKnown: true,
		SwapUsedBytes: 5 << 20, SwappedOutBytes: 3 << 20, SwapKnown: true, DiskFreeBytes: 40 << 30, DiskKnown: true,
	}
	said, _ := json.Marshal(wholeReading(4, before, now))
	if string(said) != `{"second":0,"cpu_cores":3,"memory_mb":3072,"swap_mb":5,"swapped_out_mb":2,"disk_free_gb":40}` {
		t.Fatalf("said %s", said)
	}
	if said, _ := json.Marshal(wholeReading(4, before, machine.Counters{})); string(said) != `{"second":0}` {
		t.Fatalf("said %s", said)
	}
}

// The reader itself, on the machine the tests run on: what it prints is what a Follower takes.
func TestTheReadersLinesAreReadings(t *testing.T) {
	ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
	defer cancel()
	output, printed := io.Pipe()
	ended := make(chan error, 1)
	go func() { ended <- Print(ctx, printed, log.New(io.Discard, "", 0)) }()
	line := make([]byte, 4096)
	n, err := output.Read(line)
	if err != nil {
		t.Fatal(err)
	}
	var reading Reading
	if err := json.Unmarshal(line[:n], &reading); err != nil || reading.Cores < 1 || reading.MemoryMB < 1 || reading.Whole == nil || reading.Whole.MemoryMB == nil {
		t.Fatalf("printed %s: %v", line[:n], err)
	}
	// Nobody reads it any more: it ends.
	output.CloseWithError(io.ErrClosedPipe)
	if err := <-ended; !errors.Is(err, io.ErrClosedPipe) {
		t.Fatalf("ended with %v", err)
	}
}

type syncBuffer struct {
	mu   sync.Mutex
	text bytes.Buffer
}

func (b *syncBuffer) Write(data []byte) (int, error) {
	b.mu.Lock()
	defer b.mu.Unlock()
	return b.text.Write(data)
}

func (b *syncBuffer) String() string {
	b.mu.Lock()
	defer b.mu.Unlock()
	return b.text.String()
}

func waitFor(t *testing.T, is func() bool) {
	t.Helper()
	for range 5000 {
		if is() {
			return
		}
		time.Sleep(time.Millisecond)
	}
	t.Fatal("it never came")
}
