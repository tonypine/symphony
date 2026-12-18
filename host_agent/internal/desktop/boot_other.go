//go:build !windows && !darwin

package desktop

import (
	"fmt"
	"os"
	"strings"
)

// bootID names this boot: the kernel's own name for it.
func bootID() (string, error) {
	id, err := os.ReadFile("/proc/sys/kernel/random/boot_id")
	if err != nil {
		return "", fmt.Errorf("this boot's id: %w", err)
	}
	return strings.TrimSpace(string(id)), nil
}
