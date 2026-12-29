package githubrunner

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"time"

	"github.com/tonypine/symphony/host_agent/internal/capacity"
	"github.com/tonypine/symphony/host_agent/internal/machine"
	"github.com/tonypine/symphony/host_agent/internal/manifest"
)

// A job's Docker and caches are each an ext4 file system in a file of the VM's, its size a share of its place's disk, on a
// loop device a Docker volume of the runner's mounts. The VM's own file system is ext4 with no project quotas (Ubuntu's
// cloud image), and Docker caps a container's disk only on XFS with them: a file of a fixed size is the cap that needs
// nothing of the VM's file system. It is sparse, so it takes only what the job wrote. The files stay for the repository's
// next job in the place while they have room for it (prepareDisk), and one that a job filled goes with that job's runner; the
// loop devices and the volumes always do.
//
// All the files together may never grow past the VM's disk less its reserve (capacity.DiskReserveGB), nor past what is
// free less its floor (capacity.DiskFloorGB), counted full whatever they hold now: sizeDisks removes the files unused longest for that,
// gives a job less than its place's share, or refuses its start.

// diskLabel holds the file a runner's volume is on.
const diskLabel = "symphony.github-disk"

// leastDiskGB is the least a job starts with: less holds no image of a job's Docker beside its caches.
const leastDiskGB = 5

// defaultDisks is the folder of the jobs' disks.
const defaultDisks = "/var/lib/symphony/github-disks"

// cacheMount is where a job's cache disk is in its container.
const cacheMount = "/opt/cache"

// cacheVariables are the variables of a job's container that have its tools keep what the repository's next jobs can use
// on the cache disk, each with its folder there. GitHub's runner hands its own environment on to a job's steps.
var cacheVariables = []struct{ name, folder string }{
	// GitHub's set-up actions: start.sh makes the folder.
	{"RUNNER_TOOL_CACHE", "tools"}, {"AGENT_TOOLSDIRECTORY", "tools"},
	// Playwright's browsers, Go's builds, pip and the other tools that follow the XDG rule.
	{"XDG_CACHE_HOME", "xdg"},
	{"npm_config_cache", "npm"},
	// pnpm 10 reads its settings from npm_config_ variables alone.
	{"npm_config_store_dir", "pnpm-store"},
	{"TURBO_CACHE_DIR", "turbo"},
	// symphony-build's (package buildstore).
	{"SYMPHONY_BUILD_STORE", "builds"}, {"SYMPHONY_BUILD_KEPT", "build-folders"},
}

// diskParts are a job's disks, where they are mounted in its container, the quarters of its place's share each takes, and the
// room the next job needs to start from it (prepareDisk). Of 736 jobs measured, the one that wrote most put 6.1 GB and 320,000
// files on the Docker disk (an image build) and 1.4 GB and 53,000 files on the cache disk. The shares leave a larger place's
// jobs more.
var diskParts = []struct {
	name, mountedAt string
	quarters        int64
	needs           neededRoom
}{{"docker", "/var/lib/docker", 3, neededRoom{percent: 40, bytes: 8 << 30, files: 400_000}}, {"cache", cacheMount, 1, neededRoom{percent: 20, bytes: 2 << 30, files: 70_000}}}

func (c *Containers) disks() string {
	if c.Disks != "" {
		return c.Disks
	}
	return defaultDisks
}

func (c *Containers) fileSystem() (sizeGB, freeGB float64) {
	if c.FileSystem != nil {
		return c.FileSystem()
	}
	return machine.DiskGB(), machine.DiskFreeGB()
}

// mountedUse is the use of the file system mounted at path, false when none is.
func (c *Containers) mountedUse(path string) (manifest.DiskUse, bool) {
	if c.MountedUse != nil {
		return c.MountedUse(path)
	}
	use, mounted := machine.MountedUse(path)
	return manifest.DiskUse(use), mounted
}

// keptDisks are the files of one repository's and place's disks, by their volumes' name.
type keptDisks struct {
	files []string
	// size is what they may grow to, and allocated what they take now.
	size, allocated int64
	usedAt          time.Time
	inUse           bool
}

