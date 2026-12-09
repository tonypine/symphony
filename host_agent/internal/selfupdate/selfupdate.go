// Package selfupdate swaps the agent's own program for the build Symphony serves, when Symphony
// sends agent.update: Install downloads the new build beside the running one, checks its SHA-256
// against the one the command carries, and puts it in place of the running program, keeping the
// old one aside. The agent then exits with ExitCode, and its supervisor (systemd on a Linux host,
// the Windows service manager on a machine) starts the new build.
//
// The new build is on trial until Symphony took one of its reports and its command stream heard
// from Symphony (the agent's commitUpdate): each start calls Settle, which counts the starts; past
// MaxStarts without a Commit (the new build keeps failing, or exits at TrialTimeout with its trial
// not ended) it puts the old program back and the agent exits, so the supervisor starts the old one
// again. Commit forgets the old one.
package selfupdate

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"runtime"
	"strconv"
	"time"
)

// ExitCode is what the agent exits with to have its supervisor start it again on the new build (or,
// after a rollback, the old one). systemd restarts it whatever the code (Restart=always); the Windows
// service manager restarts a service whose process ends while it runs (the installer's recovery
// actions).
const ExitCode = 75

// MaxStarts is how many times a new build may start before it reports once; at the next start the
// old program is put back.
const MaxStarts = 3

// TrialTimeout is how long a new build runs without ending its trial before it exits, for its
// supervisor to start it again: a build that runs but cannot hear Symphony's commands is rolled
// back MaxStarts starts later.
const TrialTimeout = 10 * time.Minute

// ErrDigestMismatch is a download whose SHA-256 is not the one agent.update carries: nothing is
// installed.
var ErrDigestMismatch = errors.New("the downloaded build's SHA-256 is not the one Symphony sent")

// Fetch writes the new build to out.
type Fetch func(ctx context.Context, out io.Writer) error

// Start is what Settle found at the agent's start.
type Start int

const (
	// Usual is a start with no update on trial.
	Usual Start = iota
	// Trial is a start of a new build that has not reported yet.
	Trial
	// RolledBack is a start of a new build that started MaxStarts times without reporting: the old
	// program is back in place, and the agent exits for its supervisor to start it.
	RolledBack
)

// trial is the file beside the program while a new build is on trial: the old program's path and
// the new build's starts so far.
type trial struct {
	Previous string `json:"previous"`
	Starts   int    `json:"starts"`
}

func trialPath(executable string) string { return executable + ".update" }

// Arch is the architecture of this build, in the names Symphony serves the agent's binary by
// (GET /agent/binary/<arch>): Linux by Debian's (amd64, arm64), others by their system's name
// before it (darwin-arm64, windows-amd64).
func Arch() string { return archOf(runtime.GOOS, runtime.GOARCH) }

func archOf(system, arch string) string {
	if system == "linux" {
		return arch
	}
	return system + "-" + arch
}

// Install downloads the new build with fetch beside executable, checks its SHA-256 is want, and
// puts it in place of executable, which is moved aside (executable.old, or a name of its own when
// that one cannot be removed: a Windows program still running from it). The new build is then on
// trial (Settle). Anything that fails leaves executable as it was.
func Install(ctx context.Context, executable, want string, fetch Fetch) error {
	incoming := executable + ".new"
	if err := download(ctx, incoming, want, fetch); err != nil {
		_ = os.Remove(incoming)
		return err
	}
	aside := asidePath(executable)
	if err := os.Rename(executable, aside); err != nil {
		_ = os.Remove(incoming)
		return fmt.Errorf("moving the running program aside: %w", err)
	}
	if err := os.Rename(incoming, executable); err != nil {
		_ = os.Rename(aside, executable)
		_ = os.Remove(incoming)
		return fmt.Errorf("putting the new build in place: %w", err)
	}
	if err := writeTrial(executable, trial{Previous: aside}); err != nil {
		// With no trial, nothing could put the old program back: it goes back now.
		_ = os.Remove(executable)
		_ = os.Rename(aside, executable)
		return fmt.Errorf("recording the update: %w", err)
	}
	syncFolder(filepath.Dir(executable))
	return nil
}

