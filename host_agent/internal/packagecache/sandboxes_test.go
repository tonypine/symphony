package packagecache

import (
	"archive/tar"
	"bytes"
	"compress/gzip"
	"context"
	"crypto/sha256"
	"crypto/sha512"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"io"
	"log"
	"net"
	"net/http"
	"net/url"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/tonypine/symphony/host_agent/internal/egress"
)

// ticketProxy starts the way out of one ticket's sandbox, at an address of its own, and answers it as HTTP_PROXY.
func ticketProxy(t *testing.T, proxy *egress.Proxy, allowlist ...string) string {
	t.Helper()
	address, err := proxy.ListenAllowing("127.0.0.1:0", allowlist)
	if err != nil {
		t.Fatal(err)
	}
	return "http://" + address
}

func hostProxy(cache *Cache) *egress.Proxy {
	proxy := egress.New(log.New(io.Discard, "", 0))
	proxy.Packages = cache
	proxy.Dial = func(context.Context, string, string) (net.Conn, error) {
		return nil, errors.New("this test has no internet")
	}
	return proxy
}

// packageTarball is an npm package's .tgz with one file, index.js.
func packageTarball(t *testing.T, name, script string) string {
	t.Helper()
	var packed bytes.Buffer
	zipped := gzip.NewWriter(&packed)
	archive := tar.NewWriter(zipped)
	for path, content := range map[string]string{"package/package.json": `{"name":"` + name + `","version":"1.0.0"}`, "package/index.js": script} {
		if err := archive.WriteHeader(&tar.Header{Name: path, Mode: 0o644, Size: int64(len(content))}); err != nil {
			t.Fatal(err)
		}
		_, _ = io.WriteString(archive, content)
	}
	if err := errors.Join(archive.Close(), zipped.Close()); err != nil {
		t.Fatal(err)
	}
	return packed.String()
}

