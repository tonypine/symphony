//go:build darwin

package desktop

import (
	"fmt"

	"golang.org/x/sys/unix"
)

// bootID names this boot: the time the kernel says it started (kern.boottime).
func bootID() (string, error) {
	started, err := unix.SysctlTimeval("kern.boottime")
	if err != nil {
		return "", fmt.Errorf("the time this host started (kern.boottime): %w", err)
	}
	return fmt.Sprintf("%d.%06d", started.Sec, started.Usec), nil
}
