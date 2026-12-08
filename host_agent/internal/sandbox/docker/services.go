package docker

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"sort"
	"strconv"
	"strings"
	"time"

	"github.com/tonypine/symphony/host_agent/internal/sandbox"
	"github.com/tonypine/symphony/host_agent/internal/uisession"
)

// The bounds of a start: the images it pulls, then the services' readiness, each its own. The
// runner waits for the answer as long as both together (SymphonyElixir.Runner.AppServices).
var (
	servicePullTimeout  = 10 * time.Minute
	serviceReadyTimeout = 3 * time.Minute
	serviceReadyPoll    = time.Second
)

// servicePIDs bounds the processes and threads of one service container.
const servicePIDs = 2048

// appServices are a ticket's app services (uisession.Services): each a container
// symphony-svc-<ticket>-<name> on the sandbox's internal network, reachable from the sandbox at its
// name (--network-alias), labelled with the ticket so Remove finds them. The network's fence keeps
// them in as it keeps the sandbox in: they reach nothing outside it. Each is held to the sandbox's
// own limits (its CPUs and memory, the run's slot sizing) and to servicePIDs processes.
type appServices struct {
	ticket string
	limits sandbox.Limits
}

func serviceContainer(ticket, name string) string { return "symphony-svc-" + ticket + "-" + name }

// Start removes the ticket's services, then starts these: a pass starts from fresh databases. The
// images the host lacks are pulled first, within servicePullTimeout; each service then runs, and
// Start returns once every one is running and, where its image declares a healthcheck, healthy,
// within serviceReadyTimeout. An error names the service that did not start or get ready.
func (s appServices) Start(ctx context.Context, services []uisession.Service) error {
	if err := s.Stop(ctx); err != nil {
		return err
	}
	for _, service := range services {
		if strings.HasPrefix(service.Image, "-") {
			return fmt.Errorf("%q is not an image", service.Image)
		}
	}
	if err := pullImages(ctx, services); err != nil {
		return err
	}
	for _, service := range services {
		if _, err := run(ctx, nil, nil, s.runArgs(service)...); err != nil {
			return fmt.Errorf("app service %s (%s): %w", service.Name, service.Image, err)
		}
	}
	ready, cancel := context.WithTimeout(ctx, serviceReadyTimeout)
	defer cancel()
	for _, service := range services {
		if err := s.awaitReady(ready, service); err != nil {
			return err
		}
	}
	return nil
}

func (s appServices) runArgs(service uisession.Service) []string {
	args := []string{
		"run", "-d", "--name", serviceContainer(s.ticket, service.Name),
		"--label", "symphony.ticket=" + s.ticket, "--label", "symphony.service=" + service.Name,
		"--network", networkName(s.ticket), "--network-alias", service.Name,
		"--security-opt", "no-new-privileges",
		"--cpus", strconv.FormatFloat(s.limits.CPUs, 'f', -1, 64),
		"--memory", strconv.Itoa(s.limits.MemoryMB) + "m",
		"--pids-limit", strconv.Itoa(servicePIDs),
	}
	names := make([]string, 0, len(service.Env))
	for name := range service.Env {
		names = append(names, name)
	}
	sort.Strings(names)
	for _, name := range names {
		args = append(args, "-e", name+"="+service.Env[name])
	}
	return append(args, service.Image)
}

// pullImages pulls each image the host does not hold yet, all within servicePullTimeout.
func pullImages(ctx context.Context, services []uisession.Service) error {
	pulling, cancel := context.WithTimeout(ctx, servicePullTimeout)
	defer cancel()
	for _, service := range services {
		_, err := run(pulling, nil, nil, "image", "inspect", service.Image)
		if err == nil {
			continue
		}
		if isMissing(err) {
			_, err = run(pulling, nil, nil, "pull", service.Image)
		}
		switch {
		case err == nil:
		case errors.Is(pulling.Err(), context.DeadlineExceeded):
			return fmt.Errorf("app service %s (%s): the image was not pulled within %s", service.Name, service.Image, servicePullTimeout)
		default:
			return fmt.Errorf("app service %s (%s): %w", service.Name, service.Image, err)
		}
	}
	return nil
}

// serviceState is what docker says of a service container: its status and, when its image
// declares a healthcheck, its health.
type serviceState struct {
	State struct {
		Status string `json:"Status"`
		Health *struct {
			Status string `json:"Status"`
		} `json:"Health"`
	} `json:"State"`
}

// awaitReady waits until the service runs and, with a healthcheck, is healthy; a container that
// stopped or fails its healthcheck, or one still not ready when ready ends, is an error naming it.
func (s appServices) awaitReady(ready context.Context, service uisession.Service) error {
	name := serviceContainer(s.ticket, service.Name)
	last := "it was never inspected"
	for {
		state, err := inspectService(ready, name)
		if err != nil && ready.Err() == nil {
			return fmt.Errorf("app service %s (%s): %w", service.Name, service.Image, err)
		}
		if err == nil {
			status, health := state.State.Status, ""
			if state.State.Health != nil {
				health = state.State.Health.Status
			}
			switch {
			case status == "running" && (health == "" || health == "healthy"):
				return nil
			case status == "exited" || status == "dead":
				return fmt.Errorf("app service %s (%s) stopped before it was ready: it is %s", service.Name, service.Image, status)
			case health == "unhealthy":
				return fmt.Errorf("app service %s (%s) is unhealthy: its image's healthcheck fails", service.Name, service.Image)
			case health != "":
				last = "its healthcheck is " + health
			default:
				last = "it is " + status
			}
		}
		select {
		case <-ready.Done():
			return fmt.Errorf("app service %s (%s) was not ready within %s: %s", service.Name, service.Image, serviceReadyTimeout, last)
		case <-time.After(serviceReadyPoll):
		}
	}
}

func inspectService(ctx context.Context, name string) (serviceState, error) {
	output, err := run(ctx, nil, nil, "container", "inspect", name)
	if err != nil {
		return serviceState{}, err
	}
	var states []serviceState
	if err := json.Unmarshal(output, &states); err != nil || len(states) != 1 {
		return serviceState{}, fmt.Errorf("docker container inspect %s: unreadable", name)
	}
	return states[0], nil
}

// Stop removes every service container of the ticket.
func (s appServices) Stop(ctx context.Context) error {
	output, err := run(ctx, nil, nil, "ps", "-aq", "--filter", "label=symphony.service", "--filter", "label=symphony.ticket="+s.ticket)
	if err != nil {
		return fmt.Errorf("listing the app services: %w", err)
	}
	ids := strings.Fields(string(output))
	if len(ids) == 0 {
		return nil
	}
	if _, err := run(ctx, nil, nil, append([]string{"rm", "-f"}, ids...)...); err != nil && !isMissing(err) {
		return fmt.Errorf("removing the app services: %w", err)
	}
	return nil
}
