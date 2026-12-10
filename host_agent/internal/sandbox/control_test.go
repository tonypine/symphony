//go:build !windows

package sandbox

import (
	"context"
	"net"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestDialControlDialsASocketAndRefusesALinkOrAFile(t *testing.T) {
	folder, err := os.MkdirTemp(shortTempRoot(), "ctl")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { os.RemoveAll(folder) })
	hostSocket := filepath.Join(folder, "host.sock")
	listener, err := net.Listen("unix", hostSocket)
	if err != nil {
		t.Fatal(err)
	}
	defer listener.Close()
	ctx := context.Background()

	connection, err := DialControl(ctx, hostSocket)
	if err != nil {
		t.Fatal(err)
	}
	connection.Close()

	link := filepath.Join(folder, "control.sock")
	if err := os.Symlink(hostSocket, link); err != nil {
		t.Fatal(err)
	}
	if _, err := DialControl(ctx, link); err == nil || !strings.Contains(err.Error(), "is not a socket") {
		t.Fatalf("a link to a host socket was dialed: %v", err)
	}
	file := filepath.Join(folder, "file")
	if err := os.WriteFile(file, nil, 0o600); err != nil {
		t.Fatal(err)
	}
	if _, err := DialControl(ctx, file); err == nil {
		t.Fatal("a file was dialed")
	}
	if _, err := DialControl(ctx, filepath.Join(folder, "none")); err == nil {
		t.Fatal("a missing socket was dialed")
	}
}

// shortTempRoot is where a test makes a folder for Unix sockets: $TMPDIR when it is short (a
// sandbox's), else /tmp, since a Mac's own TMPDIR leaves too little of sun_path's 104 bytes.
func shortTempRoot() string {
	if root := os.TempDir(); len(root) <= 32 {
		return root
	}
	return "/tmp"
}
