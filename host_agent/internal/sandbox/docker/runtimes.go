package docker

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"net/url"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"sort"
	"strings"
	"time"

	"github.com/tonypine/symphony/host_agent/internal/sandbox"
)

// The host's runtime cache: the repository's runtimes (the manifest's toolchain runtimes, name ->
// version, which the runner installs with `mise install <name>@<version>` at prepare) are installed
// once per host into RuntimeRoot, outside every sandbox, since a sandbox's only way out (the egress
// proxy) does not reach the runtimes' download hosts. Before a run's sandbox starts, Create fills
// what the run needs and is not there yet: a short-lived helper container from the run's own image
// (so mise, libc and the architecture are the sandbox's), on Docker's default network, with only
// a folder of the cache mounted, runs `mise install --shared` into a fresh folder, which is merged
// into the cache only once the install succeeded. Every sandbox mounts the cache read-only:
//
//   - RuntimeRoot/mise at /usr/local/share/mise (miseSharedDir): installs/ is mise's system shared
//     installs, which mise always reads, so a runtime there is installed for the sandbox; versions/
//     is the version list of each tool as the last fill saw it (mise's remote_versions cache files),
//     which the runner's start copies into the sandbox user's mise cache (runnerScript), so mise
//     resolves a fuzzy version (node@24) to the version the fill installed without asking the
//     network;
//   - RuntimeRoot/config at /etc/mise (miseSystemConfigDir): mise's system config, which turns
//     prefer_offline on, so a cached version list is used however old it is.
//
// Both are files, not environment variables: the runner runs prepare's commands with only the agent
// environment (SymphonyElixir.AgentEnv), which drops every MISE_ variable.
//
// A fill installs only with backends that download and unpack a published artifact (core, aqua, ubi,
// github: installBackends); a runtime whose backend runs code at install is refused
// (checkBackend), a registry name (pnpm) by the backend mise's own registry gives it first.
//
// A fill runs, for the tool asked, the versions asked of it before too (RuntimeRoot/filled), so the
// version list it publishes resolves each of them to a version that is installed. Fills of one tool
// run one at a time; a request already filled costs no container and no network.
const (
	miseSharedDir       = "/usr/local/share/mise"
	miseSystemConfigDir = "/etc/mise"
	// helperInstalledDir is where a fill's helper sees the cache's installs (MISE_SHARED_INSTALL_DIRS),
	// so it installs only what is not there yet.
	helperInstalledDir = "/opt/symphony/installed"
	// runtimeFillTimeout bounds a fill, as the runner bounds its own `mise install`.
	runtimeFillTimeout = 30 * time.Minute
	// maxFillOutput bounds what of a failed fill's output its reason carries.
	maxFillOutput = 2048
	// miseSystemConfig is the sandboxes' mise system config.
	miseSystemConfig = "# Written by the Symphony host agent: a sandbox's runtimes come from the host's runtime cache.\n[settings]\nprefer_offline = true\n"
)

// runtimeFolders are the cache's folders under RuntimeRoot.
type runtimeFolders struct {
	shared   string // mounted at miseSharedDir
	installs string
	versions string
	config   string // mounted at miseSystemConfigDir
	filled   string // a folder per tool, a file per version filled
	filling  string // the fills in progress
}

func (d *Driver) runtimeFolders() runtimeFolders {
	shared := filepath.Join(d.RuntimeRoot, "mise")
	return runtimeFolders{
		shared:   shared,
		installs: filepath.Join(shared, "installs"),
		versions: filepath.Join(shared, "versions"),
		config:   filepath.Join(d.RuntimeRoot, "config"),
		filled:   filepath.Join(d.RuntimeRoot, "filled"),
		filling:  filepath.Join(d.RuntimeRoot, "filling"),
	}
}

// prepareRuntimeCache makes the cache's folders and the sandboxes' mise config.
func (d *Driver) prepareRuntimeCache() (runtimeFolders, error) {
	folders := d.runtimeFolders()
	for _, folder := range []string{d.RuntimeRoot, folders.shared, folders.installs, folders.versions, folders.config} {
		if err := os.MkdirAll(folder, 0o755); err != nil {
			return folders, err
		}
	}
	for _, folder := range []string{folders.filled, folders.filling} {
		if err := os.MkdirAll(folder, 0o700); err != nil {
			return folders, err
		}
	}
	configFile := filepath.Join(folders.config, "config.toml")
	if current, err := os.ReadFile(configFile); err == nil && string(current) == miseSystemConfig {
		return folders, nil
	}
	return folders, writeFileAtomically(configFile, []byte(miseSystemConfig), 0o644)
}

