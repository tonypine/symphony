package runnerrelease

import (
	"archive/tar"
	"bytes"
	"compress/gzip"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"io"
	"os"
	"path/filepath"
	"strings"
	"syscall"
	"testing"
)

const platform = "linux-amd64"

var (
	tree  = strings.Repeat("a", 40)
	other = strings.Repeat("b", 40)
)

// entry is one tar entry of a test tarball.
type entry struct {
	name     string
	kind     byte
	body     string
	linkname string
	mode     int64
}

func tarball(t *testing.T, entries ...entry) []byte {
	t.Helper()
	var buffer bytes.Buffer
	zipped := gzip.NewWriter(&buffer)
	archive := tar.NewWriter(zipped)
	for _, e := range entries {
		mode := e.mode
		if mode == 0 {
			mode = 0o644
		}
		header := &tar.Header{Name: e.name, Typeflag: e.kind, Linkname: e.linkname, Mode: mode, Size: int64(len(e.body))}
		if e.kind != tar.TypeReg {
			header.Size = 0
		}
		if err := archive.WriteHeader(header); err != nil {
			t.Fatal(err)
		}
		if e.kind == tar.TypeReg {
			if _, err := archive.Write([]byte(e.body)); err != nil {
				t.Fatal(err)
			}
		}
	}
	if err := archive.Close(); err != nil {
		t.Fatal(err)
	}
	if err := zipped.Close(); err != nil {
		t.Fatal(err)
	}
	return buffer.Bytes()
}

func release(t *testing.T) []byte {
	return tarball(t,
		entry{name: "bin/", kind: tar.TypeDir},
		entry{name: "bin/symphony_runner", kind: tar.TypeReg, body: "#!/bin/sh\n", mode: 0o700},
		entry{name: "lib/app.beam", kind: tar.TypeReg, body: "beam", mode: 0o600},
		entry{name: "bin/runner", kind: tar.TypeSymlink, linkname: "symphony_runner"},
		entry{name: "lib/copy.beam", kind: tar.TypeLink, linkname: "lib/app.beam"},
	)
}

func digest(data []byte) string {
	sum := sha256.Sum256(data)
	return hex.EncodeToString(sum[:])
}

// serving is a Download that serves data and counts its calls.
func serving(data []byte, calls *int) Download {
	return func(_ context.Context, gotTree, gotPlatform string, into io.Writer) error {
		*calls++
		if gotTree != tree || gotPlatform != platform {
			return errors.New("asked for another runner")
		}
		_, err := into.Write(data)
		return err
	}
}

func TestFetchUnpacksTheReleaseOnceAndKeepsItReadableByAll(t *testing.T) {
	cache := &Cache{Root: filepath.Join(t.TempDir(), "runners")}
	data := release(t)
	calls := 0
	sum := strings.ToUpper(digest(data))

	folder, err := cache.Fetch(context.Background(), tree, platform, sum, serving(data, &calls))
	if err != nil {
		t.Fatal(err)
	}
	if folder != cache.Folder(tree) {
		t.Fatalf("folder %s", folder)
	}
	if info, err := os.Stat(filepath.Join(folder, Executable)); err != nil || info.Mode().Perm() != 0o755 {
		t.Fatalf("executable %v %v", info, err)
	}
	if info, err := os.Stat(filepath.Join(folder, "lib/app.beam")); err != nil || info.Mode().Perm() != 0o644 {
		t.Fatalf("file %v %v", info, err)
	}
	if target, err := os.Readlink(filepath.Join(folder, "bin/runner")); err != nil || target != "symphony_runner" {
		t.Fatalf("symlink %q %v", target, err)
	}
	if body, err := os.ReadFile(filepath.Join(folder, "lib/copy.beam")); err != nil || string(body) != "beam" {
		t.Fatalf("hard link %q %v", body, err)
	}

	again, err := cache.Fetch(context.Background(), tree, platform, sum, serving(data, &calls))
	if err != nil || again != folder || calls != 1 {
		t.Fatalf("second fetch %s %v, %d downloads", again, err, calls)
	}
	entries, _ := os.ReadDir(cache.Root)
	if len(entries) != 1 || entries[0].Name() != tree {
		t.Fatalf("cache holds %v", entries)
	}
}

