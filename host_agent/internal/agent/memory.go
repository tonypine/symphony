package agent

import (
	"context"
	"slices"
	"strings"
	"time"

	"github.com/tonypine/symphony/host_agent/internal/sandbox"
)

// memoryLookPause is what WatchMemory waits after a look at what the runs use before it looks again: a run is stopped only
// when both looks find none left, and files read and written without end cost at most these few looks.
var memoryLookPause = 250 * time.Millisecond

// GitHubJobMemory is the host's GitHub jobs whose containers share its memory with the runs (githubrunner.Runners).
type GitHubJobMemory interface {
	// ListRunning are the ids of the runners that run.
	ListRunning(ctx context.Context) ([]string, error)
	// GiveMemory has runner id's container work by memory from now on.
	GiveMemory(ctx context.Context, id string, memory sandbox.MemoryShare) error
	// HasOwnMemory says whether runner id's container was made before the jobs were held together with the runs.
	HasOwnMemory(ctx context.Context, id string) (bool, error)
	// UsedByRunnerMB is what each runner's container held together with the runs uses, in MB, by its id.
	UsedByRunnerMB(ctx context.Context) (map[string]int, error)
	// EndForMemory ends runner id, whose job uses usedMB of which guaranteedMB is guaranteed to it: its end says so.
	EndForMemory(ctx context.Context, id string, usedMB, guaranteedMB int)
}

// memoryHolder is one the host's memory is divided for: a sandbox with a run going in it, by its key, or a GitHub job, by its
// runner's id.
type memoryHolder struct {
	key         string
	isGitHubJob bool
}

func (h memoryHolder) String() string {
	if h.isGitHubJob {
		return "GitHub runner " + h.key
	}
	return "sandbox " + h.key
}

// memoryRoom is the memory the host has for its work: roomMB for all of it, and reservedMB of it for each run and job.
// With withGitHubJobs the jobs share it, and the reserves of keptForGitHub places are held back from the runs while no job
// uses them. Without, it is of a Symphony from before that (sent with a run's spec): the runs' alone, those reserves
// already out of it, and a job has a fixed limit of its own.
type memoryRoom struct {
	roomMB         int
	reservedMB     int
	keptForGitHub  int
	withGitHubJobs bool
}

// leaveForMB is what of the room those at work may use while githubJobs jobs are among them, never less than one reserve.
func (m memoryRoom) leaveForMB(githubJobs int) int {
	return max(m.roomMB-max(m.keptForGitHub-githubJobs, 0)*m.reservedMB, m.reservedMB)
}

// memoryDivision is how the host's runs and GitHub jobs share the memory it has for them: each is guaranteed its reserve and
// may use all the others leave (sandbox.WorkMemory). A container made before they were held together has an even part of
// the room of its own until it is next made (HasOwnMemory), and the others share the rest. room and among are what it was
// last divided by and for: among is nil when that has to be done again. fromSpec is the room as the latest run's spec said
// it, for a Symphony that sends none with the host's limits.
type memoryDivision struct {
	fromSpec memoryRoom
	room     memoryRoom
	among    []memoryHolder
}

// findRoom is the room the memory is divided by now. divisionMu is held.
func (r *Runs) findRoom() memoryRoom {
	if limits := r.limits.Load(); limits != nil && limits.WorkRoomMB > 0 {
		return memoryRoom{roomMB: limits.WorkRoomMB, reservedMB: limits.PlaceReserveMB, keptForGitHub: limits.KeptForGitHub, withGitHubJobs: true}
	}
	return r.division.fromSpec
}

