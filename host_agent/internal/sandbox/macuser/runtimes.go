//go:build !windows

package macuser

import (
	"bytes"
	"context"
	_ "embed"
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"text/template"

	"github.com/tonypine/symphony/host_agent/internal/sandbox/runtimecache"
)

// The host's runtime cache (package runtimecache) on a Mac. macOS has no containers to fill it in
// and no mounts to show a sandbox a folder at another path, so:
//
//   - The sandboxes read mise's own system folders, where mise looks without any variable:
//     MiseShared (/usr/local/share/mise: installs/ and versions/) and MiseSystemConfig (/etc/mise,
//     whose config.toml turns prefer_offline on). The runner's start copies versions/ into the
//     sandbox user's mise cache (runnerScript).
//   - A fill's mise installs into a fresh folder of RuntimeRoot/store, which is kept once the fill
//     succeeded, root's and read-only, and cloned into MiseShared/installs (runtimecache's Linked):
//     a runtime is never moved, so a path mise wrote into it stays true. Every sandbox's profile
//     reads the store.
//   - The fill runs as RuntimeFillUser, a hidden account with no password, no admin and a group of
//     its own, that owns nothing but the fill's fresh folder while the fill runs, started as the
//     runner is (`launchctl asuser`, the agent's as-user) under a Seatbelt profile of its own
//     (fill.sb.tmpl): it reads the system's tools and the cache, writes its fresh folder alone, and
//     only the host's mise binary itself, by its path, reaches the network. A runtime's own code
//     that mise runs at install (node -v, a build) runs with no network, as the fill account,
//     reaching nothing it could hand on. Once mise ends, the account's processes are killed and
//     the fresh folder is made root's before the cache reads it; a link the fill made is never
//     followed.
//   - A registry name is looked up the same way, with no network at all.
//
// A fill installs only with backends that download and unpack a published artifact, with names
// and versions held to an allow list (runtimecache.CheckRuntime), as on Linux.

// RuntimeFillUser is the account runtime fills run as. Its name does not start with userPrefix:
// Remove never deletes it.
const RuntimeFillUser = "symphony-runtimes"

// runtimeFillHome is the fill account's home: it has none (each fill's HOME is its fresh folder).
const runtimeFillHome = "/var/empty"

//go:embed fill.sb.tmpl
var fillProfileTemplate string

var fillProfileText = template.Must(template.New("fill").Funcs(template.FuncMap{"q": quote}).Parse(fillProfileTemplate))

// FillProfile is what a fill's Seatbelt profile says: the fresh folder (read and written), the
// other paths read (and started from), the Mach services reached, the mise binary by its resolved
// path, and whether that binary reaches the network.
type FillProfile struct {
	Fresh    string
	Reads    []string
	Services []string
	Mise     string
	Network  bool
}

// RenderFill is profile's Seatbelt text. A path with a quote, a backslash or a line break is
// refused.
func RenderFill(profile FillProfile) (string, error) {
	if profile.Fresh == "" || !filepath.IsAbs(profile.Mise) {
		return "", errors.New("a fill's profile needs its folder and mise's absolute path")
	}
	profile.Reads = append([]string{profile.Fresh}, profile.Reads...)
	for _, path := range append(append([]string{profile.Mise}, profile.Reads...), profile.Services...) {
		if strings.ContainsAny(path, "\"\\\n\r") {
			return "", errors.New("a fill's path holds a quote, a backslash or a line break")
		}
	}
	var text strings.Builder
	if err := fillProfileText.Execute(&text, profile); err != nil {
		return "", err
	}
	return text.String(), nil
}

// runtimeStore is where the fills' folders are kept.
func (d *Driver) runtimeStore() string { return filepath.Join(d.RuntimeRoot, "store") }

// sandboxReads are what every sandbox reads besides its home: the system's (systemReads), the
// runtime cache's store, which the shared installs link into, and the UI adapter cache, whose
// browser a coding run's commands start (read and exec, never write).
func (d *Driver) sandboxReads() []string {
	reads := append(systemReads(d.RunnerRoot, d.MiseShared), resolve(d.runtimeStore()))
	if d.AdapterRoot != "" {
		reads = append(reads, resolve(d.AdapterRoot))
	}
	return reads
}

// runtimeCache is the driver's cache, made at its first use.
func (d *Driver) runtimeCache() *runtimecache.Cache {
	d.runtimesMu.Lock()
	defer d.runtimesMu.Unlock()
	if d.runtimes == nil {
		d.runtimes = &runtimecache.Cache{
			Shared:  d.MiseShared,
			Config:  d.MiseSystemConfig,
			Filled:  filepath.Join(d.RuntimeRoot, "filled"),
			Filling: d.runtimeStore(),
			Linked:  true,
			Log:     d.Log,
		}
	}
	return d.runtimes
}

// fillRuntimes installs into the cache every runtime of runtimes (name -> version) not filled yet.
func (d *Driver) fillRuntimes(ctx context.Context, runtimes map[string]string) error {
	if d.oneAccount != nil {
		return d.oneAccount.FillRuntimes(ctx, runtimes)
	}
	if len(runtimes) == 0 {
		return nil
	}
	if err := rootDir(d.RuntimeRoot, 0o755); err != nil {
		return err
	}
	return d.runtimeCache().Fill(ctx, fillInstaller{driver: d}, runtimes)
}

// runtimeFiller fills the cache with one runtime a sandbox's run asks for (uisession.RuntimePath),
// as Create fills the manifest's.
type runtimeFiller struct{ driver *Driver }