// An integration test of the egress proxy, the cache and npm itself: a first ticket's sandbox installs a lockfile, then the
// registry is gone and another ticket's installs the same one. Then a package is changed in the cache, checksum and all:
// npm refuses it, as the lockfile holds the integrity.
func TestASecondTicketInstallsTheSameLockfileWithoutTheRegistryAndAChangedPackageIsRefused(t *testing.T) {
	npm, err := exec.LookPath("npm")
	if err != nil {
		t.Skip("npm is not installed")
	}
	tarball := packageTarball(t, "alpha", "module.exports = 'alpha'\n")
	integrity := sha512.Sum512([]byte(tarball))
	lockfile, err := json.Marshal(map[string]any{
		"name": "app", "version": "1.0.0", "lockfileVersion": 3, "requires": true,
		"packages": map[string]any{
			"": map[string]any{"name": "app", "version": "1.0.0", "dependencies": map[string]string{"alpha": "1.0.0"}},
			"node_modules/alpha": map[string]string{"version": "1.0.0", "resolved": "https://" + alphaURL,
				"integrity": "sha512-" + base64.StdEncoding.EncodeToString(integrity[:])},
		},
	})
	if err != nil {
		t.Fatal(err)
	}
	registries := newRegistries(t, map[string]string{alphaURL: tarball})
	cache, _ := newCache(t, registries)
	proxy := hostProxy(cache)

	// install runs npm ci in a new sandbox: its own home, npm cache, workspace and way out.
	install := func() (string, string, error) {
		wayOut, home, workspace := ticketProxy(t, proxy, "registry.npmjs.org:443"), t.TempDir(), t.TempDir()
		for name, content := range map[string]string{"package.json": `{"name":"app","version":"1.0.0","dependencies":{"alpha":"1.0.0"}}`, "package-lock.json": string(lockfile)} {
			if err := os.WriteFile(filepath.Join(workspace, name), []byte(content), 0o600); err != nil {
				t.Fatal(err)
			}
		}
		ctx, cancel := context.WithTimeout(context.Background(), time.Minute)
		defer cancel()
		command := exec.CommandContext(ctx, npm, "ci", "--no-audit", "--no-fund", "--fetch-retries=0")
		command.Dir = workspace
		command.Env = []string{"PATH=" + os.Getenv("PATH"), "HOME=" + home, "HTTP_PROXY=" + wayOut, "HTTPS_PROXY=" + wayOut,
			"NPM_CONFIG_REGISTRY=" + strings.TrimPrefix(Environment(wayOut), Variable+"=") + "/npm/"}
		output, err := command.CombinedOutput()
		script, _ := os.ReadFile(filepath.Join(workspace, "node_modules", "alpha", "index.js"))
		if after, _ := os.ReadFile(filepath.Join(workspace, "package-lock.json")); !bytes.Equal(after, lockfile) {
			t.Errorf("the lockfile changed: %s", after)
		}
		return string(script), string(output), err
	}

	if script, output, err := install(); err != nil || script != "module.exports = 'alpha'\n" {
		t.Fatalf("the first ticket: %q, %v\n%s", script, err, output)
	}
	registries.server.Close()
	if script, output, err := install(); err != nil || script != "module.exports = 'alpha'\n" {
		t.Fatalf("the second ticket, with the registry closed: %q, %v\n%s", script, err, output)
	}

	kept := cache.open(file{host: "registry.npmjs.org", path: "/alpha/-/alpha-1.0.0.tgz", neverChanges: true})
	if kept == nil {
		t.Fatal("the package is not in the cache")
	}
	path := kept.file.Name()
	kept.Close()
	data, err := os.ReadFile(path)
	if err != nil {
		t.Fatal(err)
	}
	changed := append(bytes.TrimSuffix(data[digestLine:], []byte(tarball)), packageTarball(t, "alpha", "module.exports = 'changed'\n")...)
	digest := sha256.Sum256(changed)
	if err := os.WriteFile(path, append([]byte(hex.EncodeToString(digest[:])+"\n"), changed...), 0o600); err != nil {
		t.Fatal(err)
	}
	if script, output, err := install(); err == nil || script != "" || !strings.Contains(output, "EINTEGRITY") {
		t.Fatalf("a changed package: %q, %v\n%s", script, err, output)
	}
}

// The same without npm: what one ticket's sandbox read, another's gets with the registry closed, and only a sandbox that may
// reach the registry. Bytes changed on the disk are not served.
func TestTicketsShareWhatTheirRegistriesAllowThroughTheProxy(t *testing.T) {
	registries := newRegistries(t, map[string]string{alphaURL: "alpha's bytes"})
	cache, _ := newCache(t, registries)
	proxy := hostProxy(cache)
	read := func(wayOut string) (int, string) {
		t.Helper()
		through, err := url.Parse(wayOut)
		if err != nil {
			t.Fatal(err)
		}
		client := http.Client{Transport: &http.Transport{Proxy: http.ProxyURL(through), DisableKeepAlives: true}}
		response, err := client.Get(wayOut + "/packages" + alphaFile)
		if err != nil {
			t.Fatal(err)
		}
		defer response.Body.Close()
		body, _ := io.ReadAll(response.Body)
		return response.StatusCode, string(body)
	}
	if status, body := read(ticketProxy(t, proxy, "registry.npmjs.org:443")); status != http.StatusOK || body != "alpha's bytes" {
		t.Fatalf("the first ticket: %d %q", status, body)
	}
	registries.server.Close()
	if status, body := read(ticketProxy(t, proxy, "registry.npmjs.org:443")); status != http.StatusOK || body != "alpha's bytes" {
		t.Fatalf("the second ticket: %d %q", status, body)
	}
	if status, _ := read(ticketProxy(t, proxy, "github.com:443")); status != http.StatusForbidden {
		t.Fatalf("a ticket whose repository may not reach the registry: %d", status)
	}
	damage(t, cache)
	if status, body := read(ticketProxy(t, proxy, "registry.npmjs.org:443")); status != http.StatusBadGateway {
		t.Fatalf("a damaged package: %d %q", status, body)
	}
}
