// Package usage reads what the services of the host's environments use: CPU and memory every Interval from the Docker
// daemon's Engine API, kept by quarter hour until a report took them, and the disk under their volumes every
// StorageInterval. CPU comes from counters that only grow, so use between two readings is in the next one, however
// short it was.
package usage

import (
	"context"
	"errors"
	"log"
	"math"
	"slices"
	"sync"
	"time"

	"github.com/tonypine/symphony/host_agent/internal/manifest"
)

const (
	// Interval is the time between two readings.
	Interval = 5 * time.Second
	// StorageInterval is the least time between two walks of the volumes, from the end of one to the next.
	StorageInterval = 5 * time.Minute
	// freshFor is how old a reading may be to be what a service uses now: one that failed is bridged.
	freshFor = 3 * Interval
)

// Meter reads the services it is told to watch. Its methods are safe from several goroutines, but only one Run.
type Meter struct {
	engine engine

	mu sync.Mutex
	// watched are the services to read, "project/service".
	watched map[string]bool
	// readAt is when the daemon last said which containers run, zero before it did.
	readAt  time.Time
	now     map[string]reading
	storage map[string]int
	buckets buckets

	// What follows is the sampling goroutine's alone. last is each watched container's last counters, limits its
	// memory's, running every container of the last answer, and host the processors' counter then.
	last    map[string]counters
	limits  map[string]uint64
	running map[string]bool
	host    uint64

	failures failures
	// storageFailures is the walk's alone.
	storageFailures failures
}

type reading struct {
	at      time.Time
	service manifest.ServiceUsage
}

// New is a Meter of the Docker daemon at socket.
func New(socket string, logger *log.Logger) *Meter {
	return &Meter{
		engine: newEngine(socket), now: map[string]reading{}, storage: map[string]int{}, last: map[string]counters{}, limits: map[string]uint64{},
		failures: failures{logger, map[string]bool{}}, storageFailures: failures{logger, map[string]bool{}},
	}
}

// Watch sets the services to read, by project. What is kept of others stays until a report took it.
func (m *Meter) Watch(projects map[string][]string) {
	watched := map[string]bool{}
	for project, services := range projects {
		for _, service := range services {
			watched[project+"/"+service] = true
		}
	}
	m.mu.Lock()
	defer m.mu.Unlock()
	m.watched = watched
}

// Run reads until ctx ends. The volumes are walked beside the readings, one walk at a time, so a slow disk holds up
// nothing but the next walk.
func (m *Meter) Run(ctx context.Context) {
	ticker := time.NewTicker(Interval)
	defer ticker.Stop()
	walked := make(chan struct{}, 1)
	var walking bool
	var lastWalk time.Time
	for {
		containers := m.sample(ctx, time.Now())
		if !walking && len(containers) > 0 && (lastWalk.IsZero() || time.Since(lastWalk) >= StorageInterval) {
			walking = true
			go func() {
				m.measureStorage(ctx, containers)
				walked <- struct{}{}
			}()
		}
		for waiting := true; waiting; {
			select {
			case <-ctx.Done():
				return
			case <-walked:
				walking, lastWalk = false, time.Now()
			case <-ticker.C:
				waiting = false
			}
		}
	}
}

// sample reads every watched service once and answers their containers.
func (m *Meter) sample(ctx context.Context, now time.Time) []container {
	m.mu.Lock()
	watched := m.watched
	m.mu.Unlock()
	if len(watched) == 0 {
		// Nothing is asked of the daemon, and what it said before is of no service any more.
		m.last, m.limits, m.running = map[string]counters{}, map[string]uint64{}, nil
		m.keepReadings(nil, nil, now)
		return nil
	}
	all, err := m.engine.containers(ctx)
	if ctx.Err() != nil {
		return nil
	}
	m.failures.tell("the containers", err)
	if err != nil {
		return nil
	}
	containers := slices.DeleteFunc(slices.Clone(all), func(one container) bool { return !watched[one.service] })
	readings := map[string]manifest.ServiceUsage{}
	host := m.host
	for _, one := range containers {
		used, at, err := m.read(ctx, one)
		if ctx.Err() != nil {
			return nil
		}
		if errors.Is(err, errGone) {
			continue
		}
		m.failures.tell(one.service, err)
		if err != nil {
			continue
		}
		host = max(host, at)
		if other, two := readings[one.service]; two {
			used = together(other, used)
		}
		readings[one.service] = used
	}
	m.forget(all, host)
	m.keepReadings(containers, readings, now)
	return containers
}

// read is what the container uses, and the processors' counter at the reading.
func (m *Meter) read(ctx context.Context, one container) (manifest.ServiceUsage, uint64, error) {
	now, memory, err := m.engine.stats(ctx, one.id)
	if err != nil {
		return manifest.ServiceUsage{}, 0, err
	}
	used := manifest.ServiceUsage{CPUPercent: m.cpuPercent(one.id, now), MemoryMB: max(1, toMB(memory))}
	m.last[one.id] = now
	limit, known := m.limits[one.id]
	if !known {
		limit, err = m.engine.memoryLimit(ctx, one.id)
		if !errors.Is(err, errGone) && ctx.Err() == nil {
			m.failures.tell("the memory limit of "+one.service, err)
		}
		if err == nil {
			m.limits[one.id] = limit
		}
	}
	used.LimitMB = toMB(limit)
	return used, now.host, nil
}

