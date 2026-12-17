package sandbox

import (
	"context"
	"fmt"
	"net"
	"os"
)

// DialControl connects to the runner's control socket at path, which must be a socket itself and have
// user, the sandbox's own, at its other end: the folder it is in is the sandbox's to write, so the path
// says nothing of who answers there. Nothing is written to anyone else.
func DialControl(ctx context.Context, path string, user int) (net.Conn, error) {
	info, err := os.Lstat(path)
	if err != nil {
		return nil, err
	}
	if info.Mode().Type() != os.ModeSocket {
		return nil, fmt.Errorf("%s is not a socket (%s)", path, info.Mode().Type())
	}
	var dialer net.Dialer
	connection, err := dialer.DialContext(ctx, "unix", path)
	if err != nil {
		return nil, err
	}
	peer, err := peerUser(connection.(*net.UnixConn))
	if err == nil && peer != user {
		err = fmt.Errorf("%s is answered by user %d, not by its sandbox's, %d", path, peer, user)
	}
	if err != nil {
		connection.Close()
		return nil, err
	}
	return connection, nil
}
