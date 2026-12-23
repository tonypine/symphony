//go:build unix

// Package buildstore is symphony-build: it runs a build once per source tree and keeps what it leaves, for any
// repository. A build asked for again, on the same sources, platform and tools, is put back instead of run:
//
//	symphony-build --artifact dist -- pnpm build
//
// A build's key (key.go) is made from the working copy, uncommitted changes included, so nothing needs to be told that a
// source changed. The key is locked while it is built: another job that asks for the same build waits and takes it.
//
// Who shares builds follows from where the store is, never from a rule here: a ticket's sandbox has it on the ticket's own
// disk ($HOME/.symphony/builds), and a machine of GitHub jobs on its repository's cache disk (StoreVariable).
//
// A build that can't be keyed (no git repository, a submodule with changes) or a store that can't be used never fails a
// build: the command runs plainly, and why is said on stderr.
package buildstore

import (
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
	"os/signal"
	"path/filepath"
	"strings"
	"syscall"
	"time"
)

const (
	// StoreVariable names the store's folder; unset, it is $HOME/.symphony/builds.
	StoreVariable = "SYMPHONY_BUILD_STORE"
	// KeptVariable names the folder compilers' own folders (Build.Kept) are kept in between jobs. Unset, none is kept:
	// a ticket's workspace stays as it is between runs, so its compilers' folders do too.
	KeptVariable = "SYMPHONY_BUILD_KEPT"
	recordName   = "build.json"
)

// Build is a build asked for: its command, run in Dir, and the paths it leaves (Artifacts, relative to Dir).
type Build struct {
	Dir       string
	Command   []string
	Artifacts []string
	// Inputs narrows the key to these paths of the repository (relative to Dir); none means the whole tree.
	Inputs []string
	// Env names the variables whose values the build depends on.
	Env []string
	// Kept are the compiler's own folders (relative to Dir): put back before a build and saved after it (kept.go).
	Kept []string
	// Clean asks for a build made with its Kept folders emptied, and takes no other.
	Clean bool
}

// Store builds, or puts back what was built.
type Store struct {
	Dir     string
	KeptDir string
	Stdin   io.Reader
	Stdout  io.Writer
	Stderr  io.Writer
	// Tools are the versions of the build tools (ToolVersions, but in tests).
	Tools func(dir string) []string
	// FreeBytes is the free space of a folder's disk; Now the time.
	FreeBytes func(path string) (uint64, error)
	Now       func() time.Time
}

// record is what the store says of a kept build. It is written last, so a folder without one is no build.
type record struct {
	Command   []string  `json:"command"`
	Artifacts []string  `json:"artifacts"`
	Clean     bool      `json:"clean"`
	Seconds   float64   `json:"seconds"`
	BuiltAt   time.Time `json:"built_at"`
}

// Run makes build, or puts back its artifacts, and returns the exit status: the command's own when it ran.
func (s Store) Run(build Build) int {
	key, err := s.keyOf(build)
	if err != nil {
		s.note("not kept: %v", err)
		return s.execute(build)
	}
	if len(build.Artifacts) == 0 {
		return s.executeOnKept(build, key)
	}
	if err := os.MkdirAll(s.Dir, 0o755); err != nil {
		s.note("not kept: %v", err)
		return s.execute(build)
	}
	if s.takeShared(build, key) {
		return 0
	}
	lock, err := acquire(s.lockPath(key), syscall.LOCK_EX, func() { s.note("another job is making this build; waiting for it") })
	if err != nil {
		s.note("not kept: %v", err)
		return s.execute(build)
	}
	defer lock.release()
	// The job waited for may have made it.
	if s.take(build, key) {
		return 0
	}
	return s.make(build, key)
}

// executeOnKept runs a command that leaves nothing to put back, on what its compiler keeps. What it compiled is kept
// though it fails: tests that fail were built all the same. A command a signal ended may have stopped in a write.
func (s Store) executeOnKept(build Build, key buildKey) int {
	s.prune()
	kept := s.keptFolders(build, key)
	if err := kept.prepare(); err != nil {
		s.note("kept folders: %v", err)
	}
	status := s.execute(build)
	if status > 128 {
		return status
	}
	if err := kept.save(); err != nil {
		s.note("kept folders: %v", err)
	}
	return status
}