// syncFolder flushes the folder's entries (the renames) to disk, so a power loss soon after leaves
// the program and its trial as they were renamed. Best effort: Windows opens no folder to sync.
func syncFolder(path string) {
	folder, err := os.Open(path)
	if err != nil {
		return
	}
	_ = folder.Sync()
	_ = folder.Close()
}

func download(ctx context.Context, path, want string, fetch Fetch) error {
	file, err := os.OpenFile(path, os.O_CREATE|os.O_TRUNC|os.O_WRONLY, 0o755)
	if err != nil {
		return fmt.Errorf("the new build's file: %w", err)
	}
	hash := sha256.New()
	err = fetch(ctx, io.MultiWriter(file, hash))
	if err == nil {
		// On disk before it is renamed into place: a rename is not a flush of the file's data.
		err = file.Sync()
	}
	if closed := file.Close(); err == nil {
		err = closed
	}
	if err != nil {
		return fmt.Errorf("downloading the new build: %w", err)
	}
	if got := hex.EncodeToString(hash.Sum(nil)); got != want {
		return fmt.Errorf("%w (%s, not %s)", ErrDigestMismatch, got, want)
	}
	// The mode asked at creation is narrowed by the umask: the program must run.
	return os.Chmod(path, 0o755)
}

func asidePath(executable string) string {
	aside := executable + ".old"
	if err := os.Remove(aside); err == nil || errors.Is(err, os.ErrNotExist) {
		return aside
	}
	return executable + "." + strconv.FormatInt(time.Now().UnixNano(), 10) + ".old"
}

// Settle counts this start of executable when a new build is on trial, and past MaxStarts puts the
// old program back (RolledBack). A trial file that does not read is removed: the build that runs
// is kept.
func Settle(executable string) (Start, error) {
	data, err := os.ReadFile(trialPath(executable))
	if errors.Is(err, os.ErrNotExist) {
		return Usual, nil
	}
	var current trial
	if err == nil {
		err = json.Unmarshal(data, &current)
	}
	if err != nil || current.Previous == "" {
		_ = os.Remove(trialPath(executable))
		return Usual, fmt.Errorf("an unreadable update record, removed: %v", err)
	}
	if current.Starts >= MaxStarts {
		return rollBack(executable, current)
	}
	current.Starts++
	if err := writeTrial(executable, current); err != nil {
		return Trial, err
	}
	return Trial, nil
}

func rollBack(executable string, current trial) (Start, error) {
	failed := executable + ".failed"
	_ = os.Remove(failed)
	if err := os.Rename(executable, failed); err != nil {
		return Trial, fmt.Errorf("moving the failing build aside: %w", err)
	}
	if err := os.Rename(current.Previous, executable); err != nil {
		_ = os.Rename(failed, executable)
		return Trial, fmt.Errorf("putting the old program back: %w", err)
	}
	_ = os.Remove(trialPath(executable))
	return RolledBack, nil
}

// Commit ends the trial of the new build at executable, which reported: the old program is
// removed (best effort: a Windows program still running from it keeps it until it ends).
func Commit(executable string) error {
	data, err := os.ReadFile(trialPath(executable))
	if errors.Is(err, os.ErrNotExist) {
		return nil
	}
	if err != nil {
		return err
	}
	if err := os.Remove(trialPath(executable)); err != nil {
		return err
	}
	var current trial
	if json.Unmarshal(data, &current) == nil && current.Previous != "" {
		_ = os.Remove(current.Previous)
	}
	return nil
}

func writeTrial(executable string, current trial) error {
	data, err := json.Marshal(current)
	if err != nil {
		return err
	}
	file, err := os.OpenFile(trialPath(executable), os.O_CREATE|os.O_TRUNC|os.O_WRONLY, 0o600)
	if err != nil {
		return err
	}
	_, err = file.Write(data)
	if err == nil {
		err = file.Sync()
	}
	if closed := file.Close(); err == nil {
		err = closed
	}
	return err
}
