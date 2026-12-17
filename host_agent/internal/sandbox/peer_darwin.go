package sandbox

import (
	"net"

	"golang.org/x/sys/unix"
)

// peerUser is the user that listens at the other end of connection.
func peerUser(connection *net.UnixConn) (int, error) {
	raw, err := connection.SyscallConn()
	if err != nil {
		return 0, err
	}
	var peer *unix.Xucred
	var asked error
	if err := raw.Control(func(descriptor uintptr) {
		peer, asked = unix.GetsockoptXucred(int(descriptor), unix.SOL_LOCAL, unix.LOCAL_PEERCRED)
	}); err != nil {
		return 0, err
	}
	if asked != nil {
		return 0, asked
	}
	return int(peer.Uid), nil
}
