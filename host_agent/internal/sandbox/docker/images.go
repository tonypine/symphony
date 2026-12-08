package docker

import (
	"context"
	"errors"
	"fmt"
	"os"
	"strings"

	"github.com/tonypine/symphony/host_agent/internal/sandbox"
)

var (
	_ sandbox.PlatformReporter = (*Driver)(nil)
	_ sandbox.ImagePuller      = (*Driver)(nil)
)

// Platform is the platform of the host's sandboxes: linux and the Docker daemon's architecture
// (Arch when set), which picks the run image's variant and so must pick the runner's too. It is
// asked of the daemon once; a daemon that does not answer is asked again next time.
func (d *Driver) Platform(ctx context.Context) (string, error) {
	d.platformMu.Lock()
	defer d.platformMu.Unlock()
	if d.Arch != "" {
		return "linux-" + d.Arch, nil
	}
	if d.platform != "" {
		return d.platform, nil
	}
	output, err := run(ctx, nil, nil, "version", "--format", "{{.Server.Arch}}")
	if err != nil {
		return "", fmt.Errorf("the Docker daemon's architecture: %w", err)
	}
	arch := strings.TrimSpace(string(output))
	if arch == "" || strings.ContainsAny(arch, " /") {
		return "", fmt.Errorf("the Docker daemon's architecture is %q", arch)
	}
	d.platform = "linux-" + arch
	return d.platform, nil
}

// RunImages are the run images (RunImageRepository) the host holds.
func (d *Driver) RunImages(ctx context.Context) ([]string, error) {
	listed, err := run(ctx, nil, nil, "image", "ls", "--format", "{{.Repository}}:{{.Tag}}", RunImageRepository)
	if err != nil {
		return nil, err
	}
	var images []string
	for _, image := range strings.Fields(string(listed)) {
		if !strings.HasSuffix(image, ":<none>") {
			images = append(images, image)
		}
	}
	return images, nil
}

// HasImage says whether the host holds image.
func (d *Driver) HasImage(ctx context.Context, image string) (bool, error) {
	if err := checkImage(image); err != nil {
		return false, err
	}
	_, err := run(ctx, nil, nil, "image", "inspect", image)
	if isMissing(err) {
		return false, nil
	}
	return err == nil, err
}

// PullImage pulls image from its registry, logged in with credential under a Docker config of its
// own: a folder only root reads, made for this pull and removed after it, whatever came of it. The
// token reaches docker on its standard input only: never on a command line, in the agent's own
// Docker config or in a log.
func (d *Driver) PullImage(ctx context.Context, image string, credential sandbox.RegistryCredential) error {
	if err := checkImage(image); err != nil {
		return err
	}
	if credential.Username == "" || credential.Token == "" || strings.HasPrefix(credential.Username, "-") {
		return errors.New("the image pull credential is incomplete")
	}
	registry, _, _ := strings.Cut(image, "/")
	config, err := os.MkdirTemp("", "symphony-pull-*")
	if err != nil {
		return err
	}
	defer os.RemoveAll(config)
	if err := os.Chmod(config, 0o700); err != nil {
		return err
	}
	env := append(clientEnv([]string{"DOCKER_CONFIG"}), "DOCKER_CONFIG="+config)
	if _, err := run(ctx, env, []byte(credential.Token), "login", registry, "--username", credential.Username, "--password-stdin"); err != nil {
		return fmt.Errorf("logging in to %s: %w", registry, err)
	}
	if _, err := run(ctx, env, nil, "pull", image); err != nil {
		return fmt.Errorf("pulling %s: %w", image, err)
	}
	return nil
}

// checkImage refuses an image that is not a run image: the credential is for that package alone.
func checkImage(image string) error {
	if !strings.HasPrefix(image, RunImageRepository+":") || strings.ContainsAny(image, " \t\n") {
		return fmt.Errorf("%q is not a run image", image)
	}
	return nil
}
