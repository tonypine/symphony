package apply

import (
	"bufio"
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"slices"
	"strings"
)

// The states a service is reported in.
const (
	Healthy   = "healthy"
	Starting  = "starting"
	Unhealthy = "unhealthy"
	Running   = "running"
	Stopped   = "stopped"
	Missing   = "missing"
	// Finished is a one-shot's that did what it was for, as a deploy's migration: nothing is down.
	Finished = "finished"
	// Paused is one a site that moves keeps stopped while it is read-only: nothing is down.
	Paused = "paused"
)

// state is how the service at is now, named as Health names it.
func (a Applier) state(ctx context.Context, at string) (string, error) {
	project, service, _ := strings.Cut(at, "/")
	states, err := a.Health(ctx, map[string][]string{project: {service}})
	return states[at], err
}

// Health is each service's state, keyed "project/service": every service the manifest names, so a
// service with no container is reported missing. The project's other containers are reported too: what the manifest
// names must run, and one it does not name may be a one-shot that is finished.
func (a Applier) Health(ctx context.Context, projects map[string][]string) (map[string]string, error) {
	states := map[string]string{}
	var unread []error
	for project, services := range projects {
		// From no folder: a project taken over has none of the agent's, and Compose finds it by its name.
		output, err := a.Run(ctx, "", "compose", "-p", project, "ps", "--all", "--format", "json")
		if err != nil {
			unread = append(unread, fmt.Errorf("%s: docker compose ps: %w: %s", project, err, strings.TrimSpace(string(output))))
			continue
		}
		containers, err := parsePS(output)
		if err != nil {
			unread = append(unread, fmt.Errorf("%s: %w", project, err))
			continue
		}
		for _, service := range services {
			states[project+"/"+service] = Missing
		}
		for _, container := range containers {
			if container.oneOff() {
				continue
			}
			state := container.state()
			if state == Stopped && !slices.Contains(services, container.Service) {
				finished, err := a.finished(ctx, container)
				if err != nil {
					unread = append(unread, fmt.Errorf("%s: %w", project, err))
				}
				if finished {
					state = Finished
				}
			}
			states[project+"/"+container.Service] = state
		}
	}
	return states, errors.Join(unread...)
}

// finished is whether c is a one-shot that ended with 0: its project declares that it is not started again
// (restart "no"). One that ended otherwise stays stopped.
func (a Applier) finished(ctx context.Context, c container) (bool, error) {
	if c.State != "exited" || c.ExitCode != 0 {
		return false, nil
	}
	output, err := a.Run(ctx, "", "inspect", "--format", "{{.HostConfig.RestartPolicy.Name}}", c.ID)
	if err != nil {
		return false, fmt.Errorf("docker inspect %s: %w: %s", c.Service, err, strings.TrimSpace(string(output)))
	}
	return strings.TrimSpace(string(output)) == "no", nil
}

type container struct {
	ID       string `json:"ID"`
	Service  string `json:"Service"`
	State    string `json:"State"`
	ExitCode int    `json:"ExitCode"`
	Health   string `json:"Health"`
	Labels   string `json:"Labels"`
}

// oneOff is a container of `docker compose run`: a command someone ran, not the service.
func (c container) oneOff() bool { return strings.Contains(c.Labels, "com.docker.compose.oneoff=True") }

// state is the container's health when it has a check, else whether it runs.
func (c container) state() string {
	switch {
	case c.State != "running":
		return Stopped
	case c.Health == "healthy":
		return Healthy
	case c.Health == "starting":
		return Starting
	case c.Health == "unhealthy":
		return Unhealthy
	default:
		return Running
	}
}

// parsePS reads `docker compose ps --format json`: one JSON array (Compose before 2.21) or one
// object per line (since).
func parsePS(output []byte) ([]container, error) {
	trimmed := bytes.TrimSpace(output)
	if len(trimmed) == 0 {
		return nil, nil
	}
	if trimmed[0] == '[' {
		var containers []container
		err := json.Unmarshal(trimmed, &containers)
		return containers, err
	}
	var containers []container
	scanner := bufio.NewScanner(bytes.NewReader(trimmed))
	scanner.Buffer(make([]byte, 0, 64<<10), 4<<20)
	for scanner.Scan() {
		line := bytes.TrimSpace(scanner.Bytes())
		if len(line) == 0 {
			continue
		}
		var c container
		if err := json.Unmarshal(line, &c); err != nil {
			return nil, err
		}
		containers = append(containers, c)
	}
	return containers, scanner.Err()
}
