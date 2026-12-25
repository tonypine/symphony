//go:build !windows

package machine

import (
	"os"
	"path/filepath"
	"syscall"
)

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

// MountedUse is the use of the file system mounted at path, false when none is. What the system keeps for itself counts as
// used by no one and as no room: a program that is not its own can't write there.
func MountedUse(path string) (FileSystemUse, bool) {
	var mounted, parent syscall.Stat_t
	if syscall.Stat(path, &mounted) != nil || syscall.Stat(filepath.Dir(path), &parent) != nil || mounted.Dev == parent.Dev {
		return FileSystemUse{}, false
	}
	var stat syscall.Statfs_t
	if syscall.Statfs(path, &stat) != nil {
		return FileSystemUse{}, false
	}
	usedBlocks := int64(stat.Blocks) - int64(stat.Bfree)
	return FileSystemUse{
		UsedBytes:  usedBlocks * int64(stat.Bsize),
		SizeBytes:  (usedBlocks + int64(stat.Bavail)) * int64(stat.Bsize),
		UsedInodes: int64(stat.Files) - int64(stat.Ffree),
		Inodes:     int64(stat.Files),
	}, true
}

// AllocatedBytes is what the file of info takes of the disk: less than its size when it is sparse.
func AllocatedBytes(info os.FileInfo) int64 {
	if stat, ok := info.Sys().(*syscall.Stat_t); ok {
		return int64(stat.Blocks) * 512
	}
	return info.Size()
}
