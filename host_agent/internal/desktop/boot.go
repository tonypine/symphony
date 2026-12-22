//go:build !windows

package desktop

import (
	"fmt"
	"strings"
)

// bootID names this boot: the kernel's UUID for it (bootIDSource). One that cannot be read or is no UUID is an error.
func bootID() (string, error) {
	read, err := readBootID()
	if err != nil {
		return "", fmt.Errorf("this boot's id (%s): %w", bootIDSource, err)
	}
	id := strings.TrimSpace(read)
	if !isUUID(id) {
		return "", fmt.Errorf("this boot's id (%s) is not a UUID: %q", bootIDSource, id)
	}
	return strings.ToUpper(id), nil
}

// isUUID: 8-4-4-4-12 hexadecimal digits.
func isUUID(text string) bool {
	if len(text) != 36 {
		return false
	}
	for at, character := range text {
		switch {
		case at == 8 || at == 13 || at == 18 || at == 23:
			if character != '-' {
				return false
			}
		case !strings.ContainsRune("0123456789abcdefABCDEF", character):
			return false
		}
	}
	return true
}
