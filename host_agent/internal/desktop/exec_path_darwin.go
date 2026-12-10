//go:build darwin

package desktop

import (
	"bytes"
	"errors"
	"path/filepath"
	"unsafe"

	"golang.org/x/sys/unix"
)

// proc_pidpath's call: proc_info(PROC_INFO_CALL_PIDINFO, pid, PROC_PIDPATHINFO, 0, buffer, size),
// from <sys/proc_info.h>.
const (
	procInfoCallPIDInfo   = 2
	procPIDPathInfo       = 11
	procPIDPathInfoMaxLen = 4 * unix.PathMax
)

// execPath reads pid's executable path from the kernel. proc_pidpath answers the absolute path
// of the executable's vnode, whatever path or argv[0] the process was started with; when it fails,
// KERN_PROCARGS2's exec_path (the path given to exec, possibly relative) is judged instead, by
// resolvedExecPath.
func execPath(pid int) (string, error) {
	if path, err := procPIDPath(pid); err == nil {
		return resolvedExecPath(path, filepath.EvalSymlinks)
	}
	args, err := unix.SysctlRaw("kern.procargs2", pid)
	if err != nil {
		return "", err
	}
	path, err := execPathOfProcargs(args)
	if err != nil {
		return "", err
	}
	return resolvedExecPath(path, filepath.EvalSymlinks)
}

// procPIDPath is libproc's proc_pidpath, through the proc_info system call (no cgo).
func procPIDPath(pid int) (string, error) {
	buffer := make([]byte, procPIDPathInfoMaxLen)
	//nolint:staticcheck // proc_info has no libSystem wrapper in x/sys; the syscall is stable.
	_, _, errno := unix.Syscall6(unix.SYS_PROC_INFO, procInfoCallPIDInfo, uintptr(pid), procPIDPathInfo, 0,
		uintptr(unsafe.Pointer(&buffer[0])), uintptr(len(buffer)))
	if errno != 0 {
		return "", errno
	}
	// The call answers 0, as libproc's proc_pidpath reads it: the path is the buffer up to its NUL.
	path, _, _ := bytes.Cut(buffer, []byte{0})
	if len(path) == 0 {
		return "", errors.New("proc_pidpath answered no path")
	}
	return string(path), nil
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
