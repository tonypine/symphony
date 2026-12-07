package macuser

import (
	"bufio"
	"context"
	"encoding/json"
	"io"
	"log"
	"net"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strings"
	"testing"
	"time"

	"github.com/tonypine/symphony/host_agent/internal/desktop"
	"github.com/tonypine/symphony/host_agent/internal/egress"
	"github.com/tonypine/symphony/host_agent/internal/sandbox"
)

// fakeTool is every system tool the driver runs, told apart by the name it is called by. Each keeps
// its command line in <root>/s/argv; the users are files in <root>/s/users/. launchctl keeps its
// environment in <root>/s/env and, for a desktop job, prints its command line. The tools are in
// <root>/bin: the state folder is found from there, since launchctl gets only the run's variables.
const fakeTool = `#!/bin/sh
state="$(dirname "$(dirname "$0")")/s"
tool=$(basename "$0")
printf '%s %s\n' "$tool" "$*" >> "$state/argv"
mkdir -p "$state/users"
case "$tool" in
id)
  [ -f "$state/users/$2" ] || { echo "id: $2: no such user" >&2; exit 1; }
  case "$1" in -u) cat "$state/users/$2" ;; -g) echo 20 ;; esac
  exit 0 ;;
sysadminctl)
  case "$1" in
  -addUser) echo 501 > "$state/users/$2" ;;
  -deleteUser) rm -f "$state/users/$2" ;;
  esac
  exit 0 ;;
stat) echo admin; exit 0 ;;
pkill) exit 1 ;;
launchctl)
  env | sort > "$state/env"
  case "$*" in *desktop*) echo "desktop job: $*" ;; esac
  exit 0 ;;
esac
exit 0
`

type fixture struct {
	driver *Driver
	state  string
	proxy  *egress.Proxy
}

func newFixture(t *testing.T) *fixture {
	t.Helper()
	// Short folders: a unix socket's path is at most 104 bytes on macOS.
	root, err := os.MkdirTemp("", "mu")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { os.RemoveAll(root) })
	// Seatbelt matches resolved paths, so the profiles hold them: /var is /private/var.
	if root, err = filepath.EvalSymlinks(root); err != nil {
		t.Fatal(err)
	}
	state := filepath.Join(root, "s")
	bin := filepath.Join(root, "bin")
	for _, dir := range []string{state, bin, filepath.Join(root, "Users")} {
		if err := os.MkdirAll(dir, 0o755); err != nil {
			t.Fatal(err)
		}
	}
	// The console user exists: its id is 502.
	_ = os.MkdirAll(filepath.Join(state, "users"), 0o755)
	_ = os.WriteFile(filepath.Join(state, "users", "admin"), []byte("502\n"), 0o644)
	tools := Tools{}
	for name, field := range map[string]*string{
		"sysadminctl": &tools.Sysadminctl, "dscl": &tools.Dscl, "id": &tools.ID, "chown": &tools.Chown,
		"chmod": &tools.Chmod, "stat": &tools.Stat, "pkill": &tools.Pkill, "launchctl": &tools.Launchctl,
		"taskpolicy": &tools.Taskpolicy, "sandbox-exec": &tools.SandboxExec,
	} {
		path := filepath.Join(bin, name)
		if err := os.WriteFile(path, []byte(fakeTool), 0o755); err != nil {
			t.Fatal(err)
		}
		*field = path
	}
	proxy := egress.New(log.New(io.Discard, "", 0))
	t.Cleanup(proxy.Close)
	driver := &Driver{
		Proxy:       proxy,
		Desktop:     &desktop.Jobs{Lock: &desktop.Lock{Path: filepath.Join(root, "desktop.lock"), Holder: "agent"}},
		Tools:       tools,
		AsUser:      []string{"/opt/symphony/symphony-agent", "as-user"},
		HomeRoot:    filepath.Join(root, "Users"),
		ControlRoot: filepath.Join(root, "run"),
		StateRoot:   filepath.Join(root, "db"),
		RunnerRoot:  "/opt/symphony/runner",
		MiseShared:  "/usr/local/share/mise",
		Log:         log.New(io.Discard, "", 0),
	}
	t.Cleanup(driver.Close)
	return &fixture{driver: driver, state: state, proxy: proxy}
}

