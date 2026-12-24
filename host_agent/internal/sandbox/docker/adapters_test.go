package docker

import (
	"bufio"
	"bytes"
	"context"
	"fmt"
	"io"
	"log"
	"net"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"slices"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/tonypine/symphony/host_agent/internal/sandbox"
	"github.com/tonypine/symphony/host_agent/internal/uisession"
)

const adapterTree = "0123456789abcdef0123456789abcdef01234567"

// artifact is the folder a fake adapter image holds at /adapter.
func artifact(t *testing.T, withExecutable bool) string {
	t.Helper()
	folder := filepath.Join(t.TempDir(), "adapter")
	if err := os.MkdirAll(filepath.Join(folder, "bin"), 0o755); err != nil {
		t.Fatal(err)
	}
	if withExecutable {
		if err := os.WriteFile(filepath.Join(folder, "bin", "adapter"), []byte("#!/bin/sh\n"), 0o755); err != nil {
			t.Fatal(err)
		}
	}
	return folder
}

func openSession(t *testing.T, socket, body string) (net.Conn, *bufio.Reader) {
	t.Helper()
	connection, err := net.Dial("unix", socket)
	if err != nil {
		t.Fatal(err)
	}
	fmt.Fprintf(connection, "POST %s HTTP/1.1\r\nHost: agent\r\nContent-Length: %d\r\n\r\n%s", uisession.Path, len(body), body)
	reader := bufio.NewReader(connection)
	status, err := reader.ReadString('\n')
	if err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(status, "101") {
		t.Fatalf("status %q", status)
	}
	for line := ""; line != "\r\n"; {
		if line, err = reader.ReadString('\n'); err != nil {
			t.Fatal(err)
		}
	}
	return connection, reader
}

func TestASandboxsAgentSocketRunsTheAdapterAsItsUserAndRemoveClosesIt(t *testing.T) {
	f := setup(t)
	t.Setenv("FAKE_ADAPTER", artifact(t, true))
	ctx := context.Background()
	box, err := f.driver.Create(ctx, parsedSpec(t))
	if err != nil {
		t.Fatal(err)
	}
	socket := filepath.Join(f.control, box.Key, "agent.sock")

	connection, reader := openSession(t, socket, `{"adapter":"web-playwright","tree":"`+adapterTree+`","target":{}}`)
	fmt.Fprintln(connection, `{"jsonrpc":"2.0","id":1,"method":"hello"}`)
	if line, err := reader.ReadString('\n'); err != nil || line != `{"jsonrpc":"2.0","id":1,"method":"hello"}`+"\n" {
		t.Fatalf("relayed %q %v", line, err)
	}
	folder := "/opt/symphony/adapters/web-playwright-" + adapterTree
	launch := f.linesStarting(t, "exec -i -u runner -w "+folder+" symphony-sbx-formbricks-SY-1 setsid -w ")
	if len(launch) != 1 || !strings.HasSuffix(launch[0], " /tmp/symphony-ui-evidence "+folder+"/bin/adapter") {
		t.Fatalf("launch %v", f.commandLines(t))
	}
	if _, err := os.Stat(filepath.Join(f.driver.AdapterRoot, "web-playwright-"+adapterTree, "bin", "adapter")); err != nil {
		t.Fatal("the adapter is not in the cache")
	}

	// A dropped connection kills the adapter's whole session in the container.
	connection.Close()
	deadline := time.Now().Add(5 * time.Second)
	for len(f.sandboxScripts(t)) == 0 {
		if time.Now().After(deadline) {
			t.Fatalf("the adapter's session was not killed: %v", f.commandLines(t))
		}
		time.Sleep(10 * time.Millisecond)
	}

	if err := f.driver.Remove(ctx, box); err != nil {
		t.Fatal(err)
	}
	if _, err := net.Dial("unix", socket); err == nil {
		t.Fatal("the agent socket still answers")
	}
}

