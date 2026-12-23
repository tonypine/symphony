//go:build !windows

package jobvm

import (
	"io/fs"
	"syscall"
)

// rootSetUID is whether info is a file root owns with its set-user-ID bit: softnet needs root to make the VM's network.
func rootSetUID(info fs.FileInfo) bool {
	stat, ok := info.Sys().(*syscall.Stat_t)
	return ok && stat.Uid == 0 && info.Mode()&fs.ModeSetuid != 0 && info.Mode().IsRegular()
}
