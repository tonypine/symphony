//go:build !windows

package machine

import "syscall"

// disk is the size of the filesystem at path and how much of it is used, in bytes.
func disk(path string) (total, used uint64, ok bool) {
	var stat syscall.Statfs_t
	if err := syscall.Statfs(path, &stat); err != nil {
		return 0, 0, false
	}
	size := uint64(stat.Bsize)
	total = uint64(stat.Blocks) * size
	free := uint64(stat.Bfree) * size
	return total, total - free, true
}