// How an adapter of a Linux sandbox ended reaches the agent's log. The app inside the emulator, where
// ending the adapter's processes ends none, is ended and looked for by the adapter's bin/end-app: only a
// device that does not answer, or an adapter without one, leaves it unchecked.
func TestASandboxsPassEndAsksTheDeviceWhetherTheAppIsGone(t *testing.T) {
	const unanswered = `{"checked":false,"closed":true,"detail":"the Android device did not say whether the app is gone: `
	for name, test := range map[string]struct {
		adapter string
		without bool
		says    string
		want    string
	}{
		"web":           {adapter: "web-playwright", without: true, want: `{"checked":true,"closed":true}`},
		"gone":          {adapter: "android-appium", says: `{"closed":true}`, want: `{"checked":true,"closed":true}`},
		"still running": {adapter: "android-appium", says: `{"closed":false,"detail":"com.example is still running 5 s after it was stopped (pid 7)"}`, want: `{"checked":false,"closed":false,"detail":"in the sandbox's Android emulator, com.example is still running 5 s after it was stopped (pid 7)"}`},
		"no answer":     {adapter: "android-appium", want: unanswered},
		"not an answer": {adapter: "android-appium", says: "asked", want: unanswered},
		"not asked":     {adapter: "android-appium", without: true, want: `{"checked":false,"closed":true,"detail":"its adapter has no bin/end-app`},
	} {
		t.Run(name, func(t *testing.T) {
			f := setup(t)
			var logged lockedBuffer
			f.driver.Log = log.New(&logged, "", 0)
			folder := artifact(t, true)
			if !test.without {
				if err := os.WriteFile(filepath.Join(folder, "bin", "end-app"), []byte("#!/bin/sh\n"), 0o755); err != nil {
					t.Fatal(err)
				}
			}
			if test.says != "" {
				if err := os.WriteFile(filepath.Join(f.state, "end-app"), []byte(test.says), 0o644); err != nil {
					t.Fatal(err)
				}
			}
			t.Setenv("FAKE_ADAPTER", folder)
			box, err := f.driver.Create(context.Background(), parsedSpec(t))
			if err != nil {
				t.Fatal(err)
			}
			t.Cleanup(func() { _ = f.driver.Remove(context.Background(), box) })
			socket := filepath.Join(f.control, box.Key, "agent.sock")
			connection, _ := openSession(t, socket, `{"adapter":"`+test.adapter+`","tree":"`+adapterTree+`","target":{"app_package":"com.example"},"pass_id":"run-1"}`)
			connection.Close()
			client := http.Client{Transport: &http.Transport{DialContext: func(ctx context.Context, _, _ string) (net.Conn, error) {
				return (&net.Dialer{}).DialContext(ctx, "unix", socket)
			}}}
			response, err := client.Post("http://agent"+uisession.EndPath, "application/json", strings.NewReader(`{"pass_id":"run-1"}`))
			if err != nil {
				t.Fatal(err)
			}
			body, _ := io.ReadAll(response.Body)
			response.Body.Close()
			if !strings.HasPrefix(string(body), test.want) {
				t.Fatalf("%s", body)
			}
			if !strings.Contains(logged.String(), "ui session: adapter "+test.adapter+" at "+adapterTree+" for pass run-1 ended after ") {
				t.Fatalf("logged %q", logged.String())
			}
			asked := slices.DeleteFunc(f.sandboxScripts(t), func(line string) bool { return !strings.Contains(line, " end-app ") })
			if test.without != (len(asked) == 0) {
				t.Fatalf("asked %v", asked)
			}
			if !test.without && !strings.HasSuffix(asked[0], ` end-app /opt/mise/installs/node/24.11.1/bin /opt/symphony/adapters/android-appium-`+adapterTree+`/bin/end-app {"app_package":"com.example"}`) {
				t.Fatalf("asked %v", asked)
			}
		})
	}
}

