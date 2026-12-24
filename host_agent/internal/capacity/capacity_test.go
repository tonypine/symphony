package capacity

import (
	"slices"
	"testing"
)

func TestSlotsAreTheSmallestOfTheMaximumTheCPUsAndTheMemory(t *testing.T) {
	cases := []struct {
		maximum int
		cpus    int
		ramGB   float64
		want    int
	}{
		{8, 16, 64, 8},
		{8, 4, 64, 2},
		{8, 16, 15.9, 3},
		{2, 16, 64, 2},
		{8, 1, 64, 0},
		{8, 16, 0, 0},
		{0, 16, 64, 0},
	}
	for _, c := range cases {
		if got := Slots(c.maximum, c.cpus, c.ramGB); got != c.want {
			t.Errorf("Slots(%d, %d, %v) = %d, want %d", c.maximum, c.cpus, c.ramGB, got, c.want)
		}
	}
}

func TestHostKindNamesDarwinMacos(t *testing.T) {
	if HostKind("darwin") != "macos" || HostKind("linux") != "linux" {
		t.Errorf("host kinds %q %q", HostKind("darwin"), HostKind("linux"))
	}
}

func TestTicketPlacesLeaveTheOnesKeptForGitHub(t *testing.T) {
	cases := []struct {
		limits Limits
		want   int
	}{
		{Limits{Places: 5, Tickets: 4, KeptForGitHub: 1}, 4},
		{Limits{Places: 3, Tickets: 3, KeptForGitHub: 1}, 2},
		{Limits{Places: 5, Tickets: 1}, 1},
		{Limits{Tickets: 2}, 0},
	}
	for _, c := range cases {
		if got := c.limits.TicketPlaces(); got != c.want {
			t.Errorf("%+v: %d ticket places, want %d", c.limits, got, c.want)
		}
	}
}

func TestAPlaceTakesItsShareOfTheCPUs(t *testing.T) {
	cases := []struct {
		limits Limits
		cpus   int
		want   float64
	}{
		{Limits{Places: 4}, 8, 2},
		{Limits{Places: 3}, 8, 8.0 / 3},
		{Limits{Places: 8}, 4, 1},
		{Limits{}, 8, 0},
	}
	for _, c := range cases {
		if got := c.limits.PlaceCPUs(c.cpus); got != c.want {
			t.Errorf("%+v of %d CPUs: %v, want %v", c.limits, c.cpus, got, c.want)
		}
	}
}

// The places share what is left of the disk once the rest of the VM has its reserve: 20 GB, or a quarter of a larger disk.
func TestAPlaceTakesItsShareOfTheDiskLessTheReserve(t *testing.T) {
	cases := []struct {
		limits Limits
		diskGB float64
		want   int
	}{
		{Limits{Places: 1}, 80, 60},
		{Limits{Places: 2}, 80, 30},
		{Limits{Places: 4}, 120, 22},
		{Limits{Places: 1}, 40, 20},
		{Limits{Places: 2}, 15, 0},
		{Limits{Places: 2}, 0, 0},
		{Limits{}, 120, 0},
	}
	for _, c := range cases {
		if got := c.limits.PlaceDiskGB(c.diskGB); got != c.want {
			t.Errorf("%+v of %v GB: %d, want %d", c.limits, c.diskGB, got, c.want)
		}
	}
}

func TestHalfTheReserveStaysFree(t *testing.T) {
	if small, large := DiskFloorGB(80), DiskFloorGB(200); small != 10 || large != 25 {
		t.Fatalf("%v GB of 80, %v of 200", small, large)
	}
}

func TestSandboxesShareTheRoomFairlyOverTheirFloors(t *testing.T) {
	cases := []struct {
		name   string
		room   int
		floors []int
		want   []int
	}{
		{"one alone has the whole room", 8000, []int{2000}, []int{8000}},
		{"two that need little have half each", 8000, []int{3000, 2000}, []int{4000, 4000}},
		{"one that needs more than half keeps it, the other has the rest", 8000, []int{5500, 2000}, []int{5500, 2500}},
		{"three: the largest keeps its need, the others level", 9000, []int{2000, 5000, 1000}, []int{2000, 5000, 2000}},
		{"floors that fill the room are the shares", 6000, []int{4000, 2000}, []int{4000, 2000}},
		{"a room the floors do not fit in gives each its floor", 5000, []int{4000, 2000}, []int{4000, 2000}},
		{"none", 8000, nil, nil},
	}
	for _, c := range cases {
		if got := FairShares(c.room, c.floors); !slices.Equal(got, c.want) {
			t.Errorf("%s: %v, want %v", c.name, got, c.want)
		}
	}
}
