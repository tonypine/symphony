//go:build !windows

package vmuser

import (
	"bufio"
	"context"
	"errors"
	"io"
	"log"
	"net"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/tonypine/symphony/host_agent/internal/sandbox"
	"github.com/tonypine/symphony/host_agent/internal/sandbox/runtimecache"
)

const tree = "0123456789abcdef0123456789abcdef01234567"

// newVM is a VM whose runner release is script, run as this test's own user.
func newVM(t *testing.T, script string) *Driver {
	t.Helper()
	// A socket's path has a limit a test's folder passes.
	root, err := os.MkdirTemp("/tmp", "vmuser")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { os.RemoveAll(root) })
	bin := filepath.Join(root, "releases", tree, "bin")
	home := filepath.Join(root, "home")
	if err := errors.Join(os.MkdirAll(bin, 0o755), os.MkdirAll(home, 0o755),
		os.WriteFile(filepath.Join(bin, "symphony_runner"), []byte("#!/bin/sh\n"+script), 0o755)); err != nil {
		t.Fatal(err)
	}
	mise := filepath.Join(root, "mise")
	if err := os.WriteFile(mise, []byte("#!/bin/sh\necho \"no route to $HTTPS_PROXY\" >&2; exit 1\n"), 0o755); err != nil {
		t.Fatal(err)
	}
	d := &Driver{
		User: "symphony-desktop", Home: home, UID: os.Getuid(), GID: os.Getgid(),
		Releases: filepath.Join(root, "releases"), State: filepath.Join(root, "state"), Control: filepath.Join(root, "run"),
		Proxy: "http://192.168.98.9:3128", CABundle: "/etc/ssl/cert.pem", Mise: mise,
		Runtimes: &runtimecache.Cache{Shared: filepath.Join(root, "mise-shared"), Config: filepath.Join(root, "mise-config"),
			Filled: filepath.Join(root, "filled"), Filling: filepath.Join(root, "filling")},
		AsUser: []string{"/usr/bin/env"}, Log: log.New(io.Discard, "", 0),
	}
	t.Cleanup(d.Close)
	return d
}

var ctx = context.Background()

func specOf() sandbox.Spec {
	return sandbox.Spec{RunID: "run-1", Ticket: sandbox.Ticket{RepoKey: "greet", IssueID: "1"}}
}

func startOf(ended chan struct{}) sandbox.RunStart {
	return sandbox.RunStart{Spec: []byte(`{"run_id":"run-1"}`), Env: map[string]string{"RUN_TOKEN": "a-secret-token"}, RunnerTree: tree,
		ClaudeCodeVersion: "2.1.0", Ended: func() { close(ended) }}
}

// A run in the VM: the runner gets its spec, its token and the one way out, and its end is told with its last words, the
// token taken out of them. A second runner waits for the VM's next boot.
func TestARunnerRunsWithItsSpecItsTokenAndTheProxyAndItsEndIsTold(t *testing.T) {
	d := newVM(t, `cat "$3"; echo; echo "token $RUN_TOKEN proxy $HTTPS_PROXY home $HOME claude $PATH updater $DISABLE_AUTOUPDATER packages $SYMPHONY_PACKAGE_CACHE"; exit 3`)
	box, err := d.Create(ctx, specOf())
	if err != nil || box.Key != "greet-1" {
		t.Fatalf("made %v, %v", box, err)
	}
	if _, ended := d.RunnerEnd(box); ended {
		t.Fatal("no runner started, and one ended")
	}
	ended := make(chan struct{})
	if err := d.StartRunner(ctx, box, startOf(ended)); err != nil {
		t.Fatal(err)
	}
	<-ended
	end, known := d.RunnerEnd(box)
	if !known || end.Status != "exit status 3" {
		t.Fatalf("end %+v, %t", end, known)
	}
	for _, said := range []string{`{"run_id":"run-1"}`, "token [RUN_TOKEN] ", "proxy http://192.168.98.9:3128 ", "home " + d.Home + " ",
		"/claude-code-2.1.0/bin:", "updater 1 ", "packages http://192.168.98.9:3128/packages"} {
		if !strings.Contains(end.Output, said) {
			t.Fatalf("no %q in %q", said, end.Output)
		}
	}
	if err := d.StartRunner(ctx, box, startOf(nil)); !errors.Is(err, ErrStartedBefore) {
		t.Fatalf("a second runner: %v", err)
	}
}

