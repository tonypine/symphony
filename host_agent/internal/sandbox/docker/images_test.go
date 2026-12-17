package docker

import (
	"context"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"reflect"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/tonypine/symphony/host_agent/internal/sandbox"
)

// fakeToken is a made-up token: tests never hold a real credential.
const fakeToken = "ghp_fake0000000000000000000000000000000"

var runImage = RunImageRepository + ":abc"

func (f fixture) read(t *testing.T, name string) string {
	t.Helper()
	data, err := os.ReadFile(filepath.Join(f.state, name))
	if err != nil {
		t.Fatal(err)
	}
	return strings.TrimSpace(string(data))
}

func TestPlatformIsTheDockerDaemonsArchitectureAskedOnce(t *testing.T) {
	f := setup(t)
	ctx := context.Background()
	if _, err := f.driver.Platform(ctx); err == nil || !strings.Contains(err.Error(), "the Docker daemon's architecture") {
		t.Fatalf("a daemon that does not answer: %v", err)
	}
	t.Setenv("FAKE_DAEMON_ARCH", "arm64")
	for range 2 {
		if platform, err := f.driver.Platform(ctx); err != nil || platform != "linux-arm64" {
			t.Fatalf("platform %q %v", platform, err)
		}
	}
	if versions := f.linesStarting(t, "version "); len(versions) != 2 {
		t.Fatalf("asked %v", versions)
	}

	f.driver.Arch = "amd64"
	if platform, _ := f.driver.Platform(ctx); platform != "linux-amd64" {
		t.Fatalf("set arch: %q", platform)
	}

	t.Setenv("FAKE_DAEMON_ARCH", "weird arch")
	other := setup(t)
	if _, err := other.driver.Platform(ctx); err == nil {
		t.Fatal("an unreadable architecture was taken")
	}
}

func TestRunImagesAndHasImageReadTheHostsImages(t *testing.T) {
	f := setup(t)
	ctx := context.Background()
	_ = os.WriteFile(filepath.Join(f.state, "images"), []byte(runImage+"\n"+RunImageRepository+":<none>\n"), 0o644)
	if images, err := f.driver.RunImages(ctx); err != nil || !reflect.DeepEqual(images, []string{runImage}) {
		t.Fatalf("images %v %v", images, err)
	}
	if held, err := f.driver.HasImage(ctx, runImage); err != nil || held {
		t.Fatalf("held %v %v", held, err)
	}
	_ = os.WriteFile(filepath.Join(f.state, "image-"+strings.ReplaceAll(runImage, "/", "_")), nil, 0o644)
	if held, err := f.driver.HasImage(ctx, runImage); err != nil || !held {
		t.Fatalf("held %v %v", held, err)
	}
	if _, err := f.driver.HasImage(ctx, "postgres:16"); err == nil {
		t.Fatal("another image was taken for a run image")
	}
}

// daemon is a fake Docker daemon on a Unix socket: it keeps each pull's query and registry auth,
// and answers it with serve.
type daemon struct {
	mu      sync.Mutex
	queries []string
	auths   []map[string]string
	serve   func(w http.ResponseWriter)
}

func (d *daemon) listen(t *testing.T) string {
	t.Helper()
	// A Unix socket's path is short: macOS's temporary folders are too deep for one.
	folder, err := os.MkdirTemp(shortTempRoot(), "dkr")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { os.RemoveAll(folder) })
	socket := filepath.Join(folder, "docker.sock")
	listener, err := net.Listen("unix", socket)
	if err != nil {
		t.Fatal(err)
	}
	server := &http.Server{Handler: http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		encoded, _ := base64.URLEncoding.DecodeString(r.Header.Get("X-Registry-Auth"))
		var auth map[string]string
		_ = json.Unmarshal(encoded, &auth)
		d.mu.Lock()
		d.queries = append(d.queries, r.Method+" "+r.URL.Path+"?"+r.URL.RawQuery)
		d.auths = append(d.auths, auth)
		serve := d.serve
		d.mu.Unlock()
		serve(w)
	})}
	go func() { _ = server.Serve(listener) }()
	t.Cleanup(func() { _ = server.Close() })
	return socket
}

func progressLine(w http.ResponseWriter, line string) {
	_, _ = io.WriteString(w, line+"\n")
	w.(http.Flusher).Flush()
}

