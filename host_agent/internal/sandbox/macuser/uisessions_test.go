//go:build !windows

package macuser

import (
	"archive/tar"
	"bufio"
	"bytes"
	"compress/gzip"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"io"
	"log"
	"net"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"reflect"
	"slices"
	"strconv"
	"strings"
	"syscall"
	"testing"
	"time"

	"github.com/tonypine/symphony/host_agent/internal/capacity"
	"github.com/tonypine/symphony/host_agent/internal/sandbox"
	"github.com/tonypine/symphony/host_agent/internal/uisession"
)

const adapterTree = "0123456789abcdef0123456789abcdef01234567"

// cachedAdapter puts the desktop adapter in the host's cache, as a fetch would have.
func cachedAdapter(t *testing.T, f *fixture) string {
	t.Helper()
	return cachedAdapterNamed(t, f, "macos-appium", `{"requires":{"desktop":"symphony-desktop","node":"22"}}`)
}

// cachedAdapterNamed puts an adapter with its capabilities.json in the host's cache.
func cachedAdapterNamed(t *testing.T, f *fixture, adapter, capabilities string) string {
	t.Helper()
	folder := filepath.Join(f.driver.AdapterRoot, adapter+"-"+adapterTree)
	if err := os.MkdirAll(filepath.Join(folder, "bin"), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(folder, "bin", "adapter"), []byte("#!/bin/sh\n"), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(folder, "bin", "end-app"), []byte("#!/bin/sh\n"), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(folder, "capabilities.json"), []byte(capabilities), 0o644); err != nil {
		t.Fatal(err)
	}
	return folder
}

// openSession posts a UI session request on the ticket's desktop socket and answers the
// connection, its reader and the answer's status line and headers.
func openSession(t *testing.T, f *fixture, body string) (net.Conn, *bufio.Reader, string, http.Header) {
	t.Helper()
	connection, err := net.Dial("unix", filepath.Join(f.driver.ControlRoot, ticket, "desktop.sock"))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { connection.Close() })
	fmt.Fprintf(connection, "POST %s HTTP/1.1\r\nHost: agent\r\nConnection: close\r\nContent-Type: application/json\r\nContent-Length: %d\r\n\r\n%s", uisession.Path, len(body), body)
	reader := bufio.NewReader(connection)
	status, err := reader.ReadString('\n')
	if err != nil {
		t.Fatal(err)
	}
	headers := http.Header{}
	for {
		line, err := reader.ReadString('\n')
		if err != nil {
			t.Fatal(err)
		}
		if line == "\r\n" {
			return connection, reader, strings.TrimSpace(status), headers
		}
		name, value, _ := strings.Cut(strings.TrimSpace(line), ":")
		headers.Add(name, strings.TrimSpace(value))
	}
}

func desktopClient(f *fixture) *http.Client {
	socket := filepath.Join(f.driver.ControlRoot, ticket, "desktop.sock")
	return &http.Client{Transport: &http.Transport{DialContext: func(ctx context.Context, _, _ string) (net.Conn, error) {
		return (&net.Dialer{}).DialContext(ctx, "unix", socket)
	}}}
}

