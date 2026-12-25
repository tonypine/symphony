//go:build !windows

package machine

import (
	"path/filepath"
	"testing"
)

// A folder on no file system of its own answers nothing: its numbers would be those of the disk it is on.
func TestOnlyAFileSystemMountedAtThePathIsMeasured(t *testing.T) {
	folder := t.TempDir()
	for _, path := range []string{folder, filepath.Join(folder, "missing")} {
		if use, mounted := MountedUse(path); mounted {
			t.Fatalf("%s: %+v", path, use)
		}
	}
	if use, mounted := MountedUse("/dev"); !mounted || use.SizeBytes < use.UsedBytes || use.Inodes < use.UsedInodes {
		t.Fatalf("/dev: %+v, mounted %t", use, mounted)
	}
}
