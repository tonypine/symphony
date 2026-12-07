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
