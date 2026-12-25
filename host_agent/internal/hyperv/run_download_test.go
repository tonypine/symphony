package hyperv

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

const imageBytes = "an image"

func imageOf(address string) Image {
	sum := sha256.Sum256([]byte(imageBytes))
	return Image{URL: address, SHA256: hex.EncodeToString(sum[:])}
}

// serveImage serves an image a byte at a time, every apart, and once it sent stopAfter of them (0: all) no more.
func serveImage(t *testing.T, every time.Duration, stopAfter int) *httptest.Server {
	t.Helper()
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		for i := range len(imageBytes) {
			if stopAfter > 0 && i == stopAfter {
				<-r.Context().Done()
				return
			}
			_, _ = w.Write([]byte{imageBytes[i]})
			w.(http.Flusher).Flush()
			time.Sleep(every)
		}
	}))
	t.Cleanup(server.Close)
	return server
}

func TestAnImageWhoseBytesStopComingEndsItsDownloadNamingTheStall(t *testing.T) {
	server := serveImage(t, 0, 3)
	path := filepath.Join(t.TempDir(), "image")
	var done int64
	err := downloadImage(context.Background(), imageOf(server.URL), path, 50*time.Millisecond, func(bytes, _ int64) { done = bytes })
	if err == nil || !strings.Contains(err.Error(), "the download of "+server.URL+" sent nothing for 50ms") {
		t.Fatalf("err = %v", err)
	}
	if done != 3 {
		t.Fatalf("%d bytes came", done)
	}
	for _, left := range []string{path, path + ".part"} {
		if _, err := os.Stat(left); !os.IsNotExist(err) {
			t.Fatalf("%s was left: %v", left, err)
		}
	}
}

func TestASlowImageWhoseBytesKeepComingIsDownloaded(t *testing.T) {
	server := serveImage(t, 60*time.Millisecond, 0)
	path := filepath.Join(t.TempDir(), "image")
	// Longer in all than a stall may last.
	if err := downloadImage(context.Background(), imageOf(server.URL), path, 300*time.Millisecond, nil); err != nil {
		t.Fatal(err)
	}
	if got, _ := os.ReadFile(path); string(got) != imageBytes {
		t.Fatalf("image = %q", got)
	}
}
