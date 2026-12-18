package docker

import (
	"context"
	"errors"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"

	"github.com/tonypine/symphony/host_agent/internal/sandbox"
	"github.com/tonypine/symphony/host_agent/internal/sandbox/runtimecache"
)

// fills are the runtime fills' command lines: a helper container running mise install.
func (f fixture) fills(t *testing.T) []string {
	t.Helper()
	var fills []string
	for _, line := range f.linesStarting(t, "run ") {
		if strings.Contains(line, " install --shared ") {
			fills = append(fills, line)
		}
	}
	return fills
}

func TestASandboxMountsTheRuntimeCacheReadOnlyWithMiseOffline(t *testing.T) {
	f := setup(t)
	ctx := context.Background()
	box, err := f.driver.Create(ctx, parsedSpec(t))
	if err != nil {
		t.Fatal(err)
	}
	create := f.linesStarting(t, "create ")[0] + " "
	for _, want := range []string{
		"--mount type=bind,src=" + filepath.Join(f.driver.RuntimeRoot, "mise") + ",dst=/usr/local/share/mise,readonly ",
		"--mount type=bind,src=" + filepath.Join(f.driver.RuntimeRoot, "config") + ",dst=/etc/mise,readonly ",
	} {
		if !strings.Contains(create, want) {
			t.Errorf("create lacks %q: %s", want, create)
		}
	}
	config, err := os.ReadFile(filepath.Join(f.driver.RuntimeRoot, "config", "config.toml"))
	if err != nil || !strings.Contains(string(config), "[settings]\nprefer_offline = true\n") {
		t.Fatalf("mise's system config %q %v", config, err)
	}

	if err := f.driver.StartRunner(ctx, box, sandbox.RunStart{Spec: []byte(specJSON), RunnerTree: runnerTree, ClaudeCodeVersion: "2.1.337"}); err != nil {
		t.Fatal(err)
	}
	start := f.linesStarting(t, "exec -d ")[0]
	if !strings.Contains(start, `mkdir -p "$HOME/.cache/mise" && cp -R /usr/local/share/mise/versions/. "$HOME/.cache/mise/"`) {
		t.Fatalf("the runner's start does not copy the version lists into mise's cache: %s", start)
	}
}

func TestAMissingRuntimeIsFilledOnceByAHelperOnTheDefaultNetwork(t *testing.T) {
	f := setup(t)
	ctx := context.Background()
	if _, err := f.driver.Create(ctx, parsedSpec(t)); err != nil {
		t.Fatal(err)
	}
	fills := f.fills(t)
	if len(fills) != 1 {
		t.Fatalf("fills %v", fills)
	}
	fill := fills[0] + " "
	if strings.Contains(fill, "--network") {
		t.Errorf("the fill is not on Docker's default network: %s", fill)
	}
	if strings.Count(fill, "--mount ") != 2 ||
		!strings.Contains(fill, "--mount type=bind,src="+filepath.Join(f.driver.RuntimeRoot, "filling", "fill-")) ||
		!strings.Contains(fill, ",dst=/usr/local/share/mise ") ||
		!strings.Contains(fill, "--mount type=bind,src="+filepath.Join(f.driver.RuntimeRoot, "mise", "installs")+",dst=/opt/symphony/installed,readonly ") {
		t.Errorf("the fill mounts more than the runtime cache: %s", fill)
	}
	if !strings.Contains(fill, " --entrypoint mise ghcr.io/tonypine/symphony-run:abc install --shared /usr/local/share/mise/installs node@24 ") {
		t.Errorf("the fill does not install node@24 with the run's image: %s", fill)
	}
	for _, leak := range []string{"PROXY", "CLAUDE", "DATABASE_URL", "/work", "/run/symphony", "/cache/"} {
		if strings.Contains(fill, leak) {
			t.Errorf("the fill sees %q: %s", leak, fill)
		}
	}
	if fills[0] != f.linesStarting(t, "run ")[0] || indexOf(f.commandLines(t), fills[0]) > indexOf(f.commandLines(t), f.linesStarting(t, "create ")[0]) {
		t.Error("the fill ran after the sandbox was made")
	}
	if _, err := os.Stat(filepath.Join(f.driver.RuntimeRoot, "mise", "installs", "node", "24.0")); err != nil {
		t.Errorf("node 24 is not in the cache: %v", err)
	}
	if link, err := os.Readlink(filepath.Join(f.driver.RuntimeRoot, "mise", "installs", "node", "24")); err != nil || link != "./24.0" {
		t.Errorf("node's 24 link %q %v", link, err)
	}
	if _, err := os.Stat(filepath.Join(f.driver.RuntimeRoot, "mise", "versions", "node", "remote_versions-fake.msgpack.z")); err != nil {
		t.Errorf("node's version list is not in the cache: %v", err)
	}
	if entries, _ := os.ReadDir(filepath.Join(f.driver.RuntimeRoot, "filling")); len(entries) != 0 {
		t.Errorf("a fill's folder is left: %v", entries)
	}

	// A runtime in the cache costs no container.
	if _, err := f.driver.Create(ctx, parsedSpec(t)); err != nil {
		t.Fatal(err)
	}
	if fills := f.fills(t); len(fills) != 1 {
		t.Fatalf("a cached runtime was filled again: %v", fills)
	}
}

