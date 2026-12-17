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
// path), or kept where it was installed and cloned into the shared installs (Linked true: a host
// that cannot mount the fresh folder at the shared path keeps the paths mise wrote into a runtime
// true by never moving it). A clone, not a link: mise takes a version folder that is a link for an
// alias of another version (its 24 -> ./24.23.0) and gives it no bin paths of its own, so a
// runtime whose programs are not in <version>/bin (an aqua package's) would not be on the PATH.
//
// A fill runs, for the tool asked, the versions asked of it before too (Filled), so the version list
// it publishes resolves each of them to a version that is installed. Fills of one tool run one at a
// time; a request already filled costs no install and no network.
//
// A runtime whose install runs another runtime (mise checks elixir with `elixir --version`, which
// runs erlang's erl) is filled after it, and its fill names to mise the version of the other the run
// asks for (DependencyEnv, MISE_ERLANG_VERSION=28), whether this fill installed it or the cache had
// it: mise then finds it in the shared installs and puts it on the PATH of what it runs at install.
// A PATH of the fill's own would not do: mise builds the PATH of its install check itself and drops
// it. Which runtime runs which is InstallDependencies, mise's own (a core backend's dependencies),
// which no mise command lists.
package runtimecache

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"log"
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

// FillSettings are the mise settings every fill runs with: erlang is unpacked from a published
// build, never compiled (kerl builds it from source, code a fill must not run, with a compiler a
// sandbox's image does not have); and a fill is online, whatever the system config the sandboxes
// read says (prefer_offline, which a Mac's fill reads too, gives a version list 3 seconds, too
// few for a first connection: on a Mac, the first after the last fill's processes were ended).
var FillSettings = []string{"MISE_ERLANG_COMPILE=false", "MISE_PREFER_OFFLINE=false"}

// InstallDependencies are, for a tool, the tools its install runs: mise's core backends'
// dependencies (elixir's install checks itself with erl).
var InstallDependencies = map[string][]string{"elixir": {"erlang"}}

