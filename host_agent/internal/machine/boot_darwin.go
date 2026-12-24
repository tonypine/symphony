package machine

import "syscall"

// BootID names the machine's current boot: another one after each restart, a power cut's included. Empty when the
// kernel does not say.
func BootID() string {
	id, err := syscall.Sysctl("kern.bootsessionuuid")
	if err != nil {
		return ""
	}
	return id
}