func (f *fixture) argv(t *testing.T) []string {
	t.Helper()
	data, _ := os.ReadFile(filepath.Join(f.state, "argv"))
	return strings.Split(strings.TrimSpace(string(data)), "\n")
}

func (f *fixture) resetArgv() { _ = os.Remove(filepath.Join(f.state, "argv")) }

const ticket = "formbricks-SY-1"
const user = "symphony-run-formbricks-SY-1"

func spec(t *testing.T) sandbox.Spec {
	t.Helper()
	parsed, err := sandbox.ParseSpec([]byte(`{"run_id":"run-1","ticket":{"repo_key":"formbricks","issue_id":"SY-1"},
		"image":"macos","limits":{"cpus":2,"memory_mb":4096},"api_url":"https://symphony.tail.ts.net:8443/api",
		"credentials":["CLAUDE_CODE_OAUTH_TOKEN"],"manifest":{"toolchain":{"runtimes":{"node":"22"}}}}`))
	if err != nil {
		t.Fatal(err)
	}
	return parsed
}

func contains(lines []string, line string) bool {
	for _, got := range lines {
		if got == line {
			return true
		}
	}
	return false
}

func count(lines []string, prefix string) int {
	n := 0
	for _, line := range lines {
		if strings.HasPrefix(line, prefix) {
			n++
		}
	}
	return n
}

func TestCreateMakesAHiddenUserWithoutAdminWhoseHomeIsTheWorkspace(t *testing.T) {
	f := newFixture(t)
	box, err := f.driver.Create(context.Background(), spec(t))
	if err != nil || box.Ticket != ticket {
		t.Fatalf("%+v %v", box, err)
	}
	home := filepath.Join(f.driver.HomeRoot, user)
	argv := f.argv(t)
	for _, want := range []string{
		"id -u " + user,
		"sysadminctl -addUser " + user + " -fullName Symphony run " + ticket + " -shell /usr/bin/false -home " + home,
		"dscl . -create /Users/" + user + " IsHidden 1",
		"dscl . -delete /Users/" + user + " AuthenticationAuthority",
		"dscl . -create /Users/" + user + " Password *",
		"chown -h 501:20 " + home,
		"chmod +a user:admin allow " + homeRights + " " + home,
		"chmod +a user:" + user + " allow " + homeRights + " " + home,
		"chown -h 501:20 " + filepath.Join(f.driver.ControlRoot, ticket),
		"chown -h 501:20 " + filepath.Join(f.driver.ControlRoot, ticket, "desktop.sock"),
	} {
		if !contains(argv, want) {
			t.Fatalf("no %q in\n%s", want, strings.Join(argv, "\n"))
		}
	}
	for _, line := range argv {
		if strings.Contains(line, "-admin") || strings.Contains(line, "-password") {
			t.Fatalf("an admin or a password: %q", line)
		}
	}
	if info, err := os.Stat(home); err != nil || info.Mode().Perm() != 0o700 || !info.IsDir() {
		t.Fatalf("home %v %v", info, err)
	}
	// Only the user (and root) reaches the sockets: the control folder is the user's, 0700.
	if info, err := os.Stat(filepath.Join(f.driver.ControlRoot, ticket)); err != nil || info.Mode().Perm() != 0o700 {
		t.Fatalf("control folder %v %v", info, err)
	}
	if _, err := os.Stat(filepath.Join(f.driver.ControlRoot, ticket, "desktop.sock")); err != nil {
		t.Fatal(err)
	}

	// Its own egress listener on the loopback, with the spec's allowlist.
	port, err := os.ReadFile(filepath.Join(f.driver.StateRoot, ticket, "proxy-port"))
	if err != nil {
		t.Fatal(err)
	}
	address := "127.0.0.1:" + strings.TrimSpace(string(port))
	if !f.proxy.ListenerAllows(address, "symphony.tail.ts.net:8443") || !f.proxy.ListenerAllows(address, "registry.npmjs.org:443") ||
		f.proxy.ListenerAllows(address, "example.com:443") {
		t.Fatal("the listener's allowlist is not the spec's")
	}
	// sandbox-exec runs as the user: the profile, root's, is beside the control folders, where any
	// user can reach it; the state folder stays root's alone.
	for _, dir := range []string{f.driver.StateRoot, filepath.Join(f.driver.StateRoot, ticket)} {
		if info, err := os.Stat(dir); err != nil || info.Mode().Perm() != 0o700 {
			t.Fatalf("%s: %v %v", dir, info.Mode(), err)
		}
	}
	if info, err := os.Stat(filepath.Join(f.driver.ControlRoot, ticket+".sb")); err != nil || info.Mode().Perm() != 0o644 {
		t.Fatalf("profile mode %v %v", info, err)
	}
	if info, err := os.Stat(filepath.Join(f.driver.StateRoot, ticket, "proxy-port")); err != nil || info.Mode().Perm() != 0o600 {
		t.Fatalf("port mode %v %v", info.Mode(), err)
	}
	profile, err := os.ReadFile(filepath.Join(f.driver.ControlRoot, ticket+".sb"))
	if err != nil || !strings.Contains(string(profile), `(remote tcp "localhost:`+strings.TrimSpace(string(port))+`")`) {
		t.Fatalf("profile %s %v", profile, err)
	}
	// The toolchains: Xcode's license acceptance and the frameworks Apple installs apart
	// (MobileDevice) are read, and the user's own temporary folders (xcrun's cache) are written; the
	// other users' there are theirs alone (0700).
	folders := `(subpath "` + resolve("/var/folders") + `")`
	if !strings.Contains(string(profile), `(subpath "/Library/Preferences/com.apple.dt.Xcode.plist")`) ||
		!strings.Contains(string(profile), `(subpath "/Library/Apple")`) ||
		!strings.Contains(string(profile), `(subpath "/dev") `+folders) {
		t.Fatalf("profile %s", profile)
	}

	// Again (the agent's restart): the user and home are kept, the proxy listens on the same port.
	f.resetArgv()
	f.driver.Close()
	if _, err := f.driver.Create(context.Background(), spec(t)); err != nil {
		t.Fatal(err)
	}
	if count(f.argv(t), "sysadminctl") != 0 || count(f.argv(t), "chmod") != 0 {
		t.Fatalf("made again: %v", f.argv(t))
	}
	again, _ := os.ReadFile(filepath.Join(f.driver.StateRoot, ticket, "proxy-port"))
	if string(again) != string(port) || !f.proxy.ListenerAllows(address, "api.anthropic.com:443") {
		t.Fatalf("port %s then %s", port, again)
	}
}

