//go:build !(linux || darwin)

package main

import "os"

// carryVMSession opens no shell here: `symphony vm shell` runs on a Mac or Linux.
func carryVMSession(string) int {
	os.Stderr.WriteString("symphony: vm shell runs on a Mac or Linux\n")
	return 255
}
