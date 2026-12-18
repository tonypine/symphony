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
	"regexp"
	"strings"

	"github.com/tonypine/symphony/host_agent/internal/download"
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

// DefaultDockerSocket is where the Docker daemon listens when DOCKER_HOST names no Unix socket.
const DefaultDockerSocket = "/var/run/docker.sock"

// maxDaemonRefusal bounds what is read of the daemon's refusal of a pull.
const maxDaemonRefusal = 64 << 10

// PullImage pulls image from its registry with credential, through the Docker daemon's Engine API
// (POST /images/create) on its socket (DockerSocket): the credential travels in the request's
// X-Registry-Auth header only, so it is never on a command line, in a file or in a credential
// store. The pull is bounded by its progress, not by a timeout: the daemon streams a progress
// message per chunk it downloads and extracts, and the pull is cancelled once none came for
// PullStall (download.StallTimeout when zero), so nothing waiting on it waits forever.
func (d *Driver) PullImage(ctx context.Context, image string, credential sandbox.RegistryCredential) error {
	if err := checkImage(image); err != nil {
		return err
	}
	return d.pull(ctx, image, credential)
}

// PullDigest pulls image, named by its digest (<name>@sha256:…), with credential, as PullImage does: an
// image of a deploy, which Symphony named and hands the credential over for.
func (d *Driver) PullDigest(ctx context.Context, image string, credential sandbox.RegistryCredential) error {
	if !imageByDigest.MatchString(image) {
		return fmt.Errorf("%q does not name an image by its digest", image)
	}
	return d.pull(ctx, image, credential)
}

var imageByDigest = regexp.MustCompile(`^[a-z0-9][a-z0-9._:/-]*@sha256:[0-9a-f]{64}$`)

func (d *Driver) pull(ctx context.Context, image string, credential sandbox.RegistryCredential) error {
	if credential.Username == "" || credential.Token == "" {
		return errors.New("the image pull credential is incomplete")
	}
	socket, err := d.dockerSocket()
	if err != nil {
		return err
	}
	registry, _, _ := strings.Cut(image, "/")
	auth, err := json.Marshal(map[string]string{"username": credential.Username, "password": credential.Token, "serveraddress": registry})
	if err != nil {
		return err
	}
	repository, tag, byDigest := strings.Cut(image, "@")
	if !byDigest {
		repository, tag = image[:strings.LastIndex(image, ":")], image[strings.LastIndex(image, ":")+1:]
	}
	address := "http://docker/images/create?" + url.Values{"fromImage": {repository}, "tag": {tag}}.Encode()
	client := &http.Client{Transport: &http.Transport{DialContext: func(ctx context.Context, _, _ string) (net.Conn, error) {
		var dialer net.Dialer
		return dialer.DialContext(ctx, "unix", socket)
	}}}
	defer client.CloseIdleConnections()
	err = download.Guarded(ctx, d.PullStall, "the pull of "+image, func(ctx context.Context, moved func()) error {
		request, err := http.NewRequestWithContext(ctx, http.MethodPost, address, nil)
		if err != nil {
			return err
		}
		request.Header.Set("X-Registry-Auth", base64.URLEncoding.EncodeToString(auth))
		response, err := client.Do(request)
		if err != nil {
			return err
		}
		defer response.Body.Close()
		if response.StatusCode != http.StatusOK {
			var refusal struct {
				Message string `json:"message"`
			}
			body, _ := io.ReadAll(io.LimitReader(response.Body, maxDaemonRefusal))
			if json.Unmarshal(body, &refusal) != nil || refusal.Message == "" {
				refusal.Message = strings.TrimSpace(string(body))
			}
			return refused(fmt.Errorf("the Docker daemon answered %d: %s", response.StatusCode, refusal.Message))
		}
		progress := json.NewDecoder(download.Progress{Reader: response.Body, Moved: moved})
		layers := pullLayers{}
		for {
			var message pullMessage
			if err := progress.Decode(&message); errors.Is(err, io.EOF) {
				return nil
			} else if err != nil {
				return err
			}
			if message.Error != "" {
				return refused(errors.New(message.Error))
			}
			if done, total, ok := layers.take(message); ok {
				sandbox.StepProgress(ctx, sandbox.StepPullImage, done, total)
			}
		}
	})
	if err != nil {
		return fmt.Errorf("pulling %s: %w", image, err)
	}
	return nil
}