func TestPullImageSendsTheCredentialInTheRegistryAuthHeaderOnly(t *testing.T) {
	f := setup(t)
	fake := &daemon{serve: func(w http.ResponseWriter) {
		progressLine(w, `{"status":"Pulling from tonypine/symphony-run","id":"abc"}`)
		progressLine(w, `{"status":"Downloading","progressDetail":{"current":10,"total":100},"id":"l1"}`)
		progressLine(w, `{"status":"Status: Downloaded newer image"}`)
	}}
	f.driver.DockerSocket = fake.listen(t)
	if err := f.driver.PullImage(context.Background(), runImage, sandbox.RegistryCredential{Username: "puller", Token: fakeToken}); err != nil {
		t.Fatal(err)
	}
	if want := "POST /images/create?fromImage=" + url.QueryEscape(RunImageRepository) + "&tag=abc"; !reflect.DeepEqual(fake.queries, []string{want}) {
		t.Fatalf("queries %v", fake.queries)
	}
	if want := map[string]string{"username": "puller", "password": fakeToken, "serveraddress": "ghcr.io"}; !reflect.DeepEqual(fake.auths[0], want) {
		t.Fatalf("auth %v", fake.auths[0])
	}
	// No docker command: nothing on a command line, no Docker config written.
	if _, err := os.Stat(filepath.Join(f.state, "argv")); !os.IsNotExist(err) {
		t.Fatalf("docker ran: %v", err)
	}
}

// pullSteps keeps the progress a pull tells.
type pullSteps struct{ progress []string }

func (p *pullSteps) Begin(string)      {}
func (p *pullSteps) End(string, error) {}
func (p *pullSteps) Cached(string)     {}
func (p *pullSteps) Progress(step string, done, total int64) {
	p.progress = append(p.progress, fmt.Sprintf("%s %d/%d", step, done, total))
}

func TestAPullTellsItsBytesDoneOfTheLayersWhoseSizeTheDaemonGave(t *testing.T) {
	f := setup(t)
	fake := &daemon{serve: func(w http.ResponseWriter) {
		progressLine(w, `{"status":"Pulling fs layer","id":"l1"}`)
		progressLine(w, `{"status":"Downloading","progressDetail":{"current":10,"total":100},"id":"l1"}`)
		progressLine(w, `{"status":"Downloading","progressDetail":{},"id":"l2"}`)
		progressLine(w, `{"status":"Downloading","progressDetail":{"current":50,"total":300},"id":"l2"}`)
		progressLine(w, `{"status":"Download complete","id":"l1"}`)
		progressLine(w, `{"status":"Download complete","id":"unknown"}`)
		progressLine(w, `{"status":"Pull complete","id":"l2"}`)
		progressLine(w, `{"status":"Status: Downloaded newer image"}`)
	}}
	f.driver.DockerSocket = fake.listen(t)
	steps := &pullSteps{}
	ctx := sandbox.WithSetupSteps(context.Background(), steps)
	if err := f.driver.PullImage(ctx, runImage, sandbox.RegistryCredential{Username: "puller", Token: fakeToken}); err != nil {
		t.Fatal(err)
	}
	want := []string{"Pull the run image 10/100", "Pull the run image 60/400", "Pull the run image 150/400", "Pull the run image 400/400"}
	if !reflect.DeepEqual(steps.progress, want) {
		t.Fatalf("progress %v", steps.progress)
	}
}

func TestAPullThatStallsIsCancelledAndOneTheDaemonRefusesSaysWhy(t *testing.T) {
	ctx := context.Background()
	credential := sandbox.RegistryCredential{Username: "puller", Token: fakeToken}
	f := setup(t)
	release := make(chan struct{})
	t.Cleanup(func() { close(release) })
	// The daemon sends one progress message, then nothing: a registry blob that stopped.
	hangs := &daemon{serve: func(w http.ResponseWriter) {
		progressLine(w, `{"status":"Downloading","progressDetail":{"current":1,"total":100},"id":"l1"}`)
		<-release
	}}
	f.driver.DockerSocket = hangs.listen(t)
	f.driver.PullStall = 50 * time.Millisecond
	began := time.Now()
	err := f.driver.PullImage(ctx, runImage, credential)
	if err == nil || !strings.Contains(err.Error(), "sent nothing for 50ms") || time.Since(began) > 5*time.Second {
		t.Fatalf("err %v after %s", err, time.Since(began))
	}

	for name, c := range map[string]struct {
		serve   func(w http.ResponseWriter)
		want    string
		refused bool
	}{
		"refused": {func(w http.ResponseWriter) {
			w.WriteHeader(http.StatusInternalServerError)
			_, _ = io.WriteString(w, `{"message":"Head \"https://ghcr.io/v2/tonypine/symphony-run/manifests/abc\": denied"}`)
		}, "the Docker daemon answered 500: Head", true},
		"refused in plain text": {func(w http.ResponseWriter) {
			w.WriteHeader(http.StatusNotFound)
			_, _ = io.WriteString(w, "page not found")
		}, "answered 404: page not found", false},
		"failed on the way": {func(w http.ResponseWriter) {
			progressLine(w, `{"status":"Downloading","id":"l1"}`)
			progressLine(w, `{"error":"unauthorized: authentication required","errorDetail":{"message":"unauthorized"}}`)
		}, "unauthorized: authentication required", true},
		"unreadable": {func(w http.ResponseWriter) { progressLine(w, `{"status":`) }, "pulling " + runImage, false},
		"refused by the daemon's words": {func(w http.ResponseWriter) {
			progressLine(w, `{"error":"pull access denied for ghcr.io/tonypine/symphony-run, repository does not exist or may require 'docker login': denied: requested access to the resource is denied"}`)
		}, "requested access to the resource is denied", true},
		"denied by ghcr": {func(w http.ResponseWriter) {
			progressLine(w, `{"error":"denied: permission_denied: The token provided does not match expected scopes."}`)
		}, "denied: permission_denied", true},
		"a local permission denied": {func(w http.ResponseWriter) {
			progressLine(w, `{"error":"failed to register layer: open /var/lib/docker/overlay2/l1/link: permission denied"}`)
		}, "permission denied", false},
		"a local permission denied, then more": {func(w http.ResponseWriter) {
			w.WriteHeader(http.StatusInternalServerError)
			_, _ = io.WriteString(w, `{"message":"mkdir /var/lib/docker/tmp: permission denied: cannot write"}`)
		}, "permission denied: cannot write", false},
		"failed for another reason": {func(w http.ResponseWriter) {
			progressLine(w, `{"error":"write /var/lib/docker/tmp: no space left on device"}`)
		}, "no space left on device", false},
	} {
		fake := &daemon{serve: c.serve}
		f.driver.DockerSocket = fake.listen(t)
		err := f.driver.PullImage(ctx, runImage, credential)
		if err == nil || !strings.Contains(err.Error(), c.want) || strings.Contains(err.Error(), fakeToken) {
			t.Errorf("%s: %v", name, err)
		}
		// Only the registry refusing the credential is one a person must replace.
		if errors.Is(err, sandbox.ErrPullRefused) != c.refused {
			t.Errorf("%s: refused %v, want %v", name, errors.Is(err, sandbox.ErrPullRefused), c.refused)
		}
	}

	f.driver.DockerSocket = filepath.Join(t.TempDir(), "nothing.sock")
	if err := f.driver.PullImage(ctx, runImage, credential); err == nil {
		t.Fatal("a daemon that is not there pulled")
	}
}

