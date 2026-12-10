//go:build darwin

package runtimecache

import "golang.org/x/sys/unix"

// cloneTree places a copy of from (a folder and all it holds, or a file) at to, which must not be
// there, as an APFS clone: no data is copied, and its links are kept as links.
func cloneTree(from, to string) error {
	return unix.Clonefile(from, to, unix.CLONE_NOFOLLOW)
}
