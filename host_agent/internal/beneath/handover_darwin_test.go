//go:build darwin

package beneath

import (
	"errors"
	"os"
	"os/exec"
	"path/filepath"
	"slices"
	"strings"
	"syscall"
	"testing"
	"time"

	"golang.org/x/sys/unix"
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
	given, err := folder.HandOver(os.Getuid(), os.Getuid(), os.Getgid(), Bound{})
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
	if given, err := folder.HandOver(os.Getuid()+1, os.Getuid(), os.Getgid(), Bound{}); err != nil || len(given) != 0 {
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
	if _, err := folder.HandOver(from, to, toGroup, Bound{}); err != nil {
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

// A walk past its bound stops, says so, and has given what it reached.
func TestHandOverStopsAtItsBound(t *testing.T) {
	_, mine, elsewhere := folders(t)
	tree(t, mine, elsewhere)
	folder, err := Open(mine)
	if err != nil {
		t.Fatal(err)
	}
	defer folder.Close()
	given, err := folder.HandOver(os.Getuid(), os.Getuid(), os.Getgid(), Bound{Entries: 2})
	if !errors.Is(err, ErrBounded) || len(given) > 2 {
		t.Fatalf("%v %v", given, err)
	}
	if _, err := folder.HandOver(os.Getuid(), os.Getuid(), os.Getgid(), Bound{Until: time.Now().Add(-time.Second)}); !errors.Is(err, ErrBounded) {
		t.Fatalf("past its time: %v", err)
	}
}

// An immutable file (chflags uchg) of the user's is given, its user flags cleared: its new owner may remove it.
func TestHandOverClearsTheUserFlags(t *testing.T) {
	_, mine, _ := folders(t)
	file := filepath.Join(mine, "locked")
	if err := os.WriteFile(file, nil, 0o600); err != nil {
		t.Fatal(err)
	}
	if err := unix.Chflags(file, unix.UF_IMMUTABLE|unix.UF_HIDDEN); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = unix.Chflags(file, 0) })
	folder, err := Open(mine)
	if err != nil {
		t.Fatal(err)
	}
	defer folder.Close()
	if given, err := folder.HandOver(os.Getuid(), os.Getuid(), os.Getgid(), Bound{}); err != nil || !slices.Equal(given, []string{"locked"}) {
		t.Fatalf("%v %v", given, err)
	}
	var status unix.Stat_t
	if err := unix.Lstat(file, &status); err != nil || status.Flags&unix.UF_SETTABLE != 0 {
		t.Fatalf("flags %#x, %v", status.Flags, err)
	}
	if err := os.Remove(file); err != nil {
		t.Fatal(err)
	}
}

// As root: a volume mounted in the folder is not the folder's, and nothing in it is given.
func TestHandOverAsRootCrossesNoMount(t *testing.T) {
	if os.Geteuid() != 0 {
		t.Skip("mounting a volume needs root")
	}
	const from, to = 4242, 4343
	_, mine, _ := folders(t)
	attached, err := exec.Command("/usr/bin/hdiutil", "attach", "-nomount", "ram://8192").Output()
	if err != nil {
		t.Fatal(err)
	}
	disk := strings.TrimSpace(string(attached))
	t.Cleanup(func() { _ = exec.Command("/usr/bin/hdiutil", "detach", "-force", disk).Run() })
	if output, err := exec.Command("/sbin/newfs_hfs", disk).CombinedOutput(); err != nil {
		t.Fatalf("%v: %s", err, output)
	}
	mounted := filepath.Join(mine, "mounted")
	if err := os.Mkdir(mounted, 0o755); err != nil {
		t.Fatal(err)
	}
	if output, err := exec.Command("/sbin/mount", "-t", "hfs", disk, mounted).CombinedOutput(); err != nil {
		t.Fatalf("%v: %s", err, output)
	}
	t.Cleanup(func() { _ = exec.Command("/sbin/umount", "-f", mounted).Run() })
	inside := filepath.Join(mounted, "file")
	if err := os.WriteFile(inside, nil, 0o600); err != nil {
		t.Fatal(err)
	}
	beside := filepath.Join(mine, "beside")
	if err := os.WriteFile(beside, nil, 0o600); err != nil {
		t.Fatal(err)
	}
	for _, path := range []string{inside, mounted, beside} {
		if err := os.Lchown(path, from, from); err != nil {
			t.Fatal(err)
		}
	}
	folder, err := Open(mine)
	if err != nil {
		t.Fatal(err)
	}
	defer folder.Close()
	given, err := folder.HandOver(from, to, to, Bound{})
	if err != nil || !slices.Equal(given, []string{"beside"}) {
		t.Fatalf("%v %v", given, err)
	}
	for _, path := range []string{inside, mounted} {
		info, err := os.Lstat(path)
		if err != nil || int(info.Sys().(*syscall.Stat_t).Uid) != from {
			t.Fatalf("%s: %v %v", path, info, err)
		}
	}
}
