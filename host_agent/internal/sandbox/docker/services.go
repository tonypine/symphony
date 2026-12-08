package docker

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"math"
	"sort"
	"strconv"
	"strings"
	"time"

	"github.com/tonypine/symphony/host_agent/internal/sandbox"
	"github.com/tonypine/symphony/host_agent/internal/uisession"
)

// The bounds of a start: the images it pulls, then the services' readiness, each its own. The
// runner waits for the answer as long as both together (SymphonyElixir.Runner.AppServices).
// servicePortProbe bounds one connect to a service's port.
var (
	servicePullTimeout  = 10 * time.Minute
	serviceReadyTimeout = 3 * time.Minute
	serviceReadyPoll    = time.Second
	servicePortProbe    = 5 * time.Second
)

const (
	// servicePIDs bounds the processes and threads of one service container.
	servicePIDs = 2048
	// serviceShare is the part of the run's slot its services hold together while they run; the
	// sandbox keeps the rest, so the sandbox and its services never hold more than the slot.
	serviceShare = 0.5
	// serviceMinMemoryMB is docker's least memory limit.
	serviceMinMemoryMB = 6
)

// appServices are a ticket's app services (uisession.Services): each a container
// symphony-svc-<ticket>-<name> on the sandbox's internal network, reachable from the sandbox at its
// name (--network-alias), labelled with the ticket so Remove finds them. The network's fence keeps
// them in as it keeps the sandbox in: they reach nothing outside it. limits is the run's slot: while
// services run they hold serviceShare of its CPUs and memory, split evenly between them, and the
// sandbox is held to the rest (docker update); each service is also held to servicePIDs processes.
type appServices struct {
	ticket string
	limits sandbox.Limits
}

func serviceContainer(ticket, name string) string { return "symphony-svc-" + ticket + "-" + name }

// Start removes the ticket's services, then starts these: a pass starts from fresh databases. The
// images the host lacks are pulled first, within servicePullTimeout; the sandbox gives up the
// services' share of the slot, each service runs, and Start returns once every one is running,
// healthy where its image declares a healthcheck and, where it has a port, answering a connect from
// the sandbox, all within serviceReadyTimeout. An error names the service that did not start or get
// ready, and the port that never answered.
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
	share := s.serviceLimits(len(services))
	if err := s.holdSandbox(ctx, sandbox.Limits{CPUs: s.limits.CPUs - share.CPUs*float64(len(services)), MemoryMB: s.limits.MemoryMB - share.MemoryMB*len(services)}); err != nil {
		return err
	}
	for _, service := range services {
		if _, err := run(ctx, nil, nil, s.runArgs(service, share)...); err != nil {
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

// serviceLimits is each of count services' part of the slot: serviceShare of it, split evenly,
// in hundredths of a CPU and whole megabytes.
func (s appServices) serviceLimits(count int) sandbox.Limits {
	cpus := math.Max(math.Floor(s.limits.CPUs*serviceShare/float64(count)*100)/100, 0.01)
	memory := max(int(float64(s.limits.MemoryMB)*serviceShare)/count, serviceMinMemoryMB)
	return sandbox.Limits{CPUs: cpus, MemoryMB: memory}
}

// holdSandbox sets the running sandbox's CPUs and memory to limits.
func (s appServices) holdSandbox(ctx context.Context, limits sandbox.Limits) error {
	if _, err := run(ctx, nil, nil, append([]string{"update"}, append(limitArgs(limits), containerName(s.ticket))...)...); err != nil {
		return fmt.Errorf("sizing the sandbox beside its app services: %w", err)
	}
	return nil
}

func limitArgs(limits sandbox.Limits) []string {
	return []string{"--cpus", strconv.FormatFloat(limits.CPUs, 'f', -1, 64), "--memory", strconv.Itoa(limits.MemoryMB) + "m"}
}

func (s appServices) runArgs(service uisession.Service, limits sandbox.Limits) []string {
	args := []string{
		"run", "-d", "--name", serviceContainer(s.ticket, service.Name),
		"--label", "symphony.ticket=" + s.ticket, "--label", "symphony.service=" + service.Name,
		"--network", networkName(s.ticket), "--network-alias", service.Name,
		"--security-opt", "no-new-privileges",
	}
	args = append(args, limitArgs(limits)...)
	args = append(args, "--pids-limit", strconv.Itoa(servicePIDs))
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
				if service.Port == 0 || s.answers(ready, service) {
					return nil
				}
				last = "nothing answers on port " + strconv.Itoa(service.Port)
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

// answers is whether a connect from the sandbox to the service's port succeeds, within
// servicePortProbe: the sandbox's bash opens /dev/tcp/<name>/<port>. A port answers only once the
// service listens on it, past any start its image runs first (Postgres's init listens on no TCP
// address).
func (s appServices) answers(ready context.Context, service uisession.Service) bool {
	probe, cancel := context.WithTimeout(ready, servicePortProbe)
	defer cancel()
	_, err := run(probe, nil, nil, "exec", containerName(s.ticket), "bash", "-c", `exec 3<>"/dev/tcp/$0/$1"`, service.Name, strconv.Itoa(service.Port))
	return err == nil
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

// Stop removes every service container of the ticket and gives the sandbox its whole slot back.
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
	if err := s.holdSandbox(ctx, s.limits); err != nil && !isMissing(err) {
		return err
	}
	return nil
}
