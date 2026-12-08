package docker

import (
	"context"
	"os"
	"path/filepath"
	"reflect"
	"strings"
	"testing"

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

func TestPullImageLogsInUnderAThrowawayConfigWithTheTokenOnStdinOnly(t *testing.T) {
	f := setup(t)
	ctx := context.Background()
	credential := sandbox.RegistryCredential{Username: "puller", Token: fakeToken}
	if err := f.driver.PullImage(ctx, runImage, credential); err != nil {
		t.Fatal(err)
	}
	if got := f.read(t, "login-stdin"); got != fakeToken {
		t.Fatalf("stdin %q", got)
	}
	if mode := f.read(t, "login-mode"); mode != "700" {
		t.Fatalf("config mode %s", mode)
	}
	config := f.read(t, "login-config")
	if f.read(t, "pull-config") != config {
		t.Fatal("the pull did not use the login's config")
	}
	if _, err := os.Stat(config); !os.IsNotExist(err) {
		t.Fatalf("the config was kept: %v", err)
	}
	for _, line := range f.commandLines(t) {
		if strings.Contains(line, fakeToken) {
			t.Fatalf("the token is on a command line: %s", line)
		}
	}
	logins := f.linesStarting(t, "login ")
	if len(logins) != 1 || logins[0] != "login ghcr.io --username puller --password-stdin" {
		t.Fatalf("login %v", logins)
	}
	if held, _ := f.driver.HasImage(ctx, runImage); !held {
		t.Fatal("the image was not pulled")
	}
}

func TestPullImageRemovesTheConfigWhenTheLoginOrThePullFails(t *testing.T) {
	ctx := context.Background()
	credential := sandbox.RegistryCredential{Username: "puller", Token: fakeToken}

	f := setup(t)
	t.Setenv("FAKE_LOGIN_FAILS", "1")
	err := f.driver.PullImage(ctx, runImage, credential)
	if err == nil || !strings.Contains(err.Error(), "logging in to ghcr.io") || strings.Contains(err.Error(), fakeToken) {
		t.Fatalf("err %v", err)
	}
	t.Setenv("FAKE_LOGIN_FAILS", "")

	f = setup(t)
	t.Setenv("FAKE_REFUSED_IMAGE", runImage)
	if err := f.driver.PullImage(ctx, runImage, credential); err == nil || !strings.Contains(err.Error(), "pulling "+runImage) {
		t.Fatalf("err %v", err)
	}
	if _, err := os.Stat(f.read(t, "login-config")); !os.IsNotExist(err) {
		t.Fatalf("the config was kept: %v", err)
	}
}

func TestPullImageRefusesAnotherImageOrAnIncompleteCredential(t *testing.T) {
	f := setup(t)
	ctx := context.Background()
	for name, c := range map[string]struct {
		image      string
		credential sandbox.RegistryCredential
	}{
		"another image":  {"postgres:16", sandbox.RegistryCredential{Username: "u", Token: fakeToken}},
		"no token":       {runImage, sandbox.RegistryCredential{Username: "u"}},
		"no user":        {runImage, sandbox.RegistryCredential{Token: fakeToken}},
		"a flag as user": {runImage, sandbox.RegistryCredential{Username: "--help", Token: fakeToken}},
	} {
		if err := f.driver.PullImage(ctx, c.image, c.credential); err == nil {
			t.Errorf("%s: pulled", name)
		}
	}
	if _, err := os.Stat(filepath.Join(f.state, "login-stdin")); err == nil {
		t.Fatal("logged in")
	}
}
