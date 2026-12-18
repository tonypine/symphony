//go:build !(linux || darwin)

package vmsession

import (
	"context"
	"errors"
)

// Supported says whether this VM opens live sessions: not a Windows machine.
const Supported = false

// LoginShell opens no shell here.
func LoginShell(string) func(ctx context.Context, cols, rows int) (Terminal, error) {
	return func(context.Context, int, int) (Terminal, error) { return nil, errors.New("no shell on this system") }
}
