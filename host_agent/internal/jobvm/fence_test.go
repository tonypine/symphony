package jobvm

import (
	"context"
	"errors"
	"io"
	"io/fs"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/tonypine/symphony/host_agent/internal/manifest"
	"github.com/tonypine/symphony/host_agent/internal/runnerrelease"
)

// awaitFence is what Ready says until the fence's fetch ended, each sentence once.
func awaitFence(t *testing.T, m *Machine) []string {
	t.Helper()
	var said []string
	for deadline := time.Now().Add(5 * time.Second); ; time.Sleep(time.Millisecond) {
		err := m.Ready(context.Background())
		if err == nil {
			return append(said, "")
		}
		if len(said) == 0 || said[len(said)-1] != err.Error() {
			said = append(said, err.Error())
		}
		if err.Error() != fetchingFence {
			return said
		}
		if time.Now().After(deadline) {
			t.Fatalf("still fetching: %q", said)
		}
	}
}

// fenceOf is m's fence once its fetch ended.
func fenceOf(t *testing.T, m *Machine) *manifest.JobVMFence {
	t.Helper()
	for deadline := time.Now().Add(5 * time.Second); ; time.Sleep(time.Millisecond) {
		fence := m.Fence(context.Background())
		if fence.State != manifest.JobVMFenceFetching {
			return fence
		}
		if time.Now().After(deadline) {
			t.Fatalf("still fetching: %+v", fence)
		}
	}
}

// notInstalled is m on a Mac with no fence installed.
func notInstalled(m *Machine) {
	m.Stat = func(path string) (fs.FileInfo, error) {
		if path == fencePath {
			return nil, os.ErrNotExist
		}
		return os.Stat(os.Args[0])
	}
}

// A Mac with no fence fetches the pinned one beside, says so while it does, then offers it to install; once installed
// (root's, set-user-ID, the pinned program) it is installed, and an installed copy of another program is offered again.
func TestTheFenceIsFetchedThenOfferedThenInstalled(t *testing.T) {
	w := newWorld(t)
	m, _ := w.machine(oneSlot)
	notInstalled(m)
	release := make(chan struct{})
	fetch := m.Softnet
	var calls int
	var mu sync.Mutex
	m.Softnet = func(ctx context.Context) (string, error) {
		mu.Lock()
		calls++
		mu.Unlock()
		<-release
		return fetch(ctx)
	}

	if err := m.Ready(context.Background()); err == nil || err.Error() != fetchingFence {
		t.Fatalf("err = %v", err)
	}
	fetching := m.Fence(context.Background())
	if *fetching != (manifest.JobVMFence{State: manifest.JobVMFenceFetching, Version: "0.26.0", SHA256: SoftnetProgramDigest}) {
		t.Fatalf("fence %+v", fetching)
	}
	close(release)
	fence := fenceOf(t, m)
	if fence.State != manifest.JobVMFenceReadyToInstall || !filepath.IsAbs(fence.Source) || filepath.Base(fence.Source) != "softnet" ||
		fence.Version != SoftnetVersion || fence.SHA256 != SoftnetProgramDigest || fence.Problem != "" {
		t.Fatalf("fence %+v", fence)
	}
	if err := m.Ready(context.Background()); err == nil || err.Error() != noFence {
		t.Fatalf("err = %v", err)
	}
	if calls != 1 {
		t.Fatalf("fetched %d times", calls)
	}

	// The fetched program gone, it is fetched again.
	if err := os.Remove(fence.Source); err != nil {
		t.Fatal(err)
	}
	if fence := fenceOf(t, m); fence.State != manifest.JobVMFenceReadyToInstall || calls != 2 {
		t.Fatalf("fence %+v after %d fetches", fence, calls)
	}

	m.Stat = func(string) (fs.FileInfo, error) { return os.Stat(os.Args[0]) }
	if fence := m.Fence(context.Background()); fence.State != manifest.JobVMFenceInstalled || fence.Source != "" {
		t.Fatalf("fence %+v", fence)
	}

	// An installed copy of another program (an older version) is offered again, and still fences the VMs meanwhile.
	other := newWorld(t)
	older, _ := other.machine(oneSlot)
	older.FileDigest = func(path string) (string, error) {
		if path == fencePath {
			return "an older softnet", nil
		}
		return SoftnetProgramDigest, nil
	}
	if fence := fenceOf(t, older); fence.State != manifest.JobVMFenceReadyToInstall {
		t.Fatalf("fence %+v", fence)
	}
	if err := older.Ready(context.Background()); err != nil {
		t.Fatal(err)
	}
	// Nor is a copy that is not root's with its set-user-ID bit installed.
	older.RootSetUID = func(fs.FileInfo) bool { return false }
	older.FileDigest = func(string) (string, error) { return SoftnetProgramDigest, nil }
	if fence := older.Fence(context.Background()); fence.State != manifest.JobVMFenceReadyToInstall {
		t.Fatalf("fence %+v", fence)
	}
}