func TestAnAnswerAndAStopReachTheRunnersControlSocket(t *testing.T) {
	d := newVM(t, "")
	box, err := d.Create(ctx, specOf())
	if err != nil {
		t.Fatal(err)
	}
	if state, err := d.Health(ctx, box); err != nil || state != sandbox.StateIdle {
		t.Fatalf("health %q, %v", state, err)
	}
	if err := d.Stop(ctx, box); err != nil {
		t.Fatalf("a stop with no runner: %v", err)
	}
	listener, err := net.Listen("unix", filepath.Join(d.Control, controlSocket))
	if err != nil {
		t.Fatal(err)
	}
	defer listener.Close()
	lines := make(chan string, 8)
	go func() {
		for {
			connection, err := listener.Accept()
			if err != nil {
				return
			}
			if line, err := bufio.NewReader(connection).ReadString('\n'); err == nil {
				lines <- line
			}
			connection.Close()
		}
	}()
	if state, err := d.Health(ctx, box); err != nil || state != sandbox.StateRunning {
		t.Fatalf("health %q, %v", state, err)
	}
	if err := d.Deliver(ctx, box, sandbox.ControlMessage{Type: sandbox.ControlSteer, Text: "look again"}); err != nil {
		t.Fatal(err)
	}
	if line := <-lines; line != `{"type":"steer","text":"look again"}`+"\n" {
		t.Fatalf("delivered %q", line)
	}
	if err := d.Stop(ctx, box); err != nil {
		t.Fatal(err)
	}
	if line := <-lines; line != `{"type":"stop"}`+"\n" {
		t.Fatalf("stopped with %q", line)
	}
}

// An agent that comes back right after a runner started must not take it for none; a stop then ends it.
func TestARunnerThatDoesNotListenYetRunsAndIsStopped(t *testing.T) {
	d := newVM(t, "sleep 60")
	box, err := d.Create(ctx, specOf())
	if err != nil {
		t.Fatal(err)
	}
	ended := make(chan struct{})
	if err := d.StartRunner(ctx, box, startOf(ended)); err != nil {
		t.Fatal(err)
	}
	if state, err := d.Health(ctx, box); err != nil || state != sandbox.StateRunning {
		t.Fatalf("health %q, %v", state, err)
	}
	if err := d.Stop(ctx, box); err != nil {
		t.Fatal(err)
	}
	<-ended
	if end, _ := d.RunnerEnd(box); end.Status != "signal: terminated" {
		t.Fatalf("end %+v", end)
	}
	if state, err := d.Health(ctx, box); err != nil || state != sandbox.StateIdle {
		t.Fatalf("health %q, %v", state, err)
	}
}

func TestTheRunnerAsksForTheDesktopOnTheSocketBesideItsControlSocket(t *testing.T) {
	d := newVM(t, "")
	d.Desktop = func(ticket string) http.Handler {
		return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) { _, _ = io.WriteString(w, ticket+" asked "+r.URL.Path) })
	}
	for range 2 {
		if _, err := d.Create(ctx, specOf()); err != nil {
			t.Fatal(err)
		}
	}
	client := http.Client{Transport: &http.Transport{DialContext: func(context.Context, string, string) (net.Conn, error) {
		return net.Dial("unix", filepath.Join(d.Control, AgentSocket))
	}}}
	answer, err := client.Get("http://vm/run/desktop")
	if err != nil {
		t.Fatal(err)
	}
	defer answer.Body.Close()
	if said, _ := io.ReadAll(answer.Body); string(said) != "greet-1 asked /run/desktop" {
		t.Fatalf("said %q", said)
	}
}

func TestARuntimeThatDoesNotInstallIsTheRunsReason(t *testing.T) {
	d, spec := newVM(t, ""), specOf()
	spec.Manifest.Toolchain.Runtimes = map[string]string{"node": "22.1.0"}
	_, err := d.Create(ctx, spec)
	var runtime *sandbox.RuntimeError
	if !errors.As(err, &runtime) || !strings.Contains(runtime.Reason, "no route to http://192.168.98.9:3128") {
		t.Fatalf("said %v", err)
	}
}

func TestOnlyAnAddressAndAPortAreAProxy(t *testing.T) {
	if err := CheckProxy("http://192.168.98.9:3128"); err != nil {
		t.Fatal(err)
	}
	for _, proxy := range []string{"", "http://example.com:3128", "http://192.168.98.9", "http://192.168.98.9:0", "http://192.168.98.9:3128;reboot"} {
		if CheckProxy(proxy) == nil {
			t.Fatalf("%q is taken", proxy)
		}
	}
}
