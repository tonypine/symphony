package uisession

import (
	"bufio"
	"context"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"
)

const tree = "0123456789abcdef0123456789abcdef01234567"

// processTable is a fake host's process table: every adapter the launcher started and whether it
// still runs.
type processTable struct {
	mu        sync.Mutex
	processes []*fakeProcess
	launched  []string
}

// fakeProcess is an adapter that answers each line it reads with "echo: <line>", until it is stopped
// or its stdin ends.
type fakeProcess struct {
	table              *processTable
	stdinRead          *io.PipeReader
	stdinWrite         *io.PipeWriter
	stdoutRead         *io.PipeReader
	stdoutWrite        *io.PipeWriter
	done               chan struct{}
	once               sync.Once
	mu                 sync.Mutex
	running            bool
	stoppedByTheAgent  bool
	endedOnItsOwnAfter int
}

func (t *processTable) Launch(_ context.Context, folder, evidenceDir string) (Process, error) {
	t.mu.Lock()
	defer t.mu.Unlock()
	process := &fakeProcess{table: t, done: make(chan struct{}), running: true}
	process.stdinRead, process.stdinWrite = io.Pipe()
	process.stdoutRead, process.stdoutWrite = io.Pipe()
	t.processes = append(t.processes, process)
	t.launched = append(t.launched, folder+" "+evidenceDir)
	go process.serve()
	return process, nil
}

func (p *fakeProcess) serve() {
	scanner := bufio.NewScanner(p.stdinRead)
	lines := 0
	for scanner.Scan() {
		lines++
		fmt.Fprintf(p.stdoutWrite, "echo: %s\n", scanner.Text())
		if p.endedOnItsOwnAfter > 0 && lines == p.endedOnItsOwnAfter {
			break
		}
	}
	p.end()
}

func (p *fakeProcess) end() {
	p.once.Do(func() {
		p.mu.Lock()
		p.running = false
		p.mu.Unlock()
		p.stdoutWrite.Close()
		p.stdinRead.Close()
		close(p.done)
	})
}

func (p *fakeProcess) Stdin() io.WriteCloser { return p.stdinWrite }
func (p *fakeProcess) Stdout() io.Reader     { return p.stdoutRead }
func (p *fakeProcess) Wait() error           { <-p.done; return nil }

func (p *fakeProcess) Stop() error {
	p.mu.Lock()
	if p.running {
		p.stoppedByTheAgent = true
	}
	p.mu.Unlock()
	p.end()
	return nil
}

func (t *processTable) alive() int {
	t.mu.Lock()
	defer t.mu.Unlock()
	alive := 0
	for _, process := range t.processes {
		process.mu.Lock()
		if process.running {
			alive++
		}
		process.mu.Unlock()
	}
	return alive
}

type fakeFetcher struct {
	err     error
	fetched []string
}

func (f *fakeFetcher) Fetch(_ context.Context, adapter, tree string) (string, error) {
	if f.err != nil {
		return "", f.err
	}
	f.fetched = append(f.fetched, adapter+"@"+tree)
	return "/var/cache/symphony/adapters/" + adapter + "-" + tree, nil
}

// listen serves a Server on a Unix socket in a short folder (macOS's temporary folders are too
// deep for one).
func listen(t *testing.T, server *Server) string {
	t.Helper()
	folder, err := os.MkdirTemp("/tmp", "uis")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { os.RemoveAll(folder) })
	path := filepath.Join(folder, "agent.sock")
	if err := server.Listen(path); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { server.Close() })
	return path
}

// open posts body to the socket and answers the connection and the response's first line.
func open(t *testing.T, socket, body string) (net.Conn, *bufio.Reader, string) {
	t.Helper()
	connection, err := net.Dial("unix", socket)
	if err != nil {
		t.Fatal(err)
	}
	fmt.Fprintf(connection, "POST %s HTTP/1.1\r\nHost: agent\r\nContent-Type: application/json\r\nContent-Length: %d\r\n\r\n%s", Path, len(body), body)
	reader := bufio.NewReader(connection)
	status, err := reader.ReadString('\n')
	if err != nil {
		t.Fatal(err)
	}
	return connection, reader, strings.TrimSpace(status)
}

