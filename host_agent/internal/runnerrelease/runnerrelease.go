// Package runnerrelease is a host's cache of what a run starts from outside its image, the same on
// every host kind: the runner release and Claude Code. A run's runner is the release of the runner
// tree its spec names (SymphonyElixir.BuildInfo.runner_tree), which the agent downloads from
// Symphony over the agent channel (GET /agent/runner/<tree>/<platform>, with its own credential)
// and unpacks into <Root>/<tree>. Its Claude Code is the version its spec names
// (SymphonyElixir.ClaudeCode.Release), Anthropic's native binary, which the agent downloads from
// Anthropic's release bucket (ClaudeCodeDownload) into <Root>/claude-code-<version>/bin/claude.
// Both are fetched for the platform the host reports, checked against the SHA-256 run.start carries
// for that platform, kept root's and readable by all with the digest they were checked against
// beside them (.sha256), checked against it again at each use, and fetched again when the folder
// lost its executable. A download that stalls is cancelled (download.Guarded). A Linux host's
// sandboxes mount Root read-only, a macOS host's read it under their profile. Prune drops what no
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
	"io/fs"
	"os"
	"path/filepath"
	"regexp"
	"runtime"
	"strings"
	"sync"
)

// Executable is the runner's command in a release, from the release's root.
const Executable = "bin/symphony_runner"

// digestRecord is the file of a release that holds the SHA-256 its tarball was checked against.
const digestRecord = ".sha256"

// ClaudeCodeExecutable is Claude Code's command in its folder, from the folder's root.
const ClaudeCodeExecutable = "bin/claude"

// maxReleaseBytes bounds a release's unpacked files: ERTS and Symphony's code, nothing else.
var maxReleaseBytes int64 = 1 << 30

// ErrDigestMismatch is a download whose SHA-256 is not the one given: a bad pin or a tampered
// file, which fetching again does not mend.
var ErrDigestMismatch = errors.New("the download's SHA-256 is not the one given")

// maxDownloadBytes bounds a download: a runner tarball, a Claude Code binary (some 430 MB).
var maxDownloadBytes int64 = 1 << 30

// Download writes what key names (a runner tree, a Claude Code version) for platform to out: the
// agent channel's GET /agent/runner/<tree>/<platform> (channel.Client.Runner), Anthropic's release
// of a Claude Code version (ClaudeCodeDownload).
type Download func(ctx context.Context, key, platform string, out io.Writer) error

// Cache holds a host's runner releases, one folder per tree, and its Claude Code versions, one
// folder per version (ClaudeCodeFolder).
type Cache struct {
	// Root holds a folder per tree and per Claude Code version.
	Root string

	mu sync.Mutex
}

// artifact is one kind of what the cache holds.
type artifact struct {
	// what names it in errors: "runner 0123…", "Claude Code 2.1.337".
	what string
	// executable must be in its folder, from the folder's root.
	executable string
	// settle puts the checked download in partial, a folder that does not exist yet.
	settle func(download *os.File, partial string) error
}

// Platform is the platform of the agent's own binary as Symphony names a runner tarball:
// linux-amd64, linux-arm64, darwin-arm64. A driver that knows better reports its sandboxes' own
// (a Docker host's is its daemon's architecture).
func Platform() string { return runtime.GOOS + "-" + runtime.GOARCH }

var treeName = regexp.MustCompile(`^[0-9a-f]{40}$`)

// CheckTree refuses a name that is not a git tree hash.
func CheckTree(tree string) error {
	if !treeName.MatchString(tree) {
		return fmt.Errorf("%q is not a runner tree", tree)
	}
	return nil
}

// Folder is the release of tree in the cache.
func (c *Cache) Folder(tree string) string { return filepath.Join(c.Root, tree) }

var versionName = regexp.MustCompile(`^[0-9]+\.[0-9]+\.[0-9]+$`)

