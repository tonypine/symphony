// Package capacity is how many tickets' runs a host takes at once. A place (a slot) is held by a ticket's run while it
// is going: from its start being carried out until its runner is gone. A run that waits on a person's answer keeps its
// runner, so it keeps its place. A sandbox's folder holds none: one kept after its run ended or was stopped is disk,
// and the ticket's next run asks for a place again. Symphony places a run on a host with a free place, and the host
// says in each report that it counts this way (manifest.Capacity.PlacesByRuns).
package capacity

import (
	"math"
	"slices"
)

// The share of the host one slot takes.
const (
	cpusPerSlot  = 2
	ramGBPerSlot = 4
)

// Limits are how much work the host takes at once, as a person set them in Symphony, which sends them with each report's
// answer and each run's start (vm_limits).
type Limits struct {
	Places            int `json:"places"`
	Tickets           int `json:"tickets"`
	GitHubJobs        int `json:"github_jobs"`
	KeptForGitHub     int `json:"kept_for_github"`
	HeavySteps        int `json:"heavy_steps"`
	PlaceReserveMB    int `json:"place_reserve_mb"`
	PlaceMaxMB        int `json:"place_max_mb"`
	FreeMemoryFloorMB int `json:"free_memory_floor_mb"`
}

// TicketPlaces are the places tickets may take together.
func (l Limits) TicketPlaces() int { return max(0, min(l.Tickets, l.Places-l.KeptForGitHub)) }

// PlaceCPUs is a place's share of a host's cpus, at least one, 0 while no places are set.
func (l Limits) PlaceCPUs(cpus int) float64 {
	if l.Places <= 0 {
		return 0
	}
	return max(1, float64(cpus)/float64(l.Places))
}

// FairShares splits roomMB of memory between sandboxes that each need at least their floor (floorsMB): what the floors
// leave goes to the smallest shares first, so sandboxes that need little end with equal shares and one that needs more
// keeps what it needs. One sandbox has the whole room. A room the floors do not fit in gives each its floor.
func FairShares(roomMB int, floorsMB []int) []int {
	shares := slices.Clone(floorsMB)
	left := roomMB
	for _, floor := range floorsMB {
		left -= floor
	}
	if left <= 0 {
		return shares
	}
	smallestFirst := make([]int, len(floorsMB))
	for index := range smallestFirst {
		smallestFirst[index] = index
	}
	slices.SortStableFunc(smallestFirst, func(a, b int) int { return floorsMB[a] - floorsMB[b] })
	raised := 0
	for count := 1; count <= len(smallestFirst); count++ {
		raised += floorsMB[smallestFirst[count-1]]
		level := (left + raised) / count
		if count == len(smallestFirst) || level <= floorsMB[smallestFirst[count]] {
			for _, index := range smallestFirst[:count] {
				shares[index] = level
			}
			break
		}
	}
	return shares
}

// DiskReserveGB is what of a host's disk of diskGB GitHub jobs' disks never take: the system, the agent, the images of
// Docker and the tickets' sandboxes are on it, and have no limit of their own. 20 GB is what Symphony leaves free of a
// machine's disk too, and a quarter has it grow with the disk, as the tickets do with the VM.
func DiskReserveGB(diskGB float64) float64 { return max(20, diskGB/4) }

// DiskFloorGB is what has to stay free of a host's disk of diskGB, half its reserve: no GitHub job's disks are sized into
// it, and below it the job that fills the disk is ended.
func DiskFloorGB(diskGB float64) float64 { return DiskReserveGB(diskGB) / 2 }

// PlaceDiskGB is a place's share of a host's disk of diskGB less its reserve, in whole GB, 0 while no places are set, the
// disk is not known or the reserve is all of it.
func (l Limits) PlaceDiskGB(diskGB float64) int {
	if l.Places <= 0 {
		return 0
	}
	return int(max(0, diskGB-DiskReserveGB(diskGB)) / float64(l.Places))
}

// HostKind is the kind of runs a host of operating system goos (runtime.GOOS) takes, as a
// repository manifest names it: "macos" for darwin, else the system's own name ("linux").
func HostKind(goos string) string {
	if goos == "darwin" {
		return "macos"
	}
	return goos
}

// Slots is the slots of a host nobody set Limits on: the configured maximum, but no more than one per two CPUs and one
// per 4 GB of memory.
func Slots(maximum, cpus int, ramGB float64) int {
	return max(0, min(maximum, cpus/cpusPerSlot, int(math.Floor(ramGB/ramGBPerSlot))))
}
