//go:build darwin

package desktop

import (
	"time"

	"golang.org/x/sys/unix"
)

// bootIDSource names where this boot's id is read: macOS gives each boot a UUID of its own, which a clock step does not move
// (kern.boottime does).
const bootIDSource = "kern.bootsessionuuid"

var readBootID = func() (string, error) { return unix.Sysctl(bootIDSource) }

// bootStarted is when this boot started, for a log line only: a clock step moves it.
func bootStarted() string {
	started, err := unix.SysctlTimeval("kern.boottime")
	if err != nil {
		return "at a time not known: " + err.Error()
	}
	return time.Unix(started.Sec, int64(started.Usec)*1000).UTC().Format(time.RFC3339)
}
