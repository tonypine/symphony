// Package uisession is the relayed UI session: the runner in a sandbox asks the host agent for a
// UI adapter (POST /run/ui-session on the agent socket beside its control socket), the agent fetches
// the adapter's artifact into its cache, starts the adapter in the sandbox, and relays the adapter's
// stdin and stdout over the same connection, which the request hijacks. The bytes are the UI driver
// protocol (priv/ui_driver/protocol.schema.json); the agent never reads them. Closing the
// connection ends the adapter, and an adapter that ends closes the connection.
package uisession

import (
	"bufio"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log"
	"net"
	"net/http"
	"os"
	"regexp"
	"sync"
	"time"
)

// Path is the request that opens a session.
const Path = "/run/ui-session"

// Upgrade is the protocol the connection switches to once the adapter runs.
const Upgrade = "symphony-ui-session"

// maxRequestBytes bounds the request's body: an adapter's name, its tree and its target.
const maxRequestBytes = 64 << 10

// Request is what the runner asks for: the adapter (its name, <platform>-<tool>), the tree of its
// folder, which names its artifact, the target the session will start (kept for the log), and where
// in the sandbox the adapter writes its pictures ($UI_EVIDENCE_DIR).
type Request struct {
	Adapter     string          `json:"adapter"`
	Tree        string          `json:"tree"`
	Target      json.RawMessage `json:"target"`
	EvidenceDir string          `json:"evidence_dir"`
}

// DefaultEvidenceDir is the adapter's $UI_EVIDENCE_DIR when the request names none.
const DefaultEvidenceDir = "/tmp/symphony-ui-evidence"

var (
	adapterName = regexp.MustCompile(`^[a-z]+-[a-z0-9]+$`)
	treeHash    = regexp.MustCompile(`^[0-9a-f]{40}$`)
	sandboxPath = regexp.MustCompile(`^/[A-Za-z0-9_./-]*$`)
	parentStep  = regexp.MustCompile(`(^|/)\.\.(/|$)`)
)

// Check refuses a request whose adapter, tree or evidence folder is not one.
func (r Request) Check() error {
	switch {
	case !adapterName.MatchString(r.Adapter):
		return fmt.Errorf("%q is not an adapter name: <platform>-<tool>", r.Adapter)
	case !treeHash.MatchString(r.Tree):
		return fmt.Errorf("%q is not a tree hash", r.Tree)
	case r.EvidenceDir != "" && (!sandboxPath.MatchString(r.EvidenceDir) || parentStep.MatchString(r.EvidenceDir)):
		return fmt.Errorf("%q is not an absolute path in the sandbox", r.EvidenceDir)
	}
	return nil
}

// Fetcher puts an adapter's artifact in the host's cache, once per tree, and answers its folder.
type Fetcher interface {
	Fetch(ctx context.Context, adapter, tree string) (folder string, err error)
}

// Process is one running adapter.
type Process interface {
	// Stdin is the adapter's standard input: the protocol's requests.
	Stdin() io.WriteCloser
	// Stdout is the adapter's standard output: the protocol's answers.
	Stdout() io.Reader
	// Stop ends the adapter and everything it started, and waits for it.
	Stop() error
	// Wait waits for the adapter to end on its own.
	Wait() error
}

// Launcher starts an adapter from its folder in the cache, with UI_EVIDENCE_DIR as its only setting.
type Launcher interface {
	Launch(ctx context.Context, folder, evidenceDir string) (Process, error)
}

// Server answers the agent socket of one sandbox.
type Server struct {
	Fetcher  Fetcher
	Launcher Launcher
	Log      *log.Logger

	mu       sync.Mutex
	listener net.Listener
	sessions sync.WaitGroup
}

