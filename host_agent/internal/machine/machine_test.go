package machine

import (
	"errors"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"sync"
	"testing"
	"time"
)

const meminfo = `MemTotal:        8131148 kB
MemFree:          512000 kB
MemAvailable:    7197200 kB
Buffers:           10000 kB
`

const stat = `cpu  100 0 100 700 100 0 0 0 0 0
cpu0 50 0 50 350 50 0 0 0 0 0
intr 1
`

func TestMeminfoGivesTotalAndAvailable(t *testing.T) {
	total, available := ParseMeminfo(strings.NewReader(meminfo + "garbage\nMemShared: x kB\n"))
	if total != 8131148 || available != 7197200 {
		t.Fatalf("total %d available %d", total, available)
	}
	if total, available := ParseMeminfo(strings.NewReader("MemTotal: 10 kB\nMemAvailable: 20 kB\n")); available != total {
		t.Fatalf("available %d over total %d", available, total)
	}
}

func TestCPUUseIsTheShareNotIdleBetweenTwoReadings(t *testing.T) {
	before, ok := ParseStat(strings.NewReader(stat))
	if !ok || before != (CPUTimes{Idle: 800, Total: 1000}) {
		t.Fatalf("before = %+v", before)
	}
	after := CPUTimes{Idle: 1700, Total: 2000}
	if got, ok := CPUPercent(before, after); got != 10 || !ok {
		t.Fatalf("cpu = %v %v", got, ok)
	}
	// Counted from zero again, or read twice at once: no figure, never idle.
	for _, pair := range [][2]CPUTimes{{after, before}, {after, after}, {{Idle: 10, Total: 100}, {Idle: 90, Total: 120}}} {
		if got, ok := CPUPercent(pair[0], pair[1]); ok {
			t.Fatalf("cpu = %v from %+v", got, pair)
		}
	}
	if _, ok := ParseStat(strings.NewReader("cpu a b c d e\n")); ok {
		t.Fatal("parsed a bad line")
	}
	if _, ok := ParseStat(strings.NewReader("intr 1\n")); ok {
		t.Fatal("parsed no cpu line")
	}
}

func TestReadIsSafeFromSeveralGoroutines(t *testing.T) {
	proc := t.TempDir()
	_ = os.WriteFile(filepath.Join(proc, "stat"), []byte(stat), 0o644)
	sampler := &Sampler{Proc: proc, Disk: t.TempDir()}
	var readers sync.WaitGroup
	for range 4 {
		readers.Add(1)
		go func() {
			defer readers.Done()
			for range 20 {
				_ = sampler.Read()
			}
		}()
	}
	readers.Wait()
}

func TestReadSamplesProcAndTheDisk(t *testing.T) {
	proc := t.TempDir()
	_ = os.WriteFile(filepath.Join(proc, "meminfo"), []byte(meminfo), 0o644)
	_ = os.WriteFile(filepath.Join(proc, "stat"), []byte(stat), 0o644)
	sampler := &Sampler{Proc: proc, Disk: t.TempDir()}

	first := sampler.Read()
	if first.VCPU != runtime.NumCPU() || first.RAMGB != 7.8 || *first.RAMUsedMB != 912.1 || first.CPUPercent != nil {
		t.Fatalf("first = %+v", first)
	}
	if first.DiskGB <= 0 || *first.DiskUsedGB <= 0 || first.DiskFreeGB <= 0 {
		t.Fatalf("disk = %+v", first)
	}
	// The free space is what the used space leaves of the disk.
	if gap := first.DiskGB - *first.DiskUsedGB - first.DiskFreeGB; gap > 0.2 || gap < -0.2 {
		t.Fatalf("free disk = %+v", first)
	}
	_ = os.WriteFile(filepath.Join(proc, "stat"), []byte("cpu  200 0 200 1500 100 0 0 0 0 0\n"), 0o644)
	if second := sampler.Read(); second.CPUPercent == nil || *second.CPUPercent != 20 {
		t.Fatalf("second = %+v", second)
	}

	none := (&Sampler{Proc: filepath.Join(proc, "none"), Disk: filepath.Join(proc, "none")}).Read()
	// Without /proc a Mac or a Windows machine still has its memory, from the kernel.
	kernelSays := runtime.GOOS == "darwin" || runtime.GOOS == "windows"
	if (none.RAMGB != 0) != kernelSays || none.DiskGB != 0 || none.DiskUsedGB != nil || none.CPUPercent != nil {
		t.Fatalf("none = %+v", none)
	}
}

// A Mac has no /proc: its memory comes from the kernel (hw.memsize, kern.memorystatus_level), and its CPU use from its
// ticks (host_statistics).
func TestAMacReadsItsFiguresWithoutProc(t *testing.T) {
	if runtime.GOOS != "darwin" {
		t.Skip("macOS only")
	}
	sampler := &Sampler{Proc: t.TempDir(), Disk: "/"}
	figures := sampler.Read()
	if figures.RAMGB <= 0 || figures.VCPU <= 0 || figures.RAMAvailableMB <= 0 || figures.RAMAvailableMB > figures.RAMGB*1024 {
		t.Fatalf("figures %+v", figures)
	}
	if figures.RAMUsedMB == nil || *figures.RAMUsedMB <= 0 || figures.CPUPercent != nil {
		t.Fatalf("figures %+v", figures)
	}
	// This loop keeps a core busy until the kernel counts time not idle since the first reading, so the CPU
	// use since then is above zero. A Mac under load adds to its counts late: for a second they may not move.
	busyAt := func() uint64 {
		times, _ := kernelCPUTimes()
		return times.Total - times.Idle
	}
	for first, started := busyAt(), time.Now(); time.Since(started) < 300*time.Millisecond || (busyAt() == first && time.Since(started) < 10*time.Second); {
	}
	if busy := sampler.Read().CPUPercent; busy == nil || *busy <= 0 || *busy > 100 {
		t.Fatalf("cpu use %v", busy)
	}
}

