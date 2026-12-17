package hostvm

import (
	"crypto/sha256"
	"encoding/hex"
	"fmt"
	"io/fs"

	hostagent "github.com/tonypine/symphony/host_agent"
)

// Provisioning is what Symphony answers for a VM to be made with, in two parts run one after the other: SetUp
// installs what every VM of its platform has and holds nothing of this one, so the machine keeps a copy of the VM
// as it is after it; Identity makes the VM its host's, with a single-use token. SetUp is empty from a Symphony that
// knows no such part: Identity then installs what it needs.
type Provisioning struct{ SetUp, Identity string }

// XcodeVersion is the Xcode every Mac VM has beside its image's own, the one .xcode-version names.
const XcodeVersion = "26.6"

// SetUpVersion names what a VM of system (a GOOS) is set up with, and how: it is of the set-up's own source, so a copy
// saved before any change of it is not used.
func SetUpVersion(system string) string {
	if system == "darwin" {
		return versionOf(hostagent.MacSetUp, "xcode "+XcodeVersion)
	}
	return versionOf(hostagent.LinuxSetUp, "")
}

func versionOf(sources fs.FS, pinned string) string {
	sum := sha256.New()
	fmt.Fprintln(sum, pinned)
	// Embedded files are always read.
	_ = fs.WalkDir(sources, ".", func(path string, entry fs.DirEntry, err error) error {
		if err == nil && !entry.IsDir() {
			text, _ := fs.ReadFile(sources, path)
			fmt.Fprintf(sum, "%s %d\n%s", path, len(text), text)
		}
		return err
	})
	return hex.EncodeToString(sum.Sum(nil))[:12]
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
