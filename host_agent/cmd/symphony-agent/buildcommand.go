//go:build unix

package main

import (
	"os"

	"github.com/tonypine/symphony/host_agent/internal/buildstore"
)

const buildCommandName = buildstore.CommandName

func runBuild(arguments []string) int {
	return buildstore.Main(arguments, os.Stdin, os.Stdout, os.Stderr)
}
