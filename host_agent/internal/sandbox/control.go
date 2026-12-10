package sandbox

import (
	"context"
	"fmt"
	"net"
	"os"
)

// DialControl connects to the runner's control socket at path, which must be a socket itself: the
// folder it is in is the sandbox's to write, and a link there to another of the host's sockets is
// refused rather than dialed with the agent's rights.
func DialControl(ctx context.Context, path string) (net.Conn, error) {
	info, err := os.Lstat(path)
	if err != nil {
		return nil, err
	}
	if info.Mode().Type() != os.ModeSocket {
		return nil, fmt.Errorf("%s is not a socket (%s)", path, info.Mode().Type())
	}
	var dialer net.Dialer
	return dialer.DialContext(ctx, "unix", path)
}
