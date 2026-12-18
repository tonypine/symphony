//go:build !windows

package usage

import (
	"io/fs"
	"syscall"
)

// onDisk is the disk the file takes: the blocks it has, not its length, which a sparse file does not fill.
func onDisk(info fs.FileInfo) uint64 {
	if stat, ok := info.Sys().(*syscall.Stat_t); ok {
		return uint64(stat.Blocks) * 512
	}
	return uint64(info.Size())
}
