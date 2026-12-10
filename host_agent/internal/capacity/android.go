package capacity

import (
	"os"
	"strings"
)

// CapabilityAndroidEmulator is the capability that says how a host's sandboxes run an Android
// emulator, which the android-appium adapter requires (capabilities.json, requires):
// AndroidEmulatorKVM in a Linux sandbox given /dev/kvm, AndroidEmulatorHVF on a Mac through
// Hypervisor.framework. A host that offers neither leaves it out.
const (
	CapabilityAndroidEmulator = "android-emulator"
	AndroidEmulatorKVM        = "kvm"
	AndroidEmulatorHVF        = "hvf"
)

// AndroidEmulatorProbe reads what a host has for an Android emulator.
type AndroidEmulatorProbe struct {
	// KVMDevice is Linux's KVM device (/dev/kvm), which the host's sandboxes are given.
	KVMDevice string
	// HypervisorSupport answers macOS's kern.hv_support ("1" when Hypervisor.framework runs).
	HypervisorSupport func() (string, error)
	// Emulator is the macOS host's Android SDK emulator, which its provisioning installs.
	Emulator string
}

// Offer is the android-emulator capability a host of hostKind ("linux" or "macos") offers, or ""
// when it offers none: KVM when its KVM device opens for reading and writing, Hypervisor.framework
// when the Mac supports it and has the SDK's emulator.
func (p AndroidEmulatorProbe) Offer(hostKind string) string {
	switch hostKind {
	case "linux":
		if p.KVMDevice != "" && opens(p.KVMDevice) {
			return AndroidEmulatorKVM
		}
	case "macos":
		if p.HypervisorSupport == nil || p.Emulator == "" {
			return ""
		}
		support, err := p.HypervisorSupport()
		if err != nil || strings.TrimSpace(support) != "1" {
			return ""
		}
		if info, err := os.Stat(p.Emulator); err == nil && info.Mode().IsRegular() && info.Mode()&0o111 != 0 {
			return AndroidEmulatorHVF
		}
	}
	return ""
}

func opens(device string) bool {
	file, err := os.OpenFile(device, os.O_RDWR, 0)
	if err != nil {
		return false
	}
	file.Close()
	return true
}
