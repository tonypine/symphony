package sandbox

import (
	"context"
	"errors"
	"net"
)

// DialControlIn is a host's with sandboxes: never a Windows machine's.
func DialControlIn(context.Context, string, string, string) (net.Conn, error) {
	return nil, errors.New("a Windows machine runs no sandbox")
}
