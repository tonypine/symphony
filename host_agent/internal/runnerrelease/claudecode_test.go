package runnerrelease

import (
	"context"
	"errors"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

const version = "2.1.337"

// The Claude Code binary of the tests: no test downloads the real one.
var binary = []byte("#!/bin/sh\necho fake claude\n")

func TestFetchClaudeCodeKeepsTheCheckedBinaryOncePerVersion(t *testing.T) {
	cache := &Cache{Root: filepath.Join(t.TempDir(), "runners")}
	calls := 0
	serve := func(_ context.Context, key, gotPlatform string, out io.Writer) error {
		calls++
		if key != version || gotPlatform != platform {
			return errors.New("asked for another Claude Code")
		}
		_, err := out.Write(binary)
		return err
	}
	folder, err := cache.FetchClaudeCode(context.Background(), version, platform, digest(binary), serve)
	if err != nil {
		t.Fatal(err)
	}
	if folder != cache.Folder(ClaudeCodeFolder(version)) || filepath.Base(folder) != "claude-code-2.1.337" {
		t.Fatalf("folder %s", folder)
	}
	if info, err := os.Stat(filepath.Join(folder, ClaudeCodeExecutable)); err != nil || info.Mode().Perm() != 0o755 {
		t.Fatalf("binary %v %v", info, err)
	}
	if again, err := cache.FetchClaudeCode(context.Background(), version, platform, digest(binary), serve); err != nil || again != folder || calls != 1 {
		t.Fatalf("second fetch %s %v, %d downloads", again, err, calls)
	}

	// A cached binary checked against another digest is fetched again; one whose download does not
	// match is refused and the cache keeps what it held.
	other := []byte("another build")
	if _, err := cache.FetchClaudeCode(context.Background(), version, platform, digest(other), writing(other)); err != nil {
		t.Fatal(err)
	}
	if body, _ := os.ReadFile(filepath.Join(folder, ClaudeCodeExecutable)); string(body) != "another build" {
		t.Fatalf("binary %q", body)
	}
	if _, err := cache.FetchClaudeCode(context.Background(), version, platform, digest(binary), writing(other)); err == nil || !strings.Contains(err.Error(), "Claude Code 2.1.337 for linux-amd64: the download's SHA-256") {
		t.Fatalf("err = %v", err)
	}

	// A folder left without the binary is fetched again, never reused.
	if err := os.Remove(filepath.Join(folder, ClaudeCodeExecutable)); err != nil {
		t.Fatal(err)
	}
	if _, err := cache.FetchClaudeCode(context.Background(), version, platform, digest(other), nil); err == nil || !strings.Contains(err.Error(), "no way to download Claude Code 2.1.337") {
		t.Fatalf("err = %v", err)
	}

	// Prune keeps the versions named, beside the trees.
	if err := cache.Prune(func() []string { return []string{tree} }); err != nil {
		t.Fatal(err)
	}
	if _, err := os.Stat(folder); !os.IsNotExist(err) {
		t.Fatalf("a version no run names stayed: %v", err)
	}
}

func TestFetchClaudeCodeRefusesWhatItCannotName(t *testing.T) {
	cache := &Cache{Root: t.TempDir()}
	for _, name := range []string{"", "latest", "2.1", "../2.1.337", "2.1.337-beta"} {
		if _, err := cache.FetchClaudeCode(context.Background(), name, platform, digest(binary), writing(binary)); err == nil {
			t.Errorf("%q passed", name)
		}
	}
	if _, err := cache.FetchClaudeCode(context.Background(), version, platform, "", writing(binary)); err == nil || !strings.Contains(err.Error(), "no digest of Claude Code") {
		t.Fatalf("err = %v", err)
	}
}

func TestFetchClaudeCodeRefusesADownloadLargerThanTheBound(t *testing.T) {
	bound := maxDownloadBytes
	maxDownloadBytes = 8
	t.Cleanup(func() { maxDownloadBytes = bound })
	cache := &Cache{Root: t.TempDir()}
	if _, err := cache.FetchClaudeCode(context.Background(), version, platform, digest(binary), writing(binary)); err == nil || !strings.Contains(err.Error(), "larger than 8 bytes") {
		t.Fatalf("err = %v", err)
	}
}

func TestClaudeCodeDownloadAsksAnthropicsNameOfThePlatform(t *testing.T) {
	var asked []string
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		asked = append(asked, r.URL.Path)
		if r.Header.Get("Authorization") != "" {
			t.Errorf("a credential went to the release bucket")
		}
		if r.URL.Path != "/releases/2.1.337/linux-x64/claude" {
			http.NotFound(w, r)
			return
		}
		_, _ = w.Write(binary)
	}))
	defer server.Close()
	fetch := ClaudeCodeDownload(server.URL+"/releases/", server.Client(), 0)

	var out strings.Builder
	if err := fetch(context.Background(), version, "linux-amd64", &out); err != nil || out.String() != string(binary) {
		t.Fatalf("download %q %v", out.String(), err)
	}
	if err := fetch(context.Background(), version, "linux-arm64", io.Discard); err == nil || !strings.Contains(err.Error(), "404") {
		t.Fatalf("err = %v", err)
	}
	if err := fetch(context.Background(), version, "windows-amd64", io.Discard); err == nil || !strings.Contains(err.Error(), "no Claude Code for windows-amd64") {
		t.Fatalf("err = %v", err)
	}
	if strings.Join(asked, ",") != "/releases/2.1.337/linux-x64/claude,/releases/2.1.337/linux-arm64/claude" {
		t.Fatalf("asked %v", asked)
	}
	if ClaudeCodeDownload("", http.DefaultClient, 0) == nil {
		t.Fatal("no download from Anthropic's releases")
	}
	unreachable := ClaudeCodeDownload("http://127.0.0.1:1", server.Client(), 0)
	if err := unreachable(context.Background(), version, "linux-amd64", io.Discard); err == nil {
		t.Fatal("an unreachable bucket answered")
	}
	bad := ClaudeCodeDownload("http://bad host", server.Client(), 0)
	if err := bad(context.Background(), version, "linux-amd64", io.Discard); err == nil {
		t.Fatal("a bad address answered")
	}
}

func TestClaudeCodeDownloadCancelsAStalledDownload(t *testing.T) {
	release := make(chan struct{})
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		_, _ = w.Write([]byte("part"))
		w.(http.Flusher).Flush()
		select {
		case <-release:
		case <-r.Context().Done():
		}
	}))
	defer server.Close()
	defer close(release)
	fetch := ClaudeCodeDownload(server.URL, server.Client(), 50*time.Millisecond)
	started := time.Now()
	err := fetch(context.Background(), version, "darwin-arm64", io.Discard)
	if err == nil || !strings.Contains(err.Error(), "the Claude Code download sent nothing for 50ms") {
		t.Fatalf("err = %v", err)
	}
	if time.Since(started) > 5*time.Second {
		t.Fatal("the stall was not cancelled in time")
	}
}
