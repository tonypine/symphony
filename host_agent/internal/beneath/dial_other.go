//go:build !linux && !windows

package beneath

import (
	"context"
	"fmt"
	"net"

	"golang.org/x/sys/unix"
)

// Dial connects to the socket name, which must be one itself. Only Linux can dial what is open: elsewhere the name
// is looked at, then dialled, so the caller must ask who answers (sandbox.DialControl) where others write in the
// folder. The sandboxes whose sockets are dialled by this alone are Linux's.
func (f *Folder) Dial(ctx context.Context, name string) (net.Conn, error) {
	if err := f.checkName(name); err != nil {
		return nil, err
	}
	var status unix.Stat_t
	if err := unix.Fstatat(f.descriptor(), name, &status, unix.AT_SYMLINK_NOFOLLOW); err != nil {
		return nil, f.failed("stat", name, err)
	}
	if status.Mode&unix.S_IFMT != unix.S_IFSOCK {
		return nil, fmt.Errorf("%s is not a socket", f.path(name))
	}
	var dialer net.Dialer
	return dialer.DialContext(ctx, "unix", f.path(name))
}
