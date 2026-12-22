//go:build darwin

package beneath

import (
	"os"
	"path/filepath"
	"slices"
	"strings"
	"syscall"
	"testing"
)

// tree makes, in mine: a file, a folder with a file in it, a link to a file elsewhere, a link to a folder elsewhere, and
// a file with a second name elsewhere. It answers the files elsewhere, which nothing may give.
func tree(t *testing.T, mine, elsewhere string) []string {
	t.Helper()
	outside, outsideFolder, twice := filepath.Join(elsewhere, "outside"), filepath.Join(elsewhere, "folder"), filepath.Join(elsewhere, "twice")
	for _, file := range []string{filepath.Join(mine, "file"), outside, twice} {
		if err := os.WriteFile(file, []byte("x"), 0o600); err != nil {
			t.Fatal(err)
		}
	}
	for _, folder := range []string{filepath.Join(mine, "folder", "inner"), filepath.Join(outsideFolder, "deep")} {
		if err := os.MkdirAll(folder, 0o700); err != nil {
			t.Fatal(err)
		}
	}
	if err := os.WriteFile(filepath.Join(mine, "folder", "inner", "file"), []byte("x"), 0o600); err != nil {
		t.Fatal(err)
	}
	for target, link := range map[string]string{outside: "link", outsideFolder: "folder-link"} {
		if err := os.Symlink(target, filepath.Join(mine, link)); err != nil {
			t.Fatal(err)
		}
	}
	if err := os.Link(twice, filepath.Join(mine, "twice")); err != nil {
		t.Fatal(err)
	}
	return []string{outside, outsideFolder, filepath.Join(outsideFolder, "deep"), twice}
}

// Everything of the user's in the folder is given, contents before their folder, a link as the link; a file with a name
// elsewhere is not, and nothing through a link is reached.
func TestHandOverGivesWhatIsInTheFolderAndNothingALinkLeadsTo(t *testing.T) {
	_, mine, elsewhere := folders(t)
	tree(t, mine, elsewhere)
	folder, err := Open(mine)
	if err != nil {
		t.Fatal(err)
	}
	defer folder.Close()
	given, err := folder.HandOver(os.Getuid(), os.Getuid(), os.Getgid())
	if err != nil {
		t.Fatal(err)
	}
	want := []string{"file", "folder/inner/file", "folder/inner", "folder", "folder-link", "link"}
	if !slices.Equal(slices.Sorted(slices.Values(given)), slices.Sorted(slices.Values(want))) {
		t.Fatalf("given %v, want %v", given, want)
	}
	if inner, outer := slices.Index(given, "folder/inner/file"), slices.Index(given, "folder"); inner > outer {
		t.Fatalf("a folder before its contents: %v", given)
	}
	// Someone else's: nothing is given.
	if given, err := folder.HandOver(os.Getuid()+1, os.Getuid(), os.Getgid()); err != nil || len(given) != 0 {
		t.Fatalf("%v %v", given, err)
	}
}

// As root (a VM's agent), with real owners: what the desktop user (from) made is the job's after, the link itself too,
// and nothing outside the folder changes owner, not through a link nor through a second name.
func TestHandOverAsRootChangesOnlyTheOwnersInTheFolder(t *testing.T) {
	if os.Geteuid() != 0 {
		t.Skip("giving files to another user needs root")
	}
	const from, to, toGroup = 4242, 4343, 4344
	_, mine, elsewhere := folders(t)
	outside := tree(t, mine, elsewhere)
	every := func(root string) []string {
		var paths []string
		_ = filepath.Walk(root, func(path string, _ os.FileInfo, _ error) error {
			paths = append(paths, path)
			return nil
		})
		return paths
	}
	for _, path := range append(every(elsewhere), every(mine)[1:]...) {
		if err := os.Lchown(path, from, from); err != nil {
			t.Fatal(err)
		}
	}
	folder, err := Open(mine)
	if err != nil {
		t.Fatal(err)
	}
	defer folder.Close()
	if _, err := folder.HandOver(from, to, toGroup); err != nil {
		t.Fatal(err)
	}
	owner := func(path string) (int, int) {
		info, err := os.Lstat(path)
		if err != nil {
			t.Fatal(err)
		}
		status := info.Sys().(*syscall.Stat_t)
		return int(status.Uid), int(status.Gid)
	}
	for _, path := range every(mine)[1:] {
		uid, gid := owner(path)
		second := strings.HasSuffix(path, "/twice")
		if second && uid != from || !second && (uid != to || gid != toGroup) {
			t.Fatalf("%s is %d:%d", path, uid, gid)
		}
	}
	for _, path := range append(outside, every(elsewhere)...) {
		if uid, _ := owner(path); uid != from {
			t.Fatalf("%s outside the folder is %d's now", path, uid)
		}
	}
}