// readDisks are the jobs' disks in the folder, by their volumes' name, inUse those a runner's volume is on. What a making
// that was cut short left goes.
func (c *Containers) readDisks(ctx context.Context) (map[string]*keptDisks, error) {
	volumes, err := volumesOf(ctx, runnerLabel)
	if err != nil {
		return nil, err
	}
	inUse := map[string]bool{}
	for _, of := range volumes {
		inUse[of[1]] = true
	}
	entries, err := os.ReadDir(c.disks())
	if err != nil {
		return nil, err
	}
	kept := map[string]*keptDisks{}
	for _, entry := range entries {
		file := filepath.Join(c.disks(), entry.Name())
		if strings.HasSuffix(file, ".part") {
			if err := removeIfThere(file); err != nil {
				return nil, err
			}
			continue
		}
		info, err := entry.Info()
		if err != nil {
			return nil, err
		}
		volumes := entry.Name()
		for _, part := range diskParts {
			volumes = strings.TrimSuffix(volumes, "-"+part.name+".img")
		}
		disks := kept[volumes]
		if disks == nil {
			disks = &keptDisks{}
			kept[volumes] = disks
		}
		disks.files = append(disks.files, file)
		disks.size += info.Size()
		disks.allocated += machine.AllocatedBytes(info)
		disks.inUse = disks.inUse || inUse[file]
		if info.ModTime().After(disks.usedAt) {
			disks.usedAt = info.ModTime()
		}
	}
	return kept, nil
}

// sizeDisks is the size in GB of the disks a job of volumes gets: shareGB, its place's, or what the VM has room for when
// that is less, or that of the ones kept for it when they fit and are no less than half of it. Other jobs' disks no runner
// uses go, those unused longest first, until there is room for the share. An error says why there is not enough.
func (c *Containers) sizeDisks(ctx context.Context, volumes string, shareGB int) (int, error) {
	diskGB, _ := c.fileSystem()
	if diskGB <= 0 {
		return 0, errors.New("the size of the VM's disk could not be read")
	}
	if shareGB < leastDiskGB {
		return 0, fmt.Errorf("a place of this VM has only %d GB of its %.0f GB disk, and a GitHub job needs %d GB: give the VM a larger disk or fewer places",
			shareGB, diskGB, leastDiskGB)
	}
	reserveGB, floorGB := capacity.DiskReserveGB(diskGB), capacity.DiskFloorGB(diskGB)
	for {
		kept, err := c.readDisks(ctx)
		if err != nil {
			return 0, err
		}
		_, freeGB := c.fileSystem()
		own := kept[volumes]
		if own == nil {
			own = &keptDisks{}
		}
		delete(kept, volumes)
		var othersSize, othersAllocated int64
		oldest := ""
		for name, disks := range kept {
			othersSize += disks.size
			othersAllocated += disks.allocated
			if !disks.inUse && (oldest == "" || disks.usedAt.Before(kept[oldest].usedAt)) {
				oldest = name
			}
		}
		// What the others may still write is taken already, and what the job's own hold is the job's.
		free := freeGB - floorGB - inGB(othersSize-othersAllocated) + inGB(own.allocated)
		room := int(max(0, min(diskGB-reserveGB-inGB(othersSize), free)))
		if room < shareGB && oldest != "" {
			if err := removeFiles(ctx, kept[oldest].files); err != nil {
				return 0, err
			}
			continue
		}
		size := min(shareGB, room)
		if size < leastDiskGB {
			return 0, fmt.Errorf("only %d GB of the VM's %.0f GB disk can go to a GitHub job's disks, and one needs %d GB: %.0f GB are free, %.0f GB of them stay free for the rest of the VM, and the disks of the jobs there may take %.0f GB",
				size, diskGB, leastDiskGB, freeGB, floorGB, inGB(othersSize))
		}
		if ownGB := int(own.size >> 30); ownGB <= size && ownGB >= max(leastDiskGB, (size+1)/2) {
			return ownGB, nil
		}
		return size, nil
	}
}

func inGB(bytes int64) float64 { return float64(bytes) / (1 << 30) }

// removeFiles removes disks no runner uses, and the loop devices a crash left on them, which would keep their space.
func removeFiles(ctx context.Context, files []string) error {
	for _, file := range files {
		if err := detachLoops(ctx, file); err != nil {
			return err
		}
		if err := removeIfThere(file); err != nil {
			return err
		}
	}
	return nil
}