// The adapter's bin/end-app gets the session's target and only the allow-listed variables, and runs
// the run image's Node, not mise's shim, as the adapter does.
func TestAnAdaptersEndAppGetsTheAdaptersEnvironment(t *testing.T) {
	shims, node := miseShimAndRunImageNode(t)
	script := filepath.Join(t.TempDir(), "end-app")
	if err := os.WriteFile(script, []byte("#!/bin/sh\necho \"$1 $HOME ${SECRET:-none} $(node)\"\n"), 0o755); err != nil {
		t.Fatal(err)
	}
	command := exec.Command("/bin/sh", "-c", endAppScript, "end-app", node, script, `{"app_package":"a b"}`)
	command.Env = []string{"PATH=" + shims + ":" + os.Getenv("PATH"), "HOME=/home/runner", "SECRET=leak"}
	if out, err := command.CombinedOutput(); err != nil || string(out) != "{\"app_package\":\"a b\"} /home/runner none the run image's node\n" {
		t.Fatalf("%q %v", out, err)
	}
}

// miseShimAndRunImageNode are a folder whose node is a mise shim with no version set (it says so and
// exits 0, as the shim does), and a bin folder whose node is the run image's.
func miseShimAndRunImageNode(t *testing.T) (shims, node string) {
	t.Helper()
	shims, node = filepath.Join(t.TempDir(), "shims"), filepath.Join(t.TempDir(), "node", "bin")
	for folder, says := range map[string]string{
		shims: "echo 'mise ERROR No version is set for shim: node. Run `mise use -g node@26.15.1` to set a default' >&2",
		node:  "echo \"the run image's node\"",
	} {
		if err := os.MkdirAll(folder, 0o755); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(filepath.Join(folder, "node"), []byte("#!/bin/sh\n"+says+"\n"), 0o755); err != nil {
			t.Fatal(err)
		}
	}
	return shims, node
}

// The adapter's `node` is the run image's, by path, even when mise's shim, first on the sandbox's PATH,
// would resolve another version from the sandbox's mise config (a repository's Node 22, the runtime
// cache's 26.15.1) and no global mise default reaches the adapter's cleared environment.
func TestTheAdapterRunsOnTheRunImagesNodeNotMisesShim(t *testing.T) {
	shims, node := miseShimAndRunImageNode(t)
	adapter := filepath.Join(t.TempDir(), "adapter")
	if err := os.WriteFile(adapter, []byte("#!/bin/sh\nexec node adapter.mjs\n"), 0o755); err != nil {
		t.Fatal(err)
	}
	command := exec.Command("/bin/sh", "-c", adapterScript, "adapter", node, "mark", t.TempDir(), adapter)
	command.Env = []string{"PATH=" + shims + ":" + os.Getenv("PATH"), "HOME=/home/runner", "MISE_GLOBAL_CONFIG_FILE=/opt/mise/config/config.toml"}
	if out, err := command.CombinedOutput(); err != nil || string(out) != "the run image's node\n" {
		t.Fatalf("%q %v", out, err)
	}
}

