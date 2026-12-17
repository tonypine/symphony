// Package beneath works in folders that someone other than the agent writes; a Windows machine has none.
package beneath

import (
	"errors"
	"net"
)

// Listen is a host's with sandboxes: never a Windows machine's.
func Listen(string, func(socket string) error) (net.Listener, error) {
	return nil, errors.New("a Windows machine runs no sandbox")
}
