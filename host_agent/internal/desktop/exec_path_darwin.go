//go:build darwin

package desktop

import (
	"bytes"
	"errors"
	"path/filepath"

	"golang.org/x/sys/unix"
)

// execPath reads pid's executable path from the kernel: KERN_PROCARGS2 holds argc, then the path
// the process was executed from, then its arguments. That path is the one given to exec, so its
// symlinks are resolved: a link under a system folder to an app elsewhere names the app.
func execPath(pid int) (string, error) {
	args, err := unix.SysctlRaw("kern.procargs2", pid)
	if err != nil {
		return "", err
	}
	path, err := execPathOfProcargs(args)
	if err != nil {
		return "", err
	}
	if resolved, err := filepath.EvalSymlinks(path); err == nil {
		return resolved, nil
	}
	return path, nil
}

// execPathOfProcargs takes the exec path out of a KERN_PROCARGS2 buffer: past the 4-byte argc, up
// to the first NUL.
func execPathOfProcargs(args []byte) (string, error) {
	if len(args) < 4 {
		return "", errors.New("procargs2 holds no argc")
	}
	path, _, found := bytes.Cut(args[4:], []byte{0})
	if !found || len(path) == 0 {
		return "", errors.New("procargs2 holds no exec path")
	}
	return string(path), nil
}