func (s Store) make(build Build, key buildKey) int {
	// Before the build too: on a full disk it would fail, and nothing would ever make room.
	s.prune()
	kept := s.keptFolders(build, key)
	if err := kept.prepare(); err != nil {
		s.note("kept folders: %v", err)
	}
	for _, artifact := range build.Artifacts {
		// What an earlier build left must never be filed as this one's.
		if err := os.RemoveAll(filepath.Join(build.Dir, artifact)); err != nil {
			s.note("%s could not be cleared: %v", artifact, err)
			return 1
		}
	}
	started := s.Now()
	if status := s.execute(build); status != 0 {
		return status
	}
	seconds := s.Now().Sub(started).Seconds()
	if err := kept.save(); err != nil {
		s.note("kept folders: %v", err)
	}
	after, err := s.keyOf(build)
	switch {
	case err != nil:
		s.note("not kept: %v", err)
	case after.hash != key.hash:
		s.note("not kept: the sources changed while it was built")
	default:
		s.prune()
		if err := s.file(build, key, seconds); err != nil {
			s.note("not kept: %v", err)
		}
	}
	return 0
}

// takeShared takes the build while others may be taking it too, and never waits for one that makes it.
func (s Store) takeShared(build Build, key buildKey) bool {
	lock, held := tryAcquire(s.lockPath(key), syscall.LOCK_SH)
	if !held {
		return false
	}
	defer lock.release()
	return s.take(build, key)
}

// take puts the key's artifacts back, each beside its place and then moved in, so a stopped take leaves no half of one.
func (s Store) take(build Build, key buildKey) bool {
	entry := s.entry(key)
	var kept record
	contents, err := os.ReadFile(filepath.Join(entry, recordName))
	if err != nil || json.Unmarshal(contents, &kept) != nil || (build.Clean && !kept.Clean) {
		return false
	}
	for index, artifact := range build.Artifacts {
		target := filepath.Join(build.Dir, artifact)
		if err := replaceWithCopy(filepath.Join(entry, fmt.Sprint(index)), target); err != nil {
			s.note("the kept build could not be put back, so it is made again: %v", err)
			return false
		}
	}
	now := s.Now()
	_ = os.Chtimes(entry, now, now) // the last use, which prune goes by
	s.note("%s: already built from these sources (%.0f s saved)", strings.Join(build.Command, " "), kept.Seconds)
	return true
}

func (s Store) file(build Build, key buildKey, seconds float64) error {
	entry := s.entry(key)
	making, err := os.MkdirTemp(s.Dir, ".making-")
	if err != nil {
		return err
	}
	defer os.RemoveAll(making)
	if err := os.Chmod(making, 0o755); err != nil {
		return err
	}
	for index, artifact := range build.Artifacts {
		path := filepath.Join(build.Dir, artifact)
		if _, err := os.Lstat(path); errors.Is(err, os.ErrNotExist) {
			return fmt.Errorf("the command left no %s", artifact)
		}
		if err := copyTree(path, filepath.Join(making, fmt.Sprint(index))); err != nil {
			return err
		}
	}
	contents, err := json.Marshal(record{Command: build.Command, Artifacts: build.Artifacts, Clean: build.Clean, Seconds: seconds, BuiltAt: s.Now()})
	if err != nil {
		return err
	}
	if err := os.WriteFile(filepath.Join(making, recordName), contents, 0o644); err != nil {
		return err
	}
	if err := os.RemoveAll(entry); err != nil {
		return err
	}
	return os.Rename(making, entry)
}

// execute runs the command in the build's folder with this process's own streams. A signal that asks this process to stop
// is passed on, and the command's end is waited for.
func (s Store) execute(build Build) int {
	command := exec.Command(build.Command[0], build.Command[1:]...)
	command.Dir, command.Stdin, command.Stdout, command.Stderr = build.Dir, s.Stdin, s.Stdout, s.Stderr
	signals := make(chan os.Signal, 4)
	signal.Notify(signals, syscall.SIGTERM, syscall.SIGINT, syscall.SIGHUP)
	defer signal.Stop(signals)
	if err := command.Start(); err != nil {
		s.note("%v", err)
		return 127
	}
	ended := make(chan error, 1)
	go func() { ended <- command.Wait() }()
	for {
		select {
		case received := <-signals:
			_ = command.Process.Signal(received)
		case <-ended:
			state := command.ProcessState
			if status, ok := state.Sys().(syscall.WaitStatus); ok && status.Signaled() {
				return 128 + int(status.Signal())
			}
			return state.ExitCode()
		}
	}
}

func (s Store) entry(key buildKey) string    { return filepath.Join(s.Dir, key.hash) }
func (s Store) lockPath(key buildKey) string { return filepath.Join(s.Dir, "."+key.hash+".lock") }

func (s Store) note(format string, arguments ...any) {
	fmt.Fprintf(s.Stderr, "symphony-build: "+format+"\n", arguments...)
}
