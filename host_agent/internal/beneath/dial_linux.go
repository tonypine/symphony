package beneath

import (
	"context"
	"fmt"
	"net"
	"os"
	"strconv"

	"golang.org/x/sys/unix"
)

// Dial connects to the socket name, which must be one itself. What is dialled is what was opened, so whatever
// takes the name meanwhile is not.
func (f *Folder) Dial(ctx context.Context, name string) (net.Conn, error) {
	socket, err := f.socket(name)
	if err != nil {
		return nil, err
	}
	defer socket.Close()
	return dialOpened(ctx, socket)
}

func dialOpened(ctx context.Context, socket *os.File) (net.Conn, error) {
	var dialer net.Dialer
	return dialer.DialContext(ctx, "unix", "/proc/self/fd/"+strconv.Itoa(int(socket.Fd())))
}

// socket opens the socket name, only to name it.
func (f *Folder) socket(name string) (*os.File, error) {
	if err := f.checkName(name); err != nil {
		return nil, err
	}
	descriptor, err := unix.Openat(f.descriptor(), name, unix.O_PATH|unix.O_NOFOLLOW|unix.O_CLOEXEC, 0)
	if err != nil {
		return nil, f.failed("open", name, err)
	}
	socket := os.NewFile(uintptr(descriptor), f.path(name))
	var status unix.Stat_t
	if err := unix.Fstat(descriptor, &status); err != nil {
		socket.Close()
		return nil, f.failed("stat", name, err)
	}
	if status.Mode&unix.S_IFMT != unix.S_IFSOCK {
		socket.Close()
		return nil, fmt.Errorf("%s is not a socket", f.path(name))
	}
	return socket, nil
}
