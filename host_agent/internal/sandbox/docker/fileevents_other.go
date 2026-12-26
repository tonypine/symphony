//go:build !linux

package docker

import (
	"errors"
	"os"
)

// Control groups are Linux's: no other host holds its sandboxes together.
func openFileEvents() (*os.File, error) {
	return nil, errors.ErrUnsupported
}

func watchFile(*os.File, string) error { return errors.ErrUnsupported }
