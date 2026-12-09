// Package runtimecache is a host's runtime cache, the part every sandbox driver shares: the
// repositories' runtimes (the manifest's toolchain runtimes, name -> version, which the runner
// installs with `mise install <name>@<version>` at prepare) are installed once per host, outside
// every sandbox, since a sandbox's only way out (the egress proxy) does not reach the runtimes'
// download hosts. Before a run's sandbox starts, the driver fills what the run needs and is not
// there yet, and every sandbox reads the cache, never writes it:
//
//   - Shared is mise's system shared folder as the sandboxes see it: installs/ is mise's shared
//     installs, which mise always reads, so a runtime there is installed for the sandbox; versions/
//     is the version list of each tool as the last fill saw it (mise's remote_versions cache files),
//     which the runner's start copies into the sandbox user's mise cache, so mise resolves a fuzzy
//     version (node@24) to the version the fill installed without asking the network;
//   - Config is mise's system config folder, whose config.toml turns prefer_offline on, so a cached
//     version list is used however old it is.
//
// Both are files, not environment variables: the runner runs prepare's commands with only the agent
// environment (SymphonyElixir.AgentEnv), which drops every MISE_ variable.
//
// A fill installs only with backends that download and unpack a published artifact (core, aqua,
// ubi, github: installBackends); a runtime whose backend runs code at install is refused, a
// registry name (pnpm) by the backend mise's own registry gives it first. Names and versions are
// held to an allow list, so no tool option, version prefix or shell syntax reaches mise.
//
// How a fill's mise runs is the driver's (an Installer): Linux runs it in a helper container,
// macOS as an unprivileged account under a Seatbelt profile. The cache only asks it to install
// into a fresh folder, and publishes what it installed only once the install succeeded: moved into
// the shared installs (Linked false: the helper saw the fresh folder at the shared folder's own
// path), or kept where it was installed and linked from the shared installs (Linked true: a host
// that cannot mount the fresh folder at the shared path keeps the paths mise wrote into a runtime
// true by never moving it).
//
// A fill runs, for the tool asked, the versions asked of it before too (Filled), so the version list
// it publishes resolves each of them to a version that is installed. Fills of one tool run one at a
// time; a request already filled costs no install and no network.
package runtimecache

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"net/url"
	"os"
	"path/filepath"
	"regexp"
	"sort"
	"strings"
	"sync"
	"time"

	"github.com/tonypine/symphony/host_agent/internal/sandbox"
)

const (
	// FillTimeout bounds a fill, as the runner bounds its own `mise install`.
	FillTimeout = 30 * time.Minute
	// MaxFillOutput bounds what of a failed fill's output its reason carries.
	MaxFillOutput = 2048
	// SystemConfig is the sandboxes' mise system config.
	SystemConfig = "# Written by the Symphony host agent: a sandbox's runtimes come from the host's runtime cache.\n[settings]\nprefer_offline = true\n"
	// CodeBackends are the backends known to run code at install, which a fill's mise may not fall
	// back to (MISE_DISABLE_BACKENDS) when the backend a registry name was checked with is not usable.
	CodeBackends = "npm,cargo,go,pipx,gem,asdf,vfox,spm,dotnet,conda,packslip"
)

// Installer runs a fill's mise the driver's way.
type Installer interface {
	// Registry answers `mise registry --json <name>`, asked with no network.
	Registry(ctx context.Context, name string) ([]byte, error)
	// Install has mise install name at each of versions into fresh: the runtimes in fresh/installs,
	// the version lists it fetched in fresh/cache. It answers what mise wrote, stdout and stderr
	// together. ctx is bounded by FillTimeout.
	Install(ctx context.Context, fresh, name string, versions []string) ([]byte, error)
}

// Cache is a host's runtime cache.
type Cache struct {
	// Shared is mise's system shared folder as the sandboxes read it: installs/ and versions/.
	Shared string
	// Config is mise's system config folder as the sandboxes read it: config.toml.
	Config string
	// Filled is the agent's own: a folder per tool, a file per version filled.
	Filled string
	// Filling holds the fills' fresh folders: each is removed once its fill ends, unless Linked.
	Filling string
	// Linked keeps a fill's folder in Filling, readable by every sandbox, and links the shared
	// installs to its runtimes; else they are moved into the shared installs.
	Linked bool

	mu    sync.Mutex
	locks map[string]chan struct{}
}

// Installs is mise's shared installs.
func (c *Cache) Installs() string { return filepath.Join(c.Shared, "installs") }

// Versions is the version lists the sandboxes' runner copies into its mise cache.
func (c *Cache) Versions() string { return filepath.Join(c.Shared, "versions") }

