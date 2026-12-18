package usage

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/url"
	"strings"
	"time"
)

// answerWithin bounds one question to the Docker daemon, and maxAnswer what is read of its answer.
const (
	answerWithin = 2 * time.Second
	maxAnswer    = 8 << 20
)

// errGone is a container or a volume the daemon no longer has, or a container that does not run.
var errGone = errors.New("it is gone")

// engine asks the Docker daemon through its Engine API, over one connection kept open.
type engine struct {
	http   *http.Client
	within time.Duration
}

func newEngine(socket string) engine {
	dial := func(ctx context.Context, _, _ string) (net.Conn, error) {
		var dialer net.Dialer
		return dialer.DialContext(ctx, "unix", socket)
	}
	return engine{http: &http.Client{Transport: &http.Transport{DialContext: dial}}, within: answerWithin}
}

func (e engine) get(ctx context.Context, path string, answer any) error {
	ctx, cancel := context.WithTimeout(ctx, e.within)
	defer cancel()
	request, err := http.NewRequestWithContext(ctx, http.MethodGet, "http://docker"+path, nil)
	if err != nil {
		return err
	}
	response, err := e.http.Do(request)
	if err != nil {
		return err
	}
	defer response.Body.Close()
	body, err := io.ReadAll(io.LimitReader(response.Body, maxAnswer))
	switch {
	case err != nil:
		return err
	case response.StatusCode == http.StatusNotFound, response.StatusCode == http.StatusConflict:
		return errGone
	case response.StatusCode != http.StatusOK:
		return fmt.Errorf("the Docker daemon answered %d: %.200s", response.StatusCode, strings.TrimSpace(string(body)))
	}
	return json.Unmarshal(body, answer)
}

// container is a running container of a Compose project; volumes are the names of those it mounts.
type container struct {
	id, service string
	volumes     []string
}

// containers are the running ones of every Compose project, but those of a command someone ran (docker compose run).
func (e engine) containers(ctx context.Context) ([]container, error) {
	var listed []struct {
		ID     string `json:"Id"`
		Labels map[string]string
		Mounts []struct{ Type, Name string }
	}
	filters := url.Values{"filters": {`{"label":["com.docker.compose.project"],"status":["running"]}`}}
	if err := e.get(ctx, "/containers/json?"+filters.Encode(), &listed); err != nil {
		return nil, err
	}
	var containers []container
	for _, one := range listed {
		if one.Labels["com.docker.compose.oneoff"] == "True" {
			continue
		}
		made := container{id: one.ID, service: one.Labels["com.docker.compose.project"] + "/" + one.Labels["com.docker.compose.service"]}
		for _, mount := range one.Mounts {
			if mount.Type == "volume" {
				made.volumes = append(made.volumes, mount.Name)
			}
		}
		containers = append(containers, made)
	}
	return containers, nil
}

// counters are a container's CPU time since it started and, read with it, that of all the host's processors since the
// host did, both in nanoseconds.
type counters struct{ container, host uint64 }

// stats are a container's counters and the memory it uses, less the file cache, in bytes.
func (e engine) stats(ctx context.Context, id string) (counters, uint64, error) {
	var answer struct {
		CPU struct {
			Usage struct {
				Total uint64 `json:"total_usage"`
			} `json:"cpu_usage"`
			System uint64 `json:"system_cpu_usage"`
		} `json:"cpu_stats"`
		Memory struct {
			Usage uint64            `json:"usage"`
			Stats map[string]uint64 `json:"stats"`
		} `json:"memory_stats"`
	}
	if err := e.get(ctx, "/containers/"+id+"/stats?stream=false&one-shot=true", &answer); err != nil {
		return counters{}, 0, err
	}
	// The daemon answers for a container that just stopped with nothing in it.
	if answer.CPU.System == 0 {
		return counters{}, 0, errGone
	}
	if answer.Memory.Usage == 0 {
		return counters{}, 0, errors.New("the Docker daemon says nothing of its memory")
	}
	return counters{answer.CPU.Usage.Total, answer.CPU.System}, lessFileCache(answer.Memory.Usage, answer.Memory.Stats), nil
}

// lessFileCache is what docker stats shows: the first is cgroup v1's name of the figure, the second v2's.
func lessFileCache(usage uint64, stats map[string]uint64) uint64 {
	for _, name := range []string{"total_inactive_file", "inactive_file"} {
		if cache, said := stats[name]; said && cache < usage {
			return usage - cache
		}
	}
	return usage
}

// memoryLimit is the container's own limit in bytes, 0 for none.
func (e engine) memoryLimit(ctx context.Context, id string) (uint64, error) {
	var answer struct{ HostConfig struct{ Memory uint64 } }
	err := e.get(ctx, "/containers/"+id+"/json", &answer)
	return answer.HostConfig.Memory, err
}

// mountpoint is the folder of the volume name on the host, empty for one that is not on it.
func (e engine) mountpoint(ctx context.Context, name string) (string, error) {
	var answer struct{ Mountpoint string }
	err := e.get(ctx, "/volumes/"+url.PathEscape(name), &answer)
	return answer.Mountpoint, err
}
