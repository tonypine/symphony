// Package capacity is how many tickets' sandboxes a host takes: a slot is a ticket, held while its
// sandbox exists (a waiting ticket keeps its slot). Symphony places a run on a host with a free slot.
package capacity

import "math"

// The share of the host one slot takes.
const (
	cpusPerSlot  = 2
	ramGBPerSlot = 4
)

// HostKind is the kind of runs a host of operating system goos (runtime.GOOS) takes, as a
// repository manifest names it: "macos" for darwin, else the system's own name ("linux").
func HostKind(goos string) string {
	if goos == "darwin" {
		return "macos"
	}
	return goos
}

// Slots is the host's slots: the configured maximum, but no more than one per two CPUs and one
// per 4 GB of memory.
func Slots(maximum, cpus int, ramGB float64) int {
	return max(0, min(maximum, cpus/cpusPerSlot, int(math.Floor(ramGB/ramGBPerSlot))))
}