func TestFetchRefusesARunnerItCannotTrustAndKeepsNothing(t *testing.T) {
	data := release(t)
	escaping := func(entries ...entry) struct {
		digest   string
		download Download
	} {
		data := tarball(t, entries...)
		return struct {
			digest   string
			download Download
		}{digest(data), writing(data)}
	}
	for name, c := range map[string]struct {
		tree     string
		digest   string
		download Download
		want     string
	}{
		"not a tree":      {tree: "../x", digest: digest(data), want: "not a runner tree"},
		"no digest":       {tree: tree, want: "no digest"},
		"wrong digest":    {tree: tree, digest: digest([]byte("other")), download: writing(data), want: "SHA-256"},
		"no download":     {tree: tree, digest: digest(data), want: "no way to download"},
		"download fails":  {tree: tree, digest: digest(data), download: func(context.Context, string, string, io.Writer) error { return errors.New("refused: 404") }, want: "refused: 404"},
		"not a tarball":   {tree: tree, digest: digest([]byte("plain")), download: writing([]byte("plain")), want: "unpacking"},
		"a broken stream": {tree: tree, digest: digest(release(t)[:40]), download: writing(release(t)[:40]), want: "unpacking"},
	} {
		t.Run(name, func(t *testing.T) {
			refused(t, c.tree, c.digest, c.download, c.want)
		})
	}
	for name, c := range map[string]struct {
		entries []entry
		want    string
	}{
		"no executable": {[]entry{{name: "lib/a", kind: tar.TypeReg, body: "a"}}, "holds no"},
		"escaping link": {[]entry{{name: "bin/x", kind: tar.TypeSymlink, linkname: "../../etc"}}, "outside"},
		"absolute link": {[]entry{{name: "x", kind: tar.TypeSymlink, linkname: "/etc"}}, "outside"},
		"hard link out": {[]entry{{name: "x", kind: tar.TypeLink, linkname: "missing"}}, "outside"},
		"a device":      {[]entry{{name: "dev", kind: tar.TypeChar}}, "neither"},
		// Each link stays inside on its own; followed one after the other they lead out.
		"chained links": {[]entry{
			{name: "bin/symphony_runner", kind: tar.TypeReg, body: "#!/bin/sh\n", mode: 0o755},
			{name: "a/b/s", kind: tar.TypeSymlink, linkname: "../.."},
			{name: "x", kind: tar.TypeSymlink, linkname: "a/b/s/../../.."},
		}, "x links outside"},
		"a link to nowhere": {[]entry{
			{name: "bin/symphony_runner", kind: tar.TypeReg, body: "#!/bin/sh\n", mode: 0o755},
			{name: "x", kind: tar.TypeSymlink, linkname: "missing"},
		}, "x links outside"},
		// A link unpacked first, then a file written through it.
		"a write through a chained link": {[]entry{
			{name: "a/b/s", kind: tar.TypeSymlink, linkname: "../.."},
			{name: "x", kind: tar.TypeSymlink, linkname: "a/b/s/../../.."},
			{name: "x/escape", kind: tar.TypeReg, body: "x"},
		}, "outside"},
	} {
		t.Run(name, func(t *testing.T) {
			made := escaping(c.entries...)
			refused(t, tree, made.digest, made.download, c.want)
		})
	}
}

// refused fetches tree into a new cache, wants an error saying want, and an empty cache.
func refused(t *testing.T, tree, sum string, download Download, want string) {
	t.Helper()
	cache := &Cache{Root: filepath.Join(t.TempDir(), "runners")}
	_, err := cache.Fetch(context.Background(), tree, platform, sum, download)
	if err == nil || !strings.Contains(err.Error(), want) {
		t.Fatalf("err %v, want %q", err, want)
	}
	entries, _ := os.ReadDir(cache.Root)
	if len(entries) != 0 {
		t.Fatalf("cache kept %v", entries)
	}
}

func TestFetchKeepsNamesThatClimbInsideTheRelease(t *testing.T) {
	data := tarball(t,
		entry{name: "../../bin/symphony_runner", kind: tar.TypeReg, body: "#!/bin/sh\n", mode: 0o755},
		entry{name: "/lib/../lib/app.beam", kind: tar.TypeReg, body: "beam"},
		entry{name: "./", kind: tar.TypeDir},
	)
	cache := &Cache{Root: filepath.Join(t.TempDir(), "runners")}
	folder, err := cache.Fetch(context.Background(), tree, platform, digest(data), writing(data))
	if err != nil {
		t.Fatal(err)
	}
	for _, name := range []string{Executable, "lib/app.beam"} {
		if _, err := os.Stat(filepath.Join(folder, name)); err != nil {
			t.Fatalf("%s: %v", name, err)
		}
	}
	if _, err := os.Stat(filepath.Join(filepath.Dir(cache.Root), "bin")); err == nil {
		t.Fatal("a name climbed out of the release")
	}
}

