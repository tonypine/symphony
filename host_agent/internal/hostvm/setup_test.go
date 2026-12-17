package hostvm

import (
	"errors"
	"os"
	"strings"
	"testing"
)

func TestTheSetUpsXcodeIsTheRepositorys(t *testing.T) {
	pinned, err := os.ReadFile("../../../.xcode-version")
	if err != nil || strings.TrimSpace(string(pinned)) != XcodeVersion {
		t.Fatalf(".xcode-version says %q (%v), the set-up %s", pinned, err, XcodeVersion)
	}
}

func TestTheSetUpsVersionChangesWithAnyPartOfIt(t *testing.T) {
	version := SetUpVersion()
	if len(version) != 12 || version != SetUpVersion() {
		t.Fatalf("version %q", version)
	}
	defer func(parts []string) { setUpParts = parts }(setUpParts)
	setUpParts = append([]string{"another"}, setUpParts...)
	if SetUpVersion() == version {
		t.Fatal("another part, the same version")
	}
}

func TestAMachineWithTooLittleDiskSaysHowMuchAVMNeeds(t *testing.T) {
	var low *LowDiskError
	if err := CheckRoom(12.7, 35); !errors.As(err, &low) || err.Error() != "the machine has 12 GB of disk free and a new VM needs 35 GB" {
		t.Fatalf("err = %v", err)
	}
	if CheckRoom(35, 35) != nil || CheckRoom(0, 35) != nil {
		t.Fatal("enough disk, or one not read, refuses nothing")
	}
}
