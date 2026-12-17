//go:build !linux && !darwin

package sandbox

import (
	"errors"
	"net"
)

// peerUser is not known where no sandbox runs.
func peerUser(*net.UnixConn) (int, error) {
	return 0, errors.New("this system runs no sandbox")
}
