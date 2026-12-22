package runnerrelease

import (
	"bytes"
	"context"
	"net/http"
	"net/http/httptest"
	"testing"
)

func TestGitHubsRunnerIsDownloadedByItsVersion(t *testing.T) {
	var asked string
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		asked = r.URL.Path
		_, _ = w.Write([]byte("tarball"))
	}))
	defer server.Close()
	var out bytes.Buffer
	if err := GitHubRunnerDownload(server.URL+"/", server.Client(), 0)(context.Background(), "2.1.0", "", &out); err != nil {
		t.Fatal(err)
	}
	if asked != "/v2.1.0/actions-runner-osx-arm64-2.1.0.tar.gz" || out.String() != "tarball" {
		t.Fatalf("asked %s, got %s", asked, out.String())
	}
}
