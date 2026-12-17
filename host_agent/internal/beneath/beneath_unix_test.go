//go:build !windows

package beneath

import (
	"errors"
	"io/fs"
	"net"
	"os"
	"path/filepath"
	"testing"
)

// folders are root, with the folder mine in it and elsewhere beside it, under a path short enough for a socket's.
func folders(t *testing.T) (root, mine, elsewhere string) {
	t.Helper()
	root, err := os.MkdirTemp("/tmp", "bnt")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { os.RemoveAll(root) })
	mine, elsewhere = filepath.Join(root, "mine"), filepath.Join(root, "elsewhere")
	for _, folder := range []string{mine, elsewhere} {
		if err := os.Mkdir(folder, 0o700); err != nil {
			t.Fatal(err)
		}
	}
	return root, mine, elsewhere
}

// swap puts a link to target where path was.
func swap(t *testing.T, path, target string) {
	t.Helper()
	if err := os.Rename(path, path+".before"); err != nil && !errors.Is(err, fs.ErrNotExist) {
		t.Fatal(err)
	}
	if err := os.Symlink(target, path); err != nil {
		t.Fatal(err)
	}
}

func opened(t *testing.T, root string, steps ...string) *Folder {
	t.Helper()
	folder, err := Open(root, steps...)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { folder.Close() })
	return folder
}

func TestNoStepIsALink(t *testing.T) {
	root, mine, elsewhere := folders(t)
	if err := os.Mkdir(filepath.Join(elsewhere, "in"), 0o700); err != nil {
		t.Fatal(err)
	}
	opened(t, root, "elsewhere", "in")
	swap(t, mine, elsewhere)
	if _, err := Open(root, "mine", "in"); err == nil {
		t.Error("a link was followed on the way")
	}
	if _, err := Open(root, "mine"); err == nil {
		t.Error("a link was opened")
	}
	if _, _, err := opened(t, root).Make("mine"); err == nil {
		t.Error("a link passed for the folder made")
	}
	if _, err := Open(root, "none"); !errors.Is(err, fs.ErrNotExist) {
		t.Errorf("a step not there: %v", err)
	}
}

// What is done in an open folder stays in it, though its path leads elsewhere by then.
func TestASwappedFolderChangesNothingElsewhere(t *testing.T) {
	root, mine, elsewhere := folders(t)
	for _, folder := range []string{mine, elsewhere} {
		if err := os.WriteFile(filepath.Join(folder, "kept"), nil, 0o600); err != nil {
			t.Fatal(err)
		}
	}
	folder := opened(t, root, "mine")
	swap(t, mine, elsewhere)
	made, isNew, err := folder.Make("sub")
	if err != nil || !isNew {
		t.Fatalf("made %v, %v", isNew, err)
	}
	made.Close()
	if again, isNew, err := folder.Make("sub"); err != nil || isNew {
		t.Fatalf("made again %v, %v", isNew, err)
	} else {
		again.Close()
	}
	file, err := folder.Create("file")
	if err != nil {
		t.Fatal(err)
	}
	file.Close()
	if _, err := folder.Create("file"); !errors.Is(err, fs.ErrExist) {
		t.Fatalf("created twice: %v", err)
	}
	if err := errors.Join(folder.Remove("kept"), folder.Remove("none")); err != nil {
		t.Fatal(err)
	}
	if left, _ := os.ReadDir(elsewhere); len(left) != 1 || left[0].Name() != "kept" {
		t.Fatalf("elsewhere holds %v", left)
	}
	if _, err := os.Stat(filepath.Join(mine+".before", "kept")); !errors.Is(err, fs.ErrNotExist) {
		t.Fatal("the folder still has what was removed")
	}
	if err := folder.Remove("sub"); err == nil {
		t.Fatal("a folder was removed")
	}
	for _, name := range []string{"", ".", "..", "a/b"} {
		_, _, makeErr := folder.Make(name)
		_, createErr := folder.Create(name)
		if makeErr == nil || createErr == nil || folder.Remove(name) == nil {
			t.Errorf("%q passed for a name", name)
		}
	}
}

func answers(path string) bool {
	connection, err := net.Dial("unix", path)
	if err != nil {
		return false
	}
	connection.Close()
	return true
}

// The socket gets its mode where only the agent writes, and neither what is planted at its path nor a swap of its
// folder turns that, or its move, on anything else.
func TestASocketIsMadeReadyOutOfReach(t *testing.T) {
	root, mine, elsewhere := folders(t)
	other, path := filepath.Join(elsewhere, "file"), filepath.Join(mine, "a.sock")
	if err := os.WriteFile(other, nil, 0o600); err != nil {
		t.Fatal(err)
	}
	swap(t, path, other)
	listener, err := Listen(path, func(socket string) error {
		if filepath.Dir(socket) != root || len(socket) > len(path) {
			t.Errorf("made ready at %s", socket)
		}
		swap(t, mine, elsewhere)
		return os.Chmod(socket, 0o666)
	})
	if err != nil {
		t.Fatal(err)
	}
	if info, err := os.Lstat(other); err != nil || info.Mode().Perm() != 0o600 {
		t.Fatalf("the other file: %v, %v", info, err)
	}
	if left, _ := os.ReadDir(elsewhere); len(left) != 1 {
		t.Fatalf("elsewhere holds %v", left)
	}
	moved := filepath.Join(mine+".before", "a.sock")
	if info, err := os.Lstat(moved); err != nil || info.Mode().Perm() != 0o666 || !answers(moved) {
		t.Fatalf("the socket: %v, %v", info, err)
	}
	listener.Close()
}

func TestAListenerTakesThePlaceOfTheLastAndLeavesNothing(t *testing.T) {
	root, mine, _ := folders(t)
	path := filepath.Join(mine, "a.sock")
	// What an agent that was killed left.
	for _, left := range []string{path, filepath.Join(root, "mine@a.sock")} {
		if err := os.WriteFile(left, nil, 0o600); err != nil {
			t.Fatal(err)
		}
	}
	listener, err := Listen(path, func(string) error { return nil })
	if err != nil || !answers(path) {
		t.Fatalf("err = %v", err)
	}
	if err := listener.Close(); err != nil {
		t.Fatal(err)
	}
	if _, err := Listen(path, func(string) error { return errors.New("not ready") }); err == nil {
		t.Fatal("a socket that could not be made ready listens")
	}
	for _, folder := range []string{root, mine} {
		entries, _ := os.ReadDir(folder)
		for _, entry := range entries {
			if !entry.IsDir() {
				t.Errorf("%s is left in %s", entry.Name(), folder)
			}
		}
	}
	if err := os.Mkdir(path, 0o700); err != nil {
		t.Fatal(err)
	}
	if _, err := Listen(path, func(string) error { return nil }); err == nil {
		t.Fatal("a folder was replaced")
	}
	if _, err := Listen(filepath.Join(root, "none", "a.sock"), func(string) error { return nil }); err == nil {
		t.Fatal("a folder that is not there has a socket")
	}
}
