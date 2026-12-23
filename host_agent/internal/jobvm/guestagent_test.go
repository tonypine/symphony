package jobvm

import (
	"archive/tar"
	"bytes"
	"compress/gzip"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"sync/atomic"
	"testing"
)

// guestAgentRelease is an archive as the release's: the program in a folder, beside a README.
func guestAgentRelease(t *testing.T, program string) []byte {
	t.Helper()
	var archive bytes.Buffer
	zipped := gzip.NewWriter(&archive)
	files := tar.NewWriter(zipped)
	for _, file := range []struct{ name, body string }{{"README.md", "readme"}, {"tart-guest-agent-darwin-all/tart-guest-agent", program}} {
		if err := files.WriteHeader(&tar.Header{Name: file.name, Mode: 0o755, Size: int64(len(file.body)), Typeflag: tar.TypeReg}); err != nil {
			t.Fatal(err)
		}
		if _, err := files.Write([]byte(file.body)); err != nil {
			t.Fatal(err)
		}
	}
	if err := files.Close(); err != nil {
		t.Fatal(err)
	}
	if err := zipped.Close(); err != nil {
		t.Fatal(err)
	}
	return archive.Bytes()
}

// The pinned archive is downloaded once and its program kept; later fetches use what was kept.
func TestTheGuestAgentIsDownloadedCheckedAndKept(t *testing.T) {
	archive := guestAgentRelease(t, "the 0.16.0 program")
	sum := sha256.Sum256(archive)
	var asked atomic.Int32
	server := httptest.NewServer(http.HandlerFunc(func(answer http.ResponseWriter, request *http.Request) {
		asked.Add(1)
		_, _ = answer.Write(archive)
	}))
	defer server.Close()
	fetch := fetchGuestAgent(t.TempDir(), server.URL+"/a.tar.gz", hex.EncodeToString(sum[:]), server.Client())
	for range 2 {
		program, err := fetch(context.Background())
		if err != nil {
			t.Fatal(err)
		}
		if kept, err := os.ReadFile(program); err != nil || string(kept) != "the 0.16.0 program" || filepath.Base(program) != "tart-guest-agent" {
			t.Fatalf("%s: %q %v", program, kept, err)
		}
	}
	if asked.Load() != 1 {
		t.Fatalf("downloaded %d times", asked.Load())
	}
}

// An archive that is not the pinned one is refused, saying both digests, and nothing of it is kept.
func TestAGuestAgentWhoseDigestDiffersIsRefused(t *testing.T) {
	server := httptest.NewServer(http.HandlerFunc(func(answer http.ResponseWriter, request *http.Request) {
		_, _ = answer.Write(guestAgentRelease(t, "someone else's program"))
	}))
	defer server.Close()
	folder := t.TempDir()
	_, err := fetchGuestAgent(folder, server.URL+"/a.tar.gz", GuestAgentArchiveDigest, server.Client())(context.Background())
	if err == nil || !strings.Contains(err.Error(), "is not the pinned one") || !strings.Contains(err.Error(), "not "+GuestAgentArchiveDigest) {
		t.Fatalf("err = %v", err)
	}
	if left, _ := os.ReadDir(folder); len(left) != 0 {
		t.Fatalf("kept %v", left)
	}
}

// A release that is not there is said with the address and GitHub's answer.
func TestAGuestAgentThatCannotBeDownloadedSaysWhy(t *testing.T) {
	server := httptest.NewServer(http.NotFoundHandler())
	defer server.Close()
	_, err := FetchGuestAgent(t.TempDir(), server.URL, server.Client())(context.Background())
	if err == nil || !strings.Contains(err.Error(), "/v"+GuestAgentVersion+"/tart-guest-agent-darwin-all.tar.gz answered 404") {
		t.Fatalf("err = %v", err)
	}
}

// An archive without the program says so.
func TestAnArchiveWithoutTheGuestAgentSaysSo(t *testing.T) {
	if _, err := programInArchive(guestAgentRelease(t, "x"), "softnet"); err == nil || err.Error() != "it holds no softnet" {
		t.Fatalf("err = %v", err)
	}
	if _, err := programInArchive([]byte("not gzip"), "tart-guest-agent"); err == nil {
		t.Fatal("a file that is no archive was read")
	}
}