func TestTheProfileRendersTheHomeAndDeniesEverythingElse(t *testing.T) {
	text, err := Render(Profile{
		Home: "/Users/symphony-run-x", ControlDir: "/private/var/run/symphony/x", DesktopSocket: "/private/var/run/symphony/x/desktop.sock",
		ProxyPort: 41001, Reads: []string{"/usr", "/opt/symphony/runner"},
	})
	if err != nil {
		t.Fatal(err)
	}
	for _, want := range []string{
		`(deny file-read* file-write* (subpath "/"))`,
		`(subpath "/Users/symphony-run-x")`,
		`(subpath "/opt/symphony/runner")`,
		`(deny network*)`,
		`(allow network-outbound (remote tcp "localhost:41001"))`,
		`(allow network-bind network-inbound (local unix-socket (subpath "/private/var/run/symphony/x")))`,
		`(allow network-outbound (remote unix-socket (path-literal "/private/var/run/symphony/x/desktop.sock")))`,
	} {
		if !strings.Contains(text, want) {
			t.Fatalf("no %s in\n%s", want, text)
		}
	}
	for _, refused := range []string{`(subpath "/Users")`, `"/Users/admin`, `localhost:*`} {
		if strings.Contains(text, refused) {
			t.Fatalf("%s in\n%s", refused, text)
		}
	}
	if _, err := Render(Profile{Home: `/Users/a"b`, ProxyPort: 1}); err == nil {
		t.Fatal("a quote in a path was rendered")
	}
}

