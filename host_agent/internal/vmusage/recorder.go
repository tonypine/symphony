package vmusage

import (
	"context"
	"slices"
	"sync"
	"time"

	"github.com/tonypine/symphony/host_agent/internal/manifest"
)

const (
	// maxMinutes is how many minutes of each VM are kept while Symphony takes none: the oldest go first.
	maxMinutes = 120
	// maxReported is how many minutes one report carries, so that the reports after an outage stay small.
	maxReported = 20
	// maxWhole and maxProcesses bound a minute, whatever a VM prints: the readings that fit in one, and some that came late.
	maxWhole, maxProcesses = 75, 15
	// maxDiagnostics is how many diagnostics are kept until a report took them.
	maxDiagnostics = 40
)

// VM is a VM a Mac made, as its report names it (manifest.MacosVM); the zero VM is the agent's own machine.
type VM struct {
	Name string
	Kind string
}

// Recorder keeps the readings of the agent's own machine, and of each VM it follows, by minute until a report took them. A
// minute is reported once it is over, whole, so that one sent twice is the same.
type Recorder struct {
	// WorkIDs are the runs and the GitHub runners at work now in vm.
	WorkIDs func(vm VM) []string
	// Clock is the time a report is made at, by which a minute is over; nil is the machine's.
	Clock func() time.Time

	mu          sync.Mutex
	open        map[VM]*minute
	over        []*minute
	diagnostics []manifest.VMDiagnostic
}

type minute struct {
	start time.Time
	said  manifest.UsageMinute
}

func (m *minute) addWorkID(id string) {
	if !slices.Contains(m.said.WorkIDs, id) {
		m.said.WorkIDs = append(m.said.WorkIDs, id)
	}
}

// Now is the time by the recorder's clock.
func (r *Recorder) Now() time.Time {
	if r.Clock != nil {
		return r.Clock()
	}
	return time.Now()
}

// Run records the readings of the agent's own machine until ctx ends.
func (r *Recorder) Run(ctx context.Context, reader Reader) {
	reader.Run(ctx, func(reading Reading) { r.Take(VM{}, reading, time.Now()) })
}

// Take keeps a reading of vm made at now.
func (r *Recorder) Take(vm VM, reading Reading, now time.Time) {
	var workIDs []string
	if r.WorkIDs != nil && r.asksWork(vm, reading, now) {
		workIDs = r.WorkIDs(vm)
	}
	r.mu.Lock()
	defer r.mu.Unlock()
	running := r.minuteAt(vm, now)
	running.said.Cores, running.said.MemoryMB = reading.Cores, reading.MemoryMB
	for _, id := range workIDs {
		running.addWorkID(id)
	}
	second := int(now.Sub(running.start).Seconds())
	if reading.Whole != nil && len(running.said.Whole) < maxWhole {
		whole := *reading.Whole
		whole.Second = second
		running.said.Whole = append(running.said.Whole, whole)
	}
	if reading.Processes != nil && len(running.said.Processes) < maxProcesses {
		processes := *reading.Processes
		processes.Second = second
		if vm.Name != "" {
			processes.WorkItems = onlyItem(vm, workIDs, processes.Work)
		}
		if processes.WorkItems != nil {
			for _, item := range *processes.WorkItems {
				running.addWorkID(item.ID)
			}
		}
		running.said.Processes = append(running.said.Processes, processes)
	}
}

// onlyItem are the work items of a reading of vm, a VM a Mac made, which is made for one kind of work: all of used is the one
// run's or GitHub job's at work in it, and of several nobody can say whose it is (nil).
func onlyItem(vm VM, workIDs []string, used manifest.Use) *[]manifest.WorkItemUse {
	if len(workIDs) > 1 {
		return nil
	}
	kind := manifest.WorkItemRun
	if vm.Kind == manifest.MacosVMForJobs {
		kind = manifest.WorkItemGitHubJob
	}
	items := []manifest.WorkItemUse{}
	for _, id := range workIDs {
		items = append(items, manifest.WorkItemUse{WorkItem: manifest.WorkItem{ID: id, Kind: kind}, Use: used})
	}
	return &items
}

