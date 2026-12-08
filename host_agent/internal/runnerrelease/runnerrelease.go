// Package runnerrelease is a host's cache of the runner release, the same on every host kind: a
// run's runner is the release of the runner tree its spec names (SymphonyElixir.BuildInfo
// .runner_tree), which the agent downloads from Symphony over the agent channel
// (GET /agent/runner/<tree>/<platform>, with its own credential), checks against the SHA-256
// run.start carries for its platform, and unpacks once per tree into <Root>/<tree>, root's and
// readable by all. A Linux host's sandboxes mount Root read-only, a macOS host's read it under
// their profile: the runner starts from <tree>/bin/symphony_runner. Prune drops the trees no
// sandbox's latest run names.
package runnerrelease

import (
	"archive/tar"
	"compress/gzip"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"regexp"
	"runtime"
	"strings"
	"sync"
)

// Executable is the runner's command in a release, from the release's root.
const Executable = "bin/symphony_runner"

// maxReleaseBytes bounds a release's unpacked files: ERTS and Symphony's code, nothing else.
const maxReleaseBytes = 1 << 30

// Download writes the tarball of runner tree for platform into into: the agent channel's
// GET /agent/runner/<tree>/<platform> (channel.Client.Runner).
type Download func(ctx context.Context, tree, platform string, into io.Writer) error

// Cache holds the runner releases of a host, one folder per tree.
type Cache struct {
	// Root holds a folder per tree.
	Root string
	// Platform is the host's, as Symphony names its tarballs (Platform()); empty is this host's.
	Platform string

	mu sync.Mutex
}

// Platform is this host's platform as Symphony names a runner tarball: linux-amd64, linux-arm64,
// darwin-arm64.
func Platform() string { return runtime.GOOS + "-" + runtime.GOARCH }

var treeName = regexp.MustCompile(`^[0-9a-f]{40}$`)

// CheckTree refuses a name that is not a git tree hash.
func CheckTree(tree string) error {
	if !treeName.MatchString(tree) {
		return fmt.Errorf("%q is not a runner tree", tree)
	}
	return nil
}

func (c *Cache) platform() string {
	if c.Platform != "" {
		return c.Platform
	}
	return Platform()
}

// Folder is the release of tree in the cache.
func (c *Cache) Folder(tree string) string { return filepath.Join(c.Root, tree) }

// Fetch answers the release of tree in the cache, downloading it with download and unpacking it
// when it is not there. The tarball must match digests' SHA-256 for the host's platform: one
// Symphony gave none for, or one that does not match, is refused and nothing is kept.
func (c *Cache) Fetch(ctx context.Context, tree string, digests map[string]string, download Download) (string, error) {
	if err := CheckTree(tree); err != nil {
		return "", err
	}
	c.mu.Lock()
	defer c.mu.Unlock()
	folder := c.Folder(tree)
	if _, err := os.Stat(filepath.Join(folder, Executable)); err == nil {
		return folder, nil
	}
	platform := c.platform()
	want := strings.ToLower(digests[platform])
	if want == "" {
		return "", fmt.Errorf("Symphony gave no digest of runner %s for %s", tree, platform)
	}
	if download == nil {
		return "", errors.New("no way to download the runner")
	}
	if err := os.MkdirAll(c.Root, 0o755); err != nil {
		return "", err
	}
	if err := os.Chmod(c.Root, 0o755); err != nil {
		return "", err
	}
	tarball, err := os.CreateTemp(c.Root, ".download-*")
	if err != nil {
		return "", err
	}
	defer os.Remove(tarball.Name())
	defer tarball.Close()
	hash := sha256.New()
	if err := download(ctx, tree, platform, io.MultiWriter(tarball, hash)); err != nil {
		return "", fmt.Errorf("downloading runner %s for %s: %w", tree, platform, err)
	}
	if got := hex.EncodeToString(hash.Sum(nil)); got != want {
		return "", fmt.Errorf("runner %s for %s: the tarball's SHA-256 is %s, Symphony gave %s", tree, platform, got, want)
	}
	if _, err := tarball.Seek(0, io.SeekStart); err != nil {
		return "", err
	}
	partial := folder + ".partial"
	if err := os.RemoveAll(partial); err != nil {
		return "", err
	}
	if err := unpack(tarball, partial); err != nil {
		os.RemoveAll(partial)
		return "", fmt.Errorf("unpacking runner %s: %w", tree, err)
	}
	if _, err := os.Stat(filepath.Join(partial, Executable)); err != nil {
		os.RemoveAll(partial)
		return "", fmt.Errorf("runner %s holds no %s", tree, Executable)
	}
	if err := os.Rename(partial, folder); err != nil {
		os.RemoveAll(partial)
		return "", err
	}
	return folder, nil
}

