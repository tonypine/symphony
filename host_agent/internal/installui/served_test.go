package installui

import (
	"context"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
)

func TestTheServedBuildIsAskedOfTheAgentChannel(t *testing.T) {
	const digest = "9f86d081884c7d659a2feaa0c55ad015a3bf4f1b2b0b822cd15d6c15b0f00a08"
	answer := digest + "\n"
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path != "/agent/binary/windows-amd64/sha256" {
			http.NotFound(w, r)
			return
		}
		_, _ = w.Write([]byte(answer))
	}))
	defer server.Close()
	served := ServedDigest(server.Client(), server.URL+"/agent")
	if got, err := served(context.Background()); err != nil || got != digest {
		t.Fatalf("digest %q, %v", got, err)
	}
	answer = "<html>not found</html>"
	if _, err := served(context.Background()); err == nil || !strings.Contains(err.Error(), "not a SHA-256") {
		t.Fatalf("err %v", err)
	}
	if _, err := ServedDigest(server.Client(), server.URL+"/elsewhere")(context.Background()); err == nil {
		t.Fatal("a 404 is no digest")
	}
}

func TestTheServerIsShownAsAPersonKnowsIt(t *testing.T) {
	for address, want := range map[string]string{
		"http://100.87.127.95:9080/agent":        "http://100.87.127.95:9080",
		"https://symphony.example.ts.net/agent/": "https://symphony.example.ts.net",
		"not a url":                              "not a url",
	} {
		if got := DisplayAddress(address); got != want {
			t.Fatalf("%q: %q", address, got)
		}
	}
}