func skipHeaders(t *testing.T, reader *bufio.Reader) {
	t.Helper()
	for {
		line, err := reader.ReadString('\n')
		if err != nil {
			t.Fatal(err)
		}
		if line == "\r\n" {
			return
		}
	}
}

func eventually(t *testing.T, condition func() bool, what string) {
	t.Helper()
	deadline := time.Now().Add(5 * time.Second)
	for !condition() {
		if time.Now().After(deadline) {
			t.Fatal(what)
		}
		time.Sleep(10 * time.Millisecond)
	}
}

func TestASessionRelaysTheAdaptersStdioOverTheHijackedConnection(t *testing.T) {
	table := &processTable{}
	fetcher := &fakeFetcher{}
	socket := listen(t, &Server{Fetcher: fetcher, Launcher: table})

	connection, reader, status := open(t, socket, `{"adapter":"web-playwright","tree":"`+tree+`","target":{"base_url":"http://127.0.0.1:4173"},"evidence_dir":"/work/.evidence"}`)
	defer connection.Close()
	if status != "HTTP/1.1 101 Switching Protocols" {
		t.Fatalf("status = %q", status)
	}
	skipHeaders(t, reader)

	fmt.Fprint(connection, `{"jsonrpc":"2.0","id":1,"method":"hello","params":{"protocol":1}}`+"\n")
	answer, err := reader.ReadString('\n')
	if err != nil || answer != `echo: {"jsonrpc":"2.0","id":1,"method":"hello","params":{"protocol":1}}`+"\n" {
		t.Fatalf("answer = %q, %v", answer, err)
	}
	if strings.Join(fetcher.fetched, ",") != "web-playwright@"+tree {
		t.Fatalf("fetched = %v", fetcher.fetched)
	}
	if strings.Join(table.launched, ",") != "/var/cache/symphony/adapters/web-playwright-"+tree+" /work/.evidence" {
		t.Fatalf("launched = %v", table.launched)
	}
}

func TestADroppedConnectionLeavesNoAdapterProcess(t *testing.T) {
	table := &processTable{}
	server := &Server{Fetcher: &fakeFetcher{}, Launcher: table}
	socket := listen(t, server)

	connection, reader, status := open(t, socket, `{"adapter":"web-playwright","tree":"`+tree+`"}`)
	if status != "HTTP/1.1 101 Switching Protocols" {
		t.Fatalf("status = %q", status)
	}
	skipHeaders(t, reader)
	if table.alive() != 1 {
		t.Fatalf("alive = %d", table.alive())
	}

	connection.Close()

	eventually(t, func() bool { return table.alive() == 0 }, "the adapter outlived its connection")
	server.Wait()
	if !table.processes[0].stoppedByTheAgent {
		t.Fatal("the adapter was not stopped by the agent")
	}
	if table.launched[0] != "/var/cache/symphony/adapters/web-playwright-"+tree+" "+DefaultEvidenceDir {
		t.Fatalf("launched = %v", table.launched)
	}
}

func TestAnAdapterThatEndsClosesItsConnection(t *testing.T) {
	table := &processTable{}
	launcher := launcherFunc(func(ctx context.Context, folder, evidenceDir string) (Process, error) {
		process, err := table.Launch(ctx, folder, evidenceDir)
		process.(*fakeProcess).endedOnItsOwnAfter = 1
		return process, err
	})
	server := &Server{Fetcher: &fakeFetcher{}, Launcher: launcher}
	socket := listen(t, server)

	connection, reader, _ := open(t, socket, `{"adapter":"web-playwright","tree":"`+tree+`"}`)
	defer connection.Close()
	skipHeaders(t, reader)
	fmt.Fprint(connection, "last words\n")

	rest, err := io.ReadAll(reader)
	if err != nil || string(rest) != "echo: last words\n" {
		t.Fatalf("rest = %q, %v", rest, err)
	}
	server.Wait()
	if table.alive() != 0 || table.processes[0].stoppedByTheAgent {
		t.Fatal("the adapter that ended was not let go")
	}
}