func indexOf(lines []string, line string) int {
	for i, candidate := range lines {
		if candidate == line {
			return i
		}
	}
	return -1
}

func TestTwoStartsNeedingTheSameRuntimeFillItOnce(t *testing.T) {
	f := setup(t)
	t.Setenv("FAKE_FILL_SECONDS", "0.3")
	var wait sync.WaitGroup
	errs := make([]error, 2)
	for i := range errs {
		wait.Add(1)
		go func(i int) {
			defer wait.Done()
			errs[i] = f.driver.fillRuntimes(context.Background(), "ghcr.io/tonypine/symphony-run:abc", map[string]string{"node": "24"})
		}(i)
	}
	wait.Wait()
	for _, err := range errs {
		if err != nil {
			t.Fatal(err)
		}
	}
	if fills := f.fills(t); len(fills) != 1 {
		t.Fatalf("fills %v", fills)
	}
}

func TestAFailedFillFailsTheStartAndCountsNothingInstalled(t *testing.T) {
	f := setup(t)
	t.Setenv("FAKE_FILL_FAILS", "mise ERROR Failed to install core:node@24: no such version")
	_, err := f.driver.Create(context.Background(), parsedSpec(t))
	var refusal *sandbox.RuntimeError
	if !errors.As(err, &refusal) || refusal.Reason != "could not install node 24 for runs: mise ERROR Failed to install core:node@24: no such version" {
		t.Fatalf("err %v", err)
	}
	if creates := f.linesStarting(t, "create "); len(creates) != 0 {
		t.Fatalf("a sandbox was made without its runtimes: %v", creates)
	}
	for _, folder := range []string{"mise/installs", "filling", "filled"} {
		if entries, _ := os.ReadDir(filepath.Join(f.driver.RuntimeRoot, folder)); len(entries) != 0 {
			t.Errorf("%s holds %v after a failed fill", folder, entries)
		}
	}

	// The next start tries again.
	t.Setenv("FAKE_FILL_FAILS", "")
	if _, err := f.driver.Create(context.Background(), parsedSpec(t)); err != nil {
		t.Fatal(err)
	}
	if fills := f.fills(t); len(fills) != 2 {
		t.Fatalf("fills %v", fills)
	}
}

func TestAFailedFillsReasonIsTheEndOfItsOutput(t *testing.T) {
	f := setup(t)
	t.Setenv("FAKE_FILL_FAILS", strings.Repeat("x", 5000)+"the end")
	err := f.driver.fillRuntimes(context.Background(), "ghcr.io/tonypine/symphony-run:abc", map[string]string{"node": "24"})
	if err == nil || !strings.HasSuffix(err.Error(), "the end") || len(err.Error()) > runtimecache.MaxFillOutput+100 {
		t.Fatalf("err of %d bytes: %.100v", len(err.Error()), err)
	}
}

func TestAnotherVersionOfAToolIsFilledWithTheVersionsFilledBefore(t *testing.T) {
	f := setup(t)
	ctx := context.Background()
	image := "ghcr.io/tonypine/symphony-run:abc"
	for _, version := range []string{"24", "22"} {
		if err := f.driver.fillRuntimes(ctx, image, map[string]string{"node": version}); err != nil {
			t.Fatal(err)
		}
	}
	fills := f.fills(t)
	if len(fills) != 2 || !strings.HasSuffix(fills[1], " node@24 node@22") {
		t.Fatalf("fills %v", fills)
	}
	for _, version := range []string{"24.0", "22.0"} {
		if _, err := os.Stat(filepath.Join(f.driver.RuntimeRoot, "mise", "installs", "node", version)); err != nil {
			t.Errorf("node %s: %v", version, err)
		}
	}
}

