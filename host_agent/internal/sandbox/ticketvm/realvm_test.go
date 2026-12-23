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

	"github.com/tonypine/symphony/host_agent/internal/channel"
	"github.com/tonypine/symphony/host_agent/internal/egress"
	"github.com/tonypine/symphony/host_agent/internal/jobvm"
	"github.com/tonypine/symphony/host_agent/internal/sandbox"
	"github.com/tonypine/symphony/host_agent/internal/vmsession"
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
[ -z "$WAITS" ] || for i in $(seq 600); do [ -e ~/go-on ] && break; [ "$i" = 160 ] && touch ~/go-on; sleep 0.5; done
[ -z "$SCREEN" ] || "$(dirname "$0")/screen.sh" "$(dirname "$5")/desktop.sock"
echo done; exit 4
`

// screen makes an app and its end-to-end test, has the test run on the desktop, drives the app in a QA session, and checks
// that a server the run left going is still there once the pass ended.
const screen = `#!/bin/bash
set -e
mkdir -p ~/greeter/App ~/greeter/Tests && cd ~/greeter
cat > project.yml <<'YML'
name: Greeter
options: {bundleIdPrefix: test.symphony, deploymentTarget: {macOS: "15.0"}}
settings: {CODE_SIGN_IDENTITY: "-", GENERATE_INFOPLIST_FILE: YES, SWIFT_VERSION: "5"}
targets:
  Greeter: {type: application, platform: macOS, sources: [App]}
  GreeterTests: {type: bundle.ui-testing, platform: macOS, sources: [Tests], dependencies: [{target: Greeter}]}
schemes:
  Greeter: {build: {targets: {Greeter: all, GreeterTests: [test]}}, test: {targets: [GreeterTests]}}
YML
cat > App/App.swift <<'SWIFT'
import SwiftUI
@main struct Greeter: App { var body: some Scene { WindowGroup { Text("Good morning").frame(width: 600, height: 400) } } }
SWIFT
cat > Tests/Tests.swift <<'SWIFT'
import XCTest
final class GreeterTests: XCTestCase {
  func testItGreets() { let app = XCUIApplication(); app.launch(); XCTAssertTrue(app.staticTexts["Good morning"].waitForExistence(timeout: 20)) }
}
SWIFT
xcodegen generate >/dev/null
cp /opt/homebrew/bin/jq ~/server; mkfifo ~/hold; (exec 3<>~/hold; exec ~/server . <&3 >/dev/null 2>&1) & server=$!
curl -sS --unix-socket "$1" -H 'content-type: application/json' http://vm/run/desktop \
  -d "{\"argv\":[\"xcodebuild\",\"test\",\"-project\",\"Greeter.xcodeproj\",\"-scheme\",\"Greeter\"],\"cwd\":\"$PWD\",\"timeout\":400}" > ~/result
