package sandbox

import "context"

// SharedMemory is a driver whose sandboxes share the memory the host has for them (Limits.MemoryMB of a spec that
// reserves): each is guaranteed its part, and may use whatever the others leave.
type SharedMemory interface {
	// GiveMemory has the sandbox, its app services included, work by memory from now on.
	GiveMemory(ctx context.Context, sandbox Sandbox, memory RunMemory) error
	// HoldTogether holds the sandboxes together to memory, so what they use is never taken from the rest of the host.
	HoldTogether(ctx context.Context, memory RunsMemory) error
	// HasOwnMemory says whether the sandbox was made before the host's sandboxes were held together, and is not held with
	// them: it keeps a part of its own. arriving is the spec of the run about to start in it, which may have it made
	// again; nil for one a run is going in.
	HasOwnMemory(ctx context.Context, sandbox Sandbox, arriving *Spec) (bool, error)
	// SlowedDown receives each time the system had to slow the sandboxes down, at RunsMemory.BrakeMB: the system tells
	// it, nothing is read until then. Several times since the last receive are told once.
	SlowedDown() <-chan struct{}
	// UsedTogetherMB is what the sandboxes held together use, in MB, less what the system drops when memory is asked for.
	// False when it can't be read.
	UsedTogetherMB() (int, bool)
	// UsedByRunMB is what each sandbox uses, its app services included, in MB, by its key.
	UsedByRunMB(ctx context.Context) (map[string]int, error)
	// StopForMemory takes the sandbox, which uses usedMB, back to the memory guaranteed to it: the system ends every
	// process of one that can't give the rest back. It says whether that ended the sandbox.
	StopForMemory(ctx context.Context, sandbox Sandbox, usedMB int) (bool, error)
}

// RunMemory is the memory one run works by: what is guaranteed to it whatever the others use, the most it may use while
// they leave it, and how many runs, itself included, share the host's.
type RunMemory struct {
	GuaranteedMB int
	MostMB       int
	GoingRuns    int
}

// MemoryStop is what a run used when it was stopped for memory, in MB, and what was guaranteed to it: zero on a host
// whose runs share none.
type MemoryStop struct {
	UsedMB       int
	GuaranteedMB int
}

// RunsMemory is the memory the host has for its runs together (RoomMB), how many share it and what each is guaranteed.
type RunsMemory struct {
	RoomMB       int
	GuaranteedMB int
	GoingRuns    int
}

const (
	// memoryBrakeMB is how far under the room the system slows down what several runs still ask for, so the agent has the
	// time to choose the run that is stopped before the system has to. A small room gives a sixteenth of itself at most.
	memoryBrakeMB = 256
	// memoryNearMB is how near the brake the runs together are out of memory: the system can't take back every last
	// page of the files they read.
	memoryNearMB = 64
)

// ShareRoom is how goingRuns runs share roomMB when reservedMB is reserved for each: each is guaranteed its reserve, or an
// even part of a room that does not hold them all. What is guaranteed to several ends at the brake: past it the agent
// always finds a run above its guarantee to stop.
func ShareRoom(roomMB, reservedMB, goingRuns int) RunsMemory {
	return RunsMemory{RoomMB: roomMB, GuaranteedMB: min(reservedMB, (roomMB-brakeRoomMB(roomMB, goingRuns))/goingRuns), GoingRuns: goingRuns}
}

// brakeRoomMB is how far under roomMB the brake of goingRuns runs is, zero for a run alone.
func brakeRoomMB(roomMB, goingRuns int) int {
	if goingRuns < 2 {
		return 0
	}
	return min(memoryBrakeMB, roomMB/16)
}

// Each is what one of the runs works by: it may use the whole room while the others leave it. What they do not use of
// their guarantees is lent, and taken back once they need it: the run furthest above its own is stopped.
func (m RunsMemory) Each() RunMemory {
	return RunMemory{GuaranteedMB: m.GuaranteedMB, MostMB: m.RoomMB, GoingRuns: m.GoingRuns}
}

// BrakeMB is where the system starts to slow the runs down (memoryBrakeMB). Zero for a run alone, which has nobody to be
// chosen over and may use the whole room.
func (m RunsMemory) BrakeMB() int {
	if m.GoingRuns < 2 {
		return 0
	}
	return m.RoomMB - brakeRoomMB(m.RoomMB, m.GoingRuns)
}

// OwnMemory is what a run works by whose sandbox has partMB of its own and shares it with none.
func OwnMemory(partMB int) RunMemory {
	return RunMemory{GuaranteedMB: partMB, MostMB: partMB, GoingRuns: 1}
}

// IsOut says whether runs that use usedMB together left none of the room.
func (m RunsMemory) IsOut(usedMB int) bool {
	brakeMB := m.BrakeMB()
	return brakeMB > 0 && usedMB >= brakeMB-memoryNearMB
}