func TestADesktopAppsUISessionRunsTheAdapterAsTheDesktopUserOnTheDesktopSocket(t *testing.T) {
	f := newFixture(t)
	// The desktop user is who runs the test: the picture written below is then that user's, as its adapter's is.
	desktop := strconv.Itoa(os.Getuid())
	if err := os.WriteFile(filepath.Join(f.state, "users", DesktopUser), []byte(desktop+"\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	box, err := f.driver.Create(context.Background(), spec(t))
	if err != nil {
		t.Fatal(err)
	}
	folder := cachedAdapter(t, f)
	node := filepath.Join(f.driver.MiseShared, "installs", "node", "22.11.0", "bin")
	if err := os.MkdirAll(node, 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(node, "node"), nil, 0o755); err != nil {
		t.Fatal(err)
	}

	connection, reader, status, headers := openSession(t, f, `{"adapter":"macos-appium","tree":"`+adapterTree+`","pass_id":"qa-1","evidence_dir":"/Users/`+user+`/.evidence"}`)
	if status != "HTTP/1.1 101 Switching Protocols" || headers.Get(uisession.EvidencePassHeader) != "qa-1" {
		t.Fatalf("%s %v", status, headers)
	}
	fmt.Fprint(connection, `{"jsonrpc":"2.0","id":1,"method":"hello"}`+"\n")
	if line, err := reader.ReadString('\n'); err != nil || line != `{"jsonrpc":"2.0","id":1,"method":"hello"}`+"\n" {
		t.Fatalf("%q %v", line, err)
	}

	// As symphony-desktop in its own launchd domain, the adapter from the cache, no profile.
	want := "launchctl asuser " + desktop + " /opt/symphony/symphony-agent as-user " + desktop + " 20 --dir " + folder + " -- " + filepath.Join(folder, "bin", "adapter")
	if !contains(f.argv(t), want) {
		t.Fatalf("argv %v\nwant %s", f.argv(t), want)
	}
	// The desktop user holds the sandbox's home while the pass runs, opened before its adapter, so
	// the adapter reads the builds the run made there.
	home := resolve(f.driver.home(ticket))
	opened, launched := slices.Index(f.argv(t), "chmod +a "+f.driver.desktopOpen()+" "+home), slices.Index(f.argv(t), want)
	if opened < 0 || opened > launched {
		t.Fatalf("the home was not opened before the adapter:\n%s", strings.Join(f.argv(t), "\n"))
	}
	// Only the allow-listed variables: the run's own never reach the desktop.
	evidence := filepath.Join(f.driver.EvidenceRoot, ticket, "qa-1")
	env, _ := os.ReadFile(filepath.Join(f.state, "env"))
	var names []string
	for _, line := range strings.Split(strings.TrimSpace(string(env)), "\n") {
		name, value, _ := strings.Cut(line, "=")
		switch name {
		case "PWD", "SHLVL", "_", "OLDPWD":
			continue
		case "PATH":
			if !strings.HasPrefix(value, node+":") {
				t.Fatalf("PATH %s", value)
			}
		case "UI_EVIDENCE_DIR":
			if value != evidence {
				t.Fatalf("UI_EVIDENCE_DIR %s", value)
			}
		case "HOME":
			if value != filepath.Join(f.driver.HomeRoot, DesktopUser) {
				t.Fatalf("HOME %s", value)
			}
		}
		names = append(names, name)
	}
	if !reflect.DeepEqual(names, []string{"HOME", "LANG", "PATH", "UI_EVIDENCE_DIR"}) {
		t.Fatalf("env %v", names)
	}
	if !contains(f.argv(t), "chown -h "+desktop+":20 "+evidence) {
		t.Fatalf("argv %v", f.argv(t))
	}

	// What the adapter writes on the host is read back through the same socket.
	if err := os.WriteFile(filepath.Join(evidence, "look-1.png"), []byte("picture"), 0o644); err != nil {
		t.Fatal(err)
	}
	response, err := desktopClient(f).Get("http://agent" + uisession.EvidencePath + "?pass=qa-1&name=look-1.png")
	if err != nil {
		t.Fatal(err)
	}
	body, _ := io.ReadAll(response.Body)
	response.Body.Close()
	if response.StatusCode != http.StatusOK || string(body) != "picture" {
		t.Fatalf("%d %q", response.StatusCode, body)
	}

	// The pass's end answers once the host looked at what the desktop user still runs.
	connection.Close()
	ended, err := desktopClient(f).Post("http://agent"+uisession.EndPath, "application/json", strings.NewReader(`{"pass_id":"qa-1"}`))
	if err != nil {
		t.Fatal(err)
	}
	body, _ = io.ReadAll(ended.Body)
	ended.Body.Close()
	if strings.TrimSpace(string(body)) != `{"checked":true,"closed":true}` {
		t.Fatalf("the pass's end: %s", body)
	}

	// Removing the sandbox removes its sessions' evidence; the pass's end closed the home.
	deadline := time.Now().Add(5 * time.Second)
	for !contains(f.argv(t), "chmod -a "+f.driver.desktopOpen()+" "+home) {
		if time.Now().After(deadline) {
			t.Fatalf("the home stayed open after the pass ended:\n%s", strings.Join(f.argv(t), "\n"))
		}
		time.Sleep(50 * time.Millisecond)
	}
	if err := f.driver.Remove(context.Background(), box); err != nil {
		t.Fatal(err)
	}
	if _, err := os.Stat(filepath.Join(f.driver.EvidenceRoot, ticket)); !os.IsNotExist(err) {
		t.Fatalf("the evidence is still there: %v", err)
	}
}

func TestAnAndroidUISessionRunsTheSameAdapterArtifactAsTheSandboxUserOffTheDesktop(t *testing.T) {
	f := newFixture(t)
	// The artifact a Linux host pulls too: ghcr.io/tonypine/symphony-ui-adapter-android-appium:<tree>.
	server := adapterRegistryServing(t, "android-appium", layer(t,
		entry{name: "adapter/bin/adapter", kind: tar.TypeReg, body: "#!/bin/sh\n"},
		entry{name: "adapter/capabilities.json", kind: tar.TypeReg, body: `{"requires":{"android-emulator":true,"node":"22"}}`},
	), "darwin/arm64")
	f.driver.AdapterRegistry = server.URL
	if _, err := f.driver.Create(context.Background(), spec(t)); err != nil {
		t.Fatal(err)
	}
	// Anyone else at the desktop: an adapter that needs none still runs.
	_ = os.WriteFile(filepath.Join(f.state, "console"), []byte("admin\n"), 0o644)
	f.driver.AndroidSDK = "/opt/symphony/android-sdk"

	connection, reader, status, _ := openSession(t, f, `{"adapter":"android-appium","tree":"`+adapterTree+`","pass_id":"qa-1"}`)
	if status != "HTTP/1.1 101 Switching Protocols" {
		body, _ := io.ReadAll(reader)
		t.Fatalf("%s %s", status, body)
	}
	fmt.Fprint(connection, `{"jsonrpc":"2.0","id":1,"method":"hello"}`+"\n")
	if line, err := reader.ReadString('\n'); err != nil || line != `{"jsonrpc":"2.0","id":1,"method":"hello"}`+"\n" {
		t.Fatalf("%q %v", line, err)
	}

	folder := filepath.Join(f.driver.AdapterRoot, "android-appium-"+adapterTree)
	want := "launchctl asuser 501 /opt/symphony/symphony-agent as-user 501 501 -- " + filepath.Join(folder, "bin", "adapter")
	if !contains(f.argv(t), want) || count(f.argv(t), "sandbox-exec") != 0 {
		t.Fatalf("argv %v\nwant %s", f.argv(t), want)
	}
	evidence := filepath.Join(f.driver.EvidenceRoot, ticket, "qa-1")
	if !contains(f.argv(t), "chown -h 501:501 "+evidence) {
		t.Fatalf("argv %v", f.argv(t))
	}
	env, _ := os.ReadFile(filepath.Join(f.state, "env"))
	home := filepath.Join(f.driver.HomeRoot, user)
	for _, want := range []string{
		"HOME=" + home,
		"TMPDIR=" + filepath.Join(home, ".tmp"),
		"PATH=/opt/symphony/android-sdk/platform-tools:/opt/symphony/android-sdk/emulator:" + searchPath,
		"UI_EVIDENCE_DIR=" + evidence,
	} {
		if !strings.Contains(string(env), want+"\n") {
			t.Fatalf("env lacks %s:\n%s", want, env)
		}
	}
	if !strings.Contains(string(env), uisession.SessionMark+"=") {
		t.Fatalf("what the adapter starts carries no mark of its session:\n%s", env)
	}
	if strings.Contains(string(env), "PROXY") {
		t.Fatalf("the adapter got the sandbox's proxy:\n%s", env)
	}
	if !marked(f, ticket) {
		t.Fatal("the live session's sandbox is not marked")
	}
	// What the adapter started detached is ended with the session, by the mark it inherited.
	var sessionMark string
	for _, line := range strings.Split(string(env), "\n") {
		if strings.HasPrefix(line, uisession.SessionMark+"=") {
			sessionMark = line
		}
	}
	listing, killed := filepath.Join(f.state, "ps"), make(chan int, 10)
	f.driver.Signal = func(pid int, _ syscall.Signal) error {
		killed <- pid
		return os.Remove(listing)
	}
	if err := os.WriteFile(listing, []byte("71 1 S /tmp/detached "+sessionMark+"\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	// The relay ends with the connection: the session's emulator stops and the mark goes.
	connection.Close()
	select {
	case pid := <-killed:
		if pid != 71 {
			t.Fatalf("killed %d", pid)
		}
	case <-time.After(10 * time.Second):
		t.Fatal("what the adapter started detached still runs")
	}
	for deadline := time.Now().Add(10 * time.Second); marked(f, ticket); time.Sleep(20 * time.Millisecond) {
		if time.Now().After(deadline) {
			t.Fatal("the mark outlived the relay")
		}
	}
	if !contains(f.argv(t), emulatorKill) {
		t.Fatalf("argv %v", f.argv(t))
	}
}

// A run's own Node of the same major, or a folder that leads to it, never stands in for the host's newer one.
func TestAnAdapterRunsOnTheNewestNodeOfTheHost(t *testing.T) {
	f := newFixture(t)
	if bin, major := f.driver.nodeBin(); bin != "" || major != 0 {
		t.Fatalf("no Node: %q %d", bin, major)
	}
	for _, version := range []string{"22", "22.9.0", "22.12.0", "22.21.1", "lts"} {
		bin := filepath.Join(f.driver.MiseShared, "installs", "node", version, "bin")
		if err := os.MkdirAll(bin, 0o755); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(filepath.Join(bin, "node"), nil, 0o755); err != nil {
			t.Fatal(err)
		}
	}
	if bin, major := f.driver.nodeBin(); major != 22 || filepath.Base(filepath.Dir(bin)) != "22.21.1" {
		t.Fatalf("%q %d", bin, major)
	}
}

func TestAnAdapterWithoutCapabilitiesIsNeverLaunched(t *testing.T) {
	f := newFixture(t)
	launcher := sessionLauncher{driver: f.driver, ticket: ticket}
	folder := cachedAdapterNamed(t, f, "android-appium", `not json`)
	request := uisession.Request{PassID: "p", EvidenceDir: filepath.Join(f.driver.EvidenceRoot, ticket, "p")}
	if _, err := launcher.Launch(context.Background(), folder, request); err == nil || !strings.Contains(err.Error(), "capabilities.json") {
		t.Fatalf("an adapter with broken capabilities: %v", err)
	}
	_ = os.Remove(filepath.Join(folder, "capabilities.json"))
	if _, err := launcher.Launch(context.Background(), folder, request); err == nil || !strings.Contains(err.Error(), "capabilities.json") {
		t.Fatalf("an adapter without capabilities: %v", err)
	}
	if _, err := launcher.Launch(context.Background(), "/usr/bin", request); err == nil {
		t.Fatal("an adapter outside the cache was launched")
	}
	folder = cachedAdapterNamed(t, f, "android-appium", `{"requires":{"android-emulator":true}}`)
	if _, err := launcher.Launch(context.Background(), folder, request); err == nil || !strings.Contains(err.Error(), "has no user") {
		t.Fatalf("a sandbox without its user: %v", err)
	}
}

func TestAMacWithHypervisorFrameworkAndTheSDKOffersTheAndroidEmulator(t *testing.T) {
	f := newFixture(t)
	emulator := filepath.Join(t.TempDir(), "emulator")
	_ = os.WriteFile(emulator, nil, 0o755)
	f.driver.Android = capacity.AndroidEmulatorProbe{HypervisorSupport: func() (string, error) { return "1\n", nil }, Emulator: emulator}

	if got := f.driver.Capabilities()["android-emulator"]; got != "hvf" {
		t.Fatalf("android-emulator %q", got)
	}
	if probe := androidEmulatorProbe("/nonexistent/sdk"); probe.Emulator != "/nonexistent/sdk/emulator/emulator" || probe.Offer("macos") != "" {
		t.Fatalf("the default probe offers %q for %s", probe.Offer("macos"), probe.Emulator)
	}
}

// androidFixture is a fixture whose Mac offers the Android emulator, with ticket's sandbox created
// and another ticket's user there too.
func androidFixture(t *testing.T) (*fixture, string) {
	t.Helper()
	f := newFixture(t)
	emulator := filepath.Join(t.TempDir(), "emulator")
	_ = os.WriteFile(emulator, nil, 0o755)
	f.driver.Android = capacity.AndroidEmulatorProbe{HypervisorSupport: func() (string, error) { return "1\n", nil }, Emulator: emulator}
	f.driver.AndroidSDK = "/opt/symphony/android-sdk"
	if _, err := f.driver.Create(context.Background(), spec(t)); err != nil {
		t.Fatal(err)
	}
	other := "formbricks-SY-2"
	_ = os.MkdirAll(f.driver.stateDir(other), 0o700)
	_ = os.WriteFile(filepath.Join(f.state, "users", userName(other)), []byte("504\n"), 0o644)
	return f, other
}

func launchAndroid(f *fixture, owner string) (uisession.Process, error) {
	launcher := sessionLauncher{driver: f.driver, ticket: owner}
	folder := filepath.Join(f.driver.AdapterRoot, "android-appium-"+adapterTree)
	request := uisession.Request{PassID: "p", EvidenceDir: filepath.Join(f.driver.EvidenceRoot, owner, "p")}
	return launcher.Launch(context.Background(), folder, request)
}

func marked(f *fixture, owner string) bool {
	_, err := os.Stat(filepath.Join(f.driver.stateDir(owner), androidMarker))
	return err == nil
}

const emulatorKill = "pkill -KILL -U 501 -f /opt/symphony/android-sdk/emulator/"

func TestAMacRunsOneAndroidSessionAtATimeAndReleasesItOnClose(t *testing.T) {
	f, other := androidFixture(t)
	cachedAdapterNamed(t, f, "android-appium", `{"requires":{"android-emulator":true,"node":"22"}}`)

	process, err := launchAndroid(f, ticket)
	if err != nil {
		t.Fatal(err)
	}
	if !marked(f, ticket) {
		t.Fatal("the live session's sandbox is not marked")
	}
	if got, offered := f.driver.Capabilities()["android-emulator"]; offered {
		t.Fatalf("android-emulator %q offered while a session holds the emulator", got)
	}
	// Another ticket's session never starts while this one lives: its emulator would share the loopback.
	if _, err := launchAndroid(f, other); err == nil || !strings.Contains(err.Error(), "sandbox "+ticket+" holds this Mac's emulator") {
		t.Fatalf("a second ticket's Android session: %v", err)
	}
	if marked(f, other) {
		t.Fatal("the refused sandbox was marked")
	}
	f.resetArgv()

	if err := process.Stop(); err != nil {
		t.Fatal(err)
	}
	if marked(f, ticket) || !contains(f.argv(t), emulatorKill) {
		t.Fatalf("after close: marked %v, argv %v", marked(f, ticket), f.argv(t))
	}
	if got := f.driver.Capabilities()["android-emulator"]; got != "hvf" {
		t.Fatalf("android-emulator %q after the session closed", got)
	}
	// The same ticket's next run qualifies, and so does another ticket's.
	process, err = launchAndroid(f, ticket)
	if err != nil {
		t.Fatalf("the same ticket's next session: %v", err)
	}
	_ = process.Stop()
	process, err = launchAndroid(f, other)
	if err != nil {
		t.Fatalf("another ticket after the first closed: %v", err)
	}
	_ = process.Stop()
}

// An emulator that outlives its KILL keeps the Mac's one Android session, and is named to its own
// pass and to the next ticket, until it is gone.
func TestAnEmulatorThatWillNotDieKeepsTheMacsAndroidSession(t *testing.T) {
	within := killedWithin
	killedWithin = 50 * time.Millisecond
	t.Cleanup(func() { killedWithin = within })
	f, other := androidFixture(t)
	cachedAdapterNamed(t, f, "android-appium", `{"requires":{"android-emulator":true}}`)
	process, err := launchAndroid(f, ticket)
	if err != nil {
		t.Fatal(err)
	}
	processes := filepath.Join(f.state, "ps")
	_ = os.WriteFile(processes, []byte("  88 R    /opt/symphony/android-sdk/emulator/qemu-system -avd qa\n  89 S    node adapter\n"), 0o644)
	named := "pid 88 (/opt/symphony/android-sdk/emulator/qemu-system -avd qa) of " + user + " still running 50ms after SIGKILL"
	if err := process.Stop(); err == nil || err.Error() != named {
		t.Fatalf("stop %v", err)
	}
	if !marked(f, ticket) {
		t.Fatal("the emulator still runs and its mark is gone")
	}
	if _, err := launchAndroid(f, other); err == nil || !strings.Contains(err.Error(), named) {
		t.Fatalf("another ticket's session: %v", err)
	}
	_ = os.Remove(processes)
	// Asked again, it is told as it is now.
	if err := process.Stop(); err != nil || marked(f, ticket) {
		t.Fatalf("once the emulator is gone: %v, marked %v", err, marked(f, ticket))
	}
	process, err = launchAndroid(f, other)
	if err != nil {
		t.Fatal(err)
	}
	_ = process.Stop()
}

func TestAnAndroidSessionWhoseAdapterExitsReleasesTheEmulator(t *testing.T) {
	f, _ := androidFixture(t)
	cachedAdapterNamed(t, f, "android-appium", `{"requires":{"android-emulator":true}}`)
	_ = os.WriteFile(filepath.Join(f.state, "adapter-exits"), nil, 0o644)

	process, err := launchAndroid(f, ticket)
	if err != nil {
		t.Fatal(err)
	}
	if err := process.Wait(); err == nil {
		t.Fatal("the adapter did not exit with an error")
	}
	if marked(f, ticket) || !contains(f.argv(t), emulatorKill) {
		t.Fatalf("after the adapter exited: marked %v, argv %v", marked(f, ticket), f.argv(t))
	}
	if got := f.driver.Capabilities()["android-emulator"]; got != "hvf" {
		t.Fatalf("android-emulator %q after the adapter exited", got)
	}
}

func TestAFailedAndroidLaunchLeavesNoMark(t *testing.T) {
	f, _ := androidFixture(t)
	cachedAdapterNamed(t, f, "android-appium", `{"requires":{"android-emulator":true}}`)
	f.driver.Tools.Launchctl = filepath.Join(t.TempDir(), "no-launchctl")

	if _, err := launchAndroid(f, ticket); err == nil {
		t.Fatal("the launch succeeded without launchctl")
	}
	if marked(f, ticket) || f.driver.androidSessions[ticket] != 0 {
		t.Fatal("a failed launch holds the emulator")
	}
	if got := f.driver.Capabilities()["android-emulator"]; got != "hvf" {
		t.Fatalf("android-emulator %q after a failed launch", got)
	}
}

func TestTheAgentsStartSweepsMarksNoLiveSessionHolds(t *testing.T) {
	f, other := androidFixture(t)
	cachedAdapterNamed(t, f, "android-appium", `{"requires":{"android-emulator":true}}`)
	// A previous agent's mark (no session lives after a restart), and one a Remove left behind
	// after its user was deleted.
	_ = os.WriteFile(f.driver.androidMark(ticket), nil, 0o600)
	_ = os.WriteFile(f.driver.androidMark(other), nil, 0o600)
	_ = os.Remove(filepath.Join(f.state, "users", userName(other)))
	f.resetArgv()

	f.driver.SweepAndroidMarks(context.Background())
	if marked(f, ticket) || marked(f, other) || !contains(f.argv(t), emulatorKill) {
		t.Fatalf("after the sweep: marked %v %v, argv %v", marked(f, ticket), marked(f, other), f.argv(t))
	}
	if got := f.driver.Capabilities()["android-emulator"]; got != "hvf" {
		t.Fatalf("android-emulator %q after the sweep", got)
	}

	// A live session's mark stays.
	process, err := launchAndroid(f, ticket)
	if err != nil {
		t.Fatal(err)
	}
	defer process.Stop()
	f.driver.SweepAndroidMarks(context.Background())
	if !marked(f, ticket) {
		t.Fatal("the sweep cleared a live session's mark")
	}
}

func TestADesktopUISessionIsRefusedWhileTheDesktopIsNotSymphonyDesktops(t *testing.T) {
	f := newFixture(t)
	if _, err := f.driver.Create(context.Background(), spec(t)); err != nil {
		t.Fatal(err)
	}
	cachedAdapter(t, f)
	_ = os.WriteFile(filepath.Join(f.state, "console"), []byte("admin\n"), 0o644)
	f.resetArgv()

	_, reader, status, _ := openSession(t, f, `{"adapter":"macos-appium","tree":"`+adapterTree+`","pass_id":"qa-1"}`)
	body, _ := io.ReadAll(reader)
	if status != "HTTP/1.1 502 Bad Gateway" || !strings.Contains(string(body), `the desktop belongs to "admin", not symphony-desktop`) {
		t.Fatalf("%s %s", status, body)
	}
	if count(f.argv(t), "launchctl") != 0 {
		t.Fatal("an adapter ran")
	}
}

func TestAnAdapterOutsideTheCacheIsNeverLaunched(t *testing.T) {
	f := newFixture(t)
	launcher := desktopLauncher{driver: f.driver, ticket: ticket}
	for _, folder := range []string{"/usr/bin", filepath.Join(f.driver.AdapterRoot, "a", "b"), f.driver.AdapterRoot} {
		if _, err := launcher.Launch(context.Background(), folder, uisession.Request{PassID: "p", EvidenceDir: filepath.Join(f.driver.EvidenceRoot, ticket, "p")}); err == nil {
			t.Fatalf("%s was launched", folder)
		}
	}
	folder := cachedAdapter(t, f)
	if _, err := launcher.Launch(context.Background(), folder, uisession.Request{PassID: "p", EvidenceDir: "/tmp/p"}); err == nil {
		t.Fatal("an evidence folder outside the evidence root was taken")
	}
	_ = os.Remove(filepath.Join(f.state, "users", DesktopUser))
	if _, err := launcher.Launch(context.Background(), folder, uisession.Request{PassID: "p", EvidenceDir: filepath.Join(f.driver.EvidenceRoot, ticket, "p")}); err == nil ||
		!strings.Contains(err.Error(), "no symphony-desktop user") {
		t.Fatalf("without the desktop user: %v", err)
	}
}

func TestAMacHostOffersItsXcodeDesktopUserNodeAndRecordedGrants(t *testing.T) {
	f := newFixture(t)
	for _, version := range []string{"20.18.0", "22.11.0", "lts"} {
		bin := filepath.Join(f.driver.MiseShared, "installs", "node", version, "bin")
		_ = os.MkdirAll(bin, 0o755)
		_ = os.WriteFile(filepath.Join(bin, "node"), nil, 0o755)
	}
	_ = os.WriteFile(f.driver.GrantsFile, []byte(`{"accessibility":true,"automation-mode":true,"screen-capture":{"unknown":"the system TCC database can't be read here"},"camera":false,"Bad Name":true}`), 0o644)

	want := map[string]string{
		"xcode": "26.1", "desktop": "symphony-desktop", "node": "22",
		"accessibility-grant": "true", "automation-mode-grant": "true",
	}
	if got := f.driver.Capabilities(); !reflect.DeepEqual(got, want) {
		t.Fatalf("capabilities %v", got)
	}

	_ = os.Remove(filepath.Join(f.state, "users", DesktopUser))
	_ = os.WriteFile(f.driver.GrantsFile, []byte(`not json`), 0o644)
	_ = os.RemoveAll(f.driver.MiseShared)
	f.driver.Tools.Xcodebuild = "/nonexistent/xcodebuild"
	if got := f.driver.Capabilities(); len(got) != 0 {
		t.Fatalf("a bare host offers %v", got)
	}
}

func TestTheMacSaysItsMacosVersion(t *testing.T) {
	f := newFixture(t)
	f.driver.Tools.SwVers = filepath.Join(t.TempDir(), "sw_vers")
	if _, err := f.driver.MacosVersion(); err == nil || !strings.Contains(err.Error(), "macOS did not say its version") {
		t.Fatalf("%v", err)
	}
	if err := os.WriteFile(f.driver.Tools.SwVers, []byte("#!/bin/sh\n[ \"$1\" = -productVersion ] && echo 26.2\n"), 0o755); err != nil {
		t.Fatal(err)
	}
	if version, err := f.driver.MacosVersion(); err != nil || version != "26.2" {
		t.Fatalf("%q %v", version, err)
	}
}

// registry serves the macOS adapter's artifact the way ghcr.io does: a token, an index naming a
// darwin/arm64 image, its manifest and its layer.
func registry(t *testing.T, layer []byte, platform string) *httptest.Server {
	t.Helper()
	return adapterRegistryServing(t, "macos-appium", layer, platform)
}

// adapterRegistryServing serves one adapter's artifact the way ghcr.io does.
func adapterRegistryServing(t *testing.T, adapter string, layer []byte, platform string) *httptest.Server {
	t.Helper()
	sum := sha256.Sum256(layer)
	layerDigest := "sha256:" + hex.EncodeToString(sum[:])
	manifest, _ := json.Marshal(map[string]any{
		"mediaType": "application/vnd.oci.image.manifest.v1+json",
		"layers":    []map[string]any{{"mediaType": "application/vnd.oci.image.layer.v1.tar+gzip", "digest": layerDigest}},
	})
	system, architecture, _ := strings.Cut(platform, "/")
	index, _ := json.Marshal(map[string]any{
		"mediaType": "application/vnd.oci.image.index.v1+json",
		"manifests": []map[string]any{{"digest": "sha256:darwin", "platform": map[string]string{"os": system, "architecture": architecture}}},
	})
	repository := "/v2/tonypine/symphony-ui-adapter-" + adapter + "/"
	server := httptest.NewServer(http.HandlerFunc(func(writer http.ResponseWriter, request *http.Request) {
		authorized := request.Header.Get("Authorization") == "Bearer anonymous"
		switch {
		case request.URL.Path == "/token" && request.URL.Query().Get("scope") == "repository:tonypine/symphony-ui-adapter-"+adapter+":pull":
			_, _ = writer.Write([]byte(`{"token":"anonymous"}`))
		case authorized && request.URL.Path == repository+"manifests/"+adapterTree:
			_, _ = writer.Write(index)
		case authorized && request.URL.Path == repository+"manifests/sha256:darwin":
			_, _ = writer.Write(manifest)
		case authorized && request.URL.Path == repository+"blobs/"+layerDigest:
			_, _ = writer.Write(layer)
		default:
			http.NotFound(writer, request)
		}
	}))
	t.Cleanup(server.Close)
	return server
}

type entry struct {
	name, link, body string
	kind             byte
}

func layer(t *testing.T, entries ...entry) []byte {
	t.Helper()
	var buffer bytes.Buffer
	zipped := gzip.NewWriter(&buffer)
	archive := tar.NewWriter(zipped)
	for _, e := range entries {
		header := &tar.Header{Name: e.name, Typeflag: e.kind, Linkname: e.link, Mode: 0o755, Size: int64(len(e.body)), ModTime: time.Unix(0, 0)}
		if e.kind != tar.TypeReg {
			header.Size = 0
		}
		if err := archive.WriteHeader(header); err != nil {
			t.Fatal(err)
		}
		if e.kind == tar.TypeReg {
			_, _ = archive.Write([]byte(e.body))
		}
	}
	archive.Close()
	zipped.Close()
	return buffer.Bytes()
}

func TestAnAdaptersArtifactIsUnpackedFromTheRegistryOncePerTree(t *testing.T) {
	root := t.TempDir()
	server := registry(t, layer(t,
		entry{name: "adapter/", kind: tar.TypeDir},
		entry{name: "adapter/bin/adapter", kind: tar.TypeReg, body: "#!/bin/sh\n"},
		entry{name: "adapter/node_modules/.bin/appium", kind: tar.TypeSymlink, link: "../appium/index.js"},
		entry{name: "adapter/node_modules/appium/index.js", kind: tar.TypeReg, body: "//"},
		entry{name: "other/file", kind: tar.TypeReg, body: "not the adapter's"},
	), "darwin/arm64")
	fetcher := &registryFetcher{registry: server.URL, root: root, client: server.Client()}

	folder, err := fetcher.Fetch(context.Background(), "macos-appium", adapterTree)
	if err != nil || folder != filepath.Join(root, "macos-appium-"+adapterTree) {
		t.Fatalf("%s %v", folder, err)
	}
	info, err := os.Stat(filepath.Join(folder, "bin", "adapter"))
	if err != nil || info.Mode().Perm() != 0o755 {
		t.Fatalf("%v %v", info, err)
	}
	if target, err := os.Readlink(filepath.Join(folder, "node_modules", ".bin", "appium")); err != nil || target != "../appium/index.js" {
		t.Fatalf("%s %v", target, err)
	}
	if _, err := os.Stat(filepath.Join(folder, "other")); !os.IsNotExist(err) {
		t.Fatal("a file outside adapter/ was unpacked")
	}
	server.Close()
	if again, err := fetcher.Fetch(context.Background(), "macos-appium", adapterTree); err != nil || again != folder {
		t.Fatalf("the cached adapter was fetched again: %v", err)
	}
}

func TestAnArtifactThatReachesOutsideItsFolderOrHasNoDarwinImageIsRefused(t *testing.T) {
	for name, test := range map[string]struct {
		entries  []entry
		platform string
		why      string
	}{
		"absolute link": {[]entry{{name: "adapter/bin/adapter", kind: tar.TypeSymlink, link: "/etc/passwd"}}, "darwin/arm64", "links outside"},
		"climbing link": {[]entry{{name: "adapter/up", kind: tar.TypeSymlink, link: "../.."}}, "darwin/arm64", "links outside"},
		"chained link": {[]entry{
			{name: "adapter/sub/", kind: tar.TypeDir}, {name: "adapter/sub/up", kind: tar.TypeSymlink, link: ".."},
			{name: "adapter/sub/up/out", kind: tar.TypeSymlink, link: ".."}, {name: "adapter/sub/up/out/escaped", kind: tar.TypeReg, body: "x"},
		}, "darwin/arm64", "outside"},
		"device":      {[]entry{{name: "adapter/null", kind: tar.TypeChar}}, "darwin/arm64", "neither a folder"},
		"no adapter":  {[]entry{{name: "adapter/README", kind: tar.TypeReg, body: "x"}}, "darwin/arm64", "no adapter/bin/adapter"},
		"linux image": {[]entry{{name: "adapter/bin/adapter", kind: tar.TypeReg, body: "x"}}, "linux/arm64", "no darwin/arm64 image"},
	} {
		root := t.TempDir()
		server := registry(t, layer(t, test.entries...), test.platform)
		fetcher := &registryFetcher{registry: server.URL, root: root, client: server.Client()}
		if _, err := fetcher.Fetch(context.Background(), "macos-appium", adapterTree); err == nil || !strings.Contains(err.Error(), test.why) {
			t.Fatalf("%s: %v", name, err)
		}
		if entries, _ := os.ReadDir(root); len(entries) != 0 {
			t.Fatalf("%s: left %v", name, entries)
		}
		if _, err := os.Stat(filepath.Join(filepath.Dir(root), "escaped")); err == nil {
			t.Fatalf("%s: a file was written outside", name)
		}
	}
}

func TestAnArtifactTheRegistryDoesNotHaveIsAnError(t *testing.T) {
	server := httptest.NewServer(http.NotFoundHandler())
	defer server.Close()
	fetcher := &registryFetcher{registry: server.URL, root: t.TempDir(), client: server.Client()}
	if _, err := fetcher.Fetch(context.Background(), "macos-appium", adapterTree); err == nil || !strings.Contains(err.Error(), "404") {
		t.Fatalf("%v", err)
	}
}

func TestAPassesEvidenceFolderAnAdapterCannotReachIsRefusedNamingTheFolder(t *testing.T) {
	f := newFixture(t)
	desktopUser := account{name: DesktopUser, uid: "502", gid: "20"}
	// The agent's own state folder (/var/db/symphony-agent) is root's alone: an evidence root inside
	// it is out of the desktop user's reach, however open the evidence folders are.
	private := filepath.Join(filepath.Dir(f.driver.EvidenceRoot), "agent-state")
	if err := os.Mkdir(private, 0o700); err != nil {
		t.Fatal(err)
	}
	f.driver.EvidenceRoot = filepath.Join(private, "ui-evidence")
	folder := filepath.Join(f.driver.EvidenceRoot, ticket, "qa-1")
	err := f.driver.evidenceFolder(context.Background(), folder, desktopUser)
	resolved, _ := filepath.EvalSymlinks(private)
	want := DesktopUser + " cannot reach its evidence folder: " + resolved + " (mode 0700) is not searchable by it"
	if err == nil || err.Error() != want {
		t.Fatalf("%v\nwant %s", err, want)
	}
	if _, err := os.Stat(folder); !os.IsNotExist(err) {
		t.Fatalf("the pass's folder was made: %v", err)
	}

	// Searchable by everyone, it is made.
	if err := os.Chmod(private, 0o711); err != nil {
		t.Fatal(err)
	}
	if err := f.driver.evidenceFolder(context.Background(), folder, desktopUser); err != nil {
		t.Fatal(err)
	}
	if _, err := os.Stat(folder); err != nil {
		t.Fatal(err)
	}
}

func TestAFolderIsSearchableByItsModesBitsForItsOwnerItsGroupOrOthers(t *testing.T) {
	dir := t.TempDir()
	me, myGroup := strconv.Itoa(os.Getuid()), strconv.Itoa(os.Getgid())
	for _, test := range []struct {
		mode       os.FileMode
		user       account
		searchable bool
	}{
		{0o700, account{uid: me, gid: "1"}, true},
		{0o611, account{uid: me, gid: myGroup}, false},
		{0o710, account{uid: "99999", gid: myGroup}, true},
		{0o701, account{uid: "99999", gid: myGroup}, false},
		{0o701, account{uid: "99999", gid: "99999"}, true},
		{0o770, account{uid: "99999", gid: "99999"}, false},
	} {
		if err := os.Chmod(dir, test.mode); err != nil {
			t.Fatal(err)
		}
		info, err := os.Stat(dir)
		if err != nil {
			t.Fatal(err)
		}
		if got := searchableBy(info, test.user); got != test.searchable {
			t.Fatalf("mode %04o for %+v: searchable %v", test.mode, test.user, got)
		}
	}
	if err := os.Chmod(dir, 0o700); err != nil {
		t.Fatal(err)
	}
	if err := checkSearchable(dir, account{name: "root", uid: "0", gid: "0"}); err != nil {
		t.Fatalf("root: %v", err)
	}
	if err := checkSearchable(filepath.Join(dir, "missing"), account{uid: me, gid: myGroup}); err == nil {
		t.Fatal("a folder that is not there passed")
	}
}

// No grants file is no grant, silently. A file that does not read or parse offers none and says why
// in the agent's log, once per error, not at every report; the same error logs again after the file
// read once.
func TestAGrantsFileThatDoesNotReadIsLoggedOncePerError(t *testing.T) {
	folder := t.TempDir()
	var logged bytes.Buffer
	d := &Driver{GrantsFile: filepath.Join(folder, "grants.json"), Log: log.New(&logged, "", 0)}
	if d.grants() != nil || logged.Len() != 0 {
		t.Fatalf("no file: %q", logged.String())
	}
	_ = os.WriteFile(d.GrantsFile, []byte("not json"), 0o644)
	d.grants()
	d.grants()
	if lines := strings.Split(strings.TrimSpace(logged.String()), "\n"); len(lines) != 1 ||
		!strings.Contains(lines[0], "desktop grants: none offered: "+d.GrantsFile+" does not parse: invalid character") {
		t.Fatalf("broken file: %q", logged.String())
	}
	_ = os.Remove(d.GrantsFile)
	_ = os.Mkdir(d.GrantsFile, 0o755)
	if d.grants() != nil || !strings.Contains(logged.String(), "read "+d.GrantsFile+": is a directory") {
		t.Fatalf("unreadable file: %q", logged.String())
	}
	_ = os.Remove(d.GrantsFile)
	_ = os.WriteFile(d.GrantsFile, []byte(`{"accessibility":true}`), 0o644)
	if got := d.grants(); !reflect.DeepEqual(got, []string{"accessibility"}) {
		t.Fatalf("%v", got)
	}
	logged.Reset()
	_ = os.WriteFile(d.GrantsFile, []byte("not json"), 0o644)
	if d.grants(); !strings.Contains(logged.String(), "does not parse") {
		t.Fatalf("the error that came back is not logged again: %q", logged.String())
	}
}

func TestTheDriverFetchesARunsBrowserAdapterIntoTheCacheItsSandboxesRead(t *testing.T) {
	root := t.TempDir()
	server := adapterRegistryServing(t, "web-playwright", layer(t,
		entry{name: "adapter/", kind: tar.TypeDir},
		entry{name: "adapter/bin/adapter", kind: tar.TypeReg, body: "#!/bin/sh\n"},
	), "darwin/arm64")
	driver := &Driver{AdapterRoot: root, AdapterRegistry: server.URL}
	var _ sandbox.AdapterFetcher = driver
	if driver.HasAdapter("web-playwright", adapterTree) {
		t.Fatal("an empty cache holds the adapter")
	}
	if err := driver.FetchAdapter(context.Background(), "web-playwright", adapterTree, "ghcr.io/tonypine/symphony-ui-adapter-web-playwright:"+adapterTree); err != nil {
		t.Fatal(err)
	}
	if !driver.HasAdapter("web-playwright", adapterTree) {
		t.Fatal("the fetched adapter is not in the cache")
	}
	if reads := driver.sandboxReads(); !slices.Contains(reads, resolve(root)) {
		t.Fatalf("the sandbox cannot read the adapter cache: %v", reads)
	}
}

func TestABrowserAdapterFetchThatFailsOrIsCutShortLeavesNoAdapterInTheCache(t *testing.T) {
	missing := httptest.NewServer(http.NotFoundHandler())
	defer missing.Close()
	root := t.TempDir()
	driver := &Driver{AdapterRoot: root, AdapterRegistry: missing.URL}
	if err := driver.FetchAdapter(context.Background(), "web-playwright", adapterTree, ""); err == nil || driver.HasAdapter("web-playwright", adapterTree) {
		t.Fatalf("a missing artifact was fetched: %v", err)
	}

	slow := httptest.NewServer(http.HandlerFunc(func(_ http.ResponseWriter, request *http.Request) { <-request.Context().Done() }))
	defer slow.Close()
	driver = &Driver{AdapterRoot: root, AdapterRegistry: slow.URL}
	ctx, cancel := context.WithTimeout(context.Background(), 20*time.Millisecond)
	defer cancel()
	if err := driver.FetchAdapter(ctx, "web-playwright", adapterTree, ""); err == nil || driver.HasAdapter("web-playwright", adapterTree) {
		t.Fatalf("a fetch past its bound was taken: %v", err)
	}
	if _, err := os.Stat(filepath.Join(root, "web-playwright-"+adapterTree)); !os.IsNotExist(err) {
		t.Fatalf("a half-copied adapter is in the cache: %v", err)
	}
}