// attachDisks gives runner id the disks of volumes, its repository's and place's, at most shareGB in all (sizeDisks), and
// answers their mounts.
func (c *Containers) attachDisks(ctx context.Context, id, volumes string, shareGB int) ([]string, error) {
	if err := os.MkdirAll(c.disks(), 0o700); err != nil {
		return nil, fmt.Errorf("the GitHub jobs' disks: %w", err)
	}
	// The volumes of the repository and the place with no cap, which its jobs had before. Forced: one that is not there is
	// no failure, however this Docker words it.
	if _, err := run(ctx, nil, "docker", "volume", "rm", "--force", volumes+"-docker", volumes+"-cache"); err != nil {
		return nil, err
	}
	sizeGB, err := c.sizeDisks(ctx, volumes, shareGB)
	if err != nil {
		return nil, err
	}
	var mounts []string
	for _, part := range diskParts {
		file := filepath.Join(c.disks(), volumes+"-"+part.name+".img")
		size := int64(sizeGB) << 30 * part.quarters / 4
		// A loop device a crash left on the file would be a second way to the same file system, or keep the space of one
		// that is made again.
		if err := detachLoops(ctx, file); err != nil {
			return nil, err
		}
		disk, err := prepareDisk(ctx, part.name, file, size, part.needs)
		if err != nil {
			return nil, err
		}
		start, err := json.Marshal(disk)
		if err != nil {
			return nil, err
		}
		// Which are unused longest is told by it.
		if err := os.Chtimes(file, time.Time{}, time.Now()); err != nil {
			return nil, err
		}
		device, err := run(ctx, nil, "losetup", "--find", "--show", file)
		if err != nil {
			return nil, err
		}
		volume := containerName(id) + "-" + part.name
		if _, err := run(ctx, nil, "docker", "volume", "create", "--label", runnerLabel+"="+id, "--label", diskLabel+"="+file,
			"--label", startLabel+"="+string(start),
			"--driver", "local", "--opt", "type=ext4", "--opt", "device="+strings.TrimSpace(device), volume); err != nil {
			return nil, err
		}
		mounts = append(mounts, "--mount", "type=volume,src="+volume+",dst="+part.mountedAt)
	}
	return mounts, nil
}

// prepareDisk has the disk of name and size bytes in file for a job that starts, and answers what is known of it. The one the
// repository's last job in the place left is kept only when it has the room the job needs: nothing on it is needed, as the
// job's tools fetch or make it again, and a job must not fail for what the ones before it left.
func prepareDisk(ctx context.Context, name, file string, size int64, needs neededRoom) (manifest.GitHubRunnerDisk, error) {
	disk := manifest.GitHubRunnerDisk{Name: name, SizeBytes: size}
	start, why := readKeptUse(ctx, file, size, needs)
	if why == "" {
		disk.Reused, disk.Start = true, start
		return disk, nil
	}
	disk.MadeWhy = why
	if err := makeDisk(ctx, file, size); err != nil {
		return disk, err
	}
	start, err := readFileUse(ctx, file)
	if err != nil {
		disk.Problem = "What it held at the job's start could not be read: " + err.Error()
	}
	disk.Start = start
	return disk, nil
}

// readKeptUse is what the disk kept in file holds, or why a job of size can't start from it (prepareDisk).
func readKeptUse(ctx context.Context, file string, size int64, needs neededRoom) (use *manifest.DiskUse, why string) {
	info, err := os.Stat(file)
	if errors.Is(err, os.ErrNotExist) {
		return nil, "none was kept"
	}
	if err == nil && info.Size() != size {
		return nil, fmt.Sprintf("the one kept was of %.1f GB", inGB(info.Size()))
	}
	if err == nil {
		use, err = readFileUse(ctx, file)
	}
	if err != nil {
		return nil, "the one kept could not be read: " + err.Error()
	}
	if lack := needs.getLack(*use); lack != "" {
		return nil, "the one kept " + lack
	}
	return use, ""
}

// makeDisk makes an empty ext4 file system of size bytes in file, in place of the one there.
func makeDisk(ctx context.Context, file string, size int64) error {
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
		// Another runner's end removed it since it was listed.
		if isMissingVolume(err) {
			continue
		}
		if err != nil {
			return nil, err
		}
		runner, file, _ := strings.Cut(strings.TrimSpace(said), " ")
		volumes[name] = [2]string{runner, file}
	}
	return volumes, nil
}

// isMissingVolume is whether err is Docker's for a volume that is not there, however it words it.
func isMissingVolume(err error) bool {
	return err != nil && strings.Contains(strings.ToLower(err.Error()), "no such volume")
}

// removeDisks removes runner id's volumes, then the loop devices on their files. The files stay, but for those the job filled:
// the next job of the repository, that one run again among them, starts from an empty disk.
func (c *Containers) removeDisks(ctx context.Context, id string) error {
	volumes, err := volumesOf(ctx, runnerLabel+"="+id)
	if err != nil {
		return err
	}
	filled := c.listFilledDisks(id)
	for name, of := range volumes {
		if _, err := run(ctx, nil, "docker", "volume", "rm", "--force", name); err != nil {
			return err
		}
		if of[1] != "" {
			if err := detachLoops(ctx, of[1]); err != nil {
				return err
			}
		}
		if filled[of[1]] {
			if err := removeIfThere(of[1]); err != nil {
				return err
			}
		}
	}
	c.forgetDisks(id)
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
