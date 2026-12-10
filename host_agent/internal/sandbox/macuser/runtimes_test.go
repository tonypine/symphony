//go:build !windows

package macuser

import (
	"context"
	"errors"
	"net"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strings"
	"testing"

	"github.com/tonypine/symphony/host_agent/internal/sandbox"
	"github.com/tonypine/symphony/host_agent/internal/uisession"
)

// fills are the fake launchctl's runtime fills and registry lookups, one command line each.
func (f *fixture) fills(t *testing.T) []string {
	t.Helper()
	data, err := os.ReadFile(filepath.Join(f.state, "fills"))
	if errors.Is(err, os.ErrNotExist) {
		return nil
	}
	if err != nil {
		t.Fatal(err)
	}
	return strings.Split(strings.TrimSpace(string(data)), "\n")
}

// withFillAccount has the fill account exist already, as uid 601.
func (f *fixture) withFillAccount(t *testing.T) {
	t.Helper()
	if err := os.WriteFile(filepath.Join(f.state, "users", RuntimeFillUser), []byte("601\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(f.state, "users", RuntimeFillUser+".gid"), []byte("601\n"), 0o644); err != nil {
		t.Fatal(err)
	}
}

func indexOf(lines []string, prefix string) int {
	for i, line := range lines {
		if strings.HasPrefix(line, prefix) {
			return i
		}
	}
	return -1
}

func TestCreateFillsTheManifestsRuntimesAsTheFillAccountBeforeTheUserIsMade(t *testing.T) {
	f := newFixture(t)
	if _, err := f.driver.Create(context.Background(), spec(t)); err != nil {
		t.Fatal(err)
	}
	argv := f.argv(t)
	store := filepath.Join(f.driver.RuntimeRoot, "store")
	fills := f.fills(t)
	if len(fills) != 1 {
		t.Fatalf("fills %v", fills)
	}
	// The fill account is made once, like a sandbox's user: hidden, no shell, no password, a group
	// of its own.
	for _, want := range []string{
		"sysadminctl -addUser " + RuntimeFillUser + " -fullName Symphony runtime fills -shell /usr/bin/false -home /var/empty",
		"dscl . -create /Users/" + RuntimeFillUser + " IsHidden 1",
		"dscl . -create /Users/" + RuntimeFillUser + " Password *",
		"dscl . -create /Groups/" + RuntimeFillUser + " PrimaryGroupID 501",
	} {
		if !contains(argv, want) {
			t.Errorf("no %q in %v", want, argv)
		}
	}
	fill := fills[0]
	prefix := "asuser 501 /opt/symphony/symphony-agent as-user 501 501 -- " + f.driver.Tools.SandboxExec + " -f " + store + "/fill-"
	if !strings.HasPrefix(fill, prefix) || !strings.Contains(fill, ".sb "+f.driver.Tools.Mise+" install --shared "+store+"/fill-") ||
		!strings.HasSuffix(fill, "/installs node@22") {
		t.Fatalf("the fill does not run the host's mise as the fill account under its profile: %s", fill)
	}
	launch := indexOf(argv, "launchctl asuser 501 /opt/symphony/symphony-agent as-user 501 501 -- "+f.driver.Tools.SandboxExec)
	if launch < 0 || launch > indexOf(argv, "sysadminctl -addUser "+user) {
		t.Errorf("the fill ran after the sandbox's user was made: %v", argv)
	}
	// Its folder is root's and read-only once mise ends, and nothing the fill account started is left.
	for _, want := range []string{"chown -R 501:501 " + store + "/fill-", "pkill -KILL -U 501", "chown -R 0:0 " + store + "/fill-", "chmod -R u+rwX,go+rX,go-w " + store + "/fill-"} {
		if indexOf(argv, want) < 0 {
			t.Errorf("no %q in %v", want, argv)
		}
	}
	if indexOf(argv, "pkill -KILL -U 501") > indexOf(argv, "chown -R 0:0 ") {
		t.Errorf("the fill's folder was made root's while the fill account could still run: %v", argv)
	}

	env := waitFor(t, filepath.Join(f.state, "fill-env"))
	for _, want := range []string{
		"MISE_DISABLE_BACKENDS=npm,cargo,go,pipx,gem,asdf,vfox,spm,dotnet,conda,packslip",
		"MISE_SHARED_INSTALL_DIRS=" + store + "/fill-", "/installs:" + filepath.Join(f.driver.MiseShared, "installs") + "\n",
		"HOME=" + store + "/fill-", "MISE_DATA_DIR=" + store + "/fill-", "MISE_CACHE_DIR=" + store + "/fill-",
	} {
		if !strings.Contains(env, want) {
			t.Errorf("the fill's environment lacks %q: %s", want, env)
		}
	}
	for _, leak := range []string{"PROXY", "proxy", "CLAUDE", "TOKEN", "SECRET"} {
		if strings.Contains(env, leak) {
			t.Errorf("the fill sees %q: %s", leak, env)
		}
	}
}

func TestAFilledRuntimeIsClonedIntoMisesSharedInstallsAndStaysWhereItWasInstalled(t *testing.T) {
	f := newFixture(t)
	f.withFillAccount(t)
	ctx := context.Background()
	if _, err := f.driver.Create(ctx, spec(t)); err != nil {
		t.Fatal(err)
	}
	installs := filepath.Join(f.driver.MiseShared, "installs", "node")
	if info, err := os.Lstat(filepath.Join(installs, "22.0")); err != nil || !info.IsDir() {
		t.Fatalf("node 22 is not a folder of mise's shared installs: %v %v", info, err)
	}
	kept, _ := filepath.Glob(filepath.Join(f.driver.RuntimeRoot, "store", "fill-*", "installs", "node", "22.0"))
	if len(kept) != 1 {
		t.Fatalf("the fill's folder is gone: %v", kept)
	}
	if link, err := os.Readlink(filepath.Join(installs, "22")); err != nil || link != "./22.0" {
		t.Errorf("node's 22 link %q %v", link, err)
	}
	if _, err := os.Stat(filepath.Join(f.driver.MiseShared, "versions", "node", "remote_versions-fake.msgpack.z")); err != nil {
		t.Errorf("node's version list is not in the cache: %v", err)
	}
	config, err := os.ReadFile(filepath.Join(f.driver.MiseSystemConfig, "config.toml"))
	if err != nil || !strings.Contains(string(config), "[settings]\nprefer_offline = true\n") {
		t.Errorf("mise's system config %q %v", config, err)
	}
	if !strings.Contains(waitFor(t, filepath.Join(f.state, "argv")), "pkill -KILL -U 601") {
		t.Error("the fill account's processes were not ended")
	}
	// Every sandbox reads the fills' folders the shared installs link into.
	profile, err := os.ReadFile(f.driver.profile(ticket, ""))
	if err != nil || !strings.Contains(string(profile), `(subpath "`+filepath.Join(f.driver.RuntimeRoot, "store")+`")`) {
		t.Errorf("the sandbox's profile does not read the runtime store: %v", err)
	}

	// A runtime in the cache costs no fill.
	if _, err := f.driver.Create(ctx, spec(t)); err != nil {
		t.Fatal(err)
	}
	if fills := f.fills(t); len(fills) != 1 {
		t.Fatalf("a cached runtime was filled again: %v", fills)
	}
}

func TestAFailedFillFailsTheCreateBeforeTheUserIsMadeAndKeepsNothing(t *testing.T) {
	f := newFixture(t)
	f.withFillAccount(t)
	failing := filepath.Join(f.state, "fill-fails")
	_ = os.WriteFile(failing, []byte("mise ERROR Failed to install core:node@22: no such version\n"), 0o644)
	_, err := f.driver.Create(context.Background(), spec(t))
	var refusal *sandbox.RuntimeError
	if !errors.As(err, &refusal) || refusal.Reason != "could not install node 22 for runs: mise ERROR Failed to install core:node@22: no such version" {
		t.Fatalf("err %v", err)
	}
	argv := f.argv(t)
	if contains(argv, "sysadminctl -addUser "+user+" -fullName Symphony run "+ticket+" -shell /usr/bin/false -home "+filepath.Join(f.driver.HomeRoot, user)) {
		t.Fatal("a sandbox was made without its runtimes")
	}
	if indexOf(argv, "pkill -KILL -U 601") < 0 {
		t.Errorf("a failed fill's processes were left: %v", argv)
	}
	for _, folder := range []string{filepath.Join(f.driver.MiseShared, "installs"), filepath.Join(f.driver.RuntimeRoot, "store"), filepath.Join(f.driver.RuntimeRoot, "filled")} {
		if entries, _ := os.ReadDir(folder); len(entries) != 0 {
			t.Errorf("%s holds %v after a failed fill", folder, entries)
		}
	}

	_ = os.Remove(failing)
	if _, err := f.driver.Create(context.Background(), spec(t)); err != nil {
		t.Fatal(err)
	}
	if fills := f.fills(t); len(fills) != 2 {
		t.Fatalf("fills %v", fills)
	}
}

func TestARegistryNameIsLookedUpWithNoNetworkAndCodeBackendsAreRefused(t *testing.T) {
	f := newFixture(t)
	f.withFillAccount(t)
	ctx := context.Background()
	if err := f.driver.fillRuntimes(ctx, map[string]string{"pnpm": "11.7.0"}); err != nil {
		t.Fatal(err)
	}
	fills := f.fills(t)
	if len(fills) != 2 || !strings.HasSuffix(fills[0], f.driver.Tools.Mise+" registry --json pnpm") || !strings.HasSuffix(fills[1], " pnpm@11.7.0") {
		t.Fatalf("fills %v", fills)
	}
	if entries, _ := filepath.Glob(filepath.Join(f.driver.RuntimeRoot, "store", "registry-*")); len(entries) != 0 {
		t.Errorf("a lookup's folder is left: %v", entries)
	}
	for _, name := range []string{"prettier", "npm:prettier", "http:tool", "not-in-registry"} {
		err := f.driver.fillRuntimes(ctx, map[string]string{name: "1"})
		var refusal *sandbox.RuntimeError
		if !errors.As(err, &refusal) || refusal.Reason != "runtime "+name+" uses a mise backend runs cannot install yet; only core runtimes are cached" {
			t.Errorf("%s: %v", name, err)
		}
	}
	for _, runtime := range [][2]string{{"node[postinstall=id]", "24"}, {"node", "$(x)"}, {"aqua:../x", "1"}} {
		err := f.driver.fillRuntimes(ctx, map[string]string{runtime[0]: runtime[1]})
		if err == nil || !strings.Contains(err.Error(), "is not a name runs can install") {
			t.Errorf("%v: %v", runtime, err)
		}
	}
	for _, fill := range f.fills(t)[2:] {
		if strings.Contains(fill, " install ") {
			t.Fatalf("a refused runtime was filled: %s", fill)
		}
	}
}

func TestARunAsksForARuntimeOnTheDesktopSocket(t *testing.T) {
	f := newFixture(t)
	f.withFillAccount(t)
	if _, err := f.driver.Create(context.Background(), spec(t)); err != nil {
		t.Fatal(err)
	}
	response, err := desktopClient(f).Post("http://agent"+uisession.RuntimePath, "application/json", strings.NewReader(`{"tool":"python","version":"3.12"}`))
	if err != nil {
		t.Fatal(err)
	}
	response.Body.Close()
	if response.StatusCode != http.StatusOK {
		t.Fatalf("status %d", response.StatusCode)
	}
	if _, err := os.Lstat(filepath.Join(f.driver.MiseShared, "installs", "python", "3.12.0")); err != nil {
		t.Fatalf("python 3.12 is not in the cache: %v", err)
	}
	response, err = desktopClient(f).Post("http://agent"+uisession.RuntimePath, "application/json", strings.NewReader(`{"tool":"npm:prettier","version":"3"}`))
	if err != nil {
		t.Fatal(err)
	}
	response.Body.Close()
	if response.StatusCode != http.StatusBadGateway {
		t.Fatalf("a code backend's runtime: status %d", response.StatusCode)
	}
}

func TestAHostWithoutMiseFillsNothing(t *testing.T) {
	f := newFixture(t)
	f.withFillAccount(t)
	f.driver.Tools.Mise = filepath.Join(f.state, "no-mise")
	err := f.driver.fillRuntimes(context.Background(), map[string]string{"node": "22"})
	if err == nil || !strings.Contains(err.Error(), "the host's mise") {
		t.Fatalf("err %v", err)
	}
}

func TestARunWithoutRuntimesFillsNothing(t *testing.T) {
	f := newFixture(t)
	if err := f.driver.fillRuntimes(context.Background(), nil); err != nil {
		t.Fatal(err)
	}
	if _, err := os.Stat(f.driver.RuntimeRoot); err == nil || len(f.fills(t)) != 0 {
		t.Fatalf("a run without runtimes touched the cache: %v", f.fills(t))
	}
}

func TestRenderFillRefusesAPathThatIsNotOne(t *testing.T) {
	for _, profile := range []FillProfile{
		{Fresh: "", Mise: "/opt/homebrew/bin/mise"},
		{Fresh: "/x", Mise: "mise"},
		{Fresh: `/x"`, Mise: "/opt/homebrew/bin/mise"},
		{Fresh: "/x", Mise: "/opt/homebrew/bin/mise", Reads: []string{"/a\n(allow default)"}},
	} {
		if _, err := RenderFill(profile); err == nil {
			t.Errorf("%+v was rendered", profile)
		}
	}
	text, err := RenderFill(FillProfile{Fresh: "/x", Mise: "/opt/homebrew/bin/mise"})
	if err != nil || strings.Contains(text, "process-path") || strings.Contains(text, "network-outbound (require") {
		t.Fatalf("a lookup's profile reaches the network: %v\n%s", err, text)
	}
	text, err = RenderFill(FillProfile{Fresh: "/x", Mise: "/opt/homebrew/bin/mise", Network: true})
	if err != nil || !strings.Contains(text, `(allow network-outbound (require-all (process-path "/opt/homebrew/bin/mise") (remote tcp "*:443")))`) {
		t.Fatalf("a fill's profile does not give mise alone the network: %v\n%s", err, text)
	}
}

// The runner's start copies the cache's version lists into the user's mise cache, then runs the
// runner.
func TestTheRunnerScriptCopiesTheVersionListsIntoMisesCacheAndRunsTheRunner(t *testing.T) {
	root := t.TempDir()
	shared, home := filepath.Join(root, "mise"), filepath.Join(root, "home")
	_ = os.MkdirAll(filepath.Join(shared, "versions", "node"), 0o755)
	_ = os.MkdirAll(home, 0o700)
	_ = os.WriteFile(filepath.Join(shared, "versions", "node", "remote_versions-x.msgpack.z"), []byte("22.0\n"), 0o644)
	command := exec.Command("/bin/sh", "-c", runnerScript, "runner", shared, "/bin/echo", "runner", "started")
	command.Env = []string{"HOME=" + home, "PATH=/usr/bin:/bin"}
	output, err := command.CombinedOutput()
	if err != nil || string(output) != "runner started\n" {
		t.Fatalf("%q %v", output, err)
	}
	if data, err := os.ReadFile(filepath.Join(home, "Library", "Caches", "mise", "node", "remote_versions-x.msgpack.z")); err != nil || string(data) != "22.0\n" {
		t.Fatalf("the version list is not in mise's cache: %q %v", data, err)
	}
}

// On a Mac the fill's profile is checked by Seatbelt itself: the fill's folder is written and
// nothing beside it, and a program that is not mise reaches no network.
func TestSeatbeltConfinesAFillToItsFolderAndKeepsTheNetworkFromWhatMiseStarts(t *testing.T) {
	if runtime.GOOS != "darwin" {
		t.Skip("Seatbelt is macOS's")
	}
	if err := exec.Command("/usr/bin/sandbox-exec", "-p", "(version 1)(allow default)", "/usr/bin/true").Run(); err != nil {
		t.Skip("sandbox-exec cannot run here: ", err)
	}
	root, _ := filepath.EvalSymlinks(t.TempDir())
	fresh, beside := filepath.Join(root, "fresh"), filepath.Join(root, "beside")
	_ = os.MkdirAll(fresh, 0o700)
	_ = os.MkdirAll(beside, 0o700)
	_ = os.WriteFile(filepath.Join(beside, "sentinel"), []byte("not yours\n"), 0o600)
	listener, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer listener.Close()
	_, port, _ := net.SplitHostPort(listener.Addr().String())
	for _, network := range []bool{false, true} {
		text, err := RenderFill(FillProfile{Fresh: fresh, Reads: systemReads("/nowhere", "/nowhere"), Services: runnerServices, Mise: "/opt/homebrew/bin/mise", Network: network})
		if err != nil {
			t.Fatal(err)
		}
		profile := filepath.Join(root, "fill.sb")
		_ = os.WriteFile(profile, []byte(text), 0o644)
		run := func(argv ...string) (string, error) {
			output, err := exec.Command("/usr/bin/sandbox-exec", append([]string{"-f", profile}, argv...)...).CombinedOutput()
			return string(output), err
		}
		if output, err := run("/bin/sh", "-c", "echo x > "+filepath.Join(fresh, "written")+" && cat "+filepath.Join(fresh, "written")); err != nil || output != "x\n" {
			t.Fatalf("network %v: the fill's folder: %q %v", network, output, err)
		}
		if output, err := run("/bin/cat", filepath.Join(beside, "sentinel")); err == nil || strings.Contains(output, "not yours") {
			t.Fatalf("network %v: a file beside the fill's folder was read: %q", network, output)
		}
		if output, err := run("/bin/sh", "-c", "echo x > "+filepath.Join(beside, "written")); err == nil {
			t.Fatalf("network %v: a file beside the fill's folder was written: %q", network, output)
		}
		if output, err := run("/usr/bin/nc", "-z", "-w", "2", "127.0.0.1", port); err == nil {
			t.Fatalf("network %v: a program that is not mise reached the network: %q", network, output)
		}
	}
}

func TestElixirIsFilledAfterErlangWithMiseToldErlangsVersion(t *testing.T) {
	f := newFixture(t)
	ctx := context.Background()
	if err := f.driver.fillRuntimes(ctx, map[string]string{"elixir": "1.19.5-otp-28", "erlang": "28"}); err != nil {
		t.Fatal(err)
	}
	fills := f.fills(t)
	if len(fills) != 2 || !strings.HasSuffix(fills[0], "/installs erlang@28") || !strings.HasSuffix(fills[1], "/installs elixir@1.19.5-otp-28") {
		t.Fatalf("fills %v", fills)
	}
	// The elixir fill: erlang is in the shared installs mise reads, and mise is told its version,
	// so it puts erl on the PATH of elixir's install check. Erlang is never compiled.
	env := waitFor(t, filepath.Join(f.state, "fill-env"))
	for _, want := range []string{"MISE_ERLANG_VERSION=28\n", "MISE_ERLANG_COMPILE=false\n", "/installs:" + filepath.Join(f.driver.MiseShared, "installs") + "\n"} {
		if !strings.Contains(env, want) {
			t.Errorf("the elixir fill's environment lacks %q: %s", want, env)
		}
	}
	if _, err := os.Stat(filepath.Join(f.driver.MiseShared, "installs", "erlang", "28")); err != nil {
		t.Errorf("erlang is not in the shared installs: %v", err)
	}

	// An erlang already in the cache still reaches the elixir fill.
	if err := f.driver.fillRuntimes(ctx, map[string]string{"elixir": "1.18.4-otp-28", "erlang": "28"}); err != nil {
		t.Fatal(err)
	}
	if fills := f.fills(t); len(fills) != 3 || !strings.HasSuffix(fills[2], "elixir@1.19.5-otp-28 elixir@1.18.4-otp-28") {
		t.Fatalf("fills %v", fills)
	}
	if env := waitFor(t, filepath.Join(f.state, "fill-env")); !strings.Contains(env, "MISE_ERLANG_VERSION=28\n") {
		t.Errorf("the second elixir fill is not told erlang's version: %s", env)
	}
}

func TestErlangAloneIsFilledWithNoVersionOfAnotherTool(t *testing.T) {
	f := newFixture(t)
	if err := f.driver.fillRuntimes(context.Background(), map[string]string{"erlang": "28"}); err != nil {
		t.Fatal(err)
	}
	env := waitFor(t, filepath.Join(f.state, "fill-env"))
	if strings.Contains(env, "_VERSION=") || !strings.Contains(env, "MISE_ERLANG_COMPILE=false\n") {
		t.Errorf("the erlang fill's environment: %s", env)
	}
}
