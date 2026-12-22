//go:build darwin

package beneath

import (
	"bytes"
	"compress/zlib"
	"encoding/binary"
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
	walk, err := folder.HandOver(os.Getuid(), os.Getuid(), os.Getgid(), Bound{})
	if err != nil || walk.Next != "" {
		t.Fatal(walk, err)
	}
	given := walk.Given
	want := []string{"file", "folder/inner/file", "folder/inner", "folder", "folder-link", "link"}
	if !slices.Equal(slices.Sorted(slices.Values(given)), slices.Sorted(slices.Values(want))) {
		t.Fatalf("given %v, want %v", given, want)
	}
	if inner, outer := slices.Index(given, "folder/inner/file"), slices.Index(given, "folder"); inner > outer {
		t.Fatalf("a folder before its contents: %v", given)
	}
	// Someone else's: nothing is given.
	if walk, err := folder.HandOver(os.Getuid()+1, os.Getuid(), os.Getgid(), Bound{}); err != nil || len(walk.Given) != 0 {
		t.Fatalf("%v %v", walk, err)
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

// A walk past its bound stops, says so and where, has given what it reached, and the walks that go on from there give
// the rest, each folder after its contents, until one goes through.
func TestHandOverStopsAtItsBoundAndGoesOnFromThere(t *testing.T) {
	_, mine, elsewhere := folders(t)
	tree(t, mine, elsewhere)
	folder, err := Open(mine)
	if err != nil {
		t.Fatal(err)
	}
	defer folder.Close()
	var given []string
	bound := Bound{Entries: 2}
	for walks := 1; ; walks++ {
		walk, err := folder.HandOver(os.Getuid(), os.Getuid(), os.Getgid(), bound)
		if walk.Looked > 2 || walk.Next == "" && err != nil || walk.Next != "" && !errors.Is(err, ErrBounded) {
			t.Fatalf("walk %d: %+v %v", walks, walk, err)
		}
		given = append(given, walk.Given...)
		if walk.Next == "" {
			break
		}
		if walks > 10 {
			t.Fatalf("no end: %v", given)
		}
		bound.From = walk.Next
	}
	want := []string{"file", "folder", "folder-link", "folder/inner", "folder/inner/file", "link"}
	if !slices.Equal(slices.Sorted(slices.Values(given)), want) {
		t.Fatalf("given %v, want %v", given, want)
	}
	if slices.Index(given, "folder/inner/file") > slices.Index(given, "folder") {
		t.Fatalf("a folder before its contents: %v", given)
	}
	if walk, err := folder.HandOver(os.Getuid(), os.Getuid(), os.Getgid(), Bound{Until: time.Now().Add(-time.Second)}); !errors.Is(err, ErrBounded) || walk.Next != "file" {
		t.Fatalf("past its time: %+v %v", walk, err)
	}
}

// A file of the user's that is immutable and append-only (chflags uchg, uappnd) is given, made neither: its new owner may
// change and remove it. Its other flags stay: hidden, tracked, and compressed, without which it would read empty.
func TestHandOverClearsOnlyTheFlagsThatLockAFile(t *testing.T) {
	_, mine, _ := folders(t)
	file := filepath.Join(mine, "locked")
	if err := os.WriteFile(file, nil, 0o600); err != nil {
		t.Fatal(err)
	}
	// Compressed as decmpfs stores it: zlib in the file's com.apple.decmpfs attribute (type 3), the file flagged so.
	text := []byte(strings.Repeat("kept compressed\n", 10))
	var compressed bytes.Buffer
	writer := zlib.NewWriter(&compressed)
	_, _ = writer.Write(text)
	_ = writer.Close()
	header := binary.LittleEndian.AppendUint32([]byte("fpmc"), 3)
	header = binary.LittleEndian.AppendUint64(header, uint64(len(text)))
	if err := unix.Setxattr(file, "com.apple.decmpfs", append(header, compressed.Bytes()...), 0); err != nil {
		t.Fatal(err)
	}
	const kept = unix.UF_COMPRESSED | unix.UF_HIDDEN | unix.UF_TRACKED
	if err := unix.Chflags(file, kept); err != nil {
		t.Fatal(err)
	}
	if err := unix.Chflags(file, kept|unix.UF_IMMUTABLE|unix.UF_APPEND); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = unix.Chflags(file, 0) })
	if read, err := os.ReadFile(file); err != nil || !bytes.Equal(read, text) {
		t.Fatalf("not compressed: %q %v", read, err)
	}
	folder, err := Open(mine)
	if err != nil {
		t.Fatal(err)
	}
	defer folder.Close()
	if walk, err := folder.HandOver(os.Getuid(), os.Getuid(), os.Getgid(), Bound{}); err != nil || !slices.Equal(walk.Given, []string{"locked"}) {
		t.Fatalf("%v %v", walk, err)
	}
	var status unix.Stat_t
	if err := unix.Lstat(file, &status); err != nil || status.Flags&unix.UF_SETTABLE != kept {
		t.Fatalf("flags %#x, %v", status.Flags, err)
	}
	if read, err := os.ReadFile(file); err != nil || !bytes.Equal(read, text) {
		t.Fatalf("read after: %q %v", read, err)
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
	walk, err := folder.HandOver(from, to, to, Bound{})
	if err != nil || !slices.Equal(walk.Given, []string{"beside"}) {
		t.Fatalf("%v %v", walk, err)
	}
	for _, path := range []string{inside, mounted} {
		info, err := os.Lstat(path)
		if err != nil || int(info.Sys().(*syscall.Stat_t).Uid) != from {
			t.Fatalf("%s: %v %v", path, info, err)
		}
	}
}