// divideMemory gives every sandbox a run is going in, and every GitHub job, what it works by, when the driver's sandboxes
// share the host's memory. arriving is the spec of a run being started, whose sandbox is not made or not sized yet: what it
// works by is written into its limits, which the driver makes it with. Nil divides again for those at work. A spec that
// reserves nothing is of a Symphony that set the host no limits: its memory is its own, and nothing is shared.
func (r *Runs) divideMemory(ctx context.Context, arriving *sandbox.Spec) {
	driver, shares := r.Sandboxes.(sandbox.SharedMemory)
	if !shares || arriving != nil && arriving.Limits.MemoryReservationMB <= 0 {
		return
	}
	r.divisionMu.Lock()
	defer r.divisionMu.Unlock()
	if arriving == nil {
		r.divide(ctx, driver, nil, nil)
		return
	}
	r.division.fromSpec = memoryRoom{roomMB: arriving.Limits.MemoryMB, reservedMB: arriving.Limits.MemoryReservationMB}
	if memory, divided := r.divide(ctx, driver, &memoryHolder{key: arriving.SandboxKey()}, arriving); divided {
		arriving.Limits.MemoryMB, arriving.Limits.MemoryReservationMB, arriving.Limits.SharedBy = memory.MostMB, memory.GuaranteedMB, memory.SharedBy
	}
}

// ShareWithGitHubJob is what the GitHub job of runner id, whose container is about to be made, works by, with the memory
// divided for it too; false on a host whose jobs share none.
func (r *Runs) ShareWithGitHubJob(ctx context.Context, id string) (sandbox.MemoryShare, bool) {
	driver, shares := r.Sandboxes.(sandbox.SharedMemory)
	if !shares {
		return sandbox.MemoryShare{}, false
	}
	r.divisionMu.Lock()
	defer r.divisionMu.Unlock()
	if !r.findRoom().withGitHubJobs {
		return sandbox.MemoryShare{}, false
	}
	return r.divide(ctx, driver, &memoryHolder{key: id, isGitHubJob: true}, nil)
}

// divide divides the memory for those at work and arriving, if any (spec is its own when it is a run), and answers what
// arriving works by; false when it could not be divided. divisionMu is held.
func (r *Runs) divide(ctx context.Context, driver sandbox.SharedMemory, arriving *memoryHolder, spec *sandbox.Spec) (sandbox.MemoryShare, bool) {
	room := r.findRoom()
	among, err := r.listMemoryHolders(ctx, room, arriving)
	if err != nil {
		r.division.among = nil
		r.Log.Printf("the host's memory is not divided, as its GitHub jobs could not be read: %v", err)
		return sandbox.MemoryShare{}, false
	}
	r.division.room, r.division.among = room, among
	if room.roomMB <= 0 || len(among) == 0 {
		r.shared.Store(nil)
		return sandbox.MemoryShare{}, false
	}
	roomMB := room.leaveForMB(countGitHubJobs(among))
	partMB := roomMB / len(among)
	apart := r.listMemoryApart(ctx, driver, arriving, spec)
	var shared *sandbox.WorkMemory
	if together := len(among) - len(apart); together > 0 {
		divided := sandbox.ShareRoom(roomMB-partMB*len(apart), room.reservedMB, together)
		if usedMB, read := driver.UsedTogetherMB(); read && usedMB > divided.RoomMB {
			// They used what a kept place's job left, and that job ended. The system would end one of them at once to hold them
			// to less: they keep it until they gave it back, which each reading of the runs looks at.
			divided.RoomMB = max(divided.RoomMB, room.roomMB-partMB*len(apart))
			r.division.among = nil
		}
		shared = &divided
		if err := driver.HoldTogether(ctx, divided); err != nil {
			r.Log.Printf("the runs and GitHub jobs are not held together to %d MB of the host's memory: %v", divided.RoomMB, err)
		}
	}
	r.shared.Store(shared)
	memoryOf := func(holder memoryHolder) sandbox.MemoryShare {
		if apart[holder] {
			return sandbox.OwnMemory(partMB)
		}
		return shared.Each()
	}
	for _, holder := range among {
		if arriving != nil && holder == *arriving {
			continue
		}
		memory := memoryOf(holder)
		if err := r.giveMemory(ctx, driver, holder, memory); err != nil {
			// One whose start is still being carried out has no container yet: it is given its own at the next reading.
			r.division.among = nil
			r.Log.Printf("%s not guaranteed %d MB of the host's memory yet: %v", holder, memory.GuaranteedMB, err)
		}
	}
	if arriving == nil {
		return sandbox.MemoryShare{}, true
	}
	return memoryOf(*arriving), true
}

