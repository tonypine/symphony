//go:build !windows && !darwin

package macuser

import "syscall"

// userGroups is gid alone off macOS, where as-user runs only in tests.
func userGroups(_, gid int) error {
	return syscall.Setgroups([]int{gid})
}
