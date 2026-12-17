package hostvm

import (
	"errors"
	"os"
	"strings"
	"testing"
	"testing/fstest"
)

func TestTheSetUpsXcodeIsTheRepositorys(t *testing.T) {
	pinned, err := os.ReadFile("../../../.xcode-version")
	if err != nil || strings.TrimSpace(string(pinned)) != XcodeVersion {
		t.Fatalf(".xcode-version says %q (%v), the set-up %s", pinned, err, XcodeVersion)
	}
}

func TestTheSetUpsVersionChangesWithAnyPartOfIt(t *testing.T) {
	mac, linux := SetUpVersion("darwin"), SetUpVersion("linux")
	if len(mac) != 12 || mac == linux || mac != SetUpVersion("darwin") {
		t.Fatalf("versions %q and %q", mac, linux)
	}
	source := func(text string) fstest.MapFS { return fstest.MapFS{"set/up.go": {Data: []byte(text)}} }
	version := versionOf(source("install jq"), "xcode 1")
	for what, other := range map[string]string{
		"what it does": versionOf(source("install yq"), "xcode 1"),
		"its Xcode":    versionOf(source("install jq"), "xcode 2"),
		"another file": versionOf(fstest.MapFS{"set/up.go": {Data: []byte("install jq")}, "set/more.go": {}}, "xcode 1"),
	} {
		if other == version {
			t.Errorf("%s changed, the version did not", what)
		}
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