func (r *Runs) giveMemory(ctx context.Context, driver sandbox.SharedMemory, holder memoryHolder, memory sandbox.MemoryShare) error {
	if holder.isGitHubJob {
		return r.GitHubJobs.GiveMemory(ctx, holder.key, memory)
	}
	return driver.GiveMemory(ctx, sandbox.Sandbox{Key: holder.key}, memory)
}

func countGitHubJobs(among []memoryHolder) int {
	count := 0
	for _, holder := range among {
		if holder.isGitHubJob {
			count++
		}
	}
	return count
}

// listMemoryHolders are those room is divided for, arriving, if any, among them: the sandboxes in order, then the GitHub
// runners in order. A job counts from when its container is about to be made, not while its runner's image is.
func (r *Runs) listMemoryHolders(ctx context.Context, room memoryRoom, arriving *memoryHolder) ([]memoryHolder, error) {
	holders := []memoryHolder{}
	for _, key := range r.SandboxesWithGoingRun() {
		holders = append(holders, memoryHolder{key: key})
	}
	if room.withGitHubJobs && r.GitHubJobs != nil {
		running, err := r.GitHubJobs.ListRunning(ctx)
		if err != nil {
			return nil, err
		}
		for _, id := range running {
			holders = append(holders, memoryHolder{key: id, isGitHubJob: true})
		}
	}
	if arriving != nil && !slices.Contains(holders, *arriving) {
		holders = append(holders, *arriving)
	}
	slices.SortFunc(holders, func(a, b memoryHolder) int {
		if a.isGitHubJob != b.isGitHubJob {
			if b.isGitHubJob {
				return -1
			}
			return 1
		}
		return strings.Compare(a.key, b.key)
	})
	return holders, nil
}

// listMemoryApart are those the memory is divided for that keep a part of their own. One that can't be read is taken as
// sharing, and the memory is divided again at the next reading of the runs. spec is arriving's, when it is a run.
func (r *Runs) listMemoryApart(ctx context.Context, driver sandbox.SharedMemory, arriving *memoryHolder, spec *sandbox.Spec) map[memoryHolder]bool {
	apart := map[memoryHolder]bool{}
	for _, holder := range r.division.among {
		isArriving := arriving != nil && holder == *arriving
		var own bool
		var err error
		switch {
		case holder.isGitHubJob && isArriving:
			// Its container is made after this, with the others.
		case holder.isGitHubJob:
			own, err = r.GitHubJobs.HasOwnMemory(ctx, holder.key)
		case isArriving:
			own, err = driver.HasOwnMemory(ctx, sandbox.Sandbox{Key: holder.key}, spec)
		default:
			own, err = driver.HasOwnMemory(ctx, sandbox.Sandbox{Key: holder.key}, nil)
		}
		if err != nil {
			r.division.among = nil
			r.Log.Printf("whether %s shares the host's memory could not be read: %v", holder, err)
		}
		if own {
			apart[holder] = true
		}
	}
	return apart
}

// divideMemoryAgain divides the memory again once those at work, or the room, are not what it was divided for and by: a run
// or a job that ended guarantees nothing any more.
func (r *Runs) divideMemoryAgain(ctx context.Context) {
	if _, shares := r.Sandboxes.(sandbox.SharedMemory); !shares {
		return
	}
	// An agent that just started knows no room that counts the jobs until Symphony answers its first report. The containers
	// and their group keep what the agent before it gave them until then.
	if r.GitHubJobs != nil && r.limits.Load() == nil {
		return
	}
	r.divisionMu.Lock()
	room := r.findRoom()
	atWork, err := r.listMemoryHolders(ctx, room, nil)
	same := err == nil && room == r.division.room && slices.Equal(atWork, r.division.among)
	r.divisionMu.Unlock()
	if !same {
		r.divideMemory(ctx, nil)
	}
}