func (f runtimeFiller) Fill(ctx context.Context, tool, version string) error {
	return f.driver.fillRuntimes(ctx, map[string]string{tool: version})
}

// fillInstaller runs a fill's mise as RuntimeFillUser under its profile.
type fillInstaller struct{ driver *Driver }

func (f fillInstaller) Registry(ctx context.Context, name string) ([]byte, error) {
	d := f.driver
	fresh, err := os.MkdirTemp(d.runtimeStore(), "registry-")
	if err != nil {
		return nil, err
	}
	defer os.RemoveAll(fresh)
	var stdout bytes.Buffer
	if err := d.runFillMise(ctx, fresh, false, nil, &stdout, io.Discard, "registry", "--json", name); err != nil {
		return nil, err
	}
	return stdout.Bytes(), nil
}

func (f fillInstaller) Install(ctx context.Context, fresh, name string, versions []string, dependencies map[string]string) ([]byte, error) {
	d := f.driver
	args := []string{"install", "--shared", filepath.Join(fresh, "installs")}
	for _, version := range versions {
		args = append(args, name+"@"+version)
	}
	var output bytes.Buffer
	if err := d.runFillMise(ctx, fresh, true, runtimecache.DependencyEnv(dependencies), &output, &output, args...); err != nil {
		return output.Bytes(), err
	}
	// The fill's folder becomes the cache's: root's, read by all, written by no one.
	if _, err := d.run(ctx, d.Tools.Chown, "-R", "0:0", fresh); err != nil {
		return output.Bytes(), err
	}
	if _, err := d.run(ctx, d.Tools.Chmod, "-R", "u+rwX,go+rX,go-w", fresh); err != nil {
		return output.Bytes(), err
	}
	return output.Bytes(), nil
}

// runFillMise runs the host's mise with args as RuntimeFillUser, in fresh, under the fill's
// profile (with the network for mise alone when network), with env added to the fill's own, with
// stdout and stderr, then kills whatever the fill account left running.
func (d *Driver) runFillMise(ctx context.Context, fresh string, network bool, env []string, stdout, stderr io.Writer, args ...string) error {
	account, err := d.runtimeFillAccount(ctx)
	if err != nil {
		return err
	}
	mise, err := filepath.EvalSymlinks(d.Tools.Mise)
	if err != nil {
		return fmt.Errorf("the host's mise: %w", err)
	}
	home, temporary := filepath.Join(fresh, "home"), filepath.Join(fresh, "tmp")
	for _, folder := range []string{home, temporary} {
		if err := os.Mkdir(folder, 0o700); err != nil {
			return err
		}
	}
	if _, err := d.run(ctx, d.Tools.Chown, "-R", account.owner(), fresh); err != nil {
		return err
	}
	profile, err := RenderFill(FillProfile{
		Fresh:    resolve(fresh),
		Reads:    append(d.sandboxReads(), resolve(d.MiseSystemConfig)),
		Services: runnerServices,
		Mise:     mise,
		Network:  network,
	})
	if err != nil {
		return err
	}
	profilePath := fresh + ".sb"
	if err := writeProfile(profilePath, profile); err != nil {
		return err
	}
	defer os.Remove(profilePath)
	defer d.killFillProcesses(account)
	argv := append([]string{"asuser", account.uid}, d.AsUser...)
	argv = append(argv, account.uid, account.gid, "--", d.Tools.SandboxExec, "-f", profilePath, mise)
	command := exec.CommandContext(ctx, d.Tools.Launchctl, append(argv, args...)...)
	command.Dir = fresh
	command.Env = []string{
		"HOME=" + home, "USER=" + account.name, "LOGNAME=" + account.name, "PATH=" + searchPath,
		"LANG=en_US.UTF-8",
		"MISE_DATA_DIR=" + filepath.Join(fresh, "data"),
		"MISE_CACHE_DIR=" + filepath.Join(fresh, "cache"),
		"MISE_CONFIG_DIR=" + filepath.Join(fresh, "config"),
		// The fill's own installs come first: mise makes a tool's links (latest, 28 -> ./28.0) only
		// in its shared install folders, and repairs them in each of those it reads; the cache's
		// shared installs are read-only to the fill, so a runtime is published with its links made.
		"MISE_SHARED_INSTALL_DIRS=" + filepath.Join(fresh, "installs") + ":" + d.runtimeCache().Installs(),
		"MISE_DISABLE_BACKENDS=" + runtimecache.CodeBackends,
	}
	command.Env = append(command.Env, temporaryEnv(temporary)...)
	command.Env = append(append(command.Env, runtimecache.FillSettings...), env...)
	command.Stdout, command.Stderr = stdout, stderr
	return command.Run()
}

// killFillProcesses ends whatever the fill account still runs: nothing a fill started outlives it.
func (d *Driver) killFillProcesses(account account) {
	ctx, cancel := context.WithTimeout(context.Background(), controlTimeout)
	defer cancel()
	if err := d.endAccountProcesses(ctx, account); err != nil {
		d.Log.Printf("runtime fill: the fill account's processes: %v", err)
	}
}

// runtimeFillAccount is RuntimeFillUser, made the first time a fill needs it.
func (d *Driver) runtimeFillAccount(ctx context.Context) (account, error) {
	d.runtimesMu.Lock()
	defer d.runtimesMu.Unlock()
	user, found, err := d.lookup(ctx, RuntimeFillUser)
	if err != nil {
		return account{}, err
	}
	if !found {
		if user, err = d.addAccount(ctx, RuntimeFillUser, "Symphony runtime fills", runtimeFillHome); err != nil {
			return account{}, err
		}
	}
	return d.ownGroup(ctx, user)
}
