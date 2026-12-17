package machine

import (
	"sync"
	"syscall"
	"unsafe"
)

// hostCPULoadInfo is mach's HOST_CPU_LOAD_INFO: the host's ticks since it started, in the order of CPU_STATE_USER,
// CPU_STATE_SYSTEM, CPU_STATE_IDLE and CPU_STATE_NICE.
const hostCPULoadInfo = 3

// hostPort is this process's right to the host's port, asked for once: each mach_host_self takes another.
var hostPort = sync.OnceValue(func() uintptr {
	port, _, _ := syscallSyscall(machHostSelfAddress, 0, 0, 0)
	return port
})

// kernelCPUTimes is a Mac's cumulative idle and total CPU time over all its cores, from the kernel's host_statistics, as
// top reads it. Each count is 32 bits and starts over, after some weeks on many cores: the reading after that is lower
// than the one before it, and says no CPU use.
func kernelCPUTimes() (CPUTimes, bool) {
	var ticks [4]uint32
	count := uint32(len(ticks))
	result, _, _ := syscallSyscall6(
		hostStatisticsAddress, hostPort(), hostCPULoadInfo, uintptr(unsafe.Pointer(&ticks)), uintptr(unsafe.Pointer(&count)), 0, 0,
	)
	if result != 0 || count != uint32(len(ticks)) {
		return CPUTimes{}, false
	}
	times := CPUTimes{Idle: uint64(ticks[2])}
	for _, state := range ticks {
		times.Total += uint64(state)
	}
	return times, true
}

// The agent is built without cgo, so it calls the system's library as golang.org/x/sys/unix does: by the runtime's
// own call into a trampoline (cputimes_darwin.s) to each function.

//go:linkname syscallSyscall syscall.syscall
func syscallSyscall(function, a1, a2, a3 uintptr) (r1, r2 uintptr, err syscall.Errno)

//go:linkname syscallSyscall6 syscall.syscall6
func syscallSyscall6(function, a1, a2, a3, a4, a5, a6 uintptr) (r1, r2 uintptr, err syscall.Errno)

var machHostSelfAddress, hostStatisticsAddress uintptr

//go:cgo_import_dynamic libc_mach_host_self mach_host_self "/usr/lib/libSystem.B.dylib"
//go:cgo_import_dynamic libc_host_statistics host_statistics "/usr/lib/libSystem.B.dylib"