// CheckClaudeCodeVersion refuses a name that is not a Claude Code version (2.1.337).
func CheckClaudeCodeVersion(version string) error {
	if !versionName.MatchString(version) {
		return fmt.Errorf("%q is not a Claude Code version", version)
	}
	return nil
}

// ClaudeCodeFolder is the name of the folder of Claude Code version in the cache.
func ClaudeCodeFolder(version string) string { return "claude-code-" + version }

// Fetch answers the release of tree for platform in the cache. A release there that was checked
// against digest, and holds its executable, is kept; any other (another digest, none recorded, a
// folder left without the runner) is fetched again and replaced. The tarball must match digest,
// its SHA-256: one that does not is refused and nothing is kept.
func (c *Cache) Fetch(ctx context.Context, tree, platform, digest string, download Download) (string, error) {
	if err := CheckTree(tree); err != nil {
		return "", err
	}
	runner := artifact{what: "runner " + tree, executable: Executable, settle: func(tarball *os.File, partial string) error {
		if err := unpack(tarball, partial); err != nil {
			return fmt.Errorf("unpacking runner %s: %w", tree, err)
		}
		return nil
	}}
	return c.fetch(ctx, runner, tree, tree, platform, digest, download)
}

// FetchClaudeCode answers the folder of Claude Code version for platform in the cache, its binary
// at ClaudeCodeExecutable: kept, fetched and replaced as Fetch does a release, the binary checked
// against digest, its SHA-256.
func (c *Cache) FetchClaudeCode(ctx context.Context, version, platform, digest string, download Download) (string, error) {
	if err := CheckClaudeCodeVersion(version); err != nil {
		return "", err
	}
	claudeCode := artifact{what: "Claude Code " + version, executable: ClaudeCodeExecutable, settle: func(binary *os.File, partial string) error {
		if err := os.MkdirAll(filepath.Join(partial, filepath.Dir(ClaudeCodeExecutable)), 0o755); err != nil {
			return err
		}
		return writeFile(filepath.Join(partial, ClaudeCodeExecutable), binary, 0o755)
	}}
	return c.fetch(ctx, claudeCode, ClaudeCodeFolder(version), version, platform, digest, download)
}

// FetchGitHubRunner answers the folder of version of GitHub's runner program, fetched and checked as Fetch does a release.
func (c *Cache) FetchGitHubRunner(ctx context.Context, version, platform, digest string, download Download) (string, error) {
	program := artifact{what: "GitHub's runner " + version, executable: "run.sh", settle: func(tarball *os.File, partial string) error {
		return unpack(tarball, partial)
	}}
	return c.fetch(ctx, program, version, version, platform, digest, download)
}

// fetch answers the folder name of item in the cache, fetching key for platform with download when
// the folder is not what digest says (see Fetch).
func (c *Cache) fetch(ctx context.Context, item artifact, name, key, platform, digest string, download Download) (string, error) {
	want := strings.ToLower(digest)
	if want == "" {
		return "", fmt.Errorf("Symphony gave no digest of %s for %s", item.what, platform)
	}
	c.mu.Lock()
	defer c.mu.Unlock()
	folder := c.Folder(name)
	if holds(folder, item.executable, want) {
		return folder, nil
	}
	if download == nil {
		return "", fmt.Errorf("no way to download %s", item.what)
	}
	if err := os.MkdirAll(c.Root, 0o755); err != nil {
		return "", err
	}
	if err := os.Chmod(c.Root, 0o755); err != nil {
		return "", err
	}
	downloaded, err := os.CreateTemp(c.Root, ".download-*")
	if err != nil {
		return "", err
	}
	defer os.Remove(downloaded.Name())
	defer downloaded.Close()
	hash := sha256.New()
	out := &boundedWriter{out: io.MultiWriter(downloaded, hash), left: maxDownloadBytes}
	if err := download(ctx, key, platform, out); err != nil {
		return "", fmt.Errorf("downloading %s for %s: %w", item.what, platform, err)
	}
	if got := hex.EncodeToString(hash.Sum(nil)); got != want {
		return "", fmt.Errorf("%s for %s: %w: it is %s, Symphony gave %s", item.what, platform, ErrDigestMismatch, got, want)
	}
	if _, err := downloaded.Seek(0, io.SeekStart); err != nil {
		return "", err
	}
	partial := folder + ".partial"
	if err := os.RemoveAll(partial); err != nil {
		return "", err
	}
	if err := settle(item, downloaded, partial, want); err != nil {
		os.RemoveAll(partial)
		return "", err
	}
	if err := replace(folder, partial); err != nil {
		os.RemoveAll(partial)
		return "", err
	}
	return folder, nil
}

