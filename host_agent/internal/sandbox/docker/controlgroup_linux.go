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

// writeWaiting writes content to the control file at path and waits until the system has done what it asks. Go's own files
// don't wait (O_NONBLOCK), and the system then only sets a lower memory.max: a sandbox above it that asks for nothing more
// would keep all it has.
func writeWaiting(path, content string) error {
	descriptor, err := unix.Open(path, unix.O_WRONLY|unix.O_TRUNC|unix.O_CLOEXEC, 0)
	if err != nil {
		return &os.PathError{Op: "open", Path: path, Err: err}
	}
	defer unix.Close(descriptor)
	if _, err := unix.Write(descriptor, []byte(content)); err != nil {
		return &os.PathError{Op: "write", Path: path, Err: err}
	}
	return nil
}
