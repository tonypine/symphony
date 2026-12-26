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
	// serviceShare is the most of the run's slot its services hold together while they run; the
	// sandbox keeps the rest, so the sandbox and its services never hold more than the slot.
	serviceShare = 0.5
	// serviceMostCPUs and serviceMostMemoryMB are the most one service holds of the slot: what a
	// database or a small app uses under a run's tests. The sandbox, where the run's builds, tests and
	// browsers are, keeps what the services leave (servicesHeldMB), so one idle database does not cost it half its memory.
	serviceMostCPUs     = 0.5
	serviceMostMemoryMB = 512
	// serviceMinCPUs and serviceMinMemoryMB are the least part of the slot one service is given: a
	// slot whose services' share cannot give each of them that much starts none.
	serviceMinCPUs     = 0.1
	serviceMinMemoryMB = 64
)

// appServices are a ticket's app services (uisession.Services): each a container
// symphony-svc-<ticket>-<name> on the sandbox's internal network, reachable from the sandbox at its
// name (--network-alias), labelled with the ticket so Remove finds them. The network's fence keeps
// them in as it keeps the sandbox in: they reach nothing outside it. limits is the run's slot: while
// services run each holds serviceMostCPUs and serviceMostMemoryMB of it, or an even part of
// serviceShare of it when they are too many for that, and the sandbox is held to the rest
// (docker update); each service is also held to servicePIDs processes.
// images are the ones the ticket's run may start: a request naming another is refused before
// anything is pulled, unless it adds a service from Docker Hub (Add).
// controlGroup is the folder of the sandbox's control group, on a host whose runs share its memory.
type appServices struct {
	ticket       string
	limits       sandbox.Limits
	images       *serviceImages
	controlGroup string
	// ownMemory: the sandbox is outside WorkSlice, and so are its services, which use its part.
	ownMemory bool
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

// checkAdded refuses a service added while the run works whose image neither the run's spec names
// nor Docker Hub holds. The run's agent may add what it needs, so any image of Docker Hub goes; a
// name on another registry is refused, since the host's daemon would ask that registry for a name
// the sandbox chose, past the run's egress fence.
func (s *serviceImages) checkAdded(services []uisession.Service) error {
	for _, service := range services {
		if s != nil && s.names(service.Image) {
			continue
		}
		if registry := imageRegistry(service.Image); registry != "" {
			return uisession.ImageError{Err: fmt.Errorf("app service %s: image %s is on %s, and a run adds images from Docker Hub only: declare the service in the manifest's services to use it", service.Name, service.Image, registry)}
		}
	}
	return nil
}

func (s *serviceImages) names(image string) bool {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.images[image]
}

// imageRegistry is the registry an image's name carries, "" for one of Docker Hub: a first path
// segment with a dot or a port, or localhost, is a registry, as docker reads it.
func imageRegistry(image string) string {
	first, _, found := strings.Cut(image, "/")
	if !found || !(strings.ContainsAny(first, ".:") || first == "localhost") {
		return ""
	}
	if first == "docker.io" || first == "index.docker.io" || first == "registry-1.docker.io" {
		return ""
	}
	return first
}

// ticketServices are a ticket's app services by its last run's limits and images (the driver's, set at each Create).
type ticketServices struct {
	driver *Driver
	ticket string
}

func (t ticketServices) now() appServices {
	services, _ := t.driver.heldServices(t.ticket)
	return services
}

func (t ticketServices) Start(ctx context.Context, services []uisession.Service) error {
	return t.now().Start(ctx, services)
}

func (t ticketServices) Add(ctx context.Context, services []uisession.Service) error {
	return t.now().Add(ctx, services)
}

func (t ticketServices) Stop(ctx context.Context) error { return t.now().Stop(ctx) }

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
	return s.startBeside(ctx, nil, services, services)
}

// Add starts the services that do not run yet beside the ticket's running ones, which keep
// running with their data: the run's agent asks for a service while it works. A service that runs
// already with the same image is left as it is; one whose name runs another image is an error.
// An image must be one the run's spec names or one of Docker Hub (checkAdded). Every service, the
// running ones too, is resized to an even part of the services' share of the slot, and Add returns
// once every service asked for is ready, as Start does.
func (s appServices) Add(ctx context.Context, services []uisession.Service) error {
	if err := s.images.checkAdded(services); err != nil {
		return err
	}
	running, err := s.running(ctx)
	if err != nil {
		return err
	}
	var fresh []uisession.Service
	for _, service := range services {
		image, runs := running[service.Name]
		switch {
		case !runs:
			fresh = append(fresh, service)
		case image != service.Image:
			return fmt.Errorf("app service %s runs %s in this run already: give the one on %s another name", service.Name, image, service.Image)
		}
	}
	names := make([]string, 0, len(running))
	for name := range running {
		names = append(names, name)
	}
	sort.Strings(names)
	return s.startBeside(ctx, names, fresh, services)
}