// The look for the run image's Node finds it by path in a mise installs folder: the full version
// before a link to it, and never another major.
func TestTheNodeLookupFindsTheRunImagesNodeByPath(t *testing.T) {
	data := t.TempDir()
	installs := filepath.Join(data, "installs", "node")
	install := func(version string) {
		if err := os.MkdirAll(filepath.Join(installs, version, "bin"), 0o755); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(filepath.Join(installs, version, "bin", "node"), []byte("#!/bin/sh\n"), 0o755); err != nil {
			t.Fatal(err)
		}
	}
	lookup := func() (string, error) {
		command := exec.Command("/bin/sh", "-c", nodeBinScript, "node-bin", CapabilityNode)
		command.Env = []string{"PATH=" + os.Getenv("PATH"), "MISE_DATA_DIR=" + data}
		out, err := command.Output()
		return string(out), err
	}

	install("26.15.1")
	if out, err := lookup(); err == nil || out != "" {
		t.Fatalf("with only 26.15.1: %q %v", out, err)
	}
	install("24.11.1")
	if err := os.Symlink(filepath.Join(installs, "24.11.1"), filepath.Join(installs, CapabilityNode)); err != nil {
		t.Fatal(err)
	}
	if out, err := lookup(); err != nil || out != filepath.Join(installs, "24.11.1", "bin")+"\n" {
		t.Fatalf("%q %v", out, err)
	}
	// A link alone is taken.
	if err := os.Rename(filepath.Join(installs, "24.11.1"), filepath.Join(data, "elsewhere")); err != nil {
		t.Fatal(err)
	}
	if err := os.Remove(filepath.Join(installs, CapabilityNode)); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(filepath.Join(data, "elsewhere"), filepath.Join(installs, "24.11")); err != nil {
		t.Fatal(err)
	}
	if out, err := lookup(); err != nil || out != filepath.Join(installs, "24.11", "bin")+"\n" {
		t.Fatalf("%q %v", out, err)
	}
}

// The look rests on where the run image's mise installs its Node.
func TestTheRunImageKeepsItsNodeWhereTheLookupLooks(t *testing.T) {
	dockerfile, err := os.ReadFile("../../../../images/run/Dockerfile")
	if err != nil {
		t.Fatal(err)
	}
	for _, fact := range []string{"MISE_DATA_DIR=/opt/mise ", `mise use --global "node@${NODE_VERSION}"`} {
		if !strings.Contains(string(dockerfile), fact) {
			t.Errorf("the run image no longer has %s", fact)
		}
	}
	if runImageNodeInstalls != "/opt/mise/installs/node" {
		t.Errorf("the lookup is named %s", runImageNodeInstalls)
	}
}

// A launch first finds the run image's Node and runs the adapter on it; without one, it starts no
// adapter and its error names the missing Node, which the agent socket answers as the host's (502).
func TestALaunchRunsTheAdapterOnTheRunImagesNodeAndNoneWithoutIt(t *testing.T) {
	f := setup(t)
	t.Setenv("FAKE_ADAPTER", artifact(t, true))
	box, err := f.driver.Create(context.Background(), parsedSpec(t))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = f.driver.Remove(context.Background(), box) })
	socket := filepath.Join(f.control, box.Key, "agent.sock")

	connection, reader := openSession(t, socket, `{"adapter":"web-playwright","tree":"`+adapterTree+`","target":{}}`)
	fmt.Fprintln(connection, "ping")
	if line, err := reader.ReadString('\n'); err != nil || line != "ping\n" {
		t.Fatalf("relayed %q %v", line, err)
	}
	connection.Close()
	launch := f.linesStarting(t, "exec -i -u runner ")
	if len(launch) != 1 || !strings.Contains(launch[0], " adapter /opt/mise/installs/node/24.11.1/bin ") {
		t.Fatalf("launch %v", f.commandLines(t))
	}

	if err := os.WriteFile(filepath.Join(f.state, "no-node"), nil, 0o644); err != nil {
		t.Fatal(err)
	}
	client := http.Client{Transport: &http.Transport{DialContext: func(ctx context.Context, _, _ string) (net.Conn, error) {
		return (&net.Dialer{}).DialContext(ctx, "unix", socket)
	}}}
	response, err := client.Post("http://agent"+uisession.Path, "application/json", strings.NewReader(`{"adapter":"web-playwright","tree":"`+adapterTree+`","target":{}}`))
	if err != nil {
		t.Fatal(err)
	}
	body, _ := io.ReadAll(response.Body)
	response.Body.Close()
	want := "starting adapter web-playwright: the run image has no Node 24 for the adapter web-playwright (looked under /opt/mise/installs/node)\n"
	if response.StatusCode != http.StatusBadGateway || string(body) != want {
		t.Fatalf("%d %q", response.StatusCode, body)
	}
	if launch := f.linesStarting(t, "exec -i -u runner "); len(launch) != 1 {
		t.Fatalf("an adapter was started without its Node: %v", launch)
	}
}

