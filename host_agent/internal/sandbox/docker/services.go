package docker

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"math"
	"os/exec"
	"sort"
	"strconv"
	"strings"
	"sync"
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
	// serviceMinCPUs and serviceMinMemoryMB are the least part of the slot one service is given: a
	// slot whose services' share cannot give each of them that much starts none.
	serviceMinCPUs     = 0.1
	serviceMinMemoryMB = 64
)

// appServices are a ticket's app services (uisession.Services): each a container
// symphony-svc-<ticket>-<name> on the sandbox's internal network, reachable from the sandbox at its
// name (--network-alias), labelled with the ticket so Remove finds them. The network's fence keeps
// them in as it keeps the sandbox in: they reach nothing outside it. limits is the run's slot: while
// services run they hold serviceShare of its CPUs and memory, split evenly between them, and the
// sandbox is held to the rest (docker update); each service is also held to servicePIDs processes.
// images are the ones the ticket's run may start: a request naming another is refused before
// anything is pulled.
type appServices struct {
	ticket string
	limits sandbox.Limits
	images *serviceImages
}

// serviceImages are the app-service images a ticket's run may start: those its spec names
// (sandbox.Spec.AppServiceImages), set again at each of its runs' Create. The sandbox asks for its
// services over its agent socket, so it could name any image, and the host's daemon pulls with the
// host's own internet access: only an image Symphony named is pulled.
type serviceImages struct {
	mu     sync.Mutex
	images map[string]bool
}

func (s *serviceImages) set(images []string) {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.images = make(map[string]bool, len(images))
	for _, image := range images {
		s.images[image] = true
	}
}

// check refuses services that name an image the run's spec does not.
func (s *serviceImages) check(services []uisession.Service) error {
	if s == nil {
		return errors.New("the run's spec names no app service")
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	for _, service := range services {
		if !s.images[service.Image] {
			return fmt.Errorf("app service %s: the run's spec does not name image %s", service.Name, service.Image)
		}
	}
	return nil
}

func serviceContainer(ticket, name string) string { return "symphony-svc-" + ticket + "-" + name }

// Start removes the ticket's services, then starts these: a pass starts from fresh databases. A
// request naming an image the run's spec does not is refused, before anything else. The
// images the host lacks are pulled first, within servicePullTimeout; the sandbox gives up the
// services' share of the slot, each service runs, and Start returns once every one is running,
// healthy where its image declares a healthcheck and, where it has a port, answering a connect from
// the sandbox, all within serviceReadyTimeout. An error names the service that did not start or get
// ready, and the port that never answered.
func (s appServices) Start(ctx context.Context, services []uisession.Service) error {
	if err := s.images.check(services); err != nil {
		return err
	}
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
	share, err := s.serviceLimits(len(services))
	if err != nil {
		return err
	}
	if err := s.limitSandbox(ctx, sandbox.Limits{CPUs: s.limits.CPUs - share.CPUs*float64(len(services)), MemoryMB: s.limits.MemoryMB - share.MemoryMB*len(services)}); err != nil {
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
// in hundredths of a CPU and whole megabytes, so the sandbox keeps at least the rest. A part below
// serviceMinCPUs or serviceMinMemoryMB is an error naming the slot.
func (s appServices) serviceLimits(count int) (sandbox.Limits, error) {
	cpus := math.Floor(s.limits.CPUs*serviceShare/float64(count)*100) / 100
	memory := int(float64(s.limits.MemoryMB)*serviceShare) / count
	if cpus < serviceMinCPUs || memory < serviceMinMemoryMB {
		return sandbox.Limits{}, fmt.Errorf("the run's slot (%s CPUs, %d MB) cannot hold %d app services: each needs at least %s CPUs and %d MB of its half",
			strconv.FormatFloat(s.limits.CPUs, 'f', -1, 64), s.limits.MemoryMB, count, strconv.FormatFloat(serviceMinCPUs, 'f', -1, 64), serviceMinMemoryMB)
	}
	return sandbox.Limits{CPUs: cpus, MemoryMB: memory}, nil
}

// limitSandbox sets the running sandbox's CPUs and memory to limits.
func (s appServices) limitSandbox(ctx context.Context, limits sandbox.Limits) error {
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
				waitingOn, err := s.answers(ready, service)
				if err != nil {
					return fmt.Errorf("app service %s (%s): the sandbox cannot probe port %d: %w", service.Name, service.Image, service.Port, err)
				}
				if waitingOn == "" {
					return nil
				}
				// A probe the deadline cut short says only that it was killed: the one before it said why.
				if ready.Err() == nil || last == "" {
					last = waitingOn
				}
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

// answers probes a connect from the sandbox to the service's port, within servicePortProbe: the
// sandbox's bash opens /dev/tcp/<name>/<port>. It gives what the start still waits on, "" once the
// port answers (at once for a service with no port). A port answers only once the service listens
// on it, past any start its image runs first (Postgres's init listens on no TCP address). The
// probe's exit status tells the failures apart: 126 or 127 is a probe the sandbox cannot run (no
// bash), the error, so the start does not wait its bound on it; any other (1 for the connect bash
// refused, or docker's own for a sandbox restarting) and a probe out of time are tried again.
func (s appServices) answers(ready context.Context, service uisession.Service) (string, error) {
	if service.Port == 0 {
		return "", nil
	}
	probe, cancel := context.WithTimeout(ready, servicePortProbe)
	defer cancel()
	_, err := run(probe, nil, nil, "exec", containerName(s.ticket), "bash", "-c", `exec 3<>"/dev/tcp/$0/$1"`, service.Name, strconv.Itoa(service.Port))
	var exited *exec.ExitError
	switch {
	case err == nil:
		return "", nil
	case probe.Err() == nil && errors.As(err, &exited) && (exited.ExitCode() == 126 || exited.ExitCode() == 127):
		return "", err
	default:
		return fmt.Sprintf("nothing answers on port %d (%s)", service.Port, probeFailure(err)), nil
	}
}

// probeFailure is the last line the failed probe printed (bash's or docker's own words), else the error.
func probeFailure(err error) string {
	var failed *commandError
	if errors.As(err, &failed) {
		if lines := strings.Split(strings.TrimSpace(failed.stderr), "\n"); lines[len(lines)-1] != "" {
			return lines[len(lines)-1]
		}
	}
	return err.Error()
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

// Stop removes every service container of the ticket and gives the sandbox its whole slot back,
// whether or not any service was found: a start that failed before its first service ran, or a
// service removed by hand, has left the sandbox on the rest of the slot all the same.
func (s appServices) Stop(ctx context.Context) error {
	if err := s.removeServices(ctx); err != nil {
		return err
	}
	if err := s.limitSandbox(ctx, s.limits); err != nil && !isMissing(err) {
		return err
	}
	return nil
}

// removeServices removes every service container of the ticket and leaves the sandbox's limits
// alone: a sandbox about to be removed has no slot to be given back.
func (s appServices) removeServices(ctx context.Context) error {
	output, err := run(ctx, nil, nil, "ps", "-aq", "--filter", "label=symphony.service", "--filter", "label=symphony.ticket="+s.ticket)
	if err != nil {
		return fmt.Errorf("listing the app services: %w", err)
	}
	if ids := strings.Fields(string(output)); len(ids) > 0 {
		if _, err := run(ctx, nil, nil, append([]string{"rm", "-f"}, ids...)...); err != nil && !isMissing(err) {
			return fmt.Errorf("removing the app services: %w", err)
		}
	}
	return nil
}