func TestARuntimeThatIsNotOneArgumentIsRefused(t *testing.T) {
	f := setup(t)
	for _, runtime := range [][2]string{{"-node", "24"}, {"node", "--force"}, {"no de", "24"}, {"node", ""}, {"node", "24\n"}} {
		name, version := runtime[0], runtime[1]
		err := f.driver.fillRuntimes(context.Background(), "ghcr.io/tonypine/symphony-run:abc", map[string]string{name: version})
		if err == nil || !strings.Contains(err.Error(), "is not a name runs can install") {
			t.Errorf("%s@%s: %v", name, version, err)
		}
	}
	if _, err := os.Stat(filepath.Join(f.state, "argv")); err == nil {
		t.Fatalf("docker ran: %v", f.commandLines(t))
	}
}

func TestOnlyBackendsThatDownloadAnArtifactAreFilled(t *testing.T) {
	f := setup(t)
	ctx := context.Background()
	image := "ghcr.io/tonypine/symphony-run:abc"
	accepted := []string{"node", "python", "go", "erlang", "elixir", "ruby", "bun", "java", "deno", "core:node", "pnpm", "aqua:jqlang/jq", "ubi:cli/cli", "github:cli/cli"}
	for _, name := range accepted {
		if err := f.driver.fillRuntimes(ctx, image, map[string]string{name: "1"}); err != nil {
			t.Errorf("%s: %v", name, err)
		}
	}
	// core:node is node, filled already.
	if fills := f.fills(t); len(fills) != len(accepted)-1 {
		t.Fatalf("fills %v", fills)
	}
	for _, fill := range f.fills(t) {
		if !strings.Contains(fill, "-e MISE_DISABLE_BACKENDS=npm,cargo,go,pipx,gem,asdf,vfox,spm,dotnet,conda,packslip ") {
			t.Errorf("a fill may fall back to a backend that runs code: %s", fill)
		}
	}
	// Only the registry name was looked up, in a container with no network and nothing mounted.
	lookups := f.linesStarting(t, "run --rm --network none ")
	if len(lookups) != 1 || lookups[0] != "run --rm --network none --security-opt no-new-privileges --cap-drop ALL --pull never --entrypoint mise "+image+" registry --json pnpm" {
		t.Fatalf("lookups %v", lookups)
	}

	refused := map[string]string{"npm:prettier": "1", "cargo:ripgrep": "1", "asdf:node": "1", "go:example.com/tool": "1", "pipx:black": "1", "gem:rails": "1", "vfox:node": "1", "prettier": "1", "not-in-registry": "1", "http:tool": "1"}
	for name, version := range refused {
		err := f.driver.fillRuntimes(ctx, image, map[string]string{name: version})
		var refusal *sandbox.RuntimeError
		if !errors.As(err, &refusal) || refusal.Reason != "runtime "+name+" uses a mise backend runs cannot install yet; only core runtimes are cached" {
			t.Errorf("%s@%s: %v", name, version, err)
		}
	}
	if fills := f.fills(t); len(fills) != len(accepted)-1 {
		t.Fatalf("a refused runtime was filled: %v", fills)
	}
	if lookups := f.linesStarting(t, "run --rm --network none "); len(lookups) != 3 {
		t.Fatalf("lookups %v", lookups)
	}
}

func TestARuntimeWithToolOptionsOrOddCharactersNeverReachesMise(t *testing.T) {
	f := setup(t)
	ctx := context.Background()
	image := "ghcr.io/tonypine/symphony-run:abc"
	payload := "probe[url=https://example.com/,postinstall=touch${IFS}/tmp/pwned]"
	notInstallable := [][2]string{
		{"aqua:" + payload, "1"}, {"github:" + payload, "1"}, {"ubi:" + payload, "1"}, {payload, "1"},
		{"aqua:probe[url=http://169.254.169.254/]", "1"}, {"node[postinstall=id]", "24"},
		{"node", "1;x"}, {"node", "-rf"}, {"node", "$(x)"}, {"node", "ref:main"}, {"node", "path:/tmp"}, {"node", ""},
		{"aqua:../x", "1"}, {"aqua:/etc", "1"}, {"..", "1"}, {".", "1"}, {"-node", "1"}, {"no de", "1"}, {"", "1"},
	}
	for _, runtime := range notInstallable {
		name, version := runtime[0], runtime[1]
		err := f.driver.fillRuntimes(ctx, image, map[string]string{name: version})
		var refusal *sandbox.RuntimeError
		if !errors.As(err, &refusal) || refusal.Reason != "runtime "+name+" "+version+" is not a name runs can install" {
			t.Errorf("%s@%s: %v", name, version, err)
		}
	}
	// http: fetches any address: its backend is refused, options or not.
	for _, name := range []string{"http:" + payload, "http:tool"} {
		err := f.driver.fillRuntimes(ctx, image, map[string]string{name: "1"})
		var refusal *sandbox.RuntimeError
		if !errors.As(err, &refusal) || refusal.Reason != "runtime "+name+" uses a mise backend runs cannot install yet; only core runtimes are cached" {
			t.Errorf("%s: %v", name, err)
		}
	}
	if _, err := os.Stat(filepath.Join(f.state, "argv")); err == nil {
		t.Fatalf("docker ran: %v", f.commandLines(t))
	}
	for name, version := range map[string]string{"pnpm": "11.7.0", "node": "24", "core:python": "3.12", "aqua:pnpm/pnpm": "11.7.0"} {
		if err := f.driver.fillRuntimes(ctx, image, map[string]string{name: version}); err != nil {
			t.Errorf("%s@%s: %v", name, version, err)
		}
	}
}