// Prepare makes the cache's folders and the sandboxes' mise config. A config file Symphony did not
// write is refused, never replaced.
func (c *Cache) Prepare() error {
	readable := os.FileMode(0o755)
	filling := os.FileMode(0o700)
	if c.Linked {
		filling = readable
	}
	for _, folder := range []string{c.Shared, c.Installs(), c.Versions(), c.Config} {
		if err := os.MkdirAll(folder, readable); err != nil {
			return err
		}
	}
	if err := os.MkdirAll(c.Filled, 0o700); err != nil {
		return err
	}
	if err := os.MkdirAll(c.Filling, filling); err != nil {
		return err
	}
	configFile := filepath.Join(c.Config, "config.toml")
	current, err := os.ReadFile(configFile)
	switch {
	case err == nil && string(current) == SystemConfig:
		return nil
	case err == nil && !strings.HasPrefix(string(current), strings.SplitN(SystemConfig, "\n", 2)[0]):
		return fmt.Errorf("mise's system config %s is not Symphony's: move it away so the runtime cache can write its own", configFile)
	case err != nil && !errors.Is(err, os.ErrNotExist):
		return err
	}
	return WriteFileAtomically(configFile, []byte(SystemConfig), 0o644)
}

// Fill installs into the cache, with installer, every runtime of runtimes (name -> version) not
// filled yet, in the names' order. A runtime it may not install, or one whose fill failed, is a
// sandbox.RuntimeError.
func (c *Cache) Fill(ctx context.Context, installer Installer, runtimes map[string]string) error {
	names := make([]string, 0, len(runtimes))
	for name := range runtimes {
		names = append(names, name)
	}
	sort.Strings(names)
	for _, name := range names {
		if err := CheckRuntime(name, runtimes[name]); err != nil {
			return err
		}
	}
	if err := c.Prepare(); err != nil {
		return err
	}
	for _, name := range names {
		// core:node is node: one tool, one cache folder, one list of filled versions.
		if err := c.fillRuntime(ctx, installer, strings.TrimPrefix(name, "core:"), runtimes[name]); err != nil {
			return err
		}
	}
	return nil
}

// installBackends are the mise backends a fill may install with: each only downloads and unpacks
// a published artifact. Every other backend (npm:, cargo:, go:, pipx:, gem:, asdf:, vfox:, spm:,
// dotnet:, any backend unknown here) runs code at install, which a fill must not run.
// http: is not one: it fetches whatever address the manifest names.
var installBackends = map[string]bool{"core": true, "aqua": true, "ubi": true, "github": true}

// coreRuntimes are mise's core backends (`mise plugins ls --core`): a bare name of one is core
// without asking mise's registry.
var coreRuntimes = map[string]bool{
	"bun": true, "deno": true, "dotnet": true, "elixir": true, "erlang": true, "go": true, "java": true,
	"node": true, "python": true, "ruby": true, "rust": true, "swift": true, "zig": true,
}

// backendPattern, toolPattern and versionPattern are the characters a runtime's backend, tool
// (after its backend) and version may hold: an allow list, so none of mise's tool options
// (`tool[postinstall=…,url=…]`), version prefixes (ref:, path:) or shell syntax reaches a fill.
var (
	backendPattern = regexp.MustCompile(`^[a-z0-9-]+$`)
	toolPattern    = regexp.MustCompile(`^[A-Za-z0-9._/-]+$`)
	versionPattern = regexp.MustCompile(`^[A-Za-z0-9._+-]+$`)
)

