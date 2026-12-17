package machine

import (
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"sync"
	"testing"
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
	if got := CPUPercent(before, after); got != 10 {
		t.Fatalf("cpu = %v", got)
	}
	if got := CPUPercent(after, before); got != 0 {
		t.Fatalf("backwards cpu = %v", got)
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
	if first.VCPU != runtime.NumCPU() || first.RAMGB != 7.8 || first.RAMUsedMB != 912.1 || first.CPUPercent != 0 {
		t.Fatalf("first = %+v", first)
	}
	if first.DiskGB <= 0 || first.DiskUsedGB <= 0 || first.DiskFreeGB <= 0 {
		t.Fatalf("disk = %+v", first)
	}
	// The free space is what the used space leaves of the disk.
	if gap := first.DiskGB - first.DiskUsedGB - first.DiskFreeGB; gap > 0.2 || gap < -0.2 {
		t.Fatalf("free disk = %+v", first)
	}
	_ = os.WriteFile(filepath.Join(proc, "stat"), []byte("cpu  200 0 200 1500 100 0 0 0 0 0\n"), 0o644)
	if second := sampler.Read(); second.CPUPercent != 20 {
		t.Fatalf("second = %+v", second)
	}

	none := (&Sampler{Proc: filepath.Join(proc, "none"), Disk: filepath.Join(proc, "none")}).Read()
	// Without /proc a Mac or a Windows machine still has its memory, from the kernel.
	kernelSays := runtime.GOOS == "darwin" || runtime.GOOS == "windows"
	if (none.RAMGB != 0) != kernelSays || none.DiskGB != 0 || none.CPUPercent != 0 {
		t.Fatalf("none = %+v", none)
	}
}

// A Mac has no /proc: its memory comes from the kernel (hw.memsize, kern.memorystatus_level).
func TestAMacReadsItsMemoryWithoutProc(t *testing.T) {
	if runtime.GOOS != "darwin" {
		t.Skip("macOS only")
	}
	figures := (&Sampler{Proc: t.TempDir(), Disk: "/"}).Read()
	if figures.RAMGB <= 0 || figures.VCPU <= 0 || figures.RAMAvailableMB <= 0 || figures.RAMAvailableMB > figures.RAMGB*1024 {
		t.Fatalf("figures %+v", figures)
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
	if got := CPUPercent(before, after); got != 25 {
		t.Fatalf("cpu = %v", got)
	}
}

func TestMemoryInUseIsSetWhereThePlatformSaysWhatIsAvailable(t *testing.T) {
	var figures Figures
	figures.setMemory(memoryReading{total: 16 << 30, available: 6 << 30, availableKnown: true})
	if figures.RAMGB != 16 || figures.RAMUsedMB != 10240 || figures.RAMAvailableMB != 6144 {
		t.Fatalf("figures = %+v", figures)
	}
	figures = Figures{}
	figures.setMemory(memoryReading{total: 16 << 30})
	if figures.RAMGB != 16 || figures.RAMUsedMB != 0 || figures.RAMAvailableMB != 0 {
		t.Fatalf("what is available is not known: %+v", figures)
	}
	figures = Figures{}
	figures.setMemory(memoryReading{total: 1 << 30, available: 2 << 30, availableKnown: true})
	if figures.RAMUsedMB != 0 {
		t.Fatalf("more available than there is: %+v", figures)
	}
}
