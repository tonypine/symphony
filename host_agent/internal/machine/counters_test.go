package machine

import (
	"os"
	"path/filepath"
	"testing"
)

func TestALinuxHostsCountersAreReadFromProc(t *testing.T) {
	proc := t.TempDir()
	for name, text := range map[string]string{
		"stat": stat, "meminfo": meminfo + "SwapTotal: 2048 kB\nSwapFree: 1024 kB\n", "vmstat": "pswpin 1\npswpout 3\n",
	} {
		if err := os.WriteFile(filepath.Join(proc, name), []byte(text), 0o644); err != nil {
			t.Fatal(err)
		}
	}
	read := (&Sampler{Proc: proc, Disk: "/"}).ReadCounters()
	if !read.CPUKnown || read.CPU != (CPUTimes{Idle: 800, Total: 1000}) || !read.SwapKnown || read.SwapUsedBytes != 1<<20 || read.SwappedOutBytes != 3*uint64(os.Getpagesize()) {
		t.Fatalf("read %+v", read)
	}
	if !read.MemoryKnown || read.MemoryBytes != 8131148<<10 || read.MemoryUsedBytes > read.MemoryBytes {
		t.Fatalf("read %+v", read)
	}
	if err := os.Remove(filepath.Join(proc, "vmstat")); err != nil {
		t.Fatal(err)
	}
	if read := (&Sampler{Proc: proc, Disk: "/"}).ReadCounters(); read.SwapKnown {
		t.Fatalf("read %+v", read)
	}
	if numbers := ReadNamedNumbers(filepath.Join(proc, "none")); numbers != nil {
		t.Fatalf("a file that is not there says %v", numbers)
	}
}

// On the machine the tests run on, whichever it is.
func TestThisMachinesCountersAreRead(t *testing.T) {
	read := New().ReadCounters()
	if !read.CPUKnown || !read.MemoryKnown || !read.DiskKnown || read.MemoryUsedBytes == 0 || read.MemoryUsedBytes > read.MemoryBytes || Cores() < 1 {
		t.Fatalf("read %+v", read)
	}
}