// runtimeMountArgs are the sandbox's read-only mounts of the runtime cache.
func (d *Driver) runtimeMountArgs(folders runtimeFolders) []string {
	return []string{
		"--mount", "type=bind,src=" + folders.shared + ",dst=" + miseSharedDir + ",readonly",
		"--mount", "type=bind,src=" + folders.config + ",dst=" + miseSystemConfigDir + ",readonly",
	}
}

// fillRuntimes installs into the cache every runtime of runtimes (name -> version) not filled yet,
// with image, in the names' order.
func (d *Driver) fillRuntimes(ctx context.Context, image string, runtimes map[string]string) error {
	names := make([]string, 0, len(runtimes))
	for name := range runtimes {
		names = append(names, name)
	}
	sort.Strings(names)
	for _, name := range names {
		if err := checkRuntime(name, runtimes[name]); err != nil {
			return err
		}
	}
	folders, err := d.prepareRuntimeCache()
	if err != nil {
		return err
	}
	for _, name := range names {
		// core:node is node: one tool, one cache folder, one list of filled versions.
		if err := d.fillRuntime(ctx, folders, image, strings.TrimPrefix(name, "core:"), runtimes[name]); err != nil {
			return err
		}
	}
	return nil
}

// installBackends are the mise backends a fill may install with: each only downloads and unpacks
// a published artifact. Every other backend (npm:, cargo:, go:, pipx:, gem:, asdf:, vfox:, spm:,
// dotnet:, any backend unknown here) runs code at install, which a fill on Docker's default network
// must not run.
// http: is not one: it fetches whatever address the manifest names.
var installBackends = map[string]bool{"core": true, "aqua": true, "ubi": true, "github": true}

// codeBackends are the backends known to run code at install, which a fill's mise may not fall back
// to (MISE_DISABLE_BACKENDS) when the backend a registry name was checked with is not usable.
const codeBackends = "npm,cargo,go,pipx,gem,asdf,vfox,spm,dotnet,conda,packslip"

// coreRuntimes are mise's core backends (`mise plugins ls --core`): a bare name of one is core
// without asking mise's registry.
var coreRuntimes = map[string]bool{
	"bun": true, "deno": true, "dotnet": true, "elixir": true, "erlang": true, "go": true, "java": true,
	"node": true, "python": true, "ruby": true, "rust": true, "swift": true, "zig": true,
}

// toolPattern and versionPattern are the characters a runtime's tool (after its backend) and version
// may hold: an allow list, so none of mise's tool options (`tool[postinstall=…,url=…]`), version
// prefixes (ref:, path:) or shell syntax reaches a fill.
var (
	backendPattern = regexp.MustCompile(`^[a-z0-9-]+$`)
	toolPattern    = regexp.MustCompile(`^[A-Za-z0-9._/-]+$`)
	versionPattern = regexp.MustCompile(`^[A-Za-z0-9._+-]+$`)
)

// checkRuntime refuses, before any container runs, a runtime with a backend a fill may not install
// with, and one whose name or version holds more than toolPattern and versionPattern allow.
func checkRuntime(name, version string) error {
	if backend, _, explicit := strings.Cut(name, ":"); explicit && backendPattern.MatchString(backend) && !installBackends[backend] {
		return backendRefusal(name)
	}
	if !validToolName(name) || !versionPattern.MatchString(version) || strings.HasPrefix(version, "-") {
		return &sandbox.RuntimeError{Reason: fmt.Sprintf("runtime %s %s is not a name runs can install", name, version)}
	}
	return nil
}

// validToolName says whether name is an optional backend of installBackends and a tool of
// toolPattern that is not a path out (., .., a leading / or -, a .. segment).
func validToolName(name string) bool {
	tool := name
	if backend, rest, explicit := strings.Cut(name, ":"); explicit {
		if !installBackends[backend] {
			return false
		}
		tool = rest
	}
	if !toolPattern.MatchString(tool) || strings.HasPrefix(tool, "/") || strings.HasPrefix(tool, "-") {
		return false
	}
	for _, segment := range strings.Split(tool, "/") {
		if segment == "." || segment == ".." {
			return false
		}
	}
	return true
}

func backendRefusal(name string) error {
	return &sandbox.RuntimeError{Reason: fmt.Sprintf("runtime %s uses a mise backend runs cannot install yet; only core runtimes are cached", name)}
}

