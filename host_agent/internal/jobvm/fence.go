package jobvm

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"os"
	"path/filepath"
	"sync"
	"time"

	"github.com/tonypine/symphony/host_agent/internal/manifest"
	"github.com/tonypine/symphony/host_agent/internal/runnerrelease"
)

// The network fence is softnet at FenceFolder, root's with its set-user-ID bit: tart runs it to put a job VM behind the
// fence. The agent cannot put it there (that needs root), and never takes Homebrew's: a set-user-ID root program a person's
// own programs can overwrite would let any of them become root. So the agent fetches the pinned version itself, checks it,
// keeps it in its own folder (<Dir>/softnet/<version>/softnet) and reports it ready to install (Fence); the Mac's app
// copies it to FenceFolder in one administrator prompt, and checks the copy against SoftnetProgramDigest before it sets the
// bit.

const (
	// SoftnetVersion is the version of softnet the fence is.
	SoftnetVersion = "0.26.0"
	// SoftnetDigest is the SHA-256 of SoftnetVersion's softnet.tar.gz, as its release's checksums file says.
	SoftnetDigest = "8469759f9cdfaaba52a150b629877985129308461702bc074c3ad7727837db82"
	// SoftnetProgramDigest is the SHA-256 of the program in that tarball (softnet, a universal binary): the installed
	// copy is checked against it.
	SoftnetProgramDigest = "2ea5572268f814317bc3944d1352032f1f4dafe00bfe453eefc64e9dc32627a3"
	// noFence is what Ready says once the fence is fetched and not installed.
	noFence = "This Mac has no network fence for job VMs yet: install it from Settings › Infrastructure."
	// fetchingFence is what Ready says while the fence is fetched.
	fetchingFence = "This Mac is fetching the network fence for job VMs."
)

// fencePath is the installed fence.
var fencePath = filepath.Join(FenceFolder, "softnet")

// fencing is what is known of the fence: whether its fetch goes on, where the fetched program is, how the last fetch failed
// and when, and the digest of the installed copy as last read, with the size and time it was read at.
type fencing struct {
	mu       sync.Mutex
	fetching bool
	source   string
	failure  error
	failedAt time.Time

	readSize     int64
	readModified time.Time
	readDigest   string
}

// FetchSoftnet is softnet's program for a Mac (SoftnetVersion), in programs, downloaded with download when it is not there
// and checked against SoftnetDigest.
func FetchSoftnet(programs *runnerrelease.Cache, download runnerrelease.Download) func(ctx context.Context) (string, error) {
	return func(ctx context.Context) (string, error) {
		folder, err := programs.FetchSoftnet(ctx, SoftnetVersion, "darwin-arm64", SoftnetDigest, download)
		if err != nil {
			return "", err
		}
		return filepath.Join(folder, runnerrelease.SoftnetExecutable), nil
	}
}

// Fence is where the network fence stands, for the machine's report: installed when the installed copy is root's, with its
// set-user-ID bit, and the pinned program; else ready to install once the pinned program is fetched and checked, which it
// starts beside (fetching), or failed and why.
func (m *Machine) Fence(context.Context) *manifest.JobVMFence {
	fence := &manifest.JobVMFence{Version: SoftnetVersion, SHA256: SoftnetProgramDigest}
	if info, err := m.Stat(fencePath); err == nil && m.RootSetUID(info) && m.installedDigest(info) == SoftnetProgramDigest {
		fence.State = manifest.JobVMFenceInstalled
		return fence
	}
	source, err := m.fetchedFence()
	switch {
	case source != "":
		fence.State, fence.Source = manifest.JobVMFenceReadyToInstall, source
	case err != nil:
		fence.State, fence.Problem = manifest.JobVMFenceFailed, err.Error()
	default:
		fence.State = manifest.JobVMFenceFetching
	}
	return fence
}

// fenceMissing is why no job VM can start while the fence is not installed: it is fetched, or its fetch goes on or failed.
func (m *Machine) fenceMissing() error {
	source, err := m.fetchedFence()
	switch {
	case source != "":
		return errors.New(noFence)
	case err != nil:
		return err
	default:
		return errors.New(fetchingFence)
	}
}

// fetchedFence is the fetched and checked program, once it is there. Else it starts fetching it beside, one fetch at a time,
// unless the last fetch failed less than FetchRetry ago, which it says.
func (m *Machine) fetchedFence() (string, error) {
	m.fencing.mu.Lock()
	defer m.fencing.mu.Unlock()
	if m.fencing.fetching {
		return "", nil
	}
	if m.fencing.source != "" {
		if _, err := os.Stat(m.fencing.source); err == nil {
			return m.fencing.source, nil
		}
		m.fencing.source = ""
	}
	if m.fencing.failure != nil && m.now().Sub(m.fencing.failedAt) < m.FetchRetry {
		return "", fmt.Errorf("This Mac could not fetch the network fence for job VMs, and tries again at %s: %w", m.fencing.failedAt.Add(m.FetchRetry).Format("15:04"), m.fencing.failure)
	}
	m.fencing.fetching = true
	ctx := m.background
	if ctx == nil {
		ctx = context.Background()
	}
	go func() {
		source, err := m.fetchFence(ctx)
		m.fencing.mu.Lock()
		defer m.fencing.mu.Unlock()
		m.fencing.fetching, m.fencing.source, m.fencing.failure, m.fencing.failedAt = false, source, err, m.now()
		if err != nil {
			m.logf("the network fence could not be fetched: %v", err)
		} else {
			m.logf("fetched the network fence, softnet %s, to %s", SoftnetVersion, source)
		}
	}()
	return "", nil
}

// fetchFence fetches the pinned program and checks the file itself against SoftnetProgramDigest: the app checks its copy
// against that digest too.
func (m *Machine) fetchFence(ctx context.Context) (string, error) {
	if m.Softnet == nil {
		return "", errors.New("this agent has no way to fetch softnet")
	}
	source, err := m.Softnet(ctx)
	if err != nil {
		return "", err
	}
	digest, err := m.fileDigest(source)
	if err != nil {
		return "", fmt.Errorf("softnet's program: %w", err)
	}
	if digest != SoftnetProgramDigest {
		return "", fmt.Errorf("softnet's program is %s, not the pinned %s", digest, SoftnetProgramDigest)
	}
	return source, nil
}

// installedDigest is the SHA-256 of the installed fence, read again only when its size or time changed; "" when it cannot
// be read.
func (m *Machine) installedDigest(info fs.FileInfo) string {
	m.fencing.mu.Lock()
	defer m.fencing.mu.Unlock()
	if m.fencing.readDigest != "" && m.fencing.readSize == info.Size() && m.fencing.readModified.Equal(info.ModTime()) {
		return m.fencing.readDigest
	}
	digest, err := m.fileDigest(fencePath)
	if err != nil {
		m.logf("the network fence could not be read: %v", err)
		return ""
	}
	m.fencing.readSize, m.fencing.readModified, m.fencing.readDigest = info.Size(), info.ModTime(), digest
	return digest
}

func (m *Machine) fileDigest(path string) (string, error) {
	if m.FileDigest != nil {
		return m.FileDigest(path)
	}
	return FileDigest(path)
}

// FileDigest is the SHA-256 of the file at path, in lowercase hex.
func FileDigest(path string) (string, error) {
	file, err := os.Open(path)
	if err != nil {
		return "", err
	}
	defer file.Close()
	hash := sha256.New()
	if _, err := io.Copy(hash, file); err != nil {
		return "", err
	}
	return hex.EncodeToString(hash.Sum(nil)), nil
}
