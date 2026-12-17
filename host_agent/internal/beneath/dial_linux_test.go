package beneath

import (
	"context"
	"net"
	"os"
	"path/filepath"
	"sync/atomic"
	"testing"

	"golang.org/x/sys/unix"
)

// Two sockets of one user: what dials the one in my folder never reaches the other, however the name is swapped.
func TestADialReachesOnlyTheSocketThatWasOpened(t *testing.T) {
	root, mine, elsewhere := folders(t)
	mineAnswered, otherAnswered := accepting(t, filepath.Join(mine, "socket")), accepting(t, filepath.Join(elsewhere, "socket"))
	folder := opened(t, root, "mine")

	// Swapped once it is open.
	socket, err := folder.socket("socket")
	if err != nil {
		t.Fatal(err)
	}
	link := filepath.Join(mine, "link")
	if err := os.Symlink(filepath.Join(elsewhere, "socket"), link); err != nil {
		t.Fatal(err)
	}
	swapNames := func() error {
		return unix.Renameat2(unix.AT_FDCWD, link, unix.AT_FDCWD, filepath.Join(mine, "socket"), unix.RENAME_EXCHANGE)
	}
	if err := swapNames(); err != nil {
		t.Fatal(err)
	}
	connection, err := dialOpened(context.Background(), socket)
	if err != nil {
		t.Fatal(err)
	}
	connection.Close()
	socket.Close()
	if _, err := folder.Dial(context.Background(), "socket"); err == nil {
		t.Fatal("the link in its place was dialled")
	}
	if err := swapNames(); err != nil {
		t.Fatal(err)
	}
	if _, err := folder.Dial(context.Background(), "link"); err == nil {
		t.Fatal("a link was dialled")
	}

	// Swapped all the time.
	done, stopped := make(chan struct{}), make(chan struct{})
	go func() {
		defer close(stopped)
		for {
			select {
			case <-done:
				return
			default:
				_ = swapNames()
			}
		}
	}()
	connected := 0
	for range 5000 {
		if connection, err := folder.Dial(context.Background(), "socket"); err == nil {
			connected++
			connection.Close()
		}
	}
	close(done)
	<-stopped
	if connected == 0 {
		t.Fatal("no dial found the socket between two swaps")
	}
	if got := otherAnswered.Load(); got != 0 {
		t.Fatalf("%d of %d dials reached the other socket, %d mine", got, connected, mineAnswered.Load())
	}
}

// accepting listens at path and counts who connects.
func accepting(t *testing.T, path string) *atomic.Int64 {
	t.Helper()
	listener, err := net.Listen("unix", path)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { listener.Close() })
	var answered atomic.Int64
	go func() {
		for {
			connection, err := listener.Accept()
			if err != nil {
				return
			}
			answered.Add(1)
			connection.Close()
		}
	}()
	return &answered
}
