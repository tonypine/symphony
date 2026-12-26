// Package uisession is the relayed UI session: the runner in a sandbox asks the host agent for a
// UI adapter (POST /run/ui-session on the agent socket beside its control socket), the agent fetches
// the adapter's artifact into its cache, starts the adapter in the sandbox, and relays the adapter's
// stdin and stdout over the same connection, which the request hijacks. The bytes are the UI driver
// protocol (priv/ui_driver/protocol.schema.json); the agent never reads them. Closing the
// connection ends the adapter, and an adapter that ends closes the connection, after one line of
// the agent's own: the EndedMethod notification, how the adapter's process ended and the last of
// its stderr (ended.go).
//
// An adapter the agent runs outside the sandbox (a desktop app's, run by symphony-desktop) writes its
// evidence on the host, where the sandbox cannot read it: the server is given an EvidenceRoot, each
// pass's adapters write under <EvidenceRoot>/<pass>, the 101 answer names the pass
// (EvidencePassHeader), and the runner reads each picture or report back with
// GET EvidencePath?pass=<pass>&name=<relative path> on the same socket.
//
// Once the runner has closed a pass's sessions, POST EndPath asks whether all of it is closed
// (end.go).
//
// The same socket starts a QA pass's app services beside the sandbox (ServicesPath, services.go).
package uisession

import (
	"bufio"
	"context"
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log"
	"net"
	"net/http"
	"os"
	"path/filepath"
	"regexp"
	"sync"
	"time"

	"github.com/tonypine/symphony/host_agent/internal/beneath"
	"github.com/tonypine/symphony/host_agent/internal/heavy"
)

// Path is the request that opens a session.
const Path = "/run/ui-session"

// EvidencePath is the request that reads back one file of a pass's evidence kept on the host:
// GET EvidencePath?pass=<pass>&name=<path relative to the pass's evidence folder>.
const EvidencePath = "/run/ui-session/evidence"

// EvidencePassHeader is the 101 answer's header naming the pass whose evidence is on the host.
const EvidencePassHeader = "Symphony-Evidence-Pass"

// Upgrade is the protocol the connection switches to once the adapter runs.
const Upgrade = "symphony-ui-session"

// maxRequestBytes bounds the request's body: an adapter's name, its tree and its target.
const maxRequestBytes = 64 << 10

// Request is what the runner asks for: the adapter (its name, <platform>-<tool>), the tree of its
// folder, which names its artifact, the target the session will start (kept for the log), and where
// in the sandbox the adapter writes its pictures ($UI_EVIDENCE_DIR), and the QA pass the session
// belongs to: a pass's sessions share what the host holds for the pass (the desktop lock).
type Request struct {
	Adapter     string          `json:"adapter"`
	Tree        string          `json:"tree"`
	Target      json.RawMessage `json:"target"`
	EvidenceDir string          `json:"evidence_dir"`
	PassID      string          `json:"pass_id"`
}

// DefaultEvidenceDir is the adapter's $UI_EVIDENCE_DIR when the request names none.
const DefaultEvidenceDir = "/tmp/symphony-ui-evidence"

var (
	adapterName = regexp.MustCompile(`^[a-z]+-[a-z0-9]+$`)
	treeHash    = regexp.MustCompile(`^[0-9a-f]{40}$`)
	sandboxPath = regexp.MustCompile(`^/[A-Za-z0-9_./-]*$`)
	parentStep  = regexp.MustCompile(`(^|/)\.\.(/|$)`)
	passName    = regexp.MustCompile(`^[A-Za-z0-9_-][A-Za-z0-9._-]{0,127}$`)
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
	case r.PassID != "" && !passName.MatchString(r.PassID):
		return fmt.Errorf("%q is not a pass id", r.PassID)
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
	// Stop ends the adapter and everything it started, and waits for it. Its error names what it
	// could not end (StillRunning, or any other error), and what it could not look for (NotChecked).
	// Stopped again, it looks again: what is gone since is no error.
	Stop() error
	// Wait waits for the adapter to end on its own.
	Wait() error
	// Stderr is the last of what the adapter wrote on its standard error (a Tail), complete once
	// Wait has answered.
	Stderr() string
}

// Launcher starts an adapter from its folder in the cache for a session, with the session's
// evidence folder (its EvidenceDir, always set) as UI_EVIDENCE_DIR, its only setting.
type Launcher interface {
	Launch(ctx context.Context, folder string, session Request) (Process, error)
}

