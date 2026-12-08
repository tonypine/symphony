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
	cache := &Cache{Root: filepath.Join(t.TempDir(), "runners"), Platform: platform}
	data := release(t)
	calls := 0
	digests := map[string]string{platform: strings.ToUpper(digest(data)), "linux-arm64": "other"}

	folder, err := cache.Fetch(context.Background(), tree, digests, serving(data, &calls))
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

	again, err := cache.Fetch(context.Background(), tree, digests, serving(data, &calls))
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
	for name, c := range map[string]struct {
		tree     string
		digests  map[string]string
		download Download
		want     string
	}{
		"not a tree":      {tree: "../x", digests: map[string]string{platform: digest(data)}, want: "not a runner tree"},
		"no digest":       {tree: tree, digests: map[string]string{"linux-arm64": digest(data)}, want: "no digest"},
		"wrong digest":    {tree: tree, digests: map[string]string{platform: digest([]byte("other"))}, download: writing(data), want: "SHA-256"},
		"no download":     {tree: tree, digests: map[string]string{platform: digest(data)}, want: "no way to download"},
		"download fails":  {tree: tree, digests: map[string]string{platform: digest(data)}, download: func(context.Context, string, string, io.Writer) error { return errors.New("refused: 404") }, want: "refused: 404"},
		"not a tarball":   {tree: tree, digests: map[string]string{platform: digest([]byte("plain"))}, download: writing([]byte("plain")), want: "unpacking"},
		"no executable":   {tree: tree, digests: map[string]string{platform: digest(tarball(t, entry{name: "lib/a", kind: tar.TypeReg, body: "a"}))}, download: writing(tarball(t, entry{name: "lib/a", kind: tar.TypeReg, body: "a"})), want: "holds no"},
		"escaping link":   {tree: tree, digests: map[string]string{platform: digest(tarball(t, entry{name: "bin/x", kind: tar.TypeSymlink, linkname: "../../etc"}))}, download: writing(tarball(t, entry{name: "bin/x", kind: tar.TypeSymlink, linkname: "../../etc"})), want: "outside"},
		"absolute link":   {tree: tree, digests: map[string]string{platform: digest(tarball(t, entry{name: "x", kind: tar.TypeSymlink, linkname: "/etc"}))}, download: writing(tarball(t, entry{name: "x", kind: tar.TypeSymlink, linkname: "/etc"})), want: "outside"},
		"hard link out":   {tree: tree, digests: map[string]string{platform: digest(tarball(t, entry{name: "x", kind: tar.TypeLink, linkname: "missing"}))}, download: writing(tarball(t, entry{name: "x", kind: tar.TypeLink, linkname: "missing"})), want: "outside"},
		"a device":        {tree: tree, digests: map[string]string{platform: digest(tarball(t, entry{name: "dev", kind: tar.TypeChar}))}, download: writing(tarball(t, entry{name: "dev", kind: tar.TypeChar})), want: "neither"},
		"a broken stream": {tree: tree, digests: map[string]string{platform: digest(release(t)[:40])}, download: writing(release(t)[:40]), want: "unpacking"},
	} {
		t.Run(name, func(t *testing.T) {
			cache := &Cache{Root: filepath.Join(t.TempDir(), "runners"), Platform: platform}
			_, err := cache.Fetch(context.Background(), c.tree, c.digests, c.download)
			if err == nil || !strings.Contains(err.Error(), c.want) {
				t.Fatalf("err %v, want %q", err, c.want)
			}
			entries, _ := os.ReadDir(cache.Root)
			if len(entries) != 0 {
				t.Fatalf("cache kept %v", entries)
			}
		})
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

func TestFetchNamesThisHostsPlatformWhenTheCacheNamesNone(t *testing.T) {
	cache := &Cache{Root: t.TempDir()}
	_, err := cache.Fetch(context.Background(), tree, map[string]string{}, nil)
	if err == nil || !strings.Contains(err.Error(), Platform()) {
		t.Fatalf("err %v", err)
	}
}