// On a Mac the profile is checked by Seatbelt itself: a file in the home reads, one beside it does
// not, and only the proxy's port is reachable.
func TestSeatbeltLetsTheHomeBeReadAndNothingBesideIt(t *testing.T) {
	if runtime.GOOS != "darwin" {
		t.Skip("Seatbelt is macOS's")
	}
	if err := exec.Command("/usr/bin/sandbox-exec", "-p", "(version 1)(allow default)", "/usr/bin/true").Run(); err != nil {
		t.Skip("sandbox-exec cannot run here: ", err)
	}
	root, _ := filepath.EvalSymlinks(t.TempDir())
	home, beside := filepath.Join(root, "home"), filepath.Join(root, "beside")
	_ = os.MkdirAll(home, 0o700)
	_ = os.MkdirAll(beside, 0o700)
	_ = os.WriteFile(filepath.Join(home, "mine"), []byte("mine\n"), 0o600)
	_ = os.WriteFile(filepath.Join(beside, "sentinel"), []byte("not yours\n"), 0o600)
	text, err := Render(Profile{Home: home, ProxyPort: 41001, Reads: systemReads("/nowhere", "/nowhere")})
	if err != nil {
		t.Fatal(err)
	}
	profile := filepath.Join(root, "profile.sb")
	_ = os.WriteFile(profile, []byte(text), 0o644)
	run := func(argv ...string) (string, error) {
		output, err := exec.Command("/usr/bin/sandbox-exec", append([]string{"-f", profile}, argv...)...).CombinedOutput()
		return string(output), err
	}
	if output, err := run("/bin/cat", filepath.Join(home, "mine")); err != nil || output != "mine\n" {
		t.Fatalf("the home's file: %q %v", output, err)
	}
	if output, err := run("/bin/cat", filepath.Join(beside, "sentinel")); err == nil || strings.Contains(output, "not yours") {
		t.Fatalf("the file beside the home was read: %q", output)
	}
	if output, err := run("/bin/sh", "-c", "echo x > "+filepath.Join(beside, "written")); err == nil {
		t.Fatalf("a file beside the home was written: %q", output)
	}
	if output, err := run("/usr/bin/nc", "-z", "-w", "2", "127.0.0.1", "22"); err == nil {
		t.Fatalf("the loopback's port 22 was reached: %q", output)
	}
}

func TestStartRunnerStartsItAsTheUserUnderTheProfileWithOnlyTheRunsVariables(t *testing.T) {
	f := newFixture(t)
	t.Setenv("AGENT_ONLY_SECRET", "host-value")
	box, err := f.driver.Create(context.Background(), spec(t))
	if err != nil {
		t.Fatal(err)
	}
	f.resetArgv()
	start := sandbox.RunStart{Spec: []byte(`{"run_id":"run-1"}`), Env: map[string]string{"SYMPHONY_RUN_TOKEN": "rt-value", "CLAUDE_CODE_OAUTH_TOKEN": "oauth-value"}}
	if err := f.driver.StartRunner(context.Background(), box, start); err != nil {
		t.Fatal(err)
	}
	env := waitFor(t, filepath.Join(f.state, "env"))
	home := filepath.Join(f.driver.HomeRoot, user)
	argv := f.argv(t)
	launch := argv[len(argv)-1]
	matches, _ := filepath.Glob(filepath.Join(home, ".symphony-spec-*.json"))
	if len(matches) != 1 {
		t.Fatalf("spec files %v", matches)
	}
	want := "launchctl asuser 501 /opt/symphony/symphony-agent as-user 501 20 -- " + f.driver.Tools.Taskpolicy + " -c utility " +
		f.driver.Tools.SandboxExec + " -f " + filepath.Join(f.driver.ControlRoot, ticket+".sb") +
		" /opt/symphony/runner/bin/symphony_runner start --spec " + matches[0] + " --control " + filepath.Join(f.driver.ControlRoot, ticket, "control.sock")
	if launch != want {
		t.Fatalf("launch\n%s\nwant\n%s", launch, want)
	}
	if !contains(argv, "chown -h 501:20 "+matches[0]) {
		t.Fatalf("the spec is not the user's: %v", argv)
	}
	if info, _ := os.Stat(matches[0]); info.Mode().Perm() != 0o600 {
		t.Fatalf("spec mode %v", info.Mode())
	}
	for _, line := range argv {
		if strings.Contains(line, "rt-value") || strings.Contains(line, "oauth-value") {
			t.Fatalf("a value on a command line: %q", line)
		}
	}
	for _, want := range []string{"SYMPHONY_RUN_TOKEN=rt-value", "CLAUDE_CODE_OAUTH_TOKEN=oauth-value", "HOME=" + home, "USER=" + user, "TMPDIR=" + home + "/.tmp"} {
		if !strings.Contains(env, want+"\n") {
			t.Fatalf("no %s in\n%s", want, env)
		}
	}
	if !strings.Contains(env, "HTTPS_PROXY=http://127.0.0.1:") || strings.Contains(env, "AGENT_ONLY_SECRET") {
		t.Fatalf("env\n%s", env)
	}
	if err := f.driver.StartRunner(context.Background(), box, sandbox.RunStart{Env: map[string]string{"A=B": "x"}}); err == nil {
		t.Fatal("a bad variable name was passed")
	}
}