func TestTheVMPlatformIsOrbStackByItsKernelHyperVByItsFirmwareElseNone(t *testing.T) {
	cases := []struct{ kernelRelease, systemVendor, want string }{
		{"6.11.0-orbstack-00281-g9f2a1c0e7c1b\n", "", VMPlatformOrbStack},
		{"6.8.0-1017-azure\n", "Microsoft Corporation\n", VMPlatformHyperV},
		{"6.8.0-48-generic\n", "QEMU\n", VMPlatformNone},
		{"", "", VMPlatformNone},
	}
	for _, c := range cases {
		if got := VMPlatform(c.kernelRelease, c.systemVendor); got != c.want {
			t.Errorf("VMPlatform(%q, %q) = %q, want %q", c.kernelRelease, c.systemVendor, got, c.want)
		}
	}
}

func TestReadNamesTheVMPlatformFromProcAndSys(t *testing.T) {
	proc, sys := t.TempDir(), t.TempDir()
	_ = os.MkdirAll(filepath.Join(proc, "sys", "kernel"), 0o755)
	_ = os.MkdirAll(filepath.Join(sys, "class", "dmi", "id"), 0o755)
	_ = os.WriteFile(filepath.Join(proc, "sys", "kernel", "osrelease"), []byte("6.8.0-48-generic\n"), 0o644)
	_ = os.WriteFile(filepath.Join(sys, "class", "dmi", "id", "sys_vendor"), []byte("Microsoft Corporation\n"), 0o644)

	if got := (&Sampler{Proc: proc, Sys: sys, Disk: t.TempDir()}).Read().VMPlatform; got != VMPlatformHyperV {
		t.Fatalf("vm platform %q", got)
	}
	if got := (&Sampler{Proc: filepath.Join(proc, "none"), Disk: t.TempDir()}).Read().VMPlatform; got != VMPlatformNone {
		t.Fatalf("vm platform without /proc or /sys %q", got)
	}
}

// Windows' GetSystemTimes counts the idle time in the kernel time: the total is kernel and user.
func TestSystemTimesGiveTheCPUUse(t *testing.T) {
	if got := FiletimeTicks(1, 2); got != 1<<32+2 {
		t.Fatalf("ticks = %d", got)
	}
	before := SystemTimesCPUTimes(700, 800, 200)
	if before != (CPUTimes{Idle: 700, Total: 1000}) {
		t.Fatalf("before = %+v", before)
	}
	// 1000 ticks later, 250 of them busy (in the kernel or not), 750 idle.
	after := SystemTimesCPUTimes(700+750, 800+850, 200+150)
	if got, ok := CPUPercent(before, after); got != 25 || !ok {
		t.Fatalf("cpu = %v %v", got, ok)
	}
}

func TestMemoryInUseIsSetWhereThePlatformSaysWhatIsAvailable(t *testing.T) {
	var figures Figures
	figures.setMemory(memoryReading{total: 16 << 30, available: 6 << 30, availableKnown: true})
	if figures.RAMGB != 16 || *figures.RAMUsedMB != 10240 || figures.RAMAvailableMB != 6144 {
		t.Fatalf("figures = %+v", figures)
	}
	figures = Figures{}
	figures.setMemory(memoryReading{total: 16 << 30})
	if figures.RAMGB != 16 || figures.RAMUsedMB != nil || figures.RAMAvailableMB != 0 {
		t.Fatalf("what is available is not known: %+v", figures)
	}
	figures = Figures{}
	figures.setMemory(memoryReading{total: 1 << 30, available: 2 << 30, availableKnown: true})
	if figures.RAMUsedMB != nil {
		t.Fatalf("more available than there is: %+v", figures)
	}
}

// A sparse file takes of the disk only what was written to it.
func TestAllocatedBytesAreWhatASparseFileTakes(t *testing.T) {
	if runtime.GOOS == "windows" {
		t.Skip("counted whole there")
	}
	file, err := os.Create(filepath.Join(t.TempDir(), "sparse"))
	if err != nil {
		t.Fatal(err)
	}
	defer file.Close()
	if _, err := file.Write(make([]byte, 1<<20)); err != nil {
		t.Fatal(err)
	}
	if err := errors.Join(file.Truncate(1<<30), file.Sync()); err != nil {
		t.Fatal(err)
	}
	info, err := file.Stat()
	if err != nil {
		t.Fatal(err)
	}
	if allocated := AllocatedBytes(info); allocated < 1<<20 || allocated > 1<<28 {
		t.Fatalf("%d bytes", allocated)
	}
	if free := DiskFreeGB(); free <= 0 || free >= DiskGB() {
		t.Fatalf("%v GB free of %v", free, DiskGB())
	}
}