// restoreMemoryRoom takes the memory the host's sandboxes share from the spec of a sandbox the agent held before it
// started: it is divided at its first reading of its runs.
func (r *Runs) restoreMemoryRoom(spec sandbox.Spec) {
	if spec.Limits.MemoryReservationMB <= 0 {
		return
	}
	r.divisionMu.Lock()
	defer r.divisionMu.Unlock()
	if spec.Limits.MemoryMB > r.division.fromSpec.roomMB {
		r.division.fromSpec = memoryRoom{roomMB: spec.Limits.MemoryMB, reservedMB: spec.Limits.MemoryReservationMB}
	}
}

// WatchMemory stops, until ctx does, the run or GitHub job furthest above what is guaranteed to it whenever they together
// left none of the memory the host has for them. The system would end the largest process of any of them, one inside its
// guarantee included. The system wakes it as it slows them down, and it reads nothing until then. Those that only
// filled the room with files are slowed down too, and nobody is stopped: the system drops those.
func (r *Runs) WatchMemory(ctx context.Context) {
	driver, shares := r.Sandboxes.(sandbox.SharedMemory)
	if !shares {
		return
	}
	for {
		select {
		case <-ctx.Done():
			return
		case <-driver.SlowedDown():
		}
		_, out := r.readMemory(driver)
		select {
		case <-ctx.Done():
			return
		case <-time.After(memoryLookPause):
		}
		if !out {
			continue
		}
		if shared, stillOut := r.readMemory(driver); stillOut {
			r.stopFurthestAbove(ctx, driver, shared)
		}
	}
}

// readMemory is the memory the runs and jobs held together share, and whether they left none of it now.
func (r *Runs) readMemory(driver sandbox.SharedMemory) (sandbox.WorkMemory, bool) {
	shared := r.shared.Load()
	if shared == nil {
		return sandbox.WorkMemory{}, false
	}
	usedMB, read := driver.UsedTogetherMB()
	return *shared, read && shared.IsOut(usedMB)
}

func (r *Runs) stopFurthestAbove(ctx context.Context, driver sandbox.SharedMemory, shared sandbox.WorkMemory) {
	used, err := r.readUsedByHolderMB(ctx, driver)
	if err != nil {
		r.Log.Printf("the host is out of memory for its runs and GitHub jobs, and what each uses could not be read: %v", err)
		return
	}
	var furthest *memoryHolder
	mostMB := shared.GuaranteedMB
	for holder, usedMB := range used {
		if usedMB > mostMB {
			furthest, mostMB = &holder, usedMB
		}
	}
	if furthest == nil {
		return
	}
	if furthest.isGitHubJob {
		r.GitHubJobs.EndForMemory(ctx, furthest.key, mostMB, shared.GuaranteedMB)
		return
	}
	stopped, err := driver.StopForMemory(ctx, sandbox.Sandbox{Key: furthest.key}, mostMB)
	if err != nil {
		r.Log.Printf("the host is out of memory for its runs and GitHub jobs, and %s, which uses %d MB, could not be stopped: %v", furthest, mostMB, err)
		return
	}
	if !stopped {
		return
	}
	r.Log.Printf("the host was out of memory for its runs and GitHub jobs: %s was stopped, which used %d MB, above the %d MB guaranteed to it", furthest, mostMB, shared.GuaranteedMB)
	r.tellChanged()
}

// readUsedByHolderMB is what each run going and each GitHub job uses of the memory they share, in MB.
func (r *Runs) readUsedByHolderMB(ctx context.Context, driver sandbox.SharedMemory) (map[memoryHolder]int, error) {
	bySandbox, err := driver.UsedByRunMB(ctx)
	if err != nil {
		return nil, err
	}
	used := map[memoryHolder]int{}
	for _, key := range r.SandboxesWithGoingRun() {
		used[memoryHolder{key: key}] = bySandbox[key]
	}
	if r.GitHubJobs == nil {
		return used, nil
	}
	byRunner, err := r.GitHubJobs.UsedByRunnerMB(ctx)
	if err != nil {
		return nil, err
	}
	for id, usedMB := range byRunner {
		used[memoryHolder{key: id, isGitHubJob: true}] = usedMB
	}
	return used, nil
}