func TestARegistryBackendWithToolOptionsIsRefused(t *testing.T) {
	f := setup(t)
	err := f.driver.fillRuntimes(context.Background(), "ghcr.io/tonypine/symphony-run:abc", map[string]string{"optioned": "1"})
	var refusal *sandbox.RuntimeError
	if !errors.As(err, &refusal) || refusal.Reason != "runtime optioned uses a mise backend runs cannot install yet; only core runtimes are cached" {
		t.Fatalf("err %v", err)
	}
	if fills := f.fills(t); len(fills) != 0 {
		t.Fatalf("fills %v", fills)
	}
}

func TestCreateMakesAgainASandboxMadeBeforeTheRuntimeCacheWasMounted(t *testing.T) {
	f := setup(t)
	ctx := context.Background()
	if _, err := f.driver.Create(ctx, parsedSpec(t)); err != nil {
		t.Fatal(err)
	}
	_ = os.WriteFile(filepath.Join(f.state, "no-runtimes-mount-symphony-sbx-formbricks-SY-1"), nil, 0o644)
	if _, err := f.driver.Create(ctx, parsedSpec(t)); err != nil {
		t.Fatal(err)
	}
	if creates := f.linesStarting(t, "create "); len(creates) != 2 {
		t.Fatalf("creates %v", creates)
	}
}

func TestElixirIsFilledAfterErlangWithMiseToldErlangsVersion(t *testing.T) {
	f := setup(t)
	ctx := context.Background()
	if err := f.driver.fillRuntimes(ctx, "ghcr.io/tonypine/symphony-run:abc", map[string]string{"elixir": "1.19.5-otp-28", "core:erlang": "28"}); err != nil {
		t.Fatal(err)
	}
	fills := f.fills(t)
	if len(fills) != 2 || !strings.HasSuffix(fills[0], " erlang@28") || !strings.HasSuffix(fills[1], " elixir@1.19.5-otp-28") {
		t.Fatalf("fills %v", fills)
	}
	for _, fill := range fills {
		for _, want := range []string{"-e MISE_ERLANG_COMPILE=false ", "-e MISE_ERLANG_PRECOMPILED_OS=ubuntu-22.04 ", "-e MISE_SHARED_INSTALL_DIRS=/opt/symphony/installed "} {
			if !strings.Contains(fill, want) {
				t.Errorf("a fill lacks %q: %s", want, fill)
			}
		}
	}
	if strings.Contains(fills[0], "_VERSION=") {
		t.Errorf("the erlang fill is told another tool's version: %s", fills[0])
	}
	if !strings.Contains(fills[1], "-e MISE_ERLANG_VERSION=28 ") {
		t.Errorf("the elixir fill is not told erlang's version: %s", fills[1])
	}
	if _, err := os.Stat(filepath.Join(f.driver.RuntimeRoot, "mise", "installs", "erlang", "28.0")); err != nil {
		t.Errorf("erlang is not in the cache the elixir fill mounts: %v", err)
	}

	// An erlang already in the cache still reaches the elixir fill.
	if err := f.driver.fillRuntimes(ctx, "ghcr.io/tonypine/symphony-run:abc", map[string]string{"elixir": "1.18.4-otp-28", "erlang": "28"}); err != nil {
		t.Fatal(err)
	}
	if fills := f.fills(t); len(fills) != 3 || !strings.Contains(fills[2], "-e MISE_ERLANG_VERSION=28 ") || strings.Contains(fills[2], "erlang@") {
		t.Fatalf("fills %v", fills)
	}
}
