package sandbox

import "testing"

func TestARunIsGuaranteedItsReserveAndMayUseWhatTheOthersLeave(t *testing.T) {
	cases := []struct {
		going     int
		each      MemoryShare
		brakeMB   int
		almostMB  int
		usedUpMB  int
		neverStop bool
	}{
		{going: 1, each: MemoryShare{2048, 7895, 1}, neverStop: true},
		{going: 2, each: MemoryShare{2048, 7895, 2}, brakeMB: 7639, almostMB: 7574, usedUpMB: 7575},
		{going: 3, each: MemoryShare{2048, 7895, 3}, brakeMB: 7639, almostMB: 7574, usedUpMB: 7575},
	}
	for _, c := range cases {
		shared := ShareRoom(7895, 2048, c.going)
		if each := shared.Each(); each != c.each {
			t.Errorf("%d runs: each %+v", c.going, each)
		}
		if brakeMB := shared.BrakeMB(); brakeMB != c.brakeMB {
			t.Errorf("%d runs: slowed at %d", c.going, brakeMB)
		}
		if shared.IsOut(c.almostMB) || shared.IsOut(c.usedUpMB) == c.neverStop {
			t.Errorf("%d runs: out at %d %v, at %d %v", c.going, c.almostMB, shared.IsOut(c.almostMB), c.usedUpMB, shared.IsOut(c.usedUpMB))
		}
	}
}

func TestRunsWhoseReservesFillTheRoomAreGuaranteedAnEvenPartUnderTheBrake(t *testing.T) {
	for _, c := range []struct {
		roomMB, reservedMB, going int
		each                      MemoryShare
	}{
		{7895, 2048, 4, MemoryShare{1909, 7895, 4}},
		{8192, 2048, 4, MemoryShare{1984, 8192, 4}},
	} {
		shared := ShareRoom(c.roomMB, c.reservedMB, c.going)
		if each := shared.Each(); each != c.each {
			t.Errorf("each %+v, want %+v", each, c.each)
		}
		if brakeMB := shared.BrakeMB(); brakeMB != c.roomMB-256 || shared.GuaranteedMB*c.going > brakeMB {
			t.Errorf("slowed at %d with %d guaranteed", brakeMB, shared.GuaranteedMB*c.going)
		}
	}
}
