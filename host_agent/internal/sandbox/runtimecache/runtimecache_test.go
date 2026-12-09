package runtimecache

import (
	"context"
	"errors"
	"os"
	"path/filepath"
	"reflect"
	"strings"
	"testing"

	"github.com/tonypine/symphony/host_agent/internal/sandbox"
)

// fakeInstaller installs each name@version as installs/<name>/<version>.0 (and the link <version>)
// in the fresh folder with a version list in its cache, unless it fails; it keeps what it was asked.
type fakeInstaller struct {
	fails    string
	registry map[string]string
	asked    *[]string
	extra    func(fresh string)
}

func (f fakeInstaller) Registry(_ context.Context, name string) ([]byte, error) {
	*f.asked = append(*f.asked, "registry "+name)
	if entry, ok := f.registry[name]; ok {
		return []byte(entry), nil
	}
	return nil, errors.New("not in the registry")
}

func (f fakeInstaller) Install(_ context.Context, fresh, name string, versions []string, dependencies map[string]string) ([]byte, error) {
	asked := "install " + name + "@" + strings.Join(versions, ",")
	if env := DependencyEnv(dependencies); len(env) > 0 {
		asked += " with " + strings.Join(env, ",")
	}
	*f.asked = append(*f.asked, asked)
	if f.fails != "" {
		_ = os.MkdirAll(filepath.Join(fresh, "installs", "half"), 0o755)
		return []byte(f.fails), errors.New("exit status 1")
	}
	for _, version := range versions {
		folder := filepath.Join(fresh, "installs", ToolFolder(name))
		resolved := version
		if !strings.Contains(version, ".") {
			resolved = version + ".0"
			_ = os.MkdirAll(folder, 0o755)
			_ = os.Symlink("./"+resolved, filepath.Join(folder, version))
		}
		_ = os.MkdirAll(filepath.Join(folder, resolved), 0o755)
		_ = os.MkdirAll(filepath.Join(fresh, "cache", ToolFolder(name)), 0o755)
		_ = os.WriteFile(filepath.Join(fresh, "cache", ToolFolder(name), "remote_versions-fake.msgpack.z"), []byte(resolved+"\n"), 0o644)
	}
	if f.extra != nil {
		f.extra(fresh)
	}
	return nil, nil
}

func newCache(t *testing.T, linked bool) *Cache {
	t.Helper()
	root := t.TempDir()
	return &Cache{
		Shared:  filepath.Join(root, "mise"),
		Config:  filepath.Join(root, "config"),
		Filled:  filepath.Join(root, "filled"),
		Filling: filepath.Join(root, "filling"),
		Linked:  linked,
	}
}

func TestALinkedCacheKeepsTheFillsFolderAndLinksItsRuntimes(t *testing.T) {
	cache := newCache(t, true)
	var asked []string
	if err := cache.Fill(context.Background(), fakeInstaller{asked: &asked}, map[string]string{"core:node": "22"}); err != nil {
		t.Fatal(err)
	}
	target, err := os.Readlink(filepath.Join(cache.Installs(), "node", "22.0"))
	if err != nil || !strings.HasPrefix(target, filepath.Join(cache.Filling, "fill-")) {
		t.Fatalf("node 22 %q %v", target, err)
	}
	if info, err := os.Stat(cache.Filling); err != nil || info.Mode().Perm() != 0o755 {
		t.Fatalf("a linked cache's fills are not readable by the sandboxes: %v %v", info, err)
	}
	if link, err := os.Readlink(filepath.Join(cache.Installs(), "node", "22")); err != nil || link != "./22.0" {
		t.Errorf("node's 22 link %q %v", link, err)
	}

	// A fill that places nothing new keeps no folder.
	if err := cache.Fill(context.Background(), fakeInstaller{asked: &asked}, map[string]string{"node": "22.0"}); err != nil {
		t.Fatal(err)
	}
	if entries, _ := os.ReadDir(cache.Filling); len(entries) != 1 {
		t.Errorf("fills kept %v", entries)
	}
	if strings.Join(asked, " ") != "install node@22 install node@22,22.0" {
		t.Errorf("asked %v", asked)
	}
}

// fillSteps keeps the setup steps a fill tells.
type fillSteps struct{ told []string }

func (f *fillSteps) Begin(step string) { f.told = append(f.told, "begin "+step) }
func (f *fillSteps) End(step string, err error) {
	if err != nil {
		step += " failed"
	}
	f.told = append(f.told, "end "+step)
}
func (f *fillSteps) Cached(step string)            { f.told = append(f.told, "cached "+step) }
func (f *fillSteps) Progress(string, int64, int64) {}

