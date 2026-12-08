//go:build linux

package desktop

import (
	"os"
	"strconv"
)

// execPath reads pid's executable path from the kernel, through /proc.
func execPath(pid int) (string, error) {
	return os.Readlink("/proc/" + strconv.Itoa(pid) + "/exe")
}
