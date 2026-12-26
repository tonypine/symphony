package docker

import (
	"os"

	"golang.org/x/sys/unix"
)

// openFileEvents opens the system's notices of the files watchFile names: a read waits, using nothing, until one changed.
func openFileEvents() (*os.File, error) {
	descriptor, err := unix.InotifyInit1(unix.IN_NONBLOCK | unix.IN_CLOEXEC)
	if err != nil {
		return nil, os.NewSyscallError("inotify_init1", err)
	}
	return os.NewFile(uintptr(descriptor), "inotify"), nil
}

// watchFile has events tell each change of the file at path.
func watchFile(events *os.File, path string) error {
	connection, err := events.SyscallConn()
	if err != nil {
		return err
	}
	var watchErr error
	if err := connection.Control(func(descriptor uintptr) {
		_, watchErr = unix.InotifyAddWatch(int(descriptor), path, unix.IN_MODIFY)
	}); err != nil {
		return err
	}
	if watchErr != nil {
		return &os.PathError{Op: "watch", Path: path, Err: watchErr}
	}
	return nil
}
