//go:build !windows

package docker

import (
	"errors"
	"os"
	"strconv"
	"syscall"
)

// userOfProcess is the user the host's process pid runs as: a container's, whatever it is called inside.
func userOfProcess(pid int) (int, error) {
	info, err := os.Stat("/proc/" + strconv.Itoa(pid))
	if err != nil {
		return 0, err
	}
	owner, ok := info.Sys().(*syscall.Stat_t)
	if !ok {
		return 0, errors.New("/proc does not say whose the process is")
	}
	return int(owner.Uid), nil
}

// fileGroup is the group that owns a file.
func fileGroup(info os.FileInfo) (uint32, bool) {
	owner, ok := info.Sys().(*syscall.Stat_t)
	if !ok {
		return 0, false
	}
	return owner.Gid, true
}