func TestTheDockerSocketIsDockerHostsOrTheDefault(t *testing.T) {
	driver := &Driver{}
	t.Setenv("DOCKER_HOST", "")
	if socket, err := driver.dockerSocket(); err != nil || socket != DefaultDockerSocket {
		t.Fatalf("socket %q %v", socket, err)
	}
	t.Setenv("DOCKER_HOST", "unix:///run/user/1000/docker.sock")
	if socket, err := driver.dockerSocket(); err != nil || socket != "/run/user/1000/docker.sock" {
		t.Fatalf("socket %q %v", socket, err)
	}
	t.Setenv("DOCKER_HOST", "tcp://10.0.0.1:2375")
	if _, err := driver.dockerSocket(); err == nil {
		t.Fatal("a TCP daemon was taken")
	}
	if err := driver.PullImage(context.Background(), runImage, sandbox.RegistryCredential{Username: "u", Token: fakeToken}); err == nil {
		t.Fatal("pulled from a TCP daemon")
	}
}

func TestPullImageRefusesAnotherImageOrAnIncompleteCredential(t *testing.T) {
	f := setup(t)
	ctx := context.Background()
	for name, c := range map[string]struct {
		image      string
		credential sandbox.RegistryCredential
	}{
		"another image": {"postgres:16", sandbox.RegistryCredential{Username: "u", Token: fakeToken}},
		"no token":      {runImage, sandbox.RegistryCredential{Username: "u"}},
		"no user":       {runImage, sandbox.RegistryCredential{Token: fakeToken}},
	} {
		if err := f.driver.PullImage(ctx, c.image, c.credential); err == nil {
			t.Errorf("%s: pulled", name)
		}
	}
	if _, err := os.Stat(filepath.Join(f.state, "argv")); !os.IsNotExist(err) {
		t.Fatalf("docker ran: %v", err)
	}
}

func TestADeploysImageIsPulledByItsDigestOnly(t *testing.T) {
	f := setup(t)
	fake := &daemon{serve: func(w http.ResponseWriter) { progressLine(w, `{"status":"Status: Downloaded newer image"}`) }}
	f.driver.DockerSocket = fake.listen(t)
	credential := sandbox.RegistryCredential{Username: "puller", Token: fakeToken}
	digest := "sha256:" + strings.Repeat("0a", 32)
	if err := f.driver.PullDigest(context.Background(), "ghcr.io/example/web@"+digest, credential); err != nil {
		t.Fatal(err)
	}
	if want := "POST /images/create?fromImage=" + url.QueryEscape("ghcr.io/example/web") + "&tag=" + url.QueryEscape(digest); !reflect.DeepEqual(fake.queries, []string{want}) {
		t.Fatalf("queries %v", fake.queries)
	}
	for _, image := range []string{"ghcr.io/example/web:latest", "ghcr.io/example/web@sha256:abc", "--all@" + digest} {
		if err := f.driver.PullDigest(context.Background(), image, credential); err == nil {
			t.Errorf("pulled %s", image)
		}
	}
	if len(fake.queries) != 1 {
		t.Fatalf("queries %v", fake.queries)
	}
}
