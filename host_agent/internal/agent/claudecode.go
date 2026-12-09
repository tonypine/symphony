package agent

import (
	"context"
	"errors"
	"log"
	"sync"
	"time"

	"github.com/tonypine/symphony/host_agent/internal/channel"
	"github.com/tonypine/symphony/host_agent/internal/manifest"
	"github.com/tonypine/symphony/host_agent/internal/runnerrelease"
)

// The waits between a failed fetch of the pinned Claude Code and the next: the first, doubled
// after each failure up to the last.
const (
	ClaudeCodeMinBackoff = 30 * time.Second
	ClaudeCodeMaxBackoff = 10 * time.Minute
)

// maxClaudeCodeError bounds the reason a status carries.
const maxClaudeCodeError = 300

// ClaudeCodeKeeper fetches the Claude Code version Symphony pins (the report's answer) into the
// runner cache ahead of the host's runs, and says how it stands (Status), which the host reports:
// Symphony holds a run until the host has it. A fetch that failed on the way (the network, a stall,
// the disk) is tried again after ClaudeCodeMinBackoff, doubled up to ClaudeCodeMaxBackoff; one whose
// SHA-256 is not the pinned one is not, until Symphony pins another. A new pin is fetched at once.
type ClaudeCodeKeeper struct {
	Cache    *runnerrelease.Cache
	Download runnerrelease.Download
	// Changed is told when the status changed, so the host reports it at once.
	Changed func()
	Log     *log.Logger
	// MinBackoff and MaxBackoff default to ClaudeCodeMinBackoff and ClaudeCodeMaxBackoff.
	MinBackoff time.Duration
	MaxBackoff time.Duration

	mu     sync.Mutex
	pin    channel.ClaudeCodePin
	status *manifest.ClaudeCodeStatus
	wake   chan struct{}
}

// Want makes pin the version the host keeps: a new one is fetched at once; the same one changes
// nothing.
func (k *ClaudeCodeKeeper) Want(pin *channel.ClaudeCodePin) {
	if pin == nil || pin.Version == "" {
		return
	}
	k.mu.Lock()
	if *pin == k.pin {
		k.mu.Unlock()
		return
	}
	k.pin = *pin
	k.status = &manifest.ClaudeCodeStatus{Version: pin.Version, State: manifest.ClaudeCodeFetching}
	wake := k.wakeChannel()
	k.mu.Unlock()
	select {
	case wake <- struct{}{}:
	default:
	}
	k.changed()
}

// Status is how the host stands with the pinned version; nil before Symphony named one.
func (k *ClaudeCodeKeeper) Status() *manifest.ClaudeCodeStatus {
	k.mu.Lock()
	defer k.mu.Unlock()
	if k.status == nil {
		return nil
	}
	status := *k.status
	return &status
}

// Folder is the cache folder of the pinned version, which the cache keeps whatever runs use;
// empty before Symphony named one.
func (k *ClaudeCodeKeeper) Folder() string {
	k.mu.Lock()
	defer k.mu.Unlock()
	if k.pin.Version == "" {
		return ""
	}
	return runnerrelease.ClaudeCodeFolder(k.pin.Version)
}

// Run fetches each version Want names, trying a failed fetch again as Status says, until ctx ends.
func (k *ClaudeCodeKeeper) Run(ctx context.Context) {
	minimum, maximum := k.MinBackoff, k.MaxBackoff
	if minimum <= 0 {
		minimum = ClaudeCodeMinBackoff
	}
	if maximum <= 0 {
		maximum = ClaudeCodeMaxBackoff
	}
	k.mu.Lock()
	wake := k.wakeChannel()
	k.mu.Unlock()
	// fetched is the pin the host settled (ready, or a mismatch), attempted the last one it tried.
	var fetched, attempted channel.ClaudeCodePin
	backoff := minimum
	for {
		k.mu.Lock()
		pin := k.pin
		k.mu.Unlock()
		var retry <-chan time.Time
		if pin.Version != "" && pin != fetched {
			if pin != attempted {
				attempted, backoff = pin, minimum
			} else {
				// A retry: the status says it is fetching again, not a next attempt now past.
				k.settle(pin, manifest.ClaudeCodeStatus{State: manifest.ClaudeCodeFetching})
			}
			_, err := k.Cache.FetchClaudeCode(ctx, pin.Version, pin.Platform, pin.SHA256, k.Download)
			if ctx.Err() != nil {
				return
			}
			switch {
			case err == nil:
				k.settle(pin, manifest.ClaudeCodeStatus{State: manifest.ClaudeCodeReady})
				fetched = pin
			case errors.Is(err, runnerrelease.ErrDigestMismatch):
				k.Log.Printf("Claude Code %s: %v; not fetched again until Symphony pins another", pin.Version, err)
				k.settle(pin, manifest.ClaudeCodeStatus{State: manifest.ClaudeCodeMismatch, Error: reason(err)})
				fetched = pin
			default:
				next := time.Now().Add(backoff)
				k.Log.Printf("Claude Code %s: %v; again at %s", pin.Version, err, next.UTC().Format(time.RFC3339))
				k.settle(pin, manifest.ClaudeCodeStatus{
					State: manifest.ClaudeCodeRetrying, Error: reason(err), NextAttemptAt: next.UTC().Format(time.RFC3339),
				})
				retry = time.After(backoff)
				backoff = min(backoff*2, maximum)
			}
		}
		select {
		case <-ctx.Done():
			return
		case <-wake:
		case <-retry:
		}
	}
}

// settle records status for pin, unless Symphony pinned another meanwhile.
func (k *ClaudeCodeKeeper) settle(pin channel.ClaudeCodePin, status manifest.ClaudeCodeStatus) {
	k.mu.Lock()
	if k.pin != pin {
		k.mu.Unlock()
		return
	}
	status.Version = pin.Version
	k.status = &status
	k.mu.Unlock()
	k.changed()
}

func (k *ClaudeCodeKeeper) changed() {
	if k.Changed != nil {
		k.Changed()
	}
}

// wakeChannel is the channel Want wakes Run on; k.mu is held.
func (k *ClaudeCodeKeeper) wakeChannel() chan struct{} {
	if k.wake == nil {
		k.wake = make(chan struct{}, 1)
	}
	return k.wake
}

func reason(err error) string {
	text := err.Error()
	if len(text) > maxClaudeCodeError {
		text = text[:maxClaudeCodeError] + "…"
	}
	return text
}
