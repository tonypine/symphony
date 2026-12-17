package hostvm

import (
	"crypto/sha256"
	"encoding/hex"
	"fmt"
	"strings"
)

// Provisioning is what Symphony answers for a VM to be made with, in two parts run one after the other: SetUp
// installs what every VM of its platform has and holds nothing of this one, so the machine keeps a copy of the VM
// as it is after it; Identity makes the VM its host's, with a single-use token. SetUp is empty from a Symphony that
// knows no such part: Identity then installs what it needs.
type Provisioning struct{ SetUp, Identity string }

// XcodeVersion is the Xcode every Mac VM has beside its image's own, the one .xcode-version names.
const XcodeVersion = "26.6"

// setUpParts are what a set-up VM is made of: the version of a saved copy changes with any of them. Revision is raised by
// hand for a change of how the set-up does it.
var setUpParts = []string{"revision 1", "xcode " + XcodeVersion}

// SetUpVersion names what a VM is set up with: a copy saved by another version is not used.
func SetUpVersion() string {
	sum := sha256.Sum256([]byte(strings.Join(setUpParts, "\n")))
	return hex.EncodeToString(sum[:])[:12]
}

// LowDiskError refuses to make a VM on a machine with too little free disk for it.
type LowDiskError struct{ NeedGB, FreeGB int }

func (e *LowDiskError) Error() string {
	return fmt.Sprintf("the machine has %d GB of disk free and a new VM needs %d GB", e.FreeGB, e.NeedGB)
}

// CheckRoom refuses when freeGB is less than needGB; a free disk that could not be read (zero) refuses nothing.
func CheckRoom(freeGB float64, needGB int) error {
	if freeGB > 0 && freeGB < float64(needGB) {
		return &LowDiskError{NeedGB: needGB, FreeGB: int(freeGB)}
	}
	return nil
}
