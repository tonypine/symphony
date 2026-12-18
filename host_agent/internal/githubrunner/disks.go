package githubrunner

import (
	"context"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strings"
)

// A job's Docker and caches are each an ext4 file system in a file of the VM's, its size a share of its place's disk, on a
// loop device a Docker volume of the runner's mounts. The VM's own file system is ext4 with no project quotas (Ubuntu's
// cloud image), and Docker caps a container's disk only on XFS with them: a file of a fixed size is the cap that needs
// nothing of the VM's file system. It is sparse, so it takes only what the job wrote. The files stay for the repository's
// next job in the place, as the volumes did; the loop devices and the volumes go with the runner.

// diskLabel holds the file a runner's volume is on.
const diskLabel = "symphony.github-disk"

// defaultDisks is the folder of the jobs' disks.
const defaultDisks = "/var/lib/symphony/github-disks"

// diskParts are a job's disks, where they are mounted in its container, and the quarters of its place's share each takes.
var diskParts = []struct {
	name, mountedAt string
	quarters        int64
}{{"docker", "/var/lib/docker", 3}, {"cache", "/opt/cache", 1}}

func (c *Containers) disks() string {
	if c.Disks != "" {
		return c.Disks
	}
	return defaultDisks
}

// attachDisks gives runner id the disks of volumes, its repository's and place's, sizeGB in all, and answers their mounts.
func (c *Containers) attachDisks(ctx context.Context, id, volumes string, sizeGB int) ([]string, error) {
	if err := os.MkdirAll(c.disks(), 0o700); err != nil {
		return nil, fmt.Errorf("the GitHub jobs' disks: %w", err)
	}
	// The volumes of the repository and the place with no cap, which its jobs had before.
	if _, err := run(ctx, nil, "docker", "volume", "rm", volumes+"-docker", volumes+"-cache"); err != nil && !strings.Contains(err.Error(), "No such") {
		return nil, err
	}
	var mounts []string
	for _, part := range diskParts {
		file := filepath.Join(c.disks(), volumes+"-"+part.name+".img")
		size := max(1<<30, int64(sizeGB)<<30*part.quarters/4)
		if err := makeDisk(ctx, file, size); err != nil {
			return nil, err
		}
		// A loop device a crash left on the file would be a second way to the same file system.
		if err := detachLoops(ctx, file); err != nil {
			return nil, err
		}
		device, err := run(ctx, nil, "losetup", "--find", "--show", file)
		if err != nil {
			return nil, err
		}
		volume := containerName(id) + "-" + part.name
		if _, err := run(ctx, nil, "docker", "volume", "create", "--label", runnerLabel+"="+id, "--label", diskLabel+"="+file,
			"--driver", "local", "--opt", "type=ext4", "--opt", "device="+strings.TrimSpace(device), volume); err != nil {
			return nil, err
		}
		mounts = append(mounts, "--mount", "type=volume,src="+volume+",dst="+part.mountedAt)
	}
	return mounts, nil
}

// makeDisk has an ext4 file system of size bytes in file. One of another size is made again: the cache in it is lost.
func makeDisk(ctx context.Context, file string, size int64) error {
	if info, err := os.Stat(file); err == nil && info.Size() == size {
		return nil
	}
	part := file + ".part"
	made, err := os.OpenFile(part, os.O_CREATE|os.O_TRUNC|os.O_WRONLY, 0o600)
	if err != nil {
		return fmt.Errorf("a GitHub job's disk: %w", err)
	}
	err = errors.Join(made.Truncate(size), made.Close())
	if err == nil {
		_, err = run(ctx, nil, "mkfs.ext4", "-q", "-F", part)
	}
	if err == nil {
		err = os.Rename(part, file)
	}
	if err != nil {
		return fmt.Errorf("making a GitHub job's disk %s: %w", file, errors.Join(err, removeIfThere(part)))
	}
	return nil
}

// detachLoops detaches every loop device on file.
func detachLoops(ctx context.Context, file string) error {
	said, err := run(ctx, nil, "losetup", "-j", file)
	if err != nil {
		return err
	}
	for _, line := range strings.Split(said, "\n") {
		if device, _, found := strings.Cut(line, ":"); found && strings.HasPrefix(device, "/dev/loop") {
			if err := detach(ctx, device); err != nil {
				return err
			}
		}
	}
	return nil
}

func detach(ctx context.Context, device string) error {
	if _, err := run(ctx, nil, "losetup", "-d", device); err != nil && !strings.Contains(err.Error(), "No such") {
		return err
	}
	return nil
}

// volumesOf are the volumes with label (runnerLabel, or one runner's), each with its runner and the file of its disk.
func volumesOf(ctx context.Context, label string) (map[string][2]string, error) {
	names, err := run(ctx, nil, "docker", "volume", "ls", "--quiet", "--filter", "label="+label)
	if err != nil {
		return nil, err
	}
	volumes := map[string][2]string{}
	for _, name := range strings.Fields(names) {
		said, err := run(ctx, nil, "docker", "volume", "inspect", "--format",
			`{{index .Labels "`+runnerLabel+`"}} {{index .Labels "`+diskLabel+`"}}`, name)
		if err != nil {
			return nil, err
		}
		runner, file, _ := strings.Cut(strings.TrimSpace(said), " ")
		volumes[name] = [2]string{runner, file}
	}
	return volumes, nil
}

// removeDisks removes runner id's volumes, then the loop devices on their files; the files stay.
func (c *Containers) removeDisks(ctx context.Context, id string) error {
	volumes, err := volumesOf(ctx, runnerLabel+"="+id)
	if err != nil {
		return err
	}
	for name, of := range volumes {
		if _, err := run(ctx, nil, "docker", "volume", "rm", name); err != nil && !strings.Contains(err.Error(), "No such") {
			return err
		}
		if of[1] != "" {
			if err := detachLoops(ctx, of[1]); err != nil {
				return err
			}
		}
	}
	return nil
}

// Clean removes, at the agent's start, what a crash left of the jobs' disks: the runners whose volumes are there and whose
// containers are not, and the loop devices on a disk of the jobs' folder no volume holds.
func (c *Containers) Clean(ctx context.Context) error {
	running, err := run(ctx, nil, "docker", "ps", "--all", "--filter", "label="+runnerLabel, "--format", `{{.Label "`+runnerLabel+`"}}`)
	if err != nil {
		return err
	}
	volumes, err := volumesOf(ctx, runnerLabel)
	if err != nil {
		return err
	}
	held := map[string]bool{}
	for _, of := range volumes {
		if !strings.Contains(" "+strings.Join(strings.Fields(running), " ")+" ", " "+of[0]+" ") {
			if err := c.Remove(ctx, of[0]); err != nil {
				return err
			}
			continue
		}
		held[of[1]] = true
	}
	loops, err := run(ctx, nil, "losetup", "--list", "--noheadings", "--output", "NAME,BACK-FILE")
	if err != nil {
		return err
	}
	for _, line := range strings.Split(loops, "\n") {
		fields := strings.Fields(line)
		if len(fields) < 2 || filepath.Dir(fields[1]) != c.disks() || held[fields[1]] {
			continue
		}
		if err := detach(ctx, fields[0]); err != nil {
			return err
		}
	}
	return nil
}

// removeIfThere removes path; one already gone is no error.
func removeIfThere(path string) error {
	if err := os.Remove(path); err != nil && !errors.Is(err, os.ErrNotExist) {
		return err
	}
	return nil
}