// ServeHTTP opens a session: a POST to Path with a Request; anything else is refused.
func (s *Server) ServeHTTP(writer http.ResponseWriter, request *http.Request) {
	if request.URL.Path != Path {
		http.NotFound(writer, request)
		return
	}
	if request.Method != http.MethodPost {
		http.Error(writer, "a UI session is opened with POST", http.StatusMethodNotAllowed)
		return
	}
	var asked Request
	if err := json.NewDecoder(io.LimitReader(request.Body, maxRequestBytes)).Decode(&asked); err != nil {
		http.Error(writer, "the request is not JSON: "+err.Error(), http.StatusBadRequest)
		return
	}
	if err := asked.Check(); err != nil {
		http.Error(writer, err.Error(), http.StatusBadRequest)
		return
	}
	folder, err := s.Fetcher.Fetch(request.Context(), asked.Adapter, asked.Tree)
	if err != nil {
		http.Error(writer, fmt.Sprintf("adapter %s at %s: %v", asked.Adapter, asked.Tree, err), http.StatusBadGateway)
		return
	}
	evidenceDir := asked.EvidenceDir
	if evidenceDir == "" {
		evidenceDir = DefaultEvidenceDir
	}
	// The adapter lives as long as the connection, not the request.
	process, err := s.Launcher.Launch(context.Background(), folder, evidenceDir)
	if err != nil {
		http.Error(writer, fmt.Sprintf("starting adapter %s: %v", asked.Adapter, err), http.StatusBadGateway)
		return
	}
	hijacker, ok := writer.(http.Hijacker)
	if !ok {
		_ = process.Stop()
		http.Error(writer, "this connection cannot carry a session", http.StatusInternalServerError)
		return
	}
	connection, buffered, err := hijacker.Hijack()
	if err != nil {
		_ = process.Stop()
		return
	}
	s.logf("ui session: adapter %s at %s started", asked.Adapter, asked.Tree)
	s.sessions.Add(1)
	go func() {
		defer s.sessions.Done()
		relay(connection, buffered, process)
		s.logf("ui session: adapter %s at %s ended", asked.Adapter, asked.Tree)
	}()
}

// relay copies the connection to the adapter's stdin and its stdout to the connection until either
// side ends; then the adapter is stopped and the connection closed, whichever ended first.
func relay(connection net.Conn, buffered *bufio.ReadWriter, process Process) {
	_, _ = buffered.WriteString("HTTP/1.1 101 Switching Protocols\r\nUpgrade: " + Upgrade + "\r\nConnection: Upgrade\r\n\r\n")
	if err := buffered.Flush(); err != nil {
		_ = process.Stop()
		_ = connection.Close()
		return
	}
	ended := make(chan struct{}, 2)
	go func() {
		// Bytes the client sent before the switch are in the buffered reader.
		_, _ = io.Copy(process.Stdin(), buffered.Reader)
		ended <- struct{}{}
	}()
	go func() {
		_, _ = io.Copy(connection, process.Stdout())
		ended <- struct{}{}
	}()
	<-ended
	_ = connection.Close()
	_ = process.Stop()
	<-ended
}

// Listen serves the agent socket at path, open to the sandbox's user, until Close.
func (s *Server) Listen(path string) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.listener != nil {
		return nil
	}
	if err := os.Remove(path); err != nil && !errors.Is(err, os.ErrNotExist) {
		return err
	}
	listener, err := net.Listen("unix", path)
	if err != nil {
		return err
	}
	// The sandbox's user has a uid the host does not know.
	if err := os.Chmod(path, 0o666); err != nil {
		listener.Close()
		return err
	}
	s.listener = listener
	server := &http.Server{Handler: s, ReadHeaderTimeout: 10 * time.Second}
	go func() { _ = server.Serve(listener) }()
	return nil
}

// Close stops listening; sessions already open live on until their connection or adapter ends.
func (s *Server) Close() error {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.listener == nil {
		return nil
	}
	err := s.listener.Close()
	s.listener = nil
	return err
}

// Wait waits for every open session to end.
func (s *Server) Wait() { s.sessions.Wait() }

func (s *Server) logf(format string, args ...any) {
	if s.Log != nil {
		s.Log.Printf(format, args...)
	}
}