// checkBackend refuses a runtime whose backend runs code at install: an explicit one's
// (npm:prettier), else a core name's, else the first backend mise's registry gives the name, asked
// of mise in a container from image with no network and nothing mounted.
func checkBackend(ctx context.Context, image, name string) error {
	backend, _, explicit := strings.Cut(name, ":")
	switch {
	case explicit:
	case coreRuntimes[name]:
		backend = "core"
	default:
		output, err := run(ctx, nil, nil, "run", "--rm", "--network", "none", "--security-opt", "no-new-privileges", "--cap-drop", "ALL",
			"--pull", "never", "--entrypoint", "mise", image, "registry", "--json", name)
		var entry struct {
			Backends []string `json:"backends"`
		}
		if err != nil || json.Unmarshal(output, &entry) != nil || len(entry.Backends) == 0 {
			return backendRefusal(name)
		}
		// The backend mise resolves the name to is held to the same rule as a name the manifest
		// gives: an allowed backend, no tool options.
		if !strings.Contains(entry.Backends[0], ":") || !validToolName(entry.Backends[0]) {
			return backendRefusal(name)
		}
		backend, _, _ = strings.Cut(entry.Backends[0], ":")
	}
	if !installBackends[backend] {
		return backendRefusal(name)
	}
	return nil
}

// fillRuntime fills name@version unless it is filled, one fill of name at a time.
func (d *Driver) fillRuntime(ctx context.Context, folders runtimeFolders, image, name, version string) error {
	unlock, err := d.lockRuntime(ctx, name)
	if err != nil {
		return err
	}
	defer unlock()
	toolFilled := filepath.Join(folders.filled, url.PathEscape(name))
	if _, err := os.Stat(filepath.Join(toolFilled, url.PathEscape(version))); err == nil {
		return nil
	}
	if err := checkBackend(ctx, image, name); err != nil {
		return err
	}
	versions, err := filledVersions(toolFilled)
	if err != nil {
		return err
	}
	versions = append(versions, version)
	if err := d.runFill(ctx, folders, image, name, versions); err != nil {
		return &sandbox.RuntimeError{Reason: fmt.Sprintf("could not install %s %s for runs: %v", name, version, err)}
	}
	if err := os.MkdirAll(toolFilled, 0o700); err != nil {
		return err
	}
	return os.WriteFile(filepath.Join(toolFilled, url.PathEscape(version)), nil, 0o600)
}

// lockRuntime waits for the fill of name in progress, if any, and answers its own unlock.
func (d *Driver) lockRuntime(ctx context.Context, name string) (func(), error) {
	d.runtimeMu.Lock()
	if d.runtimeLocks == nil {
		d.runtimeLocks = map[string]chan struct{}{}
	}
	lock, ok := d.runtimeLocks[name]
	if !ok {
		lock = make(chan struct{}, 1)
		d.runtimeLocks[name] = lock
	}
	d.runtimeMu.Unlock()
	select {
	case lock <- struct{}{}:
		return func() { <-lock }, nil
	case <-ctx.Done():
		return nil, ctx.Err()
	}
}

// filledVersions are the versions of a tool filled before, from its folder in filled.
func filledVersions(toolFilled string) ([]string, error) {
	entries, err := os.ReadDir(toolFilled)
	if errors.Is(err, os.ErrNotExist) {
		return nil, nil
	}
	if err != nil {
		return nil, err
	}
	var versions []string
	for _, entry := range entries {
		if version, err := url.PathUnescape(entry.Name()); err == nil {
			versions = append(versions, version)
		}
	}
	return versions, nil
}

// runFill installs name at each of versions into a fresh folder with a helper container from image,
// then merges what it installed into the cache and publishes name's version list. The fresh folder
// is mounted where the sandboxes see the cache, so what mise writes into a runtime keeps its paths.
// A failure leaves the cache as it was and answers the end of the helper's output.
func (d *Driver) runFill(ctx context.Context, folders runtimeFolders, image, name string, versions []string) error {
	fresh, err := os.MkdirTemp(folders.filling, "fill-")
	if err != nil {
		return err
	}
	defer os.RemoveAll(fresh)
	// The helper runs as the image's user, whose uid the host does not know.
	if err := os.Chmod(fresh, 0o777); err != nil {
		return err
	}
	args := []string{
		"run", "--rm", "--label", "symphony.runtime-fill=" + name,
		"--security-opt", "no-new-privileges", "--cap-drop", "ALL",
		"--mount", "type=bind,src=" + fresh + ",dst=" + miseSharedDir,
		"--mount", "type=bind,src=" + folders.installs + ",dst=" + helperInstalledDir + ",readonly",
		"-e", "MISE_DATA_DIR=" + miseSharedDir + "/data",
		"-e", "MISE_CACHE_DIR=" + miseSharedDir + "/cache",
		"-e", "MISE_SHARED_INSTALL_DIRS=" + helperInstalledDir,
		"-e", "MISE_DISABLE_BACKENDS=" + codeBackends,
		"--pull", "never", "--entrypoint", "mise", image,
		"install", "--shared", miseSharedDir + "/installs",
	}
	for _, version := range versions {
		args = append(args, name+"@"+version)
	}
	ctx, cancel := context.WithTimeout(ctx, runtimeFillTimeout)
	defer cancel()
	if output, err := runCombined(ctx, args...); err != nil {
		return errors.New(outputTail(output, err))
	}
	if err := mergeInstalls(filepath.Join(fresh, "installs"), folders.installs); err != nil {
		return err
	}
	return publishVersionList(filepath.Join(fresh, "cache", toolFolder(name)), filepath.Join(folders.versions, toolFolder(name)))
}

