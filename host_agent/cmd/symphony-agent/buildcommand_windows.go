package main

import "os"

// A Windows machine runs its sandboxes and jobs in its Linux VM, whose own agent has the build store's command.
const buildCommandName = "symphony-build"

func runBuild([]string) int {
	os.Stderr.WriteString("symphony-build runs in a ticket's sandbox or a GitHub job, never on Windows itself\n")
	return 2
}
