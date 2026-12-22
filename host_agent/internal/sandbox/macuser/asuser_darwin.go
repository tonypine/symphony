//go:build darwin

package macuser

import (
	"syscall"
	"unsafe"
)

// userGroups gives the process gid, and has macOS resolve the user's other groups as it does for a login (initgroups:
// uid is the one whose memberships count). A process with fewer groups than the user's own reaches less of what the
// user runs: macOS gives a task's port only to a process holding every group of the task's, so the desktop user's
// step could not sample, nor debug, an app Launch Services started for it, with all of the user's groups.
func userGroups(uid, gid int) error {
	groups := []int32{int32(gid)}
	if _, _, errno := syscall.Syscall(syscall.SYS_INITGROUPS, uintptr(len(groups)), uintptr(unsafe.Pointer(&groups[0])), uintptr(uid)); errno != 0 {
		return errno
	}
	return nil
}