func waitFor(t *testing.T, path string) string {
	t.Helper()
	for deadline := time.Now().Add(5 * time.Second); time.Now().Before(deadline); time.Sleep(10 * time.Millisecond) {
		if data, err := os.ReadFile(path); err == nil && len(data) > 0 {
			return string(data)
		}
	}
	t.Fatalf("no %s", path)
	return ""
}

// listen stands for the runner: it listens on the control socket and hands over each line.
func listen(t *testing.T, f *fixture) chan string {
	t.Helper()
	listener, err := net.Listen("unix", filepath.Join(f.driver.ControlRoot, ticket, "control.sock"))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { listener.Close() })
	lines := make(chan string, 4)
	go func() {
		for {
			connection, err := listener.Accept()
			if err != nil {
				return
			}
			line, _ := bufio.NewReader(connection).ReadString('\n')
			connection.Close()
			if line != "" {
				lines <- line
			}
		}
	}()
	return lines
}

func TestDeliverStopAndHealthGoThroughTheControlSocket(t *testing.T) {
	f := newFixture(t)
	box := sandbox.Sandbox{Ticket: ticket}
	if state, err := f.driver.Health(context.Background(), box); err != nil || state != sandbox.StateMissing {
		t.Fatalf("before: %s %v", state, err)
	}
	if _, err := f.driver.Create(context.Background(), spec(t)); err != nil {
		t.Fatal(err)
	}
	if state, _ := f.driver.Health(context.Background(), box); state != sandbox.StateIdle {
		t.Fatalf("no runner: %s", state)
	}
	if err := f.driver.Stop(context.Background(), box); err != nil {
		t.Fatalf("stop without a runner: %v", err)
	}
	listen(t, f)
	if state, _ := f.driver.Health(context.Background(), box); state != sandbox.StateRunning {
		t.Fatalf("runner: %s", state)
	}
}

func TestDeliverAndStopWriteTheRunnersLines(t *testing.T) {
	f := newFixture(t)
	box, err := f.driver.Create(context.Background(), spec(t))
	if err != nil {
		t.Fatal(err)
	}
	lines := listen(t, f)
	if err := f.driver.Deliver(context.Background(), box, sandbox.ControlMessage{Type: sandbox.ControlAnswer, QuestionID: "q-1", Answer: json.RawMessage(`{"text":"yes"}`)}); err != nil {
		t.Fatal(err)
	}
	if line := <-lines; line != `{"type":"answer","question_id":"q-1","answer":{"text":"yes"}}`+"\n" {
		t.Fatalf("answer %q", line)
	}
	f.resetArgv()
	if err := f.driver.Stop(context.Background(), box); err != nil {
		t.Fatal(err)
	}
	if line := <-lines; line != `{"type":"stop"}`+"\n" {
		t.Fatalf("stop %q", line)
	}
	// Stop keeps the sandbox: no tool ran, the home is there.
	if argv := f.argv(t); len(argv) != 1 || argv[0] != "" {
		t.Fatalf("stop ran %v", argv)
	}
	if _, err := os.Stat(filepath.Join(f.driver.HomeRoot, user)); err != nil {
		t.Fatal(err)
	}
}

