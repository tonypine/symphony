package machine

import "testing"

// Windows answers its memory, its use and its CPU times: a machine with no /proc reports them.
func TestWindowsAnswersMemoryAndCPUUse(t *testing.T) {
	sampler := &Sampler{Proc: t.TempDir(), Disk: "/"}
	first := sampler.Read()
	if first.RAMGB <= 0 || first.RAMUsedMB == nil || *first.RAMUsedMB <= 0 || first.DiskGB <= 0 {
		t.Fatalf("first = %+v", first)
	}
	if _, ok := kernelCPUTimes(); !ok {
		t.Fatal("GetSystemTimes answers")
	}
	if second := sampler.Read(); second.CPUPercent != nil && (*second.CPUPercent < 0 || *second.CPUPercent > 100) {
		t.Fatalf("second = %+v", second)
	}
}
