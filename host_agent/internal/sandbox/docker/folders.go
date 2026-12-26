package docker

import (
	"context"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"path"
	"path/filepath"
	"strings"
	"time"

	"github.com/tonypine/symphony/host_agent/internal/sandbox"
)

// homeDir is the home folder of the run image's user (images/run/Dockerfile).
const homeDir = "/home/runner"

// keptFolder is a folder of a sandbox that a ticket's runs write in: each is in a volume of the ticket's own, so it
// outlives the container, whatever has it made again, and goes only with the ticket's sandbox (Remove).
type keptFolder struct{ path, volumeSuffix string }

// keptFolders are all of them. Docker fills a new volume with what the image has at its place.
//
//   - workDir: the ticket's clone;
//   - homeDir: Claude Code's sessions and notes, the runner's reports, a QA pass's evidence, the tools' caches. It hides
//     what a later run image has there, so the image puts nothing a run needs in it;
//   - tmpDir: what the agent and its tools left there, which a session that goes on may name.
var keptFolders = []keptFolder{{workDir, "-work"}, {homeDir, "-home"}, {tmpDir, "-tmp"}}

func (f keptFolder) volume(ticket string) string { return containerName(ticket) + f.volumeSuffix }

func (f keptFolder) mountArgs(ticket string) []string {
	return []string{"--mount", "type=volume,src=" + f.volume(ticket) + ",dst=" + f.path}
}

// createVolumes makes the ticket's volumes for folders; one that is there stays as it is.
func createVolumes(ctx context.Context, ticket string, folders []keptFolder) error {
	for _, folder := range folders {
		if _, err := run(ctx, nil, nil, "volume", "create", "--label", "symphony.ticket="+ticket, folder.volume(ticket)); err != nil {
			return err
		}
	}
	return nil
}

// carrierName is the container moveFoldersToVolumes fills the volumes through. It never runs.
func carrierName(ticket string) string { return containerName(ticket) + "-carrier" }

// moveFoldersToVolumes copies into the ticket's volumes the kept folders that container has in itself alone, as one made
// before they had volumes does, before the container is removed. It ends the container first, so nothing in it writes
// meanwhile. The container stays until the caller removes it: a copy cut short or failed is made again from it.
func moveFoldersToVolumes(ctx context.Context, ticket, image string, container *containerState) error {
	var folders []keptFolder
	for _, folder := range keptFolders {
		if !container.mounts(folder.path) {
			folders = append(folders, folder)
		}
	}
	if len(folders) == 0 {
		return nil
	}
	if container.State.Status == "running" {
		if _, err := run(ctx, nil, nil, "kill", containerName(ticket)); err != nil {
			return err
		}
	}
	// Docker mounts what a stopped container has before it reads it, and refuses when a folder is gone from the host: the
	// control folder after a restart (/run is a tmpfs), a cache an older agent had.
	for _, mount := range container.Mounts {
		if mount.Type != "bind" {
			continue
		}
		if _, err := os.Stat(mount.Source); errors.Is(err, os.ErrNotExist) {
			if err := os.MkdirAll(mount.Source, 0o755); err != nil {
				return err
			}
		}
	}
	if err := createVolumes(ctx, ticket, folders); err != nil {
		return err
	}
	carrier := carrierName(ticket)
	if err := removeCarrier(ctx, ticket); err != nil {
		return err
	}
	args := []string{"create", "--name", carrier, "--label", "symphony.ticket=" + ticket, "--network", "none"}
	for _, folder := range folders {
		args = append(args, folder.mountArgs(ticket)...)
	}
	if _, err := run(ctx, nil, nil, append(args, "--pull", "never", "--entrypoint", "sleep", image, "infinity")...); err != nil {
		return err
	}
	for _, folder := range folders {
		if err := copyFolder(ctx, containerName(ticket), carrier, folder.path); err != nil {
			return fmt.Errorf("%s: %w", folder.path, err)
		}
	}
	return removeCarrier(ctx, ticket)
}

func removeCarrier(ctx context.Context, ticket string) error {
	if _, err := run(ctx, nil, nil, "rm", "-f", carrierName(ticket)); err != nil && !isMissing(err) {
		return err
	}
	return nil
}

// copyFolder copies folder of container from into the same place of container to, each file with its owner and mode. It
// goes from one docker to the other as it is read: a home folder may hold gigabytes.
func copyFolder(ctx context.Context, from, to, folder string) error {
	output, input, err := os.Pipe()
	if err != nil {
		return err
	}
	var readSaid, writeSaid strings.Builder
	read := exec.CommandContext(ctx, "docker", "cp", from+":"+folder, "-")
	read.Stdout, read.Stderr, read.WaitDelay = input, &readSaid, 5*time.Second
	write := exec.CommandContext(ctx, "docker", "cp", "-", to+":"+path.Dir(folder))
	write.Stdin, write.Stderr, write.WaitDelay = output, &writeSaid, 5*time.Second
	readErr, writeErr := read.Start(), write.Start()
	// Each docker holds its own end alone, so either sees the other's end.
	input.Close()
	output.Close()
	if readErr == nil {
		readErr = read.Wait()
	}
	if writeErr == nil {
		writeErr = write.Wait()
	}
	return errors.Join(copyError(readErr, "cp from "+from, readSaid.String()), copyError(writeErr, "cp to "+to, writeSaid.String()))
}

func copyError(err error, command, said string) error {
	if err == nil {
		return nil
	}
	return &commandError{program: "docker", command: command, err: err, stderr: strings.TrimSpace(said)}
}

// processRecords are what the home folder has of processes by their pids, each read by a later run, which ends or waits
// for the process it names: the QA apps' (SymphonyElixir.Runner.AppEnvironment), and the Android adapter's folder, its
// emulator with the emulator's own locks, which the adapter makes again (adapters/android-appium/lib/host.mjs).
var processRecords = []string{".symphony/app-environments", ".symphony-android"}

// forgetEndedProcesses removes the process records of a container that was just started: every process they name ended
// with the container before, and its pid may be another's in this one.
func forgetEndedProcesses(ctx context.Context, box sandbox.Sandbox) error {
	args := []string{"exec", containerName(box.Key), "rm", "-rf"}
	for _, record := range processRecords {
		args = append(args, filepath.Join(homeDir, record))
	}
	_, err := run(ctx, nil, nil, args...)
	return err
}