func TestRemoveCancelsTheRunnerAndDeletesTheUserAndItsHome(t *testing.T) {
	f := newFixture(t)
	box, err := f.driver.Create(context.Background(), spec(t))
	if err != nil {
		t.Fatal(err)
	}
	port, _ := os.ReadFile(filepath.Join(f.driver.StateRoot, ticket, "proxy-port"))
	address := "127.0.0.1:" + strings.TrimSpace(string(port))
	lines := listen(t, f)
	// A desktop job's profile goes with it; other tickets' profiles, whose names start alike, stay.
	desktopProfile := filepath.Join(f.driver.ControlRoot, ticket+"@desktop-admin.sb")
	others := []string{filepath.Join(f.driver.ControlRoot, ticket+"0.sb"), filepath.Join(f.driver.ControlRoot, ticket+".x.sb"), filepath.Join(f.driver.ControlRoot, ticket+".x@desktop-admin.sb")}
	for _, path := range append([]string{desktopProfile}, others...) {
		if err := os.WriteFile(path, []byte("(version 1)"), 0o644); err != nil {
			t.Fatal(err)
		}
	}
	f.resetArgv()
	if err := f.driver.Remove(context.Background(), box); err != nil {
		t.Fatal(err)
	}
	for _, path := range others {
		if _, err := os.Stat(path); err != nil {
			t.Fatalf("another ticket's profile went: %v", err)
		}
	}
	if line := <-lines; line != `{"type":"cancel"}`+"\n" {
		t.Fatalf("cancel %q", line)
	}
	argv := f.argv(t)
	for _, want := range []string{"pkill -KILL -U 501", "sysadminctl -deleteUser " + user} {
		if !contains(argv, want) {
			t.Fatalf("no %q in %v", want, argv)
		}
	}
	for _, gone := range []string{filepath.Join(f.driver.HomeRoot, user), filepath.Join(f.driver.ControlRoot, ticket), filepath.Join(f.driver.StateRoot, ticket), filepath.Join(f.driver.ControlRoot, ticket+".sb"), desktopProfile} {
		if _, err := os.Lstat(gone); !os.IsNotExist(err) {
			t.Fatalf("%s is still there", gone)
		}
	}
	if f.proxy.ListenerAllows(address, "api.anthropic.com:443") {
		t.Fatal("the egress listener is kept")
	}
	// Removed again: nothing to delete.
	f.resetArgv()
	if err := f.driver.Remove(context.Background(), box); err != nil {
		t.Fatal(err)
	}
	if count(f.argv(t), "sysadminctl") != 0 {
		t.Fatalf("deleted again: %v", f.argv(t))
	}
}

func TestOnlyASandboxUserIsEverDeleted(t *testing.T) {
	f := newFixture(t)
	for _, name := range []string{"admin", "root", "symphony-runner", "symphony-run-", "symphony-run-../admin"} {
		if err := f.driver.deleteUser(context.Background(), name); err == nil {
			t.Fatalf("%s was deleted", name)
		}
	}
	if argv := f.argv(t); len(argv) != 1 || argv[0] != "" {
		t.Fatalf("ran %v", argv)
	}
	if err := f.driver.Remove(context.Background(), sandbox.Sandbox{Ticket: "../admin"}); err == nil {
		t.Fatal("an unsafe ticket was removed")
	}
}

