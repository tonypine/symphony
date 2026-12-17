//go:build !windows

package beneath

import (
	"errors"
	"io/fs"
	"net"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"golang.org/x/sys/unix"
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

// A name in the folder is read only when it is a plain file, the owner's, with no other name.
func TestOnlyAPlainFileOfTheOwnersIsRead(t *testing.T) {
	root, mine, elsewhere := folders(t)
	for path, text := range map[string]string{filepath.Join(mine, "plain"): "text", filepath.Join(elsewhere, "other"): "not yours"} {
		if err := os.WriteFile(path, []byte(text), 0o600); err != nil {
			t.Fatal(err)
		}
	}
	if err := os.Link(filepath.Join(elsewhere, "other"), filepath.Join(mine, "second")); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(filepath.Join(elsewhere, "other"), filepath.Join(mine, "link")); err != nil {
		t.Fatal(err)
	}
	if err := unix.Mkfifo(filepath.Join(mine, "pipe"), 0o600); err != nil {
		t.Fatal(err)
	}
	folder := opened(t, root, "mine")
	owner, err := folder.Owner()
	if err != nil || owner != os.Getuid() {
		t.Fatalf("owner %d, %v", owner, err)
	}
	for _, owners := range [][]int{{owner}, {owner + 1, owner}, nil} {
		if contents, err := folder.Read("plain", owners, 4); err != nil || string(contents) != "text" {
			t.Errorf("read %q, %v", contents, err)
		}
	}
	for name, want := range map[string]string{"second": "has another name", "link": "open", "pipe": "is not a file", "none": "no such file", "../elsewhere/other": "is no name"} {
		if contents, err := folder.Read(name, []int{owner}, 100); err == nil || !strings.Contains(err.Error(), want) || contents != nil {
			t.Errorf("%s: read %q, %v", name, contents, err)
		}
	}
	if _, err := folder.Read("plain", []int{owner + 1}, 100); err == nil || !strings.Contains(err.Error(), "belongs to user") {
		t.Errorf("another user's file: %v", err)
	}
	if _, err := folder.Read("plain", []int{owner}, 3); err == nil || !strings.Contains(err.Error(), "larger than 3 bytes") {
		t.Errorf("a file past the limit: %v", err)
	}
}

func TestAFileIsReplacedInTheOpenFolderNeverThroughALink(t *testing.T) {
	root, mine, elsewhere := folders(t)
	other := filepath.Join(elsewhere, "other")
	if err := os.WriteFile(other, []byte("kept"), 0o600); err != nil {
		t.Fatal(err)
	}
	for _, name := range []string{"file", "file.next"} {
		if err := os.Symlink(other, filepath.Join(mine, name)); err != nil {
			t.Fatal(err)
		}
	}
	folder := opened(t, root, "mine")
	given := ""
	if err := folder.Replace("file", []byte("new"), func(file *os.File) error { given = file.Name(); return nil }); err != nil {
		t.Fatal(err)
	}
	if contents, err := folder.Read("file", []int{os.Getuid()}, 10); err != nil || string(contents) != "new" || given != filepath.Join(mine, "file.next") {
		t.Fatalf("read %q, %v, gave %s away", contents, err, given)
	}
	refusal := errors.New("not given")
	if err := folder.Replace("file", []byte("newer"), func(*os.File) error { return refusal }); !errors.Is(err, refusal) {
		t.Fatalf("err = %v", err)
	}
	if contents, _ := folder.Read("file", []int{os.Getuid()}, 10); string(contents) != "new" {
		t.Fatalf("a file not given away took its name: %q", contents)
	}
	if kept, _ := os.ReadFile(other); string(kept) != "kept" {
		t.Fatalf("the file elsewhere holds %q", kept)
	}
	if left, _ := os.ReadDir(mine); len(left) != 1 {
		t.Fatalf("left %v", left)
	}
}
