package machine

import (
	"encoding/binary"
	"syscall"
	"unsafe"
)

// hostVMInfo64 is mach's HOST_VM_INFO64, which vm_stat prints, and hostVMInfo64Count the words of vm_statistics64 up to
// swapped_count (its rev2): the kernel fills as many as it is asked for.
const (
	hostVMInfo64      = 4
	hostVMInfo64Count = 40
)

// vmStatistics64 is <mach/vm_statistics.h>'s, up to swapped_count. Each is a number of pages.
type vmStatistics64 struct {
	Free, Active, Inactive, Wired                                                                              uint32
	ZeroFilled, Reactivations, Pageins, Pageouts, Faults, CopyOnWriteFaults, ObjectLookups, ObjectHits, Purged uint64
	Purgeable, Speculative                                                                                     uint32
	Decompressions, Compressions, SwapIns, SwapOuts                                                            uint64
	Compressor, Throttled, FileBacked, Anonymous                                                               uint32
	UncompressedInCompressor, Swapped                                                                          uint64
}

func readVMStatistics() (vmStatistics64, bool) {
	var statistics vmStatistics64
	count := uint32(hostVMInfo64Count)
	result, _, _ := syscallSyscall6(
		hostStatistics64Address, hostPort(), hostVMInfo64, uintptr(unsafe.Pointer(&statistics)), uintptr(unsafe.Pointer(&count)), 0, 0,
	)
	return statistics, result == 0
}

// kernelMemoryInUse is a Mac's memory in use less what it can drop: the programs' own pages, the wired ones and those that
// hold compressed memory, as Activity Monitor's Memory Used.
func kernelMemoryInUse() (uint64, bool) {
	pages, ok := readVMStatistics()
	if !ok {
		return 0, false
	}
	anonymous := uint64(pages.Anonymous) - min(uint64(pages.Purgeable), uint64(pages.Anonymous))
	return (anonymous + uint64(pages.Wired) + uint64(pages.Compressor)) * uint64(syscall.Getpagesize()), true
}

// kernelSwap is what a Mac's swap files hold (vm.swapusage's xsu_used, its third number) and what was written to them.
func kernelSwap() (used, swappedOut uint64, ok bool) {
	value, err := syscall.Sysctl("vm.swapusage")
	pages, read := readVMStatistics()
	if err != nil || !read {
		return 0, 0, false
	}
	// Sysctl answers the raw value as a string and drops its last byte when that is zero.
	raw := make([]byte, 32)
	copy(raw, value)
	return binary.LittleEndian.Uint64(raw[16:]), pages.SwapOuts * uint64(syscall.Getpagesize()), true
}

var hostStatistics64Address uintptr

//go:cgo_import_dynamic libc_host_statistics64 host_statistics64 "/usr/lib/libSystem.B.dylib"