// Prune removes from the cache every tree not in keep, and what an interrupted fetch left.
func (c *Cache) Prune(keep []string) error {
	c.mu.Lock()
	defer c.mu.Unlock()
	kept := map[string]bool{}
	for _, tree := range keep {
		kept[tree] = true
	}
	entries, err := os.ReadDir(c.Root)
	if errors.Is(err, os.ErrNotExist) {
		return nil
	}
	if err != nil {
		return err
	}
	var removed []error
	for _, entry := range entries {
		if !kept[entry.Name()] {
			removed = append(removed, os.RemoveAll(filepath.Join(c.Root, entry.Name())))
		}
	}
	return errors.Join(removed...)
}

// unpack unpacks a gzipped tarball into folder: folders, files and links that stay inside it,
// nothing else. Files are root's, readable by all, executable by all when the tarball's were.
func unpack(tarball io.Reader, folder string) error {
	unzipped, err := gzip.NewReader(tarball)
	if err != nil {
		return err
	}
	archive := tar.NewReader(unzipped)
	if err := os.MkdirAll(folder, 0o755); err != nil {
		return err
	}
	folder, err = filepath.EvalSymlinks(folder)
	if err != nil {
		return err
	}
	var written int64
	for {
		header, err := archive.Next()
		if errors.Is(err, io.EOF) {
			return nil
		}
		if err != nil {
			return err
		}
		relative := strings.TrimPrefix(filepath.Clean("/"+header.Name), "/")
		if relative == "" {
			continue
		}
		path := filepath.Join(folder, relative)
		if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
			return err
		}
		// A link unpacked before may stand on the path: the entry's folder, its links followed,
		// must still be the release's.
		parent, err := filepath.EvalSymlinks(filepath.Dir(path))
		if err != nil || !within(folder, parent) {
			return fmt.Errorf("%s is outside the release", relative)
		}
		path = filepath.Join(parent, filepath.Base(path))
		switch header.Typeflag {
		case tar.TypeDir:
			if err := os.MkdirAll(path, 0o755); err != nil {
				return err
			}
		case tar.TypeReg:
			written += header.Size
			if written > maxReleaseBytes {
				return fmt.Errorf("the release is larger than %d bytes", maxReleaseBytes)
			}
			if err := writeFile(path, archive, header.FileInfo().Mode()); err != nil {
				return err
			}
		case tar.TypeSymlink:
			target := filepath.Join(filepath.Dir(path), header.Linkname)
			if filepath.IsAbs(header.Linkname) || !within(folder, target) {
				return fmt.Errorf("%s links outside the release", relative)
			}
			if err := os.Symlink(header.Linkname, path); err != nil {
				return err
			}
		case tar.TypeLink:
			target := filepath.Join(folder, strings.TrimPrefix(filepath.Clean("/"+header.Linkname), "/"))
			resolved, err := filepath.EvalSymlinks(target)
			if err != nil || !within(folder, resolved) {
				return fmt.Errorf("%s links outside the release", relative)
			}
			if err := os.Link(resolved, path); err != nil {
				return err
			}
		default:
			return fmt.Errorf("%s is neither a folder, a file nor a link", relative)
		}
	}
}

func within(folder, path string) bool {
	return path == folder || strings.HasPrefix(path, folder+string(filepath.Separator))
}

// writeFile writes a file readable by all, executable by all when the tarball's was.
func writeFile(path string, contents io.Reader, mode os.FileMode) error {
	permissions := os.FileMode(0o644)
	if mode&0o111 != 0 {
		permissions = 0o755
	}
	file, err := os.OpenFile(path, os.O_WRONLY|os.O_CREATE|os.O_EXCL, permissions)
	if err != nil {
		return err
	}
	if _, err := io.Copy(file, contents); err != nil {
		file.Close()
		return err
	}
	if err := file.Close(); err != nil {
		return err
	}
	// The umask may have taken bits off: every user reads the release.
	return os.Chmod(path, permissions)
}