// together is what two containers of one service use, as while one replaces the other.
func together(one, other manifest.ServiceUsage) manifest.ServiceUsage {
	sum := manifest.ServiceUsage{CPUPercent: one.CPUPercent, MemoryMB: one.MemoryMB + other.MemoryMB}
	if one.CPUPercent != nil && other.CPUPercent != nil {
		percent := roundTenth(min(100, *one.CPUPercent+*other.CPUPercent))
		sum.CPUPercent = &percent
	} else if one.CPUPercent == nil {
		sum.CPUPercent = other.CPUPercent
	}
	if one.LimitMB > 0 && other.LimitMB > 0 {
		sum.LimitMB = one.LimitMB + other.LimitMB
	}
	return sum
}

// cpuPercent is the container's share of the processors since it was last read, nil when that can't be told. One that
// started meanwhile, or started again (its counter went back), used since then all its counter says.
func (m *Meter) cpuPercent(id string, now counters) *float64 {
	before, read := m.last[id]
	switch {
	case read && now.container < before.container:
		before.container = 0
	case !read && m.running != nil && !m.running[id] && m.host > 0:
		before = counters{host: m.host}
	case !read:
		return nil
	}
	if now.host <= before.host {
		return nil
	}
	percent := roundTenth(min(100, 100*float64(now.container-before.container)/float64(now.host-before.host)))
	return &percent
}

// forget drops what is kept of the containers that no longer run.
func (m *Meter) forget(all []container, host uint64) {
	m.running, m.host = map[string]bool{}, host
	for _, one := range all {
		m.running[one.id] = true
	}
	for id := range m.last {
		if !m.running[id] {
			delete(m.last, id)
			delete(m.limits, id)
		}
	}
}

// keepReadings makes readings what the services use now and puts them in the running bucket. A service of containers
// that was not read keeps its last reading; one with none has nothing now, but its volumes are still there.
func (m *Meter) keepReadings(containers []container, readings map[string]manifest.ServiceUsage, at time.Time) {
	m.mu.Lock()
	defer m.mu.Unlock()
	m.readAt = at
	for service := range m.now {
		if !runs(containers, service) {
			delete(m.now, service)
		}
	}
	for service := range m.storage {
		if !m.watched[service] {
			delete(m.storage, service)
		}
	}
	if len(readings) == 0 {
		return
	}
	running := m.buckets.at(at)
	for service, used := range readings {
		m.now[service] = reading{at, used}
		running.take(service, used.CPUPercent, float64(used.MemoryMB), at)
	}
}

func runs(containers []container, service string) bool {
	return slices.ContainsFunc(containers, func(one container) bool { return one.service == service })
}

// Sent is what a report held, for Accepted.
type Sent map[time.Time]int

// Reported is what a report made now says, nil when the daemon does not answer or there is nothing to say. Sent goes
// to Accepted once Symphony took the report.
func (m *Meter) Reported(now time.Time) (*manifest.Usage, Sent) {
	m.mu.Lock()
	defer m.mu.Unlock()
	if m.readAt.IsZero() || now.Sub(m.readAt) > freshFor {
		return nil, nil
	}
	usage := &manifest.Usage{Now: map[string]manifest.ServiceUsage{}, StorageMB: map[string]int{}, Buckets: []manifest.UsageBucket{}}
	for service, read := range m.now {
		if now.Sub(read.at) <= freshFor {
			usage.Now[service] = read.service
		}
	}
	for service, used := range m.storage {
		usage.StorageMB[service] = used
	}
	sent := Sent{}
	for _, one := range m.buckets {
		usage.Buckets = append(usage.Buckets, one.reported(now))
		sent[one.start] = one.readings
	}
	if len(usage.Now) == 0 && len(usage.Buckets) == 0 {
		return nil, nil
	}
	return usage, sent
}

// Accepted forgets the buckets of sent that are over and got nothing since.
func (m *Meter) Accepted(sent Sent, now time.Time) {
	m.mu.Lock()
	defer m.mu.Unlock()
	m.buckets = slices.DeleteFunc(m.buckets, func(one *bucket) bool {
		readings, held := sent[one.start]
		return held && readings == one.readings && !now.Before(one.start.Add(bucketLength))
	})
}

func toMB(bytes uint64) int { return int(math.Round(float64(bytes) / (1 << 20))) }

// failures logs what can't be read once when it starts and once when it is over. Each goroutine has its own.
type failures struct {
	log     *log.Logger
	failing map[string]bool
}

func (f failures) tell(what string, err error) {
	switch {
	case err != nil && !f.failing[what]:
		f.failing[what] = true
		f.log.Printf("usage: %s can't be read: %v", what, err)
	case err == nil && f.failing[what]:
		delete(f.failing, what)
		f.log.Printf("usage: %s can be read again", what)
	}
}