func TestTheRunnerAsksForADesktopJobOnTheSocketBesideItsControlSocket(t *testing.T) {
	f := newFixture(t)
	if _, err := f.driver.Create(context.Background(), spec(t)); err != nil {
		t.Fatal(err)
	}
	socket := filepath.Join(f.driver.ControlRoot, ticket, "desktop.sock")
	client := &http.Client{Transport: &http.Transport{DialContext: func(ctx context.Context, _, _ string) (net.Conn, error) {
		var dialer net.Dialer
		return dialer.DialContext(ctx, "unix", socket)
	}}}
	home := filepath.Join(f.driver.HomeRoot, user)
	_ = os.Mkdir(filepath.Join(home, "repo"), 0o700)
	post := func(body string) (int, desktop.Result) {
		response, err := client.Post("http://desktop/run/desktop", "application/json", strings.NewReader(body))
		if err != nil {
			t.Fatal(err)
		}
		defer response.Body.Close()
		var result desktop.Result
		_ = json.NewDecoder(response.Body).Decode(&result)
		return response.StatusCode, result
	}
	status, result := post(`{"argv":["xcodebuild","test"],"cwd":"` + home + `/repo","timeout":60}`)
	want := "desktop job: asuser 502 /opt/symphony/symphony-agent as-user 502 20 -- " + f.driver.Tools.SandboxExec + " -f " +
		filepath.Join(f.driver.ControlRoot, ticket+"@desktop-admin.sb") + " xcodebuild test\n"
	if status != http.StatusOK || result.Output != want || result.Status != 0 {
		t.Fatalf("%d %+v\nwant %q", status, result, want)
	}
	profile, err := os.ReadFile(filepath.Join(f.driver.ControlRoot, ticket+"@desktop-admin.sb"))
	if err != nil || !strings.Contains(string(profile), `(subpath "`+filepath.Join(f.driver.HomeRoot, "admin", "Library", "Developer")+`")`) {
		t.Fatalf("desktop profile %v\n%s", err, profile)
	}
	env, _ := os.ReadFile(filepath.Join(f.state, "env"))
	if !strings.Contains(string(env), "HOME="+filepath.Join(f.driver.HomeRoot, "admin")+"\n") || !strings.Contains(string(env), "USER=admin\n") {
		t.Fatalf("env %s", env)
	}
	for _, cwd := range []string{"/Users/admin", home + "/../admin", f.driver.HomeRoot} {
		if status, _ := post(`{"argv":["ls"],"cwd":"` + cwd + `","timeout":60}`); status != http.StatusUnprocessableEntity {
			t.Fatalf("cwd %s: %d", cwd, status)
		}
	}
}

func TestAsUserReadsItsArguments(t *testing.T) {
	uid, gid, argv, err := parseAsUser([]string{"501", "20", "--", "/usr/bin/true", "x"})
	if err != nil || uid != 501 || gid != 20 || strings.Join(argv, " ") != "/usr/bin/true x" {
		t.Fatalf("%d %d %v %v", uid, gid, argv, err)
	}
	for _, bad := range [][]string{{"501", "20", "/usr/bin/true"}, {"0", "20", "--", "/usr/bin/true"}, {"x", "20", "--", "/bin/sh"}, {"501", "20", "--"}, {"501", "20", "--", "true"}} {
		if _, _, _, err := parseAsUser(bad); err == nil {
			t.Fatalf("%v read", bad)
		}
	}
}

// The selected Xcode, whatever its bundle's name, is read whole: its tools load frameworks from
// beside its Developer folder.
func TestTheSelectedXcodeIsTheBundleTheXcodeSelectLinkIsIn(t *testing.T) {
	root, _ := filepath.EvalSymlinks(t.TempDir())
	developer := filepath.Join(root, "Applications", "Xcode_27.app", "Contents", "Developer")
	if err := os.MkdirAll(developer, 0o755); err != nil {
		t.Fatal(err)
	}
	link := filepath.Join(root, "xcode_select_link")
	if err := os.Symlink(developer, link); err != nil {
		t.Fatal(err)
	}
	if got, want := selectedXcode(link), filepath.Join(root, "Applications", "Xcode_27.app"); got != want {
		t.Fatalf("%q, want %q", got, want)
	}
	// The command line tools alone, or no selection: no bundle.
	tools := filepath.Join(root, "CommandLineTools")
	_ = os.Mkdir(tools, 0o755)
	_ = os.Remove(link)
	_ = os.Symlink(tools, link)
	if got := selectedXcode(link); got != "" {
		t.Fatalf("command line tools: %q", got)
	}
	if got := selectedXcode(filepath.Join(root, "none")); got != "" {
		t.Fatalf("none: %q", got)
	}
}