// asksWork is whether who is at work is asked with this reading: with each of the processes, and as a minute begins, for a
// machine that reads none.
func (r *Recorder) asksWork(vm VM, reading Reading, now time.Time) bool {
	r.mu.Lock()
	defer r.mu.Unlock()
	running := r.open[vm]
	return reading.Processes != nil || running == nil || !running.start.Equal(now.Truncate(time.Minute))
}

// minuteAt is vm's minute at now, under mu; the one before it is over.
func (r *Recorder) minuteAt(vm VM, now time.Time) *minute {
	// Without the monotonic clock: a minute is the clock's.
	start := now.Round(0).Truncate(time.Minute)
	running := r.open[vm]
	if running != nil && running.start.Equal(start) {
		return running
	}
	r.end(vm)
	if r.open == nil {
		r.open = map[VM]*minute{}
	}
	// A VM that stopped and started again within a minute goes on with that minute: Report holds it back until it is over.
	if i := slices.IndexFunc(r.over, func(one *minute) bool {
		return one.start.Equal(start) && one.said.VM == vm.Name && one.said.Kind == vm.Kind
	}); i >= 0 {
		running = r.over[i]
		r.over = slices.Delete(r.over, i, i+1)
		r.open[vm] = running
		return running
	}
	running = &minute{start: start, said: manifest.UsageMinute{VM: vm.Name, Kind: vm.Kind, Minute: start.UTC().Format(time.RFC3339), Whole: []manifest.WholeReading{}}}
	r.open[vm] = running
	return running
}

func (r *Recorder) end(vm VM) {
	ended := r.open[vm]
	if ended == nil {
		return
	}
	delete(r.open, vm)
	r.over = append(r.over, ended)
	kept := 0
	for i := len(r.over) - 1; i >= 0; i-- {
		if r.over[i].said.VM != vm.Name {
			continue
		}
		if kept++; kept > maxMinutes {
			r.over = slices.Delete(r.over, i, i+1)
		}
	}
}

// End ends vm's running minute: the VM stopped or went, and no reading of it comes any more.
func (r *Recorder) End(vm VM) {
	r.mu.Lock()
	defer r.mu.Unlock()
	r.end(vm)
}

// KeepDiagnostics keeps for the next report what DiagnosticsCommand printed in vm, which goes.
func (r *Recorder) KeepDiagnostics(vm, printed string) error {
	diagnostics, err := parseDiagnostics(vm, printed)
	if err != nil {
		return err
	}
	r.mu.Lock()
	defer r.mu.Unlock()
	r.diagnostics = append(r.diagnostics, diagnostics...)
	r.diagnostics = r.diagnostics[max(0, len(r.diagnostics)-maxDiagnostics):]
	return nil
}

// Sent is what a report held, for Accepted.
type Sent struct {
	minutes     []*minute
	diagnostics []manifest.VMDiagnostic
}

// Report puts in report the oldest minutes that are over and the diagnostics kept. What it answers goes to Accepted once
// Symphony took the report. A minute a VM's stop ended early waits for its end by the clock: the VM may start again in it.
func (r *Recorder) Report(report *manifest.Report, now time.Time) Sent {
	r.mu.Lock()
	defer r.mu.Unlock()
	sent := Sent{diagnostics: slices.Clone(r.diagnostics)}
	for _, one := range r.over {
		if len(sent.minutes) < maxReported && !now.Round(0).Before(one.start.Add(time.Minute)) {
			sent.minutes = append(sent.minutes, one)
		}
	}
	for _, one := range sent.minutes {
		said := one.said
		said.SecondsAgo = max(0, int(now.Round(0).Sub(one.start).Seconds()))
		report.UsageMinutes = append(report.UsageMinutes, said)
	}
	report.VMDiagnostics = sent.diagnostics
	return sent
}

// Accepted forgets what a report held that Symphony took.
func (r *Recorder) Accepted(sent Sent) {
	r.mu.Lock()
	defer r.mu.Unlock()
	r.over = slices.DeleteFunc(r.over, func(one *minute) bool { return slices.Contains(sent.minutes, one) })
	r.diagnostics = slices.DeleteFunc(r.diagnostics, func(one manifest.VMDiagnostic) bool { return slices.Contains(sent.diagnostics, one) })
}
