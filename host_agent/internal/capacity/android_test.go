package capacity

import (
	"errors"
	"os"
	"path/filepath"
	"testing"
)

func TestALinuxHostWhoseKVMDeviceOpensOffersKVM(t *testing.T) {
	device := filepath.Join(t.TempDir(), "kvm")
	if err := os.WriteFile(device, nil, 0o600); err != nil {
		t.Fatal(err)
	}
	if got := (AndroidEmulatorProbe{KVMDevice: device}).Offer("linux"); got != AndroidEmulatorKVM {
		t.Fatalf("offer %q", got)
	}
	if got := (AndroidEmulatorProbe{KVMDevice: device + "-missing"}).Offer("linux"); got != "" {
		t.Fatalf("offer without the device %q", got)
	}
}

func TestAMacWithHypervisorFrameworkAndTheSDKsEmulatorOffersHVF(t *testing.T) {
	emulator := filepath.Join(t.TempDir(), "emulator")
	if err := os.WriteFile(emulator, nil, 0o755); err != nil {
		t.Fatal(err)
	}
	supported := func() (string, error) { return "1\n", nil }
	if got := (AndroidEmulatorProbe{HypervisorSupport: supported, Emulator: emulator}).Offer("macos"); got != AndroidEmulatorHVF {
		t.Fatalf("offer %q", got)
	}
	for name, probe := range map[string]AndroidEmulatorProbe{
		"no emulator":          {HypervisorSupport: supported, Emulator: emulator + "-missing"},
		"no hypervisor":        {HypervisorSupport: func() (string, error) { return "0\n", nil }, Emulator: emulator},
		"an unreadable sysctl": {HypervisorSupport: func() (string, error) { return "", errors.New("unknown oid") }, Emulator: emulator},
		"nothing to ask":       {Emulator: emulator},
	} {
		if got := probe.Offer("macos"); got != "" {
			t.Errorf("%s: offer %q", name, got)
		}
	}
}

func TestAnyOtherSystemOffersNoEmulator(t *testing.T) {
	probe := AndroidEmulatorProbe{KVMDevice: os.DevNull, HypervisorSupport: func() (string, error) { return "1", nil }, Emulator: os.DevNull}
	if got := probe.Offer("windows"); got != "" {
		t.Fatalf("offer %q", got)
	}
}