echo "end-to-end $(python3 -c 'import json,sys; r=json.load(open(sys.argv[1])); print(r["status"], r["output"][-1500:] if r["status"] else "")' ~/result)"
app=$(ls -d ~/.symphony-desktop/DerivedData/Build/Products/Debug/Greeter.app)
python3 -I "$(dirname "$0")/ui_session.py" --socket "$1" --tree "$ADAPTER_TREE" --bundle-id test.symphony.Greeter --app-path "$app" --pass qa-1 --picture ~/look.png 2>&1
kill -0 $server && echo "the run's server still runs"
kill $server
`

// TestATicketsRunsInARealVM walks a ticket through real VMs on this Mac: SYMPHONY_TICKET_VM_COPY names the VM to clone and
// SYMPHONY_TICKET_VM_AGENT a build of the agent; SYMPHONY_TICKET_VM_ROOTS, a file of roots its runs trust, is
// none on a Mac whose Symphony has no CA of its own; SYMPHONY_TICKET_VM_ADAPTER, the tree of a published macOS adapter, has it walk
// the screen too. CI has no Mac that can run a VM inside its own, so it is run by hand.
func TestATicketsRunsInARealVM(t *testing.T) {
	copied, agent := os.Getenv("SYMPHONY_TICKET_VM_COPY"), os.Getenv("SYMPHONY_TICKET_VM_AGENT")
	if copied == "" || agent == "" {
		t.Skip("no SYMPHONY_TICKET_VM_COPY and SYMPHONY_TICKET_VM_AGENT")
	}
	tart, err := exec.LookPath("tart")
	if err != nil {
		t.Fatal(err)
	}
	script, err := os.ReadFile("../../../../scripts/ci/host-e2e/ui_session.py")
	if err != nil {
		t.Fatal(err)
	}
	session, adapter := string(script), os.Getenv("SYMPHONY_TICKET_VM_ADAPTER")
	dir, releases := t.TempDir(), t.TempDir()
	for path, text := range map[string]string{tree + "/bin/symphony_runner": runner, tree + "/bin/screen.sh": screen, tree + "/bin/ui_session.py": session,
		"claude-code-2.1.0/bin/claude": "#!/bin/sh\n"} {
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
			Proxy: proxy, ProxyPort: 43128, Copy: func(context.Context) (string, func(), error) { return copied, func() {}, nil },
			Place: func(context.Context, string) (func(), error) { return func() {}, nil }, Size: func() Size { return Size{CPUs: 6, MemoryMB: 8192} },
			FreeDiskGB: func() (float64, error) { return 100, nil }, DiskFloorGB: 20, Gateway: MacGateway,
			Releases: releases, AgentProgram: agent, CABundle: os.Getenv("SYMPHONY_TICKET_VM_ROOTS"),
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
			Env: map[string]string{"RUN": run, "WAITS": waits, "MAC": gateway, "OTHER_PORT": otherPort, "SCREEN": screenOf(run, adapter), "ADAPTER_TREE": adapter,
				"TOKEN": "a-secret-token"},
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
		if run == "first" && adapter != "" {
			for _, said := range []string{"end-to-end 0", "picture: ", `end: {"checked": true, "closed": true}`, "the run's server still runs"} {
				if !strings.Contains(end.Output, said) {
					t.Errorf("no %q", said)
				}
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
	// A person watches the VM's desktop, takes it and gives it back, and types in a shell there.
	open := func(kind string, did ...channel.SessionInput) (printed string, pictures int, held bool, exit int) {
		session, err := d.OpenSession(ctx, box, vmsession.Opening{Kind: kind, Cols: 100, Rows: 30})
		if err != nil {
			t.Fatal(err)
		}
		defer session.Close()
		for {
			frames, err := session.Next()
			if err != nil {
				t.Fatalf("the %s broke off: %v", kind, err)
			}
			for _, frame := range frames {
				printed += string(frame.Output)
				if frame.Picture != nil {
					pictures++
					t.Logf("%s: a picture of %d bytes", kind, len(frame.Picture))
				}
				if frame.Desktop != nil {
					held = held || frame.Desktop.Controlled
					if said := frame.Desktop.Refusal + frame.Desktop.Notice; said != "" {
						t.Errorf("%s: %s", kind, said)
					}
				}
				if frame.Exit != nil {
					return printed, pictures, held, *frame.Exit
				}
			}
			for _, frame := range did {
				if err := session.Send(frame); err != nil {
					t.Fatal(err)
				}
			}
			did = nil
			if kind == "watch" && pictures == 3 {
				_ = session.Send(channel.SessionInput{End: true})
			}
		}
	}
	within := func(ended chan struct{}) {
		select {
		case <-ended:
		case <-time.After(5 * time.Minute):
			t.Fatal("the run's end was not told")
		}
	}
	within(start("first", ""))
	check("first", "")

	// The second run goes on while the agent is replaced: the next one is told its end.
	start("second", "yes")
	if _, pictures, held, exit := open("watch", channel.SessionInput{Control: "take"}, channel.SessionInput{Event: []byte(`{"type":"move","x":0.5,"y":0.5}`)}); !held || exit != 0 {
		t.Errorf("watched with %d pictures, held %v, exit %d", pictures, held, exit)
	}
	if printed, _, _, exit := open("shell", channel.SessionInput{Input: []byte("whoami; touch ~/go-on; exit 7\n")}); exit != 7 || !strings.Contains(printed, jobvm.DesktopUser) {
		t.Errorf("the shell printed %q, exit %d", printed, exit)
	}
	d.Proxy.Close()
	d = newAgent()
	told := make(chan struct{})
	if err := d.Recover(ctx, func() { close(told) }); err != nil {
		t.Fatal(err)
	}
	within(told)
	check("second", "of first")
}

// screenOf says whether run walks the screen too: the first, when the macOS adapter's tree is given.
func screenOf(run, adapter string) string {
	if run != "first" {
		return ""
	}
	return adapter
}
