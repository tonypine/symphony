//go:build linux || darwin

package main

import (
	"context"
	"os"

	"github.com/tonypine/symphony/host_agent/internal/vmsessioncli"
)

// carryVMSession is the person's end of `symphony vm shell`, with the launcher's session file at path.
func carryVMSession(path string) int {
	session, err := vmsessioncli.ReadSession(path)
	if err != nil {
		os.Stderr.WriteString("symphony: " + err.Error() + "\n")
		return vmsessioncli.StatusLost
	}
	status, why := vmsessioncli.Carry(context.Background(), session, vmsessioncli.NewConsole(), os.Stdin, os.Stdout)
	if why != "" {
		os.Stderr.WriteString(why + "\n")
	}
	return status
}
