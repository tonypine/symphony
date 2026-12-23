package jobvm

import (
	"archive/tar"
	"bytes"
	"compress/gzip"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"net/http"
	"os"
	"path"
	"path/filepath"
	"strings"
)

// The tart guest agent the job copy holds, pinned like GitHub's runner program: the image's (0.14.1) leaks one VSOCK socket
// per `tart exec` into everything it starts, and after some 250 of them a command's shell starts with more descriptors
// than it may have. 0.15.0 marks them close-on-exec; 0.16.0 recovers from aborted connections and reaps detached
// commands. GuestAgentArchiveDigest is the SHA-256 of the release's darwin archive, as its checksums file says; the
// archive holds the universal binary tart-guest-agent.
const (
	GuestAgentVersion       = "0.16.0"
	GuestAgentArchiveDigest = "eba1075696c9ef92fd9da6a7d66e2fcaf999f12ea313d83630dea994cfbc459d"
	GuestAgentReleases      = "https://github.com/openai/tart-guest-agent/releases/download"
	// guestAgentProgram is where the image's guest agent is, as its two jobs run it: a Homebrew link, which the recipe
	// follows to the file it names.
	guestAgentProgram = "/opt/homebrew/bin/tart-guest-agent"
)

// guestAgentArchive is the release's darwin archive's address under releases.
func guestAgentArchive(releases string) string {
	return strings.TrimRight(releases, "/") + "/v" + GuestAgentVersion + "/tart-guest-agent-darwin-all.tar.gz"
}

// FetchGuestAgent is the path of the pinned tart guest agent's program on the Mac, in folder: downloaded from releases
// with client when it is not there, its archive checked against GuestAgentArchiveDigest before anything of it is kept.
func FetchGuestAgent(folder, releases string, client *http.Client) func(ctx context.Context) (string, error) {
	return fetchGuestAgent(folder, guestAgentArchive(releases), GuestAgentArchiveDigest, client)
}

// fetchGuestAgent is FetchGuestAgent for the archive at address, whose SHA-256 must be digest.
func fetchGuestAgent(folder, address, digest string, client *http.Client) func(ctx context.Context) (string, error) {
	return func(ctx context.Context) (string, error) {
		kept := filepath.Join(folder, GuestAgentVersion, "tart-guest-agent")
		record := kept + ".archive-sha256"
		if recorded, err := os.ReadFile(record); err == nil && strings.TrimSpace(string(recorded)) == digest {
			if _, err := os.Stat(kept); err == nil {
				return kept, nil
			}
		}
		request, err := http.NewRequestWithContext(ctx, http.MethodGet, address, nil)
		if err != nil {
			return "", err
		}
		response, err := client.Do(request)
		if err != nil {
			return "", fmt.Errorf("the tart guest agent %s could not be downloaded: %w", GuestAgentVersion, err)
		}
		defer response.Body.Close()
		if response.StatusCode != http.StatusOK {
			return "", fmt.Errorf("the tart guest agent %s could not be downloaded: %s answered %s", GuestAgentVersion, address, response.Status)
		}
		archive, err := io.ReadAll(io.LimitReader(response.Body, 64<<20))
		if err != nil {
			return "", fmt.Errorf("the tart guest agent %s could not be downloaded: %w", GuestAgentVersion, err)
		}
		sum := sha256.Sum256(archive)
		if got := hex.EncodeToString(sum[:]); got != digest {
			return "", fmt.Errorf("the tart guest agent %s's archive is not the pinned one: its SHA-256 is %s, not %s", GuestAgentVersion, got, digest)
		}
		program, err := programInArchive(archive, "tart-guest-agent")
		if err != nil {
			return "", fmt.Errorf("the tart guest agent %s's archive: %w", GuestAgentVersion, err)
		}
		if err := os.MkdirAll(filepath.Dir(kept), 0o700); err != nil {
			return "", err
		}
		if err := os.WriteFile(kept+".new", program, 0o755); err != nil {
			return "", err
		}
		if err := os.Rename(kept+".new", kept); err != nil {
			return "", err
		}
		if err := os.WriteFile(record, []byte(digest+"\n"), 0o600); err != nil {
			return "", err
		}
		return kept, nil
	}
}

// programInArchive is the file called name in the gzipped tarball archive, at any depth.
func programInArchive(archive []byte, name string) ([]byte, error) {
	zipped, err := gzip.NewReader(bytes.NewReader(archive))
	if err != nil {
		return nil, err
	}
	files := tar.NewReader(zipped)
	for {
		header, err := files.Next()
		if errors.Is(err, io.EOF) {
			return nil, fmt.Errorf("it holds no %s", name)
		}
		if err != nil {
			return nil, err
		}
		if header.Typeflag == tar.TypeReg && path.Base(header.Name) == name {
			return io.ReadAll(io.LimitReader(files, 128<<20))
		}
	}
}

// guestAgentScript puts the program on its standard input in place of the guest agent the image's jobs run ($1, a link
// followed to the file it names): written beside it and moved over it, so the daemon that carries this very command keeps
// running its old program until the copy's shutdown; it then checks that the new one says its version is $2.
const guestAgentScript = `set -eu
target=$(/usr/bin/readlink -f "$1")
[ -f "$target" ] || { echo "no guest agent at $1"; exit 1; }
cat > "$target.new"
chown "$(/usr/bin/stat -f %u:%g "$target")" "$target.new"
chmod 0755 "$target.new"
mv -f "$target.new" "$target"
said=$("$1" --version 2>&1)
case "$said" in *"$2"*) ;; *) echo "the guest agent at $1 says: $said"; exit 1 ;; esac
echo "$target"`
