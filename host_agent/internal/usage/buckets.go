package usage

import (
	"math"
	"slices"
	"time"

	"github.com/tonypine/symphony/host_agent/internal/manifest"
)

// A bucket is a quarter hour, and a day of them is kept at most.
const (
	bucketLength = 15 * time.Minute
	maxBuckets   = 96
)

// bucket is one quarter hour. readings counts what went into it, so that one that got more since a report read it is
// sent again.
type bucket struct {
	start    time.Time
	readings int
	services map[string]*serviceBucket
}

type serviceBucket struct {
	cpu      *figure
	memoryMB figure
}

// figure is the last and the highest reading of one thing, and when the highest was.
type figure struct {
	last, highest float64
	highestAt     time.Time
}

func (f *figure) take(value float64, at time.Time) {
	if f.highestAt.IsZero() || value > f.highest {
		f.highest, f.highestAt = value, at
	}
	f.last = value
}

func (f figure) reported(now time.Time) manifest.UsageRange {
	return manifest.UsageRange{Last: f.last, Highest: f.highest, HighestSecondsAgo: secondsBetween(f.highestAt, now)}
}

// buckets are oldest first.
type buckets []*bucket

// at is the bucket now is in, made when there is none; the oldest goes past maxBuckets.
func (b *buckets) at(now time.Time) *bucket {
	start := now.Truncate(bucketLength)
	index, found := slices.BinarySearchFunc(*b, start, func(one *bucket, start time.Time) int { return one.start.Compare(start) })
	if !found {
		*b = slices.Insert(*b, index, &bucket{start: start, services: map[string]*serviceBucket{}})
	}
	running := (*b)[index]
	if len(*b) > maxBuckets {
		*b = slices.Delete(*b, 0, len(*b)-maxBuckets)
	}
	return running
}

// take puts a reading of service in the bucket; cpuPercent is nil when only its memory was read.
func (b *bucket) take(service string, cpuPercent *float64, memoryMB float64, at time.Time) {
	held := b.services[service]
	if held == nil {
		held = &serviceBucket{}
		b.services[service] = held
	}
	if cpuPercent != nil {
		if held.cpu == nil {
			held.cpu = &figure{}
		}
		held.cpu.take(*cpuPercent, at)
	}
	held.memoryMB.take(memoryMB, at)
	b.readings++
}

func (b *bucket) reported(now time.Time) manifest.UsageBucket {
	reported := manifest.UsageBucket{SecondsAgo: secondsBetween(b.start, now), Services: map[string]manifest.BucketServiceUsage{}}
	for service, held := range b.services {
		used := manifest.BucketServiceUsage{MemoryMB: held.memoryMB.reported(now)}
		if held.cpu != nil {
			cpu := held.cpu.reported(now)
			used.CPUPercent = &cpu
		}
		reported.Services[service] = used
	}
	return reported
}

// secondsBetween is never negative: the host's clock may be set back.
func secondsBetween(then, now time.Time) int { return max(0, int(now.Sub(then).Seconds())) }

func roundTenth(value float64) float64 { return math.Round(value*10) / 10 }
