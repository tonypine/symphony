package vmusage

import (
	"time"

	"golang.org/x/sys/unix"
)

// bootTime is when the Mac or the VM started; the zero time when the kernel does not say.
func bootTime() time.Time {
	at, err := unix.SysctlTimeval("kern.boottime")
	if err != nil {
		return time.Time{}
	}
	return time.Unix(at.Unix())
}
