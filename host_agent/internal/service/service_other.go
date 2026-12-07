//go:build !windows

package service

import "context"

// Run runs run until the process is told to stop.
func Run(run func(context.Context) error) error {
	return runProcess(run)
}
