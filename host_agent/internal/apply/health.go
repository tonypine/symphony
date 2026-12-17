package apply

import (
	"bufio"
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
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
)

// state is how the service at is now, named as Health names it.
func (a Applier) state(ctx context.Context, at string) (string, error) {
	project, service, _ := strings.Cut(at, "/")
	states, err := a.Health(ctx, map[string][]string{project: {service}})
	return states[at], err
}

// Health is each service's state, keyed "project/service": every service the manifest names, so a
// service with no container is reported missing.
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
			if !container.oneOff() {
				states[project+"/"+container.Service] = container.state()
			}
		}
	}
	return states, errors.Join(unread...)
}

type container struct {
	Service string `json:"Service"`
	State   string `json:"State"`
	Health  string `json:"Health"`
	Labels  string `json:"Labels"`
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