// lockedBuffer is a log read while it is written.
type lockedBuffer struct {
	mu   sync.Mutex
	data bytes.Buffer
}

func (b *lockedBuffer) Write(p []byte) (int, error) {
	b.mu.Lock()
	defer b.mu.Unlock()
	return b.data.Write(p)
}

func (b *lockedBuffer) String() string {
	b.mu.Lock()
	defer b.mu.Unlock()
	return b.data.String()
}

func TestAnAdapterIsFetchedOncePerTree(t *testing.T) {
	f := setup(t)
	t.Setenv("FAKE_ADAPTER", artifact(t, true))
	fetcher := f.driver.fetcher()
	for range 2 {
		folder, err := fetcher.Fetch(context.Background(), "web-playwright", adapterTree)
		if err != nil || folder != filepath.Join(f.driver.AdapterRoot, "web-playwright-"+adapterTree) {
			t.Fatalf("folder %q %v", folder, err)
		}
	}
	if creates := f.linesStarting(t, "create ghcr.io/tonypine/symphony-ui-adapter-web-playwright:"+adapterTree); len(creates) != 1 {
		t.Fatalf("creates %v", creates)
	}
	if removes := f.linesStarting(t, "rm -f -v adapter-box"); len(removes) != 1 {
		t.Fatalf("removes %v", removes)
	}
}

func TestAnArtifactWithoutAnAdapterIsRefused(t *testing.T) {
	f := setup(t)
	t.Setenv("FAKE_ADAPTER", artifact(t, false))
	if _, err := f.driver.fetcher().Fetch(context.Background(), "web-playwright", adapterTree); err == nil {
		t.Fatal("an empty artifact was accepted")
	}
	if entries, _ := os.ReadDir(f.driver.AdapterRoot); len(entries) != 0 {
		t.Fatalf("the cache kept %v", entries)
	}
	t.Setenv("FAKE_ADAPTER", "")
	if _, err := f.driver.fetcher().Fetch(context.Background(), "web-playwright", adapterTree); err == nil {
		t.Fatal("a missing artifact was accepted")
	}
}

func TestTheLauncherRunsOnlyAdaptersInTheCache(t *testing.T) {
	launcher := adapterLauncher{root: "/var/cache/adapters", container: "symphony-sbx-x"}
	for _, folder := range []string{"/etc", "/var/cache/adapters/a/b", "/var/cache/other"} {
		if _, err := launcher.Launch(context.Background(), folder, uisession.Request{EvidenceDir: "/tmp/e"}); err == nil {
			t.Errorf("%s was launched", folder)
		}
	}
}

func TestALinuxHostOffersTheRunImagesNode(t *testing.T) {
	if got := New(nil).Capabilities(); got["node"] != CapabilityNode {
		t.Fatalf("capabilities %v", got)
	}
	dockerfile, err := os.ReadFile("../../../../images/run/Dockerfile")
	if err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(string(dockerfile), "\nARG NODE_VERSION="+CapabilityNode+"\n") {
		t.Fatalf("the run image's Node is not %s", CapabilityNode)
	}
}

