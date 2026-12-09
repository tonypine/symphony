//go:build !windows

package runnerrelease

import (
	"archive/tar"
	"context"
	"os"
	"path/filepath"
	"syscall"
	"testing"
)

// The umask is a Unix notion: Windows has no syscall.Umask.
func TestFetchOpensTheReleaseFoldersToAllWhateverTheUmask(t *testing.T) {
	previous := syscall.Umask(0o077)
	t.Cleanup(func() { syscall.Umask(previous) })
	data := tarball(t,
		entry{name: "bin/symphony_runner", kind: tar.TypeReg, body: "#!/bin/sh\n", mode: 0o755},
		entry{name: "lib/deep/app.beam", kind: tar.TypeReg, body: "beam"},
		entry{name: "share/", kind: tar.TypeDir},
	)
	cache := &Cache{Root: filepath.Join(t.TempDir(), "runners")}
	folder, err := cache.Fetch(context.Background(), tree, platform, digest(data), writing(data))
	if err != nil {
		t.Fatal(err)
	}
	for _, name := range []string{"", "bin", "lib", "lib/deep", "share"} {
		if info, err := os.Stat(filepath.Join(folder, name)); err != nil || info.Mode().Perm() != 0o755 {
			t.Fatalf("%q: %v %v", name, info, err)
		}
	}
}