// pullMessage is one progress message of the daemon's pull: a layer's id, its status ("Downloading",
// "Download complete", "Pull complete"), and while it downloads, its bytes so far and in all; or the
// pull's error.
type pullMessage struct {
	Error          string `json:"error"`
	ID             string `json:"id"`
	Status         string `json:"status"`
	ProgressDetail struct {
		Current int64 `json:"current"`
		Total   int64 `json:"total"`
	} `json:"progressDetail"`
}

// pullLayers is how far a pull's layers got: the bytes downloaded of each layer whose size the
// daemon gave, a layer whose download completed counting whole.
type pullLayers struct {
	done, total map[string]int64
}

// take reads message into the layers, and answers the pull's bytes done and in all when it moved
// them.
func (l *pullLayers) take(message pullMessage) (done, total int64, moved bool) {
	if message.ID == "" {
		return 0, 0, false
	}
	if l.done == nil {
		l.done, l.total = map[string]int64{}, map[string]int64{}
	}
	switch message.Status {
	case "Downloading":
		if message.ProgressDetail.Total <= 0 {
			return 0, 0, false
		}
		l.done[message.ID], l.total[message.ID] = message.ProgressDetail.Current, message.ProgressDetail.Total
	case "Download complete", "Pull complete":
		size, ok := l.total[message.ID]
		if !ok {
			return 0, 0, false
		}
		l.done[message.ID] = size
	default:
		return 0, 0, false
	}
	for id, size := range l.total {
		total += size
		done += min(l.done[id], size)
	}
	return done, total, true
}

// registryRefusal is how the daemon words a registry's refusal of the credential, and only that:
// unauthorized or authentication required (a wrong or expired token), the daemon's "requested
// access to the resource is denied", and ghcr's "denied: …" or "…: denied" (a token that cannot
// read the package). A local "permission denied" (the daemon's own storage) is no refusal: it is
// taken out before the match (localDenial).
var (
	registryRefusal = regexp.MustCompile(`(?i)\bunauthorized\b|\bauthentication required\b|requested access to the resource is denied|(^|[\s"])denied:|: denied\b`)
	localDenial     = regexp.MustCompile(`(?i)permission denied:?`)
)

// refused marks err as the registry refusing the credential (sandbox.ErrPullRefused) when the
// daemon's words say so; the daemon gives the registry's answer as text only.
func refused(err error) error {
	if registryRefusal.MatchString(localDenial.ReplaceAllString(err.Error(), "")) {
		return fmt.Errorf("%w: %w", sandbox.ErrPullRefused, err)
	}
	return err
}

// dockerSocket is the Docker daemon's socket: DockerSocket, else DOCKER_HOST's unix:// path, else
// DefaultDockerSocket. A DOCKER_HOST that is not a Unix socket is refused: the pull speaks to the
// local daemon only.
func (d *Driver) dockerSocket() (string, error) {
	if d.DockerSocket != "" {
		return d.DockerSocket, nil
	}
	socket, err := DaemonSocket()
	if err != nil {
		return "", fmt.Errorf("%w: the run image is pulled from the local Docker daemon only", err)
	}
	return socket, nil
}

// DaemonSocket is the socket the local Docker daemon listens at: DOCKER_HOST's unix:// path, else DefaultDockerSocket.
func DaemonSocket() (string, error) {
	host := os.Getenv("DOCKER_HOST")
	if host == "" {
		return DefaultDockerSocket, nil
	}
	if path, ok := strings.CutPrefix(host, "unix://"); ok && path != "" {
		return path, nil
	}
	return "", fmt.Errorf("DOCKER_HOST %q is not a Unix socket", host)
}

// checkImage refuses an image that is not a run image: the credential is for that package alone.
func checkImage(image string) error {
	if !strings.HasPrefix(image, RunImageRepository+":") || strings.ContainsAny(image, " \t\n") {
		return fmt.Errorf("%q is not a run image", image)
	}
	return nil
}
