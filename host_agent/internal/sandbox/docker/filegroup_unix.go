//go:build !windows

package docker

import (
	"os"
	"syscall"
)

// fileGroup is the group that owns a file.
func fileGroup(info os.FileInfo) (uint32, bool) {
	owner, ok := info.Sys().(*syscall.Stat_t)
	if !ok {
		return 0, false
	}
	return owner.Gid, true
}
