//go:build !windows && !darwin

package desktop

import "os"

// bootIDSource names where this boot's id is read: the kernel's UUID for it.
const bootIDSource = "/proc/sys/kernel/random/boot_id"

var readBootID = func() (string, error) {
	id, err := os.ReadFile(bootIDSource)
	return string(id), err
}

// bootStarted is when this boot started, for a log line only.
func bootStarted() string { return "at a time not read here" }