func TestTheAdapterGetsOnlyTheAllowListedEnvironment(t *testing.T) {
	f := setup(t)
	t.Setenv("FAKE_ADAPTER", artifact(t, true))
	executable := filepath.Join(t.TempDir(), "adapter")
	script := "#!/bin/sh\nenv > \"$UI_EVIDENCE_DIR.env\"\nexec cat\n"
	if err := os.WriteFile(executable, []byte(script), 0o755); err != nil {
		t.Fatal(err)
	}
	t.Setenv("FAKE_ADAPTER_EXEC", executable)
	box, err := f.driver.Create(context.Background(), parsedSpec(t))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = f.driver.Remove(context.Background(), box) })
	evidence := filepath.Join(f.state, "evidence")

	connection, reader := openSession(t, filepath.Join(f.control, box.Key, "agent.sock"),
		`{"adapter":"web-playwright","tree":"`+adapterTree+`","target":{},"evidence_dir":"`+evidence+`"}`)
	defer connection.Close()
	fmt.Fprintln(connection, "ping")
	if line, err := reader.ReadString('\n'); err != nil || line != "ping\n" {
		t.Fatalf("relayed %q %v", line, err)
	}

	data, err := os.ReadFile(evidence + ".env")
	if err != nil {
		t.Fatal(err)
	}
	names := map[string]bool{}
	for _, line := range strings.Split(strings.TrimSpace(string(data)), "\n") {
		name, _, _ := strings.Cut(line, "=")
		names[name] = true
	}
	delete(names, "PWD") // the shell's own
	delete(names, "SHLVL")
	delete(names, "_")
	want := map[string]bool{"PATH": true, "HOME": true, "LC_ALL": true, "UI_EVIDENCE_DIR": true, uisession.SessionMark: true}
	if fmt.Sprint(names) != fmt.Sprint(want) {
		t.Fatalf("the adapter's environment is %v, want %v", names, want)
	}
	if !strings.Contains(string(data), "UI_EVIDENCE_DIR="+evidence+"\n") {
		t.Fatalf("environment %s", data)
	}
}

// An adapter serves a session's requests until the session ends, however long apart they come: run as
// runc runs an exec (a session leader, whose streams Docker closes once it exits), the adapter's
// setsid waits for it, so the exec does not end, and its stdin stay open, after the first requests.
func TestASessionsRequestsReachOneAdapterWhoseInputStaysOpen(t *testing.T) {
	if runtime.GOOS != "linux" {
		t.Skip("the real setsid is Linux's")
	}
	if _, err := exec.LookPath("setsid"); err != nil {
		t.Skip("no setsid on PATH")
	}
	f := setup(t)
	t.Setenv("FAKE_ADAPTER", artifact(t, true))
	t.Setenv("FAKE_EXEC_LIKE_RUNC", "1")
	executable := filepath.Join(t.TempDir(), "adapter")
	script := "#!/bin/sh\nwhile read -r line; do echo \"$$ $line\"; done\necho \"input ended\" >&2\n"
	if err := os.WriteFile(executable, []byte(script), 0o755); err != nil {
		t.Fatal(err)
	}
	t.Setenv("FAKE_ADAPTER_EXEC", executable)
	box, err := f.driver.Create(context.Background(), parsedSpec(t))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = f.driver.Remove(context.Background(), box) })

	connection, reader := openSession(t, filepath.Join(f.control, box.Key, "agent.sock"), `{"adapter":"web-playwright","tree":"`+adapterTree+`","target":{}}`)
	defer connection.Close()
	answers := map[string]bool{}
	for _, request := range []string{"hello", "start", "open", "status", "look", "stop"} {
		fmt.Fprintln(connection, request)
		_ = connection.SetReadDeadline(time.Now().Add(5 * time.Second))
		line, err := reader.ReadString('\n')
		pid, answered, _ := strings.Cut(strings.TrimSpace(line), " ")
		if err != nil || answered != request {
			t.Fatalf("%s answered %q %v: the adapter's session ended", request, line, err)
		}
		answers[pid] = true
		// Past the grace Docker gives an ended exec's streams.
		time.Sleep(500 * time.Millisecond)
	}
	if len(answers) != 1 {
		t.Fatalf("the requests reached the adapters %v", answers)
	}
}

