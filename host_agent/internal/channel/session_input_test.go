package channel

import (
	"context"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"
)

// A session's input that goes silent (Symphony writes to it every 10 seconds) is broken off with why, so the
// session opens it again rather than wait on a dead connection.
func TestASessionsInputThatGoesSilentEndsSayingWhy(t *testing.T) {
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/x-ndjson")
		_, _ = w.Write([]byte("{}\n"))
		w.(http.Flusher).Flush()
		<-r.Context().Done()
	}))
	defer server.Close()
	client := New(server.URL, "credential")
	client.SessionSilentAfter = 100 * time.Millisecond
	stream, err := client.SessionInput(context.Background(), "s1")
	if err != nil {
		t.Fatal(err)
	}
	defer stream.Close()
	if _, err := stream.Next(); err != nil {
		t.Fatalf("the first frame: %v", err)
	}
	ended := make(chan error, 1)
	go func() {
		_, err := stream.Next()
		ended <- err
	}()
	select {
	case err := <-ended:
		if err == nil || !strings.Contains(err.Error(), "Symphony sent nothing on the session's input for 100ms") {
			t.Fatalf("ended with %v", err)
		}
	case <-time.After(5 * time.Second):
		t.Fatal("a silent input was waited on")
	}
}
