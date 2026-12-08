//go:build !windows

package console

import "os/exec"

// HideWindow changes nothing: only Windows opens a window for a console program.
func HideWindow(*exec.Cmd) {}
