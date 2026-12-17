//go:build !windows

package sandbox

import (
	"context"
	"net"

	"github.com/tonypine/symphony/host_agent/internal/beneath"
)

// DialControlIn connects to the runner's control socket name in the ticket's folder under root. Only the ticket
// writes there, and on Linux what is dialled is the socket that was opened in it, whatever takes its name since.
func DialControlIn(ctx context.Context, root, ticket, name string) (net.Conn, error) {
	folder, err := beneath.Open(root, ticket)
	if err != nil {
		return nil, err
	}
	defer folder.Close()
	return folder.Dial(ctx, name)
}