func TestAFillTellsEachRuntimeItInstallsAsASetupStepAndOneFilledBeforeAsCached(t *testing.T) {
	cache := newCache(t, true)
	var asked []string
	steps := &fillSteps{}
	ctx := sandbox.WithSetupSteps(context.Background(), steps)
	if err := cache.Fill(ctx, fakeInstaller{asked: &asked}, map[string]string{"core:node": "22"}); err != nil {
		t.Fatal(err)
	}
	if err := cache.Fill(ctx, fakeInstaller{asked: &asked}, map[string]string{"node": "22"}); err != nil {
		t.Fatal(err)
	}
	want := []string{"begin Install node 22", "end Install node 22", "cached Install node 22"}
	if !reflect.DeepEqual(steps.told, want) {
		t.Fatalf("told %v", steps.told)
	}
}

func TestAMovedCacheRemovesTheFillsFolder(t *testing.T) {
	cache := newCache(t, false)
	var asked []string
	if err := cache.Fill(context.Background(), fakeInstaller{asked: &asked}, map[string]string{"node": "24"}); err != nil {
		t.Fatal(err)
	}
	if info, err := os.Lstat(filepath.Join(cache.Installs(), "node", "24.0")); err != nil || !info.IsDir() {
		t.Fatalf("node 24 is not moved into the cache: %v", err)
	}
	if entries, _ := os.ReadDir(cache.Filling); len(entries) != 0 {
		t.Errorf("a fill's folder is left: %v", entries)
	}
}

func TestAVersionListThatIsALinkIsNeverFollowed(t *testing.T) {
	cache := newCache(t, true)
	secret := filepath.Join(t.TempDir(), "secret")
	_ = os.WriteFile(secret, []byte("not yours\n"), 0o600)
	var asked []string
	planted := fakeInstaller{asked: &asked, extra: func(fresh string) {
		_ = os.Symlink(secret, filepath.Join(fresh, "cache", "node", "remote_versions-planted.msgpack.z"))
	}}
	if err := cache.Fill(context.Background(), planted, map[string]string{"node": "22"}); err != nil {
		t.Fatal(err)
	}
	if _, err := os.Lstat(filepath.Join(cache.Versions(), "node", "remote_versions-planted.msgpack.z")); err == nil {
		t.Fatal("a link the fill made was published")
	}
	if _, err := os.Stat(filepath.Join(cache.Versions(), "node", "remote_versions-fake.msgpack.z")); err != nil {
		t.Fatalf("the version list is not published: %v", err)
	}
}

func TestAMiseConfigSymphonyDidNotWriteIsRefused(t *testing.T) {
	cache := newCache(t, true)
	_ = os.MkdirAll(cache.Config, 0o755)
	configFile := filepath.Join(cache.Config, "config.toml")
	_ = os.WriteFile(configFile, []byte("[settings]\nexperimental = true\n"), 0o644)
	err := cache.Prepare()
	if err == nil || !strings.Contains(err.Error(), "is not Symphony's") {
		t.Fatalf("err %v", err)
	}
	if data, _ := os.ReadFile(configFile); string(data) != "[settings]\nexperimental = true\n" {
		t.Fatalf("the config was replaced: %q", data)
	}

	// An older config of Symphony's is replaced.
	_ = os.WriteFile(configFile, []byte(strings.SplitN(SystemConfig, "\n", 2)[0]+"\n[settings]\n"), 0o644)
	if err := cache.Prepare(); err != nil {
		t.Fatal(err)
	}
	if data, _ := os.ReadFile(configFile); string(data) != SystemConfig {
		t.Fatalf("config %q", data)
	}
}

func TestAFailedFillKeepsNothingAndSaysWhy(t *testing.T) {
	cache := newCache(t, true)
	var asked []string
	err := cache.Fill(context.Background(), fakeInstaller{asked: &asked, fails: "mise ERROR no such version"}, map[string]string{"node": "99"})
	var refusal *sandbox.RuntimeError
	if !errors.As(err, &refusal) || refusal.Reason != "could not install node 99 for runs: mise ERROR no such version" {
		t.Fatalf("err %v", err)
	}
	for _, folder := range []string{cache.Installs(), cache.Filling, cache.Filled} {
		if entries, _ := os.ReadDir(folder); len(entries) != 0 {
			t.Errorf("%s holds %v", folder, entries)
		}
	}
	if tail := OutputTail(nil, errors.New("exit status 2")); tail != "exit status 2" {
		t.Errorf("tail %q", tail)
	}
}

