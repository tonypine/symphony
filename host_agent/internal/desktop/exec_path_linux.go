//go:build linux

package desktop

import (
	"os"
	"path/filepath"
	"strconv"
	"strings"
)

// execPath reads pid's executable path from the kernel, through /proc.
// A binary deleted since its exec reads with " (deleted)" after its path.
func execPath(pid int) (string, error) {
	path, err := os.Readlink("/proc/" + strconv.Itoa(pid) + "/exe")
	if err != nil {
		return "", err
	}
	return resolvedExecPath(strings.TrimSuffix(path, " (deleted)"), filepath.EvalSymlinks)
}