// startBeside pulls and runs fresh beside the running services named, each service holding an even
// part of the services' share of the slot, and waits until every one of awaited is ready.
func (s appServices) startBeside(ctx context.Context, running []string, fresh, awaited []uisession.Service) error {
	for _, service := range fresh {
		if strings.HasPrefix(service.Image, "-") {
			return fmt.Errorf("%q is not an image", service.Image)
		}
	}
	if err := pullImages(ctx, fresh); err != nil {
		return err
	}
	if count := len(running) + len(fresh); len(fresh) > 0 {
		share, err := s.size(ctx, running, count)
		if err != nil {
			return err
		}
		for _, service := range fresh {
			if _, err := run(ctx, nil, nil, s.runArgs(service, share)...); err != nil {
				return fmt.Errorf("app service %s (%s): %w", service.Name, service.Image, err)
			}
		}
	}
	ready, cancel := context.WithTimeout(ctx, serviceReadyTimeout)
	defer cancel()
	for _, service := range awaited {
		if err := s.awaitReady(ready, service); err != nil {
			return err
		}
	}
	return nil
}

// size holds the running services named to their part of the slot, as count services share it, and the sandbox to what
// it leaves them (servicesHeldMB); it answers a service's part.
func (s appServices) size(ctx context.Context, running []string, count int) (sandbox.Limits, error) {
	share, err := s.serviceLimits(count)
	if err != nil {
		return share, err
	}
	for _, name := range running {
		if _, err := run(ctx, nil, nil, append([]string{"update"}, append(limitArgs(share), serviceContainer(s.ticket, name))...)...); err != nil {
			return share, fmt.Errorf("sizing app service %s: %w", name, err)
		}
	}
	return share, s.limitSandbox(ctx, sandbox.Limits{
		CPUs: s.limits.CPUs - share.CPUs*float64(count), MemoryMB: s.limits.MemoryMB - s.servicesHeldMB(ctx, running, count, share),
		MemoryReservationMB: s.limits.MemoryReservationMB - share.MemoryReservationMB*count,
	})
}

// resize holds the sandbox and the services it runs to the slot as it is now: the sandbox to all of it when it runs
// none.
func (s appServices) resize(ctx context.Context) error {
	names, err := s.runningNames(ctx)
	if err != nil {
		return err
	}
	if len(names) == 0 {
		return s.limitSandbox(ctx, s.limits)
	}
	_, err = s.size(ctx, names, len(names))
	return err
}

// servicesHeldMB is what of the slot's memory the sandbox leaves its count services together, in MB: what the ones that
// run (named) use and memoryMarginMB to grow in, never more than their limits (share each). At most memoryMarginMB of
// those limits is left out, so services that grow to them all the same take little of what the host keeps free. One
// whose use can't be read counts its limit, and so does every one on a host that shares no memory, which keeps none free.
func (s appServices) servicesHeldMB(ctx context.Context, running []string, count int, share sandbox.Limits) int {
	limitsMB := share.MemoryMB * count
	if s.limits.MemoryReservationMB <= 0 {
		return limitsMB
	}
	usedMB := 0
	for _, name := range running {
		used, read := memoryUsedMB(ctx, serviceContainer(s.ticket, name))
		if !read {
			used = share.MemoryMB
		}
		usedMB += used
	}
	return min(limitsMB, max(usedMB+memoryMarginMB, limitsMB-memoryMarginMB))
}

// runningNames are the names of the ticket's service containers, in order.
func (s appServices) runningNames(ctx context.Context) ([]string, error) {
	running, err := s.running(ctx)
	if err != nil {
		return nil, err
	}
	names := make([]string, 0, len(running))
	for name := range running {
		names = append(names, name)
	}
	sort.Strings(names)
	return names, nil
}