// toolFolder is the folder mise keeps a tool in (installs/, its cache): its name with the backend's
// ":" and a path's "/" as "-" (npm:prettier, npm-prettier).
func toolFolder(name string) string {
	return strings.NewReplacer(":", "-", "/", "-").Replace(name)
}

// runCombined runs docker with args and answers what it wrote to stdout and stderr together.
func runCombined(ctx context.Context, args ...string) ([]byte, error) {
	var output bytes.Buffer
	command := exec.CommandContext(ctx, "docker", args...)
	command.Stdout, command.Stderr = &output, &output
	err := command.Run()
	return output.Bytes(), err
}

// outputTail is the last maxFillOutput bytes of a failed helper's output, else its error.
func outputTail(output []byte, err error) string {
	tail := strings.TrimSpace(string(output))
	if tail == "" {
		return err.Error()
	}
	if len(tail) > maxFillOutput {
		tail = "…" + tail[len(tail)-maxFillOutput:]
	}
	return tail
}

// mergeInstalls moves each tool's entries from source into target: a version folder or file target
// has already is kept, a link (mise's 24 -> ./24.23.0) is replaced, as the fill resolved it last.
func mergeInstalls(source, target string) error {
	tools, err := os.ReadDir(source)
	if errors.Is(err, os.ErrNotExist) {
		return nil
	}
	if err != nil {
		return err
	}
	for _, tool := range tools {
		if !tool.IsDir() {
			continue
		}
		toolTarget := filepath.Join(target, tool.Name())
		if err := os.MkdirAll(toolTarget, 0o755); err != nil {
			return err
		}
		entries, err := os.ReadDir(filepath.Join(source, tool.Name()))
		if err != nil {
			return err
		}
		for _, entry := range entries {
			from, to := filepath.Join(source, tool.Name(), entry.Name()), filepath.Join(toolTarget, entry.Name())
			if entry.Type()&os.ModeSymlink != 0 {
				if err := os.Rename(from, to); err != nil {
					return err
				}
				continue
			}
			if _, err := os.Lstat(to); err == nil {
				continue
			}
			if err := os.Rename(from, to); err != nil {
				return err
			}
		}
	}
	return nil
}

// publishVersionList replaces the cache's version list of a tool (target) with the one the fill
// fetched (source, mise's remote_versions-*.msgpack.z files), each file by a rename.
func publishVersionList(source, target string) error {
	matches, err := filepath.Glob(filepath.Join(source, "remote_versions-*"))
	if err != nil || len(matches) == 0 {
		return err
	}
	if err := os.MkdirAll(target, 0o755); err != nil {
		return err
	}
	for _, match := range matches {
		data, err := os.ReadFile(match)
		if err != nil {
			return err
		}
		if err := writeFileAtomically(filepath.Join(target, filepath.Base(match)), data, 0o644); err != nil {
			return err
		}
	}
	return nil
}

// writeFileAtomically writes data to path through a file beside it, renamed over it.
func writeFileAtomically(path string, data []byte, mode os.FileMode) error {
	file, err := os.CreateTemp(filepath.Dir(path), ".write-")
	if err != nil {
		return err
	}
	defer os.Remove(file.Name())
	if _, err := file.Write(data); err != nil {
		file.Close()
		return err
	}
	if err := file.Close(); err != nil {
		return err
	}
	if err := os.Chmod(file.Name(), mode); err != nil {
		return err
	}
	return os.Rename(file.Name(), path)
}

// runtimeFiller fills the cache with one runtime a sandbox's run asks for (uisession.RuntimePath),
// with the run's image, as Create fills the manifest's.
type runtimeFiller struct {
	driver *Driver
	image  string
}

func (f runtimeFiller) Fill(ctx context.Context, tool, version string) error {
	return f.driver.fillRuntimes(ctx, f.image, map[string]string{tool: version})
}