func TestFetchRefusesAReleaseLargerThanTheBound(t *testing.T) {
	bound := maxReleaseBytes
	maxReleaseBytes = 8
	t.Cleanup(func() { maxReleaseBytes = bound })
	data := tarball(t, entry{name: "bin/symphony_runner", kind: tar.TypeReg, body: "#!/bin/sh\nexit 0\n", mode: 0o755})
	refused(t, tree, digest(data), writing(data), "larger than 8 bytes")
}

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

func TestFetchReplacesACachedTreeThatDoesNotMatchTheDigest(t *testing.T) {
	data := release(t)
	for name, spoil := range map[string]func(folder string) error{
		"another digest recorded": func(folder string) error {
			return os.WriteFile(filepath.Join(folder, ".sha256"), []byte(digest([]byte("other"))+"\n"), 0o644)
		},
		"no digest recorded": func(folder string) error { return os.Remove(filepath.Join(folder, ".sha256")) },
		"no runner left":     func(folder string) error { return os.Remove(filepath.Join(folder, Executable)) },
	} {
		t.Run(name, func(t *testing.T) {
			cache := &Cache{Root: filepath.Join(t.TempDir(), "runners")}
			calls := 0
			folder, err := cache.Fetch(context.Background(), tree, platform, digest(data), serving(data, &calls))
			if err != nil {
				t.Fatal(err)
			}
			if err := spoil(folder); err != nil {
				t.Fatal(err)
			}
			if err := os.WriteFile(filepath.Join(folder, "leftover"), nil, 0o644); err != nil {
				t.Fatal(err)
			}
			again, err := cache.Fetch(context.Background(), tree, platform, digest(data), serving(data, &calls))
			if err != nil || again != folder || calls != 2 {
				t.Fatalf("second fetch %s %v, %d downloads", again, err, calls)
			}
			if _, err := os.Stat(filepath.Join(folder, "leftover")); err == nil {
				t.Fatal("the old folder was kept")
			}
			if recorded, err := os.ReadFile(filepath.Join(folder, ".sha256")); err != nil || strings.TrimSpace(string(recorded)) != digest(data) {
				t.Fatalf("recorded %q %v", recorded, err)
			}
			entries, _ := os.ReadDir(cache.Root)
			if len(entries) != 1 || entries[0].Name() != tree {
				t.Fatalf("cache holds %v", entries)
			}
		})
	}
}

func TestFetchNeverReusesAFolderWithoutTheRunner(t *testing.T) {
	data := release(t)
	cache := &Cache{Root: filepath.Join(t.TempDir(), "runners")}
	// A folder left without the runner, and a download that fails: it is refused, not reused.
	if err := os.MkdirAll(cache.Folder(tree), 0o755); err != nil {
		t.Fatal(err)
	}
	refusing := func(context.Context, string, string, io.Writer) error { return errors.New("refused") }
	if _, err := cache.Fetch(context.Background(), tree, platform, digest(data), refusing); err == nil {
		t.Fatal("a folder without the runner was reused")
	}
}

func writing(data []byte) Download {
	return func(_ context.Context, _, _ string, into io.Writer) error {
		_, err := into.Write(data)
		return err
	}
}

func TestPruneKeepsOnlyTheNamedTrees(t *testing.T) {
	root := filepath.Join(t.TempDir(), "runners")
	cache := &Cache{Root: root}
	if err := cache.Prune(nil); err != nil {
		t.Fatalf("a missing cache: %v", err)
	}
	for _, name := range []string{tree, other, other + ".partial", ".download-1"} {
		if err := os.MkdirAll(filepath.Join(root, name), 0o755); err != nil {
			t.Fatal(err)
		}
	}
	if err := cache.Prune([]string{tree}); err != nil {
		t.Fatal(err)
	}
	entries, _ := os.ReadDir(root)
	if len(entries) != 1 || entries[0].Name() != tree {
		t.Fatalf("cache holds %v", entries)
	}
}

func TestCheckTreeTakesOnlyAGitTreeHash(t *testing.T) {
	if err := CheckTree(tree); err != nil {
		t.Fatal(err)
	}
	for _, name := range []string{"", "abc", strings.Repeat("A", 40), strings.Repeat("a", 41), "../" + strings.Repeat("a", 37)} {
		if CheckTree(name) == nil {
			t.Errorf("%q passed", name)
		}
	}
	if Platform() == "" || !strings.Contains(Platform(), "-") {
		t.Fatalf("platform %q", Platform())
	}
}