type launcherFunc func(ctx context.Context, folder, evidenceDir string) (Process, error)

func (f launcherFunc) Launch(ctx context.Context, folder, evidenceDir string) (Process, error) {
	return f(ctx, folder, evidenceDir)
}

func TestARequestThatIsNotOneStartsNoAdapter(t *testing.T) {
	table := &processTable{}
	socket := listen(t, &Server{Fetcher: &fakeFetcher{}, Launcher: table})
	client := http.Client{Transport: &http.Transport{DialContext: func(ctx context.Context, _, _ string) (net.Conn, error) {
		return (&net.Dialer{}).DialContext(ctx, "unix", socket)
	}}}

	for _, test := range []struct {
		method, path, body string
		status             int
	}{
		{http.MethodGet, Path, "", http.StatusMethodNotAllowed},
		{http.MethodPost, "/run/other", "{}", http.StatusNotFound},
		{http.MethodPost, Path, "not json", http.StatusBadRequest},
		{http.MethodPost, Path, `{"adapter":"Playwright","tree":"` + tree + `"}`, http.StatusBadRequest},
		{http.MethodPost, Path, `{"adapter":"web-playwright","tree":"main"}`, http.StatusBadRequest},
		{http.MethodPost, Path, `{"adapter":"web-playwright","tree":"` + tree + `","evidence_dir":"/work/../etc"}`, http.StatusBadRequest},
		{http.MethodPost, Path, `{"adapter":"web-playwright","tree":"` + tree + `","evidence_dir":"relative"}`, http.StatusBadRequest},
	} {
		request, _ := http.NewRequest(test.method, "http://agent"+test.path, strings.NewReader(test.body))
		response, err := client.Do(request)
		if err != nil {
			t.Fatal(err)
		}
		response.Body.Close()
		if response.StatusCode != test.status {
			t.Fatalf("%s %s %s: status %d, want %d", test.method, test.path, test.body, response.StatusCode, test.status)
		}
	}
	if len(table.launched) != 0 {
		t.Fatalf("launched = %v", table.launched)
	}
}

func TestAnAdapterThatCannotBeFetchedOrStartedIsABadGateway(t *testing.T) {
	failing := launcherFunc(func(context.Context, string, string) (Process, error) { return nil, errors.New("no docker") })
	for _, server := range []*Server{
		{Fetcher: &fakeFetcher{err: errors.New("manifest unknown")}, Launcher: &processTable{}},
		{Fetcher: &fakeFetcher{}, Launcher: failing},
	} {
		socket := listen(t, server)
		connection, reader, status := open(t, socket, `{"adapter":"web-playwright","tree":"`+tree+`"}`)
		connection.Close()
		_ = reader
		if status != "HTTP/1.1 502 Bad Gateway" {
			t.Fatalf("status = %q", status)
		}
	}
}

func TestListenIsOnceAndCloseStopsListening(t *testing.T) {
	server := &Server{Fetcher: &fakeFetcher{}, Launcher: &processTable{}}
	socket := listen(t, server)
	if err := server.Listen(socket); err != nil {
		t.Fatal(err)
	}
	info, err := os.Stat(socket)
	if err != nil || info.Mode().Perm() != 0o666 {
		t.Fatalf("socket mode = %v, %v", info, err)
	}
	if err := server.Close(); err != nil {
		t.Fatal(err)
	}
	if err := server.Close(); err != nil {
		t.Fatal(err)
	}
	if _, err := net.Dial("unix", socket); err == nil {
		t.Fatal("the socket still answers")
	}
}
