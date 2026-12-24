//go:build !darwin

package vmusage

import "time"

// bootTime: only a Mac's VMs are asked for their diagnostics.
func bootTime() time.Time { return time.Time{} }