// running are the ticket's service containers: each service's name and the image it runs, as it was
// asked for: without --no-trunc docker drops the digest of an image named by tag and digest.
func (s appServices) running(ctx context.Context) (map[string]string, error) {
	output, err := run(ctx, nil, nil, "ps", "--filter", "label=symphony.service", "--filter", "label=symphony.ticket="+s.ticket, "-a", "--no-trunc", "--format", `{{.Label "symphony.service"}} {{.Image}}`)
	if err != nil {
		return nil, fmt.Errorf("listing the app services: %w", err)
	}
	running := map[string]string{}
	for _, line := range strings.Split(strings.TrimSpace(string(output)), "\n") {
		if name, image, found := strings.Cut(strings.TrimSpace(line), " "); found {
			running[name] = image
		}
	}
	return running, nil
}

// serviceLimits is each of count services' part of the slot: serviceMostCPUs and serviceMostMemoryMB,
// and no more than an even part of serviceShare of it, in hundredths of a CPU and whole megabytes,
// so the sandbox keeps at least the rest. A part below
// serviceMinCPUs or serviceMinMemoryMB is an error naming the slot.
func (s appServices) serviceLimits(count int) (sandbox.Limits, error) {
	cpus := math.Min(serviceMostCPUs, math.Floor(s.limits.CPUs*serviceShare/float64(count)*100)/100)
	memory := min(serviceMostMemoryMB, int(float64(s.limits.MemoryMB)*serviceShare)/count)
	if cpus < serviceMinCPUs || memory < serviceMinMemoryMB {
		return sandbox.Limits{}, fmt.Errorf("the run's slot (%s CPUs, %d MB) cannot hold %d app services: each needs at least %s CPUs and %d MB of its half",
			strconv.FormatFloat(s.limits.CPUs, 'f', -1, 64), s.limits.MemoryMB, count, strconv.FormatFloat(serviceMinCPUs, 'f', -1, 64), serviceMinMemoryMB)
	}
	return sandbox.Limits{CPUs: cpus, MemoryMB: memory, MemoryReservationMB: min(memory, int(float64(s.limits.MemoryReservationMB)*serviceShare)/count)}, nil
}

// limitSandbox sets the running sandbox's CPUs and memory to limits. Beside other runs it ends whole when the system ends
// a process of it for memory, so its ticket's next run does the step again; alone, only the process ends, as no other run
// will leave it more, and the step says so.
func (s appServices) limitSandbox(ctx context.Context, limits sandbox.Limits) error {
	if _, err := run(ctx, nil, nil, append([]string{"update"}, append(limitArgs(limits), containerName(s.ticket))...)...); err != nil {
		return fmt.Errorf("sizing the sandbox beside its app services: %w", err)
	}
	if s.limits.SharedBy > 0 {
		if err := setStopsWhole(s.controlGroup, s.limits.SharedBy > 1); err != nil {
			return fmt.Errorf("having the sandbox end whole for memory: %w", err)
		}
	}
	return nil
}

// limitArgs hold a container to limits. One with a reservation uses no swap (its most is memory and swap together), so
// it ends at its limit and not by slowing the host down.
func limitArgs(limits sandbox.Limits) []string {
	memory := strconv.Itoa(limits.MemoryMB) + "m"
	args := []string{"--cpus", strconv.FormatFloat(limits.CPUs, 'f', -1, 64), "--memory", memory}
	if limits.MemoryReservationMB > 0 {
		args = append(args, "--memory-swap", memory, "--memory-reservation", strconv.Itoa(limits.MemoryReservationMB)+"m")
	}
	return args
}

func (s appServices) runArgs(service uisession.Service, limits sandbox.Limits) []string {
	args := []string{
		"run", "-d", "--name", serviceContainer(s.ticket, service.Name),
		"--label", "symphony.ticket=" + s.ticket, "--label", "symphony.service=" + service.Name,
		"--network", networkName(s.ticket), "--network-alias", service.Name,
		"--security-opt", "no-new-privileges",
	}
	args = append(args, limitArgs(limits)...)
	if !s.ownMemory {
		args = append(args, GroupArgs(limits.MemoryReservationMB)...)
	}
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

// pullImages pulls each image the host does not hold yet, all within servicePullTimeout. An image
// that is not pulled is a uisession.ImageError.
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
			return uisession.ImageError{Err: fmt.Errorf("app service %s (%s): the image was not pulled within %s", service.Name, service.Image, servicePullTimeout)}
		default:
			return uisession.ImageError{Err: fmt.Errorf("app service %s (%s): %w", service.Name, service.Image, err)}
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
		if _, err := run(ctx, nil, nil, append([]string{"rm", "-f", "-v"}, ids...)...); err != nil && !isMissing(err) {
			return fmt.Errorf("removing the app services: %w", err)
		}
	}
	return nil
}