func TestARegistryNameIsCheckedWithTheInstallersRegistry(t *testing.T) {
	cache := newCache(t, true)
	var asked []string
	installer := fakeInstaller{asked: &asked, registry: map[string]string{
		"pnpm":     `{"backends":["aqua:pnpm/pnpm","npm:pnpm"]}`,
		"prettier": `{"backends":["npm:prettier"]}`,
		"bare":     `{"backends":["pnpm"]}`,
	}}
	if err := cache.Fill(context.Background(), installer, map[string]string{"pnpm": "11"}); err != nil {
		t.Fatal(err)
	}
	for _, name := range []string{"prettier", "bare", "missing", "npm:prettier"} {
		err := cache.Fill(context.Background(), installer, map[string]string{name: "1"})
		var refusal *sandbox.RuntimeError
		if !errors.As(err, &refusal) || !strings.Contains(refusal.Reason, "uses a mise backend runs cannot install yet") {
			t.Errorf("%s: %v", name, err)
		}
	}
	if strings.Join(asked, " ") != "registry pnpm install pnpm@11 registry prettier registry bare registry missing" {
		t.Errorf("asked %v", asked)
	}
}

func TestAFillWaitingForAnotherOfTheSameToolEndsWithItsContext(t *testing.T) {
	cache := newCache(t, true)
	unlock, err := cache.lock(context.Background(), "node")
	if err != nil {
		t.Fatal(err)
	}
	defer unlock()
	ctx, cancel := context.WithCancel(context.Background())
	cancel()
	var asked []string
	if err := cache.Fill(ctx, fakeInstaller{asked: &asked}, map[string]string{"node": "22"}); !errors.Is(err, context.Canceled) {
		t.Fatalf("err %v", err)
	}
}

func TestElixirIsFilledAfterErlangAndToldErlangsVersion(t *testing.T) {
	cache := newCache(t, true)
	var asked []string
	if err := cache.Fill(context.Background(), fakeInstaller{asked: &asked}, map[string]string{"elixir": "1.19.5-otp-28", "core:erlang": "28", "go": "1.26"}); err != nil {
		t.Fatal(err)
	}
	want := "install elixir@1.19.5-otp-28 with MISE_ERLANG_VERSION=28"
	if strings.Join(asked, " | ") != "install erlang@28 | "+want+" | install go@1.26" {
		t.Fatalf("asked %v", asked)
	}
	if _, err := os.Stat(filepath.Join(cache.Installs(), "erlang", "28")); err != nil {
		t.Fatalf("erlang is not in the shared installs the elixir fill reads: %v", err)
	}

	// A cached erlang is not filled again, and still reaches the elixir fill.
	asked = nil
	if err := cache.Fill(context.Background(), fakeInstaller{asked: &asked}, map[string]string{"elixir": "1.18.4-otp-28", "erlang": "28"}); err != nil {
		t.Fatal(err)
	}
	if strings.Join(asked, " | ") != "install elixir@1.19.5-otp-28,1.18.4-otp-28 with MISE_ERLANG_VERSION=28" {
		t.Fatalf("asked %v", asked)
	}
}

func TestErlangAloneIsFilledWithoutDependencies(t *testing.T) {
	cache := newCache(t, false)
	var asked []string
	if err := cache.Fill(context.Background(), fakeInstaller{asked: &asked}, map[string]string{"erlang": "28"}); err != nil {
		t.Fatal(err)
	}
	if strings.Join(asked, " | ") != "install erlang@28" {
		t.Fatalf("asked %v", asked)
	}
}

func TestFillOrderPutsADependencyFirstAndKeepsTheNamesOrderElse(t *testing.T) {
	got := FillOrder(map[string]string{"zig": "0.14", "elixir": "1.19", "erlang": "28", "bun": "1"})
	if strings.Join(got, " ") != "bun erlang elixir zig" {
		t.Fatalf("order %v", got)
	}
	if got := FillOrder(map[string]string{"elixir": "1.19"}); strings.Join(got, " ") != "elixir" {
		t.Fatalf("order without erlang %v", got)
	}
	if env := DependencyEnv(nil); len(env) != 0 {
		t.Fatalf("env %v", env)
	}
}
