//go:build !windows

package apply

import (
	"io/fs"
	"syscall"
)

// owner is the user and group info's file belongs to.
func owner(info fs.FileInfo) (uid, gid int) {
	if stat, ok := info.Sys().(*syscall.Stat_t); ok {
		return int(stat.Uid), int(stat.Gid)
	}
	return -1, -1
}
