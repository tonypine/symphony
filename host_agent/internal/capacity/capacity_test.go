package capacity

import "testing"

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

func TestAPlaceTakesItsShareOfTheDisk(t *testing.T) {
	cases := []struct {
		limits Limits
		diskGB float64
		want   int
	}{
		{Limits{Places: 4}, 120, 30},
		{Limits{Places: 3}, 100, 33},
		{Limits{Places: 2}, 0, 0},
		{Limits{}, 120, 0},
	}
	for _, c := range cases {
		if got := c.limits.PlaceDiskGB(c.diskGB); got != c.want {
			t.Errorf("%+v of %v GB: %d, want %d", c.limits, c.diskGB, got, c.want)
		}
	}
}