func TestALinuxHostWithKVMOffersTheEmulatorAndGivesItsSandboxesTheDevice(t *testing.T) {
	f := setup(t)
	f.driver.KVMDevice = filepath.Join(t.TempDir(), "kvm")
	if got := f.driver.Capabilities(); got["android-emulator"] != "" {
		t.Fatalf("a host without KVM offers %v", got)
	}
	if err := os.WriteFile(f.driver.KVMDevice, nil, 0o660); err != nil {
		t.Fatal(err)
	}
	_ = os.Chmod(f.driver.KVMDevice, 0o660)
	f.driver.Arch = "amd64"
	if got := f.driver.Capabilities(); got["android-emulator"] != "kvm" || got["node"] != CapabilityNode {
		t.Fatalf("capabilities %v", got)
	}
	if _, err := f.driver.Create(context.Background(), parsedSpec(t)); err != nil {
		t.Fatal(err)
	}
	create := f.linesStarting(t, "create ")[0]
	want := fmt.Sprintf("--device %s --group-add %d ", f.driver.KVMDevice, os.Getgid())
	if !strings.Contains(create, want) {
		t.Fatalf("create lacks %q: %s", want, create)
	}
}

func TestKVMIsOfferedOnlyWhenTheSandboxsUserCanOpenItAndTheImageHasTheEmulator(t *testing.T) {
	f := setup(t)
	var logged bytes.Buffer
	f.driver.Log = log.New(&logged, "", 0)
	f.driver.Arch = "amd64"
	f.driver.KVMDevice = filepath.Join(t.TempDir(), "kvm")
	if err := os.WriteFile(f.driver.KVMDevice, nil, 0o600); err != nil {
		t.Fatal(err)
	}

	// 0600 root: the agent opens it, the image's runner would not.
	for range 2 {
		if got := f.driver.Capabilities()["android-emulator"]; got != "" {
			t.Fatalf("a 0600 device offers %q", got)
		}
	}
	if args := f.driver.kvmArgs(); args != nil {
		t.Fatalf("a sandbox was given an unusable device: %v", args)
	}
	want := "android-emulator not offered: " + f.driver.KVMDevice + " is 0600, which the sandbox's user cannot open (make it group or world read-write)\n"
	if logged.String() != want {
		t.Fatalf("logged %q, want it once: %q", logged.String(), want)
	}

	_ = os.Chmod(f.driver.KVMDevice, 0o666)
	if got := f.driver.Capabilities()["android-emulator"]; got != "kvm" {
		t.Fatalf("a world read-write device offers %q", got)
	}

	// An arm64 host's run image may carry no emulator: the host falls through to the next entry.
	f.driver.Arch = "arm64"
	if got := f.driver.Capabilities()["android-emulator"]; got != "" {
		t.Fatalf("an arm64 host offers %q", got)
	}
	if !strings.HasSuffix(logged.String(), "android-emulator not offered: the arm64 run image carries no Android emulator\n") {
		t.Fatalf("logged %q", logged.String())
	}
	f.driver.Arch = ""
	if got := f.driver.Capabilities()["android-emulator"]; (got == "kvm") != ImageArchesWithEmulator[runtime.GOARCH] {
		t.Fatalf("the host's own architecture %s offers %q", runtime.GOARCH, got)
	}
}

