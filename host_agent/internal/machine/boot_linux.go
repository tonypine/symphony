package machine

import (
	"os"
	"strings"
)

// BootID names the machine's current boot: another one after each restart, a power cut's included. Empty when the
// kernel does not say.
func BootID() string {
	id, err := os.ReadFile("/proc/sys/kernel/random/boot_id")
	if err != nil {
		return ""
	}
	return strings.TrimSpace(string(id))
}
