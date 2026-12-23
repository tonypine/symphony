//go:build darwin

package ticketvm

import (
	"context"
	"log"
	"net"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/tonypine/symphony/host_agent/internal/egress"
	"github.com/tonypine/symphony/host_agent/internal/jobvm"
	"github.com/tonypine/symphony/host_agent/internal/sandbox"
)

// runner is a runner release of a few lines: it says who and where it is and what it reaches, leaves work behind, and waits
// for a file before it ends when the run is told to.
const runner = `#!/bin/bash
echo "user $(id -un) session $(launchctl managername) spec $(cat "$3")"
echo "work before: $(cat ~/work 2>/dev/null)"; echo "of $RUN" >> ~/work
code() { curl -s -o /dev/null -m 8 -w '%{http_code}' "$@"; }
echo "allowed $(code https://example.com)"
echo "refused $(code https://example.org)"
echo "around the proxy $(code --noproxy '*' https://1.1.1.1)"
echo "the Mac $(code --noproxy '*' "http://$MAC:$OTHER_PORT")"
echo "node $(MISE_NODE_VERSION=22.12.0 mise exec node@22.12.0 -- node --version 2>&1 | tail -1)"
[ -z "$WAITS" ] || for i in $(seq 600); do [ -e ~/go-on ] && break; [ "$i" = 40 ] && touch ~/go-on; sleep 0.5; done
echo done; exit 4
`

// TestATicketsRunsInARealVM walks a ticket through real VMs on this Mac: SYMPHONY_TICKET_VM_COPY names the VM to clone and
// SYMPHONY_TICKET_VM_AGENT a build of the agent. CI has no Mac that can run a VM inside its own, so it is run by hand.
func TestATicketsRunsInARealVM(t *testing.T) {
	copied, agent := os.Getenv("SYMPHONY_TICKET_VM_COPY"), os.Getenv("SYMPHONY_TICKET_VM_AGENT")
	if copied == "" || agent == "" {
		t.Skip("no SYMPHONY_TICKET_VM_COPY and SYMPHONY_TICKET_VM_AGENT")
	}
	tart, err := exec.LookPath("tart")
	if err != nil {
		t.Fatal(err)
	}
	dir, releases := t.TempDir(), t.TempDir()
	for path, text := range map[string]string{tree + "/bin/symphony_runner": runner, "claude-code-2.1.0/bin/claude": "#!/bin/sh\n"} {
		if err := os.MkdirAll(filepath.Dir(filepath.Join(releases, path)), 0o755); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(filepath.Join(releases, path), []byte(text), 0o755); err != nil {
			t.Fatal(err)
		}
	}
	// Another server of the Mac's, open to every network: the VM must not reach it.
	other, err := net.Listen("tcp", "0.0.0.0:0")
	if err != nil {
		t.Fatal(err)
	}
	defer other.Close()
	go func() { _ = http.Serve(other, http.NotFoundHandler()) }()
	_, otherPort, _ := net.SplitHostPort(other.Addr().String())

	newAgent := func() *Driver {
		proxy := egress.New(log.New(os.Stderr, "", log.Ltime))
		return &Driver{
			Tart: tart, Launchctl: "/bin/launchctl", Dir: dir, UID: os.Getuid(), Path: os.Getenv("PATH"), Run: jobvm.Exec{},
			Proxy: proxy, ProxyPort: 43128, Copy: func(context.Context) (string, error) { return copied, nil },
			Place: func(context.Context) (func(), error) { return func() {}, nil }, Size: func() Size { return Size{CPUs: 6, MemoryMB: 8192} },
			FreeDiskGB: func() (float64, error) { return 100, nil }, DiskFloorGB: 20, Gateway: MacGateway,
			Releases: releases, AgentProgram: agent, CABundle: "/etc/ssl/cert.pem",
			StartWithin: 3 * time.Minute, StopWithin: time.Minute, UnusedFor: time.Hour, Poll: time.Second, Log: log.New(os.Stderr, "", log.Ltime),
		}
	}
	d := newAgent()
	spec := specOf("rehearsal", "example.com")
	spec.Manifest.Toolchain.Runtimes = map[string]string{"node": "22.12.0"}
	box := sandbox.Sandbox{Key: spec.SandboxKey()}
	defer func() {
		if err := d.Remove(ctx, box); err != nil {
			t.Error(err)
		}
	}()

	start := func(run, waits string) chan struct{} {
		began := time.Now()
		if _, err := d.Create(ctx, spec); err != nil {
			t.Fatal(err)
		}
		t.Logf("%s run: its VM was ready in %s", run, time.Since(began).Round(time.Second))
		gateway, err := MacGateway(d.ticket(box.Key).address)
		if err != nil {
			t.Fatal(err)
		}
		ended := make(chan struct{})
		if err := d.StartRunner(ctx, box, sandbox.RunStart{Spec: []byte("the-spec"), RunnerTree: tree, ClaudeCodeVersion: "2.1.0",
			Env:   map[string]string{"RUN": run, "WAITS": waits, "MAC": gateway, "OTHER_PORT": otherPort, "TOKEN": "a-secret-token"},
			Ended: func() { close(ended) }}); err != nil {
			t.Fatal(err)
		}
		return ended
	}
	check := func(run, before string) {
		end, _ := d.RunnerEnd(box)
		t.Logf("%s run ended %s:\n%s", run, end.Status, end.Output)
		for _, said := range []string{"user symphony-desktop session Aqua spec the-spec", "work before: " + before + "\n", "allowed 200", "refused 000",
			"around the proxy 000", "the Mac 000", "node v22.12.0", "done"} {
			if !strings.Contains(end.Output, said) {
				t.Errorf("no %q", said)
			}
		}
		if end.Status != "exit status 4" {
			t.Errorf("ended %q", end.Status)
		}
		eventually(t, "the VM is off", func() bool {
			time.Sleep(time.Second)
			state, err := d.Health(ctx, box)
			return err == nil && state == sandbox.StateStopped
		})
	}
	within := func(ended chan struct{}) {
		select {
		case <-ended:
		case <-time.After(2 * time.Minute):
			t.Fatal("the run's end was not told")
		}
	}
	within(start("first", ""))
	check("first", "")

	// The second run goes on while the agent is replaced: the next one is told its end.
	start("second", "yes")
	d.Proxy.Close()
	d = newAgent()
	told := make(chan struct{})
	if err := d.Recover(ctx, func() { close(told) }); err != nil {
		t.Fatal(err)
	}
	within(told)
	check("second", "of first")
}
