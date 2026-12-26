package vmusage

import (
	"bufio"
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log"
	"reflect"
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

// A host's reading names its items; one that starts or ends within the minute is in the readings it was at work in.
func TestAMinuteHoldsEachWorkItemsUseInTheReadingsItWasIn(t *testing.T) {
	recorder := &Recorder{WorkIDs: func(VM) []string { return []string{"run-1"} }}
	item := func(id, kind string) manifest.WorkItemUse {
		return manifest.WorkItemUse{WorkItem: manifest.WorkItem{ID: id, Kind: kind}, Use: manifest.Use{CPUCores: 1, MemoryMB: 700}}
	}
	run, job := item("run-1", manifest.WorkItemRun), item("rnr_1", manifest.WorkItemGitHubJob)
	for i, items := range [][]manifest.WorkItemUse{{run}, {run, job}, {job}, {}} {
		reading := processes()
		reading.Processes.WorkItems = &items
		recorder.Take(VM{}, reading, nine.Add(time.Duration(5*i)*time.Second))
	}
	recorder.Take(VM{}, processes(), nine.Add(20*time.Second))
	recorder.End(VM{})
	minutes, _ := reported(recorder, nine.Add(time.Minute))
	said, _ := json.Marshal(minutes[0].Processes)
	for want, times := range map[string]int{`"work_items":[]`: 1, `"work_items"`: 4, `{"id":"run-1","kind":"run","cpu_cores":1,"memory_mb":700}`: 2, `{"id":"rnr_1","kind":"github_job",`: 2} {
		if strings.Count(string(said), want) != times {
			t.Errorf("not %d times %s in %s", times, want, said)
		}
	}
	// One read a moment after who is at work was asked is named all the same.
	if fmt.Sprint(minutes[0].WorkIDs) != "[run-1 rnr_1]" {
		t.Fatalf("at work were %v", minutes[0].WorkIDs)
	}
}

// All the work of a VM a Mac made is the one's it was made for; of two GitHub jobs in a job VM nobody can say whose it is.
func TestTheWorkOfAMacsVMIsTheOnesAtWorkInIt(t *testing.T) {
	var atWork []string
	recorder := &Recorder{WorkIDs: func(VM) []string { return atWork }}
	ticketVM := VM{Name: "symphony-ticket-greet-1", Kind: manifest.MacosVMForTicket}
	use := manifest.Use{CPUCores: 1}
	for _, one := range []struct {
		vm     VM
		atWork []string
		want   *[]manifest.WorkItemUse
	}{
		{ticketVM, []string{"run-1"}, &[]manifest.WorkItemUse{{WorkItem: manifest.WorkItem{ID: "run-1", Kind: "run"}, Use: use}}},
		{jobVM, []string{"rnr_1"}, &[]manifest.WorkItemUse{{WorkItem: manifest.WorkItem{ID: "rnr_1", Kind: "github_job"}, Use: use}}},
		{jobVM, []string{}, &[]manifest.WorkItemUse{}},
		{jobVM, []string{"rnr_1", "rnr_2"}, nil},
	} {
		atWork = one.atWork
		recorder.Take(one.vm, processes(), nine)
		recorder.End(one.vm)
		minutes, sent := reported(recorder, nine.Add(time.Minute))
		recorder.Accepted(sent)
		if got := minutes[0].Processes[0].WorkItems; !reflect.DeepEqual(got, one.want) {
			t.Errorf("of %v at work in %s: %+v", one.atWork, one.vm.Name, got)
		}
	}
}

func TestAVMThatStartsAgainWithinAMinuteGoesOnWithThatMinute(t *testing.T) {
	recorder := &Recorder{}
	recorder.Take(jobVM, whole(1), nine.Add(5*time.Second))
	recorder.End(jobVM)
	if minutes, _ := reported(recorder, nine.Add(20*time.Second)); len(minutes) != 0 {
		t.Fatalf("reported %+v of a minute the VM may start again in", minutes)
	}
	recorder.Take(jobVM, whole(2), nine.Add(40*time.Second))
	recorder.End(jobVM)
	minutes, _ := reported(recorder, nine.Add(60*time.Second))
	if len(minutes) != 1 || len(minutes[0].Whole) != 2 || minutes[0].Whole[0].Second != 5 || minutes[0].Whole[1].Second != 40 {
		t.Fatalf("reported %+v", minutes)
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
		problem := `{"problem":"powermetrics ended, and is started again each 1m0s:\n  not permitted"}` + "\n"
		printed := "not JSON\n{}\n" + problem + problem + `{"cores":8,"memory_mb":6144,"whole":{"second":999,"cpu_cores":2}}` + "\n" +
			`{"cores":8,"memory_mb":6144,"processes":{"second":0,"work_items":[{"id":"made up"}],"other_most":[` + strings.TrimSuffix(many, ",") + `]}}` + "\n"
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
	// The minute it was left in is said once it is over.
	minutes, _ := reported(recorder, time.Now().Add(time.Minute))
	last := minutes[len(minutes)-1]
	if minutes[0].VM != "symphony-job-greet" || minutes[0].Kind != "job" || last.Cores != 8 || len(last.Processes) != 1 || last.Processes[0].WorkItems == nil || len(*last.Processes[0].WorkItems) != 0 || len(last.Processes[0].OtherMost) != maxNamed || len(last.Processes[0].OtherMost[0].Name) != maxName {
		t.Fatalf("reported %+v", minutes)
	}
	if whole := minutes[0].Whole; len(whole) != 1 || whole[0].Second > 59 {
		t.Fatalf("the VM said when it was read: %+v", whole)
	}
	if len(commands) != 3 || commands[0] != "tart exec symphony-job-greet read-usage" || strings.Count(logged.String(), "the guest does not answer") != 1 {
		t.Fatalf("started %q, logged %s", commands, logged.String())
	}
	// What the reader in the VM could not read is in the Mac's log, each once, on one line.
	for _, problem := range []string{
		"the reader in symphony-job-greet: powermetrics ended, and is started again each 1m0s: not permitted\n",
		"the reader in symphony-job-greet: it printed a line that is no reading\n",
		"the reader in symphony-job-greet: it printed a reading of nothing\n",
	} {
		if strings.Count(logged.String(), problem) != 1 {
			t.Fatalf("logged %s, not once %q", logged.String(), problem)
		}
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
	// What this machine can't read comes as a problem, among the readings.
	lines := bufio.NewScanner(output)
	var reading Reading
	for lines.Scan() {
		reading = Reading{}
		if err := json.Unmarshal(lines.Bytes(), &reading); err != nil {
			t.Fatalf("printed %s: %v", lines.Bytes(), err)
		}
		if reading.Whole != nil {
			break
		}
	}
	if reading.Cores < 1 || reading.MemoryMB < 1 || reading.Whole == nil || reading.Whole.MemoryMB == nil {
		t.Fatalf("printed %+v: %v", reading, lines.Err())
	}
	// Nobody reads it any more: it ends.
	output.CloseWithError(io.ErrClosedPipe)
	if err := <-ended; !errors.Is(err, io.ErrClosedPipe) {
		t.Fatalf("ended with %v", err)
	}
}

func TestWhatAReaderCouldNotReadIsPrintedAsAProblem(t *testing.T) {
	var out bytes.Buffer
	failures := problems{&printer{encoder: json.NewEncoder(&out), cancel: func() {}}}
	for _, line := range []string{"top ended, and is started again each 1m0s: not found\n", "\n"} {
		if n, err := failures.Write([]byte(line)); err != nil || n != len(line) {
			t.Fatalf("wrote %d, %v", n, err)
		}
	}
	if out.String() != `{"cores":0,"memory_mb":0,"problem":"top ended, and is started again each 1m0s: not found"}`+"\n" {
		t.Fatalf("printed %s", out.String())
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