// CheckRuntime refuses, before any install runs, a runtime with a backend a fill may not install
// with, and one whose name or version holds more than the allow lists allow.
func CheckRuntime(name, version string) error {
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
// of installer.
func checkBackend(ctx context.Context, installer Installer, name string) error {
	backend, _, explicit := strings.Cut(name, ":")
	switch {
	case explicit:
	case coreRuntimes[name]:
		backend = "core"
	default:
		output, err := installer.Registry(ctx, name)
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
func (c *Cache) fillRuntime(ctx context.Context, installer Installer, name, version string) error {
	unlock, err := c.lock(ctx, name)
	if err != nil {
		return err
	}
	defer unlock()
	toolFilled := filepath.Join(c.Filled, url.PathEscape(name))
	if _, err := os.Stat(filepath.Join(toolFilled, url.PathEscape(version))); err == nil {
		return nil
	}
	if err := checkBackend(ctx, installer, name); err != nil {
		return err
	}
	versions, err := filledVersions(toolFilled)
	if err != nil {
		return err
	}
	versions = append(versions, version)
	if err := c.install(ctx, installer, name, versions); err != nil {
		return &sandbox.RuntimeError{Reason: fmt.Sprintf("could not install %s %s for runs: %v", name, version, err)}
	}
	if err := os.MkdirAll(toolFilled, 0o700); err != nil {
		return err
	}
	return os.WriteFile(filepath.Join(toolFilled, url.PathEscape(version)), nil, 0o600)
}

// lock waits for the fill of name in progress, if any, and answers its own unlock.
func (c *Cache) lock(ctx context.Context, name string) (func(), error) {
	c.mu.Lock()
	if c.locks == nil {
		c.locks = map[string]chan struct{}{}
	}
	lock, ok := c.locks[name]
	if !ok {
		lock = make(chan struct{}, 1)
		c.locks[name] = lock
	}
	c.mu.Unlock()
	select {
	case lock <- struct{}{}:
		return func() { <-lock }, nil
	case <-ctx.Done():
		return nil, ctx.Err()
	}
}

// filledVersions are the versions of a tool filled before, from its folder in Filled.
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

// install has installer install name at each of versions into a fresh folder, then publishes what
// it installed and name's version list. A failure leaves the cache as it was and answers the end of
// mise's output.
func (c *Cache) install(ctx context.Context, installer Installer, name string, versions []string) error {
	fresh, err := os.MkdirTemp(c.Filling, "fill-")
	if err != nil {
		return err
	}
	keep := false
	defer func() {
		if !keep {
			os.RemoveAll(fresh)
		}
	}()
	ctx, cancel := context.WithTimeout(ctx, FillTimeout)
	defer cancel()
	if output, err := installer.Install(ctx, fresh, name, versions); err != nil {
		return errors.New(OutputTail(output, err))
	}
	placed, err := c.merge(filepath.Join(fresh, "installs"))
	if err != nil {
		return err
	}
	keep = c.Linked && placed > 0
	return publishVersionList(filepath.Join(fresh, "cache", ToolFolder(name)), filepath.Join(c.Versions(), ToolFolder(name)))
}

// ToolFolder is the folder mise keeps a tool in (installs/, its cache): its name with the backend's
// ":" and a path's "/" as "-" (npm:prettier, npm-prettier).
func ToolFolder(name string) string {
	return strings.NewReplacer(":", "-", "/", "-").Replace(name)
}

// OutputTail is the last MaxFillOutput bytes of a failed install's output, else its error.
func OutputTail(output []byte, err error) string {
	tail := strings.TrimSpace(string(output))
	if tail == "" {
		return err.Error()
	}
	if len(tail) > MaxFillOutput {
		tail = "…" + tail[len(tail)-MaxFillOutput:]
	}
	return tail
}

// merge puts each tool's entries of a fill's installs (source) into the shared installs, and
// answers how many runtimes it placed: a version folder or file the shared installs have already
// is kept; a link (mise's 24 -> ./24.23.0) is moved, replacing the one there, as the fill resolved
// it last; any other entry is moved, or linked to where it is when Linked.
func (c *Cache) merge(source string) (int, error) {
	tools, err := os.ReadDir(source)
	if errors.Is(err, os.ErrNotExist) {
		return 0, nil
	}
	if err != nil {
		return 0, err
	}
	placed := 0
	for _, tool := range tools {
		if !tool.IsDir() {
			continue
		}
		toolTarget := filepath.Join(c.Installs(), tool.Name())
		if err := os.MkdirAll(toolTarget, 0o755); err != nil {
			return placed, err
		}
		entries, err := os.ReadDir(filepath.Join(source, tool.Name()))
		if err != nil {
			return placed, err
		}
		for _, entry := range entries {
			from, to := filepath.Join(source, tool.Name(), entry.Name()), filepath.Join(toolTarget, entry.Name())
			if entry.Type()&os.ModeSymlink != 0 {
				if err := os.Rename(from, to); err != nil {
					return placed, err
				}
				continue
			}
			if _, err := os.Lstat(to); err == nil {
				continue
			}
			place := os.Rename
			if c.Linked {
				place = os.Symlink
			}
			if err := place(from, to); err != nil {
				return placed, err
			}
			placed++
		}
	}
	return placed, nil
}

// publishVersionList replaces the cache's version list of a tool (target) with the one the fill
// fetched (source, mise's remote_versions-*.msgpack.z files), each file by a rename. Only regular
// files are read: a link the fill made is never followed.
func publishVersionList(source, target string) error {
	matches, err := filepath.Glob(filepath.Join(source, "remote_versions-*"))
	if err != nil || len(matches) == 0 {
		return err
	}
	if err := os.MkdirAll(target, 0o755); err != nil {
		return err
	}
	for _, match := range matches {
		if info, err := os.Lstat(match); err != nil || !info.Mode().IsRegular() {
			continue
		}
		data, err := os.ReadFile(match)
		if err != nil {
			return err
		}
		if err := WriteFileAtomically(filepath.Join(target, filepath.Base(match)), data, 0o644); err != nil {
			return err
		}
	}
	return nil
}

// WriteFileAtomically writes data to path through a file beside it, renamed over it.
func WriteFileAtomically(path string, data []byte, mode os.FileMode) error {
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