// Server answers the agent socket of one sandbox.
type Server struct {
	Fetcher  Fetcher
	Launcher Launcher
	// EvidenceRoot, when set, is the host folder the adapters write their evidence under, a folder
	// per pass, in place of the request's evidence_dir in the sandbox (see the package's doc).
	EvidenceRoot string
	// EvidenceUsers are the host's ids of the users the adapters run as, whose files alone are read back: a
	// pass may open sessions of several.
	EvidenceUsers func(ctx context.Context) ([]int, error)
	// Services, when set, starts and removes the sandbox's app services (ServicesPath); a host
	// without it answers that it starts none.
	Services Services
	// Runtimes, when set, fills the host's runtime cache with a runtime the run asks for
	// (RuntimePath); a host without it answers that it installs none.
	Runtimes Runtimes
	// Heavy answers heavy.Path, the turns of the sandbox's heavy steps; nil where another handler of the socket does.
	Heavy http.Handler
	// Memory answers MemoryPath; nil on a host whose sandboxes share no memory.
	Memory http.Handler
	Log    *log.Logger

	mu       sync.Mutex
	listener net.Listener
	sessions sync.WaitGroup
	// passes are the sessions of each pass the server had, live and ended, for its end (end.go).
	passes map[string]*passSessions
}

// MemoryPath is where a sandbox's runner asks, on its agent socket, how many runs share the host's memory, its own
// included, and what is guaranteed to it: GET, answered {"going_runs": 2, "guaranteed_mb": 2048}.
const MemoryPath = "/run/memory"

// ServeHTTP opens a session: a POST to Path with a Request; anything else is refused.
func (s *Server) ServeHTTP(writer http.ResponseWriter, request *http.Request) {
	if request.URL.Path == EvidencePath {
		s.serveEvidence(writer, request)
		return
	}
	if request.URL.Path == EndPath {
		s.serveEnd(writer, request)
		return
	}
	if request.URL.Path == ServicesPath {
		s.serveServices(writer, request)
		return
	}
	if request.URL.Path == RuntimePath {
		s.serveRuntime(writer, request)
		return
	}
	if request.URL.Path == heavy.Path && s.Heavy != nil {
		s.Heavy.ServeHTTP(writer, request)
		return
	}
	if request.URL.Path == MemoryPath && s.Memory != nil {
		s.Memory.ServeHTTP(writer, request)
		return
	}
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
	session := asked
	if session.EvidenceDir == "" {
		session.EvidenceDir = DefaultEvidenceDir
	}
	if s.EvidenceRoot != "" {
		if session.PassID == "" {
			session.PassID = unnamedPass()
		}
		session.EvidenceDir = filepath.Join(s.EvidenceRoot, session.PassID)
	}
	ended := s.startOfSession(session.PassID)
	// The launch may wait (for the desktop lock) as long as the request does; the adapter, once
	// started, lives as long as the connection.
	process, err := s.Launcher.Launch(request.Context(), folder, session)
	if err != nil {
		ended(nil, nil)
		http.Error(writer, fmt.Sprintf("starting adapter %s: %v", asked.Adapter, err), http.StatusBadGateway)
		return
	}
	hijacker, ok := writer.(http.Hijacker)
	if !ok {
		ended(process, process.Stop())
		http.Error(writer, "this connection cannot carry a session", http.StatusInternalServerError)
		return
	}
	connection, buffered, err := hijacker.Hijack()
	if err != nil {
		ended(process, process.Stop())
		return
	}
	s.logf("ui session: adapter %s at %s started for pass %s", asked.Adapter, asked.Tree, session.PassID)
	s.sessions.Add(1)
	started := time.Now()
	go func() {
		defer s.sessions.Done()
		end := relay(connection, buffered, process, s.switchHeaders(session))
		s.logEnd(asked, session.PassID, time.Since(started), end)
		ended(process, end.stopError)
	}()
}

// logEnd logs how a session ended: who ended it, how the adapter's process ended, the last of its
// stderr, and each direction's copy error.
func (s *Server) logEnd(asked Request, pass string, lasted time.Duration, end relayEnd) {
	by := "the runner closed the session"
	if end.byAdapter {
		by = "the adapter ended the session"
	}
	stderr := end.ended.Stderr
	if stderr == "" {
		stderr = "(none)"
	}
	s.logf("ui session: adapter %s at %s for pass %s ended after %s: %s; it %s; stderr: %s",
		asked.Adapter, asked.Tree, pass, lasted.Round(time.Millisecond), by, end.ended.Status, stderr)
	if end.stopError != nil {
		s.logf("ui session: adapter %s for pass %s: what it started was not all ended: %v", asked.Adapter, pass, end.stopError)
	}
	if end.inputError != nil {
		s.logf("ui session: adapter %s for pass %s: relaying the runner's requests to the adapter failed: %v", asked.Adapter, pass, end.inputError)
	}
	if end.outputError != nil {
		s.logf("ui session: adapter %s for pass %s: relaying the adapter's answers to the runner failed: %v", asked.Adapter, pass, end.outputError)
	}
}

// switchHeaders are the 101 answer's own headers: the pass whose evidence is on the host, when it is.
func (s *Server) switchHeaders(session Request) string {
	if s.EvidenceRoot == "" {
		return ""
	}
	return EvidencePassHeader + ": " + session.PassID + "\r\n"
}

// unnamedPass names the pass of a request that names none, so its evidence has a folder of its own.
func unnamedPass() string {
	bytes := make([]byte, 8)
	_, _ = rand.Read(bytes)
	return "pass-" + hex.EncodeToString(bytes)
}

