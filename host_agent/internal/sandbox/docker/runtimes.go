package docker

import (
	"bytes"
	"context"
	"os"
	"os/exec"
	"path/filepath"

	"github.com/tonypine/symphony/host_agent/internal/sandbox/runtimecache"
)

// The host's runtime cache (package runtimecache) lives in RuntimeRoot. A fill's mise runs in a
// short-lived helper container from the run's own image (so mise, libc and the architecture are the
// sandbox's), on Docker's default network, with only a folder of the cache mounted: its fresh
// folder, mounted where the sandboxes see the cache, so what mise writes into a runtime keeps its
// paths once it is moved into the cache. Every sandbox mounts the cache read-only:
//
//   - RuntimeRoot/mise at /usr/local/share/mise (miseSharedDir): mise's system shared folder,
//     installs/ and versions/;
//   - RuntimeRoot/config at /etc/mise (miseSystemConfigDir): mise's system config.
//
// A registry name is looked up in a container from the run's image with no network and nothing
// mounted.
const (
	miseSharedDir       = "/usr/local/share/mise"
	miseSystemConfigDir = "/etc/mise"
	// helperInstalledDir is where a fill's helper sees the cache's installs (MISE_SHARED_INSTALL_DIRS),
	// so it installs only what is not there yet.
	helperInstalledDir = "/opt/symphony/installed"
	// erlangPrecompiledOS is the builds.hex.pm target a fill's erlang is unpacked from: mise has
	// published erlang builds for Ubuntu releases alone and compiles erlang on any other system, the
	// run image's Debian bookworm included. Ubuntu 22.04's builds link against a glibc no newer than
	// bookworm's and against the OpenSSL 3 and ncurses 6 the image carries.
	erlangPrecompiledOS = "ubuntu-22.04"
)

// runtimeCache is the driver's cache in RuntimeRoot, made at its first use.
func (d *Driver) runtimeCache() *runtimecache.Cache {
	d.runtimeMu.Lock()
	defer d.runtimeMu.Unlock()
	if d.runtimes == nil {
		d.runtimes = &runtimecache.Cache{
			Shared:  filepath.Join(d.RuntimeRoot, "mise"),
			Config:  filepath.Join(d.RuntimeRoot, "config"),
			Filled:  filepath.Join(d.RuntimeRoot, "filled"),
			Filling: filepath.Join(d.RuntimeRoot, "filling"),
			Log:     d.Log,
		}
	}
	return d.runtimes
}

// runtimeMountArgs are the sandbox's read-only mounts of the runtime cache.
func (d *Driver) runtimeMountArgs(cache *runtimecache.Cache) []string {
	return []string{
		"--mount", "type=bind,src=" + cache.Shared + ",dst=" + miseSharedDir + ",readonly",
		"--mount", "type=bind,src=" + cache.Config + ",dst=" + miseSystemConfigDir + ",readonly",
	}
}

// fillRuntimes installs into the cache every runtime of runtimes (name -> version) not filled yet,
// with image.
func (d *Driver) fillRuntimes(ctx context.Context, image string, runtimes map[string]string) error {
	cache := d.runtimeCache()
	return cache.Fill(ctx, helperInstaller{image: image, installed: cache.Installs()}, runtimes)
}

// helperInstaller runs a fill's mise in helper containers from image.
type helperInstaller struct {
	image     string
	installed string
}

func (h helperInstaller) Registry(ctx context.Context, name string) ([]byte, error) {
	return run(ctx, nil, nil, "run", "--rm", "--network", "none", "--security-opt", "no-new-privileges", "--cap-drop", "ALL",
		"--pull", "never", "--entrypoint", "mise", h.image, "registry", "--json", name)
}

func (h helperInstaller) Install(ctx context.Context, fresh, name string, versions []string, dependencies map[string]string) ([]byte, error) {
	// The helper runs as the image's user, whose uid the host does not know.
	if err := os.Chmod(fresh, 0o777); err != nil {
		return nil, err
	}
	args := []string{
		"run", "--rm", "--label", "symphony.runtime-fill=" + name,
		"--security-opt", "no-new-privileges", "--cap-drop", "ALL",
		"--mount", "type=bind,src=" + fresh + ",dst=" + miseSharedDir,
		"--mount", "type=bind,src=" + h.installed + ",dst=" + helperInstalledDir + ",readonly",
		"-e", "MISE_DATA_DIR=" + miseSharedDir + "/data",
		"-e", "MISE_CACHE_DIR=" + miseSharedDir + "/cache",
		"-e", "MISE_SHARED_INSTALL_DIRS=" + helperInstalledDir,
		"-e", "MISE_DISABLE_BACKENDS=" + runtimecache.CodeBackends,
		"-e", "MISE_ERLANG_PRECOMPILED_OS=" + erlangPrecompiledOS,
	}
	for _, setting := range append(append([]string{}, runtimecache.FillSettings...), runtimecache.DependencyEnv(dependencies)...) {
		args = append(args, "-e", setting)
	}
	args = append(args, "--pull", "never", "--entrypoint", "mise", h.image, "install", "--shared", miseSharedDir+"/installs")
	for _, version := range versions {
		args = append(args, name+"@"+version)
	}
	return runCombined(ctx, args...)
}

// runCombined runs docker with args and answers what it wrote to stdout and stderr together.
func runCombined(ctx context.Context, args ...string) ([]byte, error) {
	var output bytes.Buffer
	command := exec.CommandContext(ctx, "docker", args...)
	command.Stdout, command.Stderr = &output, &output
	err := command.Run()
	return output.Bytes(), err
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