// Installer runs a fill's mise the driver's way.
type Installer interface {
	// Registry answers `mise registry --json <name>`, asked with no network.
	Registry(ctx context.Context, name string) ([]byte, error)
	// Install has mise install name at each of versions into fresh: the runtimes in fresh/installs,
	// the version lists it fetched in fresh/cache. dependencies are the runtimes (tool -> version),
	// in the cache already, that name's install runs, which mise is told of with DependencyEnv. It
	// answers what mise wrote, stdout and stderr together. ctx is bounded by FillTimeout.
	Install(ctx context.Context, fresh, name string, versions []string, dependencies map[string]string) ([]byte, error)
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
	// Linked keeps a fill's folder in Filling, readable by every sandbox, and clones its runtimes
	// into the shared installs; else they are moved into the shared installs.
	Linked bool
	// Log gets what a fill made that is left out; nothing is logged when nil.
	Log *log.Logger

	mu    sync.Mutex
	locks map[string]chan struct{}
	// repaired says the shared installs' version links of an earlier agent are clones now
	// (repairLinks).
	repaired bool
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
	if err := c.repairLinks(); err != nil {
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
// filled yet, each after the runtimes of runtimes its install runs (InstallDependencies), else in
// the names' order. A runtime it may not install, or one whose fill failed, is a
// sandbox.RuntimeError.
func (c *Cache) Fill(ctx context.Context, installer Installer, runtimes map[string]string) error {
	for name, version := range runtimes {
		if err := CheckRuntime(name, version); err != nil {
			return err
		}
	}
	if err := c.Prepare(); err != nil {
		return err
	}
	for _, name := range FillOrder(runtimes) {
		// core:node is node: one tool, one cache folder, one list of filled versions.
		tool := strings.TrimPrefix(name, "core:")
		if err := c.fillRuntime(ctx, installer, tool, runtimes[name], dependencyVersions(tool, runtimes)); err != nil {
			return err
		}
	}
	return nil
}

// FillOrder is the names of runtimes (name -> version) in the order they are filled: each after
// the runtimes of runtimes its install runs (InstallDependencies), else in the names' order.
func FillOrder(runtimes map[string]string) []string {
	names := make([]string, 0, len(runtimes))
	for name := range runtimes {
		names = append(names, name)
	}
	sort.Strings(names)
	ordered := make([]string, 0, len(names))
	placed := map[string]bool{}
	var place func(name string)
	place = func(name string) {
		if placed[name] {
			return
		}
		placed[name] = true
		for _, dependency := range InstallDependencies[strings.TrimPrefix(name, "core:")] {
			for _, candidate := range names {
				if strings.TrimPrefix(candidate, "core:") == dependency {
					place(candidate)
				}
			}
		}
		ordered = append(ordered, name)
	}
	for _, name := range names {
		place(name)
	}
	return ordered
}

// dependencyVersions are the runtimes of runtimes (name -> version) that tool's install runs, as
// tool -> version.
func dependencyVersions(tool string, runtimes map[string]string) map[string]string {
	dependencies := map[string]string{}
	for _, dependency := range InstallDependencies[tool] {
		for name, version := range runtimes {
			if strings.TrimPrefix(name, "core:") == dependency {
				dependencies[dependency] = version
			}
		}
	}
	return dependencies
}

// DependencyEnv is the environment that tells a fill's mise the version of each of dependencies
// (tool -> version), MISE_<TOOL>_VERSION, in the tools' order: mise finds each in the shared
// installs and puts it on the PATH of what it runs at install.
func DependencyEnv(dependencies map[string]string) []string {
	tools := make([]string, 0, len(dependencies))
	for tool := range dependencies {
		tools = append(tools, tool)
	}
	sort.Strings(tools)
	env := make([]string, 0, len(tools))
	for _, tool := range tools {
		variable := strings.ToUpper(strings.NewReplacer("-", "_", "/", "_", ":", "_", ".", "_").Replace(tool))
		env = append(env, "MISE_"+variable+"_VERSION="+dependencies[tool])
	}
	return env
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
func (c *Cache) fillRuntime(ctx context.Context, installer Installer, name, version string, dependencies map[string]string) error {
	unlock, err := c.lock(ctx, name)
	if err != nil {
		return err
	}
	defer unlock()
	toolFilled := filepath.Join(c.Filled, url.PathEscape(name))
	step := sandbox.InstallStep(name, version)
	if _, err := os.Stat(filepath.Join(toolFilled, url.PathEscape(version))); err == nil {
		sandbox.CachedStep(ctx, step)
		return nil
	}
	end := sandbox.BeginStep(ctx, step)
	err = c.installRuntime(ctx, installer, name, version, toolFilled, dependencies)
	end(err)
	return err
}

// installRuntime installs name at version, beside the versions of it filled before, and records it
// filled in toolFilled.
func (c *Cache) installRuntime(ctx context.Context, installer Installer, name, version, toolFilled string, dependencies map[string]string) error {
	if err := checkBackend(ctx, installer, name); err != nil {
		return err
	}
	versions, err := filledVersions(toolFilled)
	if err != nil {
		return err
	}
	versions = append(versions, version)
	if err := c.install(ctx, installer, name, versions, dependencies); err != nil {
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
func (c *Cache) install(ctx context.Context, installer Installer, name string, versions []string, dependencies map[string]string) error {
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
	if output, err := installer.Install(ctx, fresh, name, versions, dependencies); err != nil {
		return errors.New(OutputTail(output, err))
	}
	placed, err := c.merge(filepath.Join(fresh, "installs"))
	if err != nil {
		return err
	}
	keep = c.Linked && placed > 0
	return c.publishVersionList(filepath.Join(fresh, "cache", ToolFolder(name)), filepath.Join(c.Versions(), ToolFolder(name)))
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

// repairLinks replaces, once per agent, each entry of a Linked cache's shared installs that an
// earlier agent linked to a fill's kept folder with a clone of what it links to (merge), so mise
// gives that version its own bin paths. A link of mise's own (24 -> ./24.23.0) is kept.
func (c *Cache) repairLinks() error {
	c.mu.Lock()
	defer c.mu.Unlock()
	if !c.Linked || c.repaired {
		return nil
	}
	filling := filepath.Clean(c.Filling) + string(filepath.Separator)
	tools, err := os.ReadDir(c.Installs())
	if err != nil {
		return err
	}
	for _, tool := range tools {
		folder := filepath.Join(c.Installs(), tool.Name())
		entries, err := os.ReadDir(folder)
		if err != nil {
			continue
		}
		for _, entry := range entries {
			link := filepath.Join(folder, entry.Name())
			target, err := os.Readlink(link)
			if err != nil || !strings.HasPrefix(filepath.Clean(target), filling) {
				continue
			}
			if err := replaceWithClone(target, link); err != nil {
				return fmt.Errorf("replacing the link %s with a clone of %s: %w", link, target, err)
			}
		}
	}
	c.repaired = true
	return nil
}

// replaceWithClone puts a clone of target in place of link: made beside it first, so the version
// is missing only between the link's removal and the clone's rename.
func replaceWithClone(target, link string) error {
	beside := filepath.Join(filepath.Dir(link), ".clone-"+filepath.Base(link))
	if err := os.RemoveAll(beside); err != nil {
		return err
	}
	if err := cloneTree(target, beside); err != nil {
		return err
	}
	if err := os.Remove(link); err != nil {
		os.RemoveAll(beside)
		return err
	}
	return os.Rename(beside, link)
}

// merge puts each tool's entries of a fill's installs (source) into the shared installs, and
// answers how many runtimes it placed: a version folder or file the shared installs have already
// is kept; a link (mise's 24 -> ./24.23.0) is moved, replacing the one there, as the fill resolved
// it last; any other entry is moved, or cloned from where it is when Linked.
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
				place = cloneTree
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
// fetched (source, mise's remote_versions-*.msgpack.z files), each file by a rename. Only plain
// files with no other name are read (readMade): a link the fill made is left, and said in the log.
func (c *Cache) publishVersionList(source, target string) error {
	matches, err := filepath.Glob(filepath.Join(source, "remote_versions-*"))
	if err != nil || len(matches) == 0 {
		return err
	}
	if err := os.MkdirAll(target, 0o755); err != nil {
		return err
	}
	for _, match := range matches {
		data, err := readMade(source, filepath.Base(match))
		if err != nil {
			if c.Log != nil {
				c.Log.Printf("runtime cache: a version list is not published: %v", err)
			}
			continue
		}
		if err := WriteFileAtomically(filepath.Join(target, filepath.Base(match)), data, 0o644); err != nil {
			return err
		}
	}
	return nil
}

// maxVersionList bounds one version list.
const maxVersionList = 16 << 20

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
