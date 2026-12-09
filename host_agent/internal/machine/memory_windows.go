package machine

import (
	"unsafe"

	"golang.org/x/sys/windows"
)

// memoryStatus is Windows' MEMORYSTATUSEX.
type memoryStatus struct {
	Length               uint32
	MemoryLoad           uint32
	TotalPhys            uint64
	AvailPhys            uint64
	TotalPageFile        uint64
	AvailPageFile        uint64
	TotalVirtual         uint64
	AvailVirtual         uint64
	AvailExtendedVirtual uint64
}

var (
	kernel32             = windows.NewLazySystemDLL("kernel32.dll")
	globalMemoryStatusEx = kernel32.NewProc("GlobalMemoryStatusEx")
	getSystemTimes       = kernel32.NewProc("GetSystemTimes")
)

// kernelMemory is the machine's physical memory and how much of it is available, from Windows: it
// has no /proc.
func kernelMemory() (memoryReading, bool) {
	status := memoryStatus{Length: uint32(unsafe.Sizeof(memoryStatus{}))}
	if ok, _, _ := globalMemoryStatusEx.Call(uintptr(unsafe.Pointer(&status))); ok == 0 {
		return memoryReading{}, false
	}
	return memoryReading{total: status.TotalPhys, available: status.AvailPhys, availableKnown: true}, true
}

// kernelCPUTimes is the machine's cumulative idle and total CPU time over all its cores, from
// Windows' GetSystemTimes.
func kernelCPUTimes() (CPUTimes, bool) {
	var idle, kernel, user windows.Filetime
	if ok, _, _ := getSystemTimes.Call(uintptr(unsafe.Pointer(&idle)), uintptr(unsafe.Pointer(&kernel)), uintptr(unsafe.Pointer(&user))); ok == 0 {
		return CPUTimes{}, false
	}
	return SystemTimesCPUTimes(
		FiletimeTicks(idle.HighDateTime, idle.LowDateTime),
		FiletimeTicks(kernel.HighDateTime, kernel.LowDateTime),
		FiletimeTicks(user.HighDateTime, user.LowDateTime),
	), true
}