// A fetch that fails says why, on the report and in Ready, until FetchRetry passed; then the fence is fetched again.
func TestAFenceThatCouldNotBeFetchedSaysWhyAndIsFetchedAgainLater(t *testing.T) {
	w := newWorld(t)
	m, logs := w.machine(oneSlot)
	notInstalled(m)
	now := time.Date(2026, 12, 22, 14, 0, 0, 0, time.Local)
	m.Now = func() time.Time { return now }
	m.FetchRetry = 10 * time.Minute
	fetch := m.Softnet
	m.Softnet = func(context.Context) (string, error) {
		return "", errors.New("downloading softnet 0.26.0 for darwin-arm64: GET https://github.com/...: 404 Not Found")
	}
	said := awaitFence(t, m)
	want := "This Mac could not fetch the network fence for job VMs, and tries again at 14:10: downloading softnet 0.26.0 for darwin-arm64: GET https://github.com/...: 404 Not Found"
	if said[len(said)-1] != want {
		t.Fatalf("said %q", said)
	}
	if fence := m.Fence(context.Background()); fence.State != manifest.JobVMFenceFailed || fence.Problem != want || fence.Source != "" {
		t.Fatalf("fence %+v", fence)
	}
	if !strings.Contains(logs.String(), "the network fence could not be fetched") {
		t.Fatalf("logs %s", logs)
	}
	m.Softnet = fetch
	now = now.Add(10 * time.Minute)
	if fence := fenceOf(t, m); fence.State != manifest.JobVMFenceReadyToInstall {
		t.Fatalf("fence %+v", fence)
	}
}

// A fetched program that is not the pinned one is refused: the app would check its copy against the pinned digest.
func TestAFetchedFenceThatIsNotThePinnedProgramIsRefused(t *testing.T) {
	w := newWorld(t)
	m, _ := w.machine(oneSlot)
	notInstalled(m)
	m.FileDigest = func(string) (string, error) { return "another program", nil }
	fence := fenceOf(t, m)
	if fence.State != manifest.JobVMFenceFailed || !strings.Contains(fence.Problem, "softnet's program is another program, not the pinned "+SoftnetProgramDigest) {
		t.Fatalf("fence %+v", fence)
	}
	none, _ := w.machine(oneSlot)
	notInstalled(none)
	none.Softnet = nil
	if fence := fenceOf(t, none); fence.State != manifest.JobVMFenceFailed || !strings.Contains(fence.Problem, "no way to fetch softnet") {
		t.Fatalf("fence %+v", fence)
	}
}

// The installed copy is read again only when its size or time changed: a report reads its file once.
func TestTheInstalledFenceIsReadOnceUntilItChanges(t *testing.T) {
	w := newWorld(t)
	m, _ := w.machine(oneSlot)
	file := filepath.Join(t.TempDir(), "softnet")
	if err := os.WriteFile(file, []byte("softnet"), 0o755); err != nil {
		t.Fatal(err)
	}
	m.Stat = func(string) (fs.FileInfo, error) { return os.Stat(file) }
	reads := 0
	m.FileDigest = func(string) (string, error) { reads++; return SoftnetProgramDigest, nil }
	for range 3 {
		if fence := m.Fence(context.Background()); fence.State != manifest.JobVMFenceInstalled {
			t.Fatalf("fence %+v", fence)
		}
	}
	if reads != 1 {
		t.Fatalf("read %d times", reads)
	}
	if err := os.WriteFile(file, []byte("softnet, a new one"), 0o755); err != nil {
		t.Fatal(err)
	}
	m.Fence(context.Background())
	if reads != 2 {
		t.Fatalf("read %d times", reads)
	}
	m.FileDigest = func(string) (string, error) { return "", errors.New("permission denied") }
	if err := os.WriteFile(file, []byte("softnet, unreadable"), 0o755); err != nil {
		t.Fatal(err)
	}
	if fence := fenceOf(t, m); fence.State == manifest.JobVMFenceInstalled {
		t.Fatalf("fence %+v", fence)
	}
}

// FileDigest is a file's SHA-256.
func TestFileDigestIsTheFilesSHA256(t *testing.T) {
	file := filepath.Join(t.TempDir(), "softnet")
	if err := os.WriteFile(file, []byte("abc"), 0o600); err != nil {
		t.Fatal(err)
	}
	if got, err := FileDigest(file); err != nil || got != "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad" {
		t.Fatalf("got %s, err = %v", got, err)
	}
	if _, err := FileDigest(file + ".missing"); err == nil {
		t.Fatal("a missing file has a digest")
	}
}

// FetchSoftnet keeps the program at <root>/<version>/softnet, from a tarball checked against SoftnetDigest: any other is
// refused and nothing is kept.
func TestFetchSoftnetChecksTheTarballAgainstThePin(t *testing.T) {
	root := t.TempDir()
	served := 0
	program := FetchSoftnet(&runnerrelease.Cache{Root: root}, func(_ context.Context, version, platform string, out io.Writer) error {
		served++
		_, err := out.Write([]byte("not softnet " + version + " " + platform))
		return err
	})
	if _, err := program(context.Background()); !errors.Is(err, runnerrelease.ErrDigestMismatch) {
		t.Fatalf("err = %v", err)
	}
	if entries, _ := os.ReadDir(root); len(entries) != 0 {
		t.Fatalf("kept %v", entries)
	}
	if served != 1 {
		t.Fatalf("served %d", served)
	}
}
