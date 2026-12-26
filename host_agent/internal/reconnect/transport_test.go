package reconnect

import (
	"context"
	"io"
	"net/http"
	"net/http/httptest"
	"sync"
	"testing"
	"time"
)

// symphony is an HTTP/2 server that notes the connection of each request; /hang is never answered, and /half breaks off.
func symphony(t *testing.T) (server *httptest.Server, connections func() []string) {
	t.Helper()
	var mu sync.Mutex
	var seen []string
	server = httptest.NewUnstartedServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		mu.Lock()
		seen = append(seen, r.RemoteAddr)
		mu.Unlock()
		switch r.URL.Path {
		case "/hang":
			<-r.Context().Done()
		case "/half":
			_, _ = w.Write([]byte("ha"))
			w.(http.Flusher).Flush()
			<-r.Context().Done()
		case "/stream":
			for r.Context().Err() == nil {
				_, _ = w.Write([]byte("."))
				w.(http.Flusher).Flush()
				time.Sleep(5 * time.Millisecond)
			}
		}
	}))
	server.EnableHTTP2 = true
	server.StartTLS()
	t.Cleanup(server.Close)
	return server, func() []string {
		mu.Lock()
		defer mu.Unlock()
		return append([]string(nil), seen...)
	}
}

func get(ctx context.Context, client *http.Client, url string) error {
	request, err := http.NewRequestWithContext(ctx, http.MethodGet, url, nil)
	if err != nil {
		return err
	}
	response, err := client.Do(request)
	if err != nil {
		return err
	}
	defer response.Body.Close()
	_, err = io.Copy(io.Discard, response.Body)
	return err
}

func clientOf(server *httptest.Server) *http.Client {
	return &http.Client{Transport: NewTransport(server.Client().Transport.(*http.Transport)), Timeout: 100 * time.Millisecond}
}

func TestARequestWithNoAnswerHasTheNextGoOverANewConnectionWhileAStreamLivesOnTheOld(t *testing.T) {
	for _, path := range []string{"/hang", "/half"} {
		server, connections := symphony(t)
		client := clientOf(server)
		streaming := &http.Client{Transport: client.Transport}
		stream, err := streaming.Get(server.URL + "/stream")
		if err != nil {
			t.Fatal(err)
		}
		if err := get(context.Background(), client, server.URL+path); err == nil {
			t.Fatalf("%s was answered", path)
		}
		if err := get(context.Background(), client, server.URL+"/fine"); err != nil {
			t.Fatal(err)
		}
		if err := get(context.Background(), client, server.URL+"/fine"); err != nil {
			t.Fatal(err)
		}
		seen := connections()
		if len(seen) != 4 || seen[0] != seen[1] || seen[2] == seen[1] || seen[3] != seen[2] {
			t.Fatalf("%s: connections = %v", path, seen)
		}
		if _, err := io.ReadFull(stream.Body, make([]byte, 3)); err != nil {
			t.Fatalf("the stream on the old connection ended: %v", err)
		}
		stream.Body.Close()
	}
}

func TestARequestItsCallerGaveUpKeepsTheConnection(t *testing.T) {
	server, connections := symphony(t)
	client := clientOf(server)
	ctx, cancel := context.WithCancel(context.Background())
	time.AfterFunc(20*time.Millisecond, cancel)
	if err := get(ctx, client, server.URL+"/hang"); err == nil {
		t.Fatal("answered")
	}
	if err := get(context.Background(), client, server.URL+"/fine"); err != nil {
		t.Fatal(err)
	}
	if seen := connections(); len(seen) != 2 || seen[0] != seen[1] {
		t.Fatalf("connections = %v", seen)
	}
	client.CloseIdleConnections()
	if err := get(context.Background(), client, server.URL+"/fine"); err != nil {
		t.Fatal(err)
	}
	if seen := connections(); seen[2] == seen[1] {
		t.Fatalf("connections = %v", seen)
	}
}