// holds says whether folder was checked against digest and still has its executable.
func holds(folder, executable, digest string) bool {
	if _, err := os.Stat(filepath.Join(folder, executable)); err != nil {
		return false
	}
	recorded, err := os.ReadFile(filepath.Join(folder, digestRecord))
	return err == nil && strings.TrimSpace(string(recorded)) == digest
}

// settle puts the download in partial as item says and records digest in it: one that leaves no
// executable is refused.
func settle(item artifact, downloaded *os.File, partial, digest string) error {
	if err := item.settle(downloaded, partial); err != nil {
		return err
	}
	if _, err := os.Stat(filepath.Join(partial, item.executable)); err != nil {
		return fmt.Errorf("%s holds no %s", item.what, item.executable)
	}
	return writeFile(filepath.Join(partial, digestRecord), strings.NewReader(digest+"\n"), 0o644)
}

// boundedWriter refuses to write past left bytes.
type boundedWriter struct {
	out  io.Writer
	left int64
}

func (w *boundedWriter) Write(data []byte) (int, error) {
	if int64(len(data)) > w.left {
		return 0, fmt.Errorf("the download is larger than %d bytes", maxDownloadBytes)
	}
	w.left -= int64(len(data))
	return w.out.Write(data)
}

// replace puts partial in folder's place: a folder already there (a release fetched for another
// digest, or left without its runner) is moved aside first, then removed.
func replace(folder, partial string) error {
	if _, err := os.Lstat(folder); err == nil {
		stale := folder + ".stale"
		if err := os.RemoveAll(stale); err != nil {
			return err
		}
		if err := os.Rename(folder, stale); err != nil {
			return err
		}
		defer os.RemoveAll(stale)
	}
	return os.Rename(partial, folder)
}

// Prune removes from the cache every folder not named by keep (runner trees, ClaudeCodeFolder
// names), and what an interrupted fetch left. keep is read under the cache's lock, which a fetch
// holds too: a folder named only once its fetch began (a new pin) is never pruned under it.
func (c *Cache) Prune(keep func() []string) error {
	c.mu.Lock()
	defer c.mu.Unlock()
	kept := map[string]bool{}
	for _, name := range keep() {
		kept[name] = true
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
// nothing else. A symbolic link must resolve inside it once every entry is unpacked, its chain of
// links followed: one that leads out, or nowhere, is refused. Files are root's, readable by all,
// executable by all when the tarball's were; folders are open to all.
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
			return settleTree(folder)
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

// settleTree opens every folder under folder to all, whatever the umask took off, and refuses a
// symbolic link that does not resolve inside folder.
func settleTree(folder string) error {
	return filepath.WalkDir(folder, func(path string, entry fs.DirEntry, err error) error {
		if err != nil {
			return err
		}
		switch {
		case entry.IsDir():
			return os.Chmod(path, 0o755)
		case entry.Type()&fs.ModeSymlink != 0:
			resolved, err := filepath.EvalSymlinks(path)
			if err != nil || !within(folder, resolved) {
				relative, _ := filepath.Rel(folder, path)
				return fmt.Errorf("%s links outside the release", relative)
			}
		}
		return nil
	})
}

func within(folder, path string) bool {
	return path == folder || strings.HasPrefix(path, folder+string(filepath.Separator))
}

// writeFile writes a file readable by all, executable by all when mode is.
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