// What would not end is named, and looked for again at the pass's end: it is closed only once it is gone.
func TestWhatASessionLeftIsLookedForAgainAtThePassesEnd(t *testing.T) {
	f := setup(t)
	t.Setenv("FAKE_ADAPTER", artifact(t, true))
	box, err := f.driver.Create(context.Background(), parsedSpec(t))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = f.driver.Remove(context.Background(), box) })
	left := filepath.Join(f.state, "adapter-left")
	if err := os.WriteFile(left, []byte("D 71 /opt/chromium --headless\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	socket := filepath.Join(f.control, box.Key, "agent.sock")
	connection, _ := openSession(t, socket, `{"adapter":"web-playwright","tree":"`+adapterTree+`","pass_id":"run-1"}`)
	connection.Close()
	end := func() string {
		client := http.Client{Transport: &http.Transport{DialContext: func(ctx context.Context, _, _ string) (net.Conn, error) {
			return (&net.Dialer{}).DialContext(ctx, "unix", socket)
		}}}
		response, err := client.Post("http://agent"+uisession.EndPath, "application/json", strings.NewReader(`{"pass_id":"run-1"}`))
		if err != nil {
			t.Fatal(err)
		}
		defer response.Body.Close()
		body, _ := io.ReadAll(response.Body)
		return strings.TrimSpace(string(body))
	}
	if body := end(); !strings.Contains(body, `"closed":false`) || !strings.Contains(body, "71 /opt/chromium --headless") {
		t.Fatal(body)
	}
	stops := f.sandboxScripts(t)
	marks := map[string]bool{}
	for _, line := range stops {
		marks[line[strings.LastIndex(line, " ")+1:]] = true
	}
	launch := f.linesStarting(t, "exec -i -u runner -w ")
	if len(stops) < 2 || len(marks) != 1 {
		t.Fatalf("looked for %v in %d looks", marks, len(stops))
	}
	for mark := range marks {
		if value, ok := strings.CutPrefix(mark, uisession.SessionMark+"="); !ok || value == "" || !strings.Contains(launch[0], " "+value+" ") {
			t.Fatalf("looked for %q, launched %v", mark, launch)
		}
	}
	// One that may be another's is no fault, and the pass is not said to be checked.
	if err := os.WriteFile(left, []byte("unread  72 /opt/hidden\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	if body := end(); !strings.HasPrefix(body, `{"checked":false,"closed":true,`) || !strings.Contains(body, "the environment of 72 /opt/hidden in ") {
		t.Fatal(body)
	}
	if err := os.Remove(left); err != nil {
		t.Fatal(err)
	}
	if body := end(); body != `{"checked":true,"closed":true}` {
		t.Fatal(body)
	}
}

func TestTheDriverFetchesARunsBrowserAdapterIntoTheCacheItsSandboxesMount(t *testing.T) {
	f := setup(t)
	var _ sandbox.AdapterFetcher = f.driver
	t.Setenv("FAKE_ADAPTER", artifact(t, true))
	if f.driver.HasAdapter("web-playwright", adapterTree) {
		t.Fatal("an empty cache holds the adapter")
	}
	if err := f.driver.FetchAdapter(context.Background(), "web-playwright", adapterTree, "ghcr.io/tonypine/symphony-ui-adapter-web-playwright:"+adapterTree); err != nil {
		t.Fatal(err)
	}
	if !f.driver.HasAdapter("web-playwright", adapterTree) {
		t.Fatal("the fetched adapter is not in the cache")
	}
}

func TestABrowserAdapterFetchThatFailsOrIsCutShortLeavesNoAdapterInTheCache(t *testing.T) {
	f := setup(t)
	t.Setenv("FAKE_ADAPTER", "")
	if err := f.driver.FetchAdapter(context.Background(), "web-playwright", adapterTree, ""); err == nil || f.driver.HasAdapter("web-playwright", adapterTree) {
		t.Fatalf("a missing artifact was fetched: %v", err)
	}

	t.Setenv("FAKE_ADAPTER", artifact(t, true))
	t.Setenv("FAKE_CP_SECONDS", "30")
	ctx, cancel := context.WithTimeout(context.Background(), 200*time.Millisecond)
	defer cancel()
	began := time.Now()
	if err := f.driver.FetchAdapter(ctx, "web-playwright", adapterTree, ""); err == nil || f.driver.HasAdapter("web-playwright", adapterTree) {
		t.Fatalf("a fetch past its bound was taken: %v", err)
	}
	if took := time.Since(began); took > 10*time.Second {
		t.Fatalf("the fetch outlived its bound: %s", took)
	}
	if _, err := os.Stat(filepath.Join(f.driver.AdapterRoot, "web-playwright-"+adapterTree)); !os.IsNotExist(err) {
		t.Fatalf("a half-copied adapter is in the cache: %v", err)
	}
}