// relayEnd is how a relayed session ended: how the adapter's process ended and the last of its
// stderr (ended), whether the adapter ended the session by closing its output or refusing its
// input (byAdapter) rather than the runner by closing the connection, and the copy error of each direction, if any: the
// runner's requests to the adapter (inputError) and the adapter's answers to the runner
// (outputError). The ends the relay itself causes (closing the connection, stopping the adapter)
// are no error.
type relayEnd struct {
	ended       Ended
	byAdapter   bool
	inputError  error
	outputError error
	// stopError is what stopping the adapter could not end.
	stopError error
}

// relay copies the connection to the adapter's stdin and its stdout to the connection until either
// side ends; then the adapter is stopped and the connection closed, whichever ended first. An
// adapter that ended the session (its stdout ended, or its stdin refused a request) has the
// EndedMethod notification written after its last line, so the runner learns how it ended and
// whether its input had ended first.
func relay(connection net.Conn, buffered *bufio.ReadWriter, process Process, headers string) relayEnd {
	// A failed write is the Flush's error too.
	_, _ = buffered.WriteString("HTTP/1.1 101 Switching Protocols\r\nUpgrade: " + Upgrade + "\r\nConnection: Upgrade\r\n" + headers + "\r\n")
	if err := buffered.Flush(); err != nil {
		_ = connection.Close()
		stopError := process.Stop()
		return relayEnd{ended: endOf(process), stopError: stopError, outputError: fmt.Errorf("writing the session's 101 answer: %w", err)}
	}
	input := make(chan error, 1)
	output := make(chan error, 1)
	go func() {
		// Bytes the client sent before the switch are in the buffered reader.
		_, err := io.Copy(stdinWriter{process.Stdin()}, buffered.Reader)
		input <- err
	}()
	go func() {
		_, err := io.Copy(connection, process.Stdout())
		output <- err
	}()
	var end relayEnd
	select {
	case end.outputError = <-output:
		end.byAdapter = end.outputError == nil
		// Whether the adapter's input had ended before its output: an adapter serves until its stdin
		// ends, so one that ended while the runner still wrote to it says something else ended it.
		inputEnded := false
		select {
		case end.inputError = <-input:
			inputEnded = true
		default:
		}
		end.stopError = process.Stop()
		end.ended = endOf(process)
		end.ended.InputEnded = &inputEnded
		if end.byAdapter {
			if _, err := connection.Write(endedLine(end.ended)); err != nil {
				end.outputError = fmt.Errorf("writing how the adapter ended: %w", err)
			}
		}
		_ = connection.Close()
		if !inputEnded {
			end.inputError = <-input
		}
	case end.inputError = <-input:
		var refused stdinError
		if !errors.As(end.inputError, &refused) {
			_ = connection.Close()
			end.stopError = process.Stop()
			end.outputError = <-output
			end.ended = endOf(process)
			break
		}
		// The adapter's stdin refused a request: the adapter, not the runner, ended the session, and
		// the runner is told how, after the adapter's last line.
		end.byAdapter = true
		end.stopError = process.Stop()
		end.outputError = <-output
		end.ended = endOf(process)
		inputEnded := true
		end.ended.InputEnded = &inputEnded
		if _, err := connection.Write(endedLine(end.ended)); err != nil && end.outputError == nil {
			end.outputError = fmt.Errorf("writing how the adapter ended: %w", err)
		}
		_ = connection.Close()
	}
	end.inputError, end.outputError = unlessClosedByTheRelay(end.inputError), unlessClosedByTheRelay(end.outputError)
	return end
}

// stdinWriter is an adapter's stdin, whose write errors are told apart from the connection's read
// errors (stdinError).
type stdinWriter struct{ stdin io.Writer }

func (w stdinWriter) Write(p []byte) (int, error) {
	n, err := w.stdin.Write(p)
	if err != nil {
		err = stdinError{err}
	}
	return n, err
}

// stdinError is a write to an adapter's stdin that failed: its input had ended on its side.
type stdinError struct{ err error }

func (e stdinError) Error() string { return "writing to the adapter's stdin: " + e.err.Error() }
func (e stdinError) Unwrap() error { return e.err }

// endOf is how process ended, once it has: its exit status and the last of its stderr.
func endOf(process Process) Ended {
	return Ended{Status: ExitStatus(process.Wait()), Stderr: process.Stderr()}
}

// unlessClosedByTheRelay is err, unless it is a read or write on what the relay closed itself (the
// connection, the adapter's stdio once it was stopped).
func unlessClosedByTheRelay(err error) error {
	if errors.Is(err, net.ErrClosed) || errors.Is(err, os.ErrClosed) {
		return nil
	}
	return err
}

// Listen serves the agent socket at path, open to the sandbox's user, until Close (beneath.Listen: path's
// folder is the sandbox's, and the folder above it the agent's alone).
func (s *Server) Listen(path string) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.listener != nil {
		return nil
	}
	// The sandbox's user has a uid the host does not know.
	listener, err := beneath.Listen(path, func(socket string) error { return os.Chmod(socket, 0o666) })
	if err != nil {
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
