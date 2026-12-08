//go:build !windows && !darwin && !linux

package desktop

import "errors"

// execPath has no kernel source on this system: no process is resolved, so a pass ends none.
func execPath(int) (string, error) {
	return "", errors.New("no executable path source on this system")
}
