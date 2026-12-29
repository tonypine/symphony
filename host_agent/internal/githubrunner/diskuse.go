package githubrunner

import (
	"context"
	"encoding/json"
	"fmt"
	"strconv"
	"strings"

	"github.com/tonypine/symphony/host_agent/internal/manifest"
)

// How full a job's own disks are (disks.go). As a job starts and once it ended, a disk is a file no one has mounted, and
// its file system's own summary says it (dumpe2fs). While the job runs, the disk watch's look reads each mounted one
// (NoteUse), which costs a system call: a docker build that runs out of room takes its layer away as it fails, so the
// end alone may not show it.

// startLabel holds, on a runner's volume, what was known of its disk as the job started (manifest.GitHubRunnerDisk).
const startLabel = "symphony.github-disk-start"

// fullFreePercent is the free share of a disk, of its bytes or its files, under which a job counts as having filled it. It is
// not 0: the use is read every two seconds, and what fails for want of room gives it back at once.
const fullFreePercent = 5

// runnerDisk is a disk of a runner the VM still has: its file, where the VM has it mounted, and what is known of it.
type runnerDisk struct {
	file, mountedAt string
	known           manifest.GitHubRunnerDisk
}

func hasLessFree(used, size, percent int64) bool {
	return size > 0 && float64(size-used)*100 < float64(size)*float64(percent)
}

// neededRoom is what a job needs free of a disk that was used before: percent of its bytes and of its files, and never less
// than bytes and files.
type neededRoom struct{ percent, bytes, files int64 }

// getLack says what use leaves too little of for the job, "" when it leaves enough bytes and files.
func (n neededRoom) getLack(use manifest.DiskUse) string {
	bytes, files := max(use.SizeBytes*n.percent/100, n.bytes), max(use.Inodes*n.percent/100, n.files)
	if free := use.SizeBytes - use.UsedBytes; free < bytes {
		return fmt.Sprintf("had %.1f of its %.1f GB free, and a job starts with %.1f", inGB(free), inGB(use.SizeBytes), inGB(bytes))
	}
	if free := use.Inodes - use.UsedInodes; free < files {
		return fmt.Sprintf("had room for %d of its %d files, and a job starts with room for %d", free, use.Inodes, files)
	}
	return ""
}

// notePeak keeps use when it is the most the disk was seen to hold, and whether that filled it.
func (d *runnerDisk) notePeak(use manifest.DiskUse) {
	peak := use
	if before := d.known.Peak; before != nil {
		if before.UsedBytes > use.UsedBytes {
			peak.UsedBytes, peak.SizeBytes = before.UsedBytes, before.SizeBytes
		}
		if before.UsedInodes > use.UsedInodes {
			peak.UsedInodes, peak.Inodes = before.UsedInodes, before.Inodes
		}
	}
	d.known.Peak = &peak
	d.known.Full = hasLessFree(peak.UsedBytes, peak.SizeBytes, fullFreePercent) || hasLessFree(peak.UsedInodes, peak.Inodes, fullFreePercent)
}

// readFileUse is the use of the ext4 file system in file, which no one has mounted. One that was not unmounted, as after a
// crash of the VM, has a summary that may be old: that is an error.
func readFileUse(ctx context.Context, file string) (*manifest.DiskUse, error) {
	said, err := run(ctx, nil, "dumpe2fs", "-h", file)
	if err != nil {
		return nil, err
	}
	return parseFileSystemSummary(said)
}

// parseFileSystemSummary reads the use of a file system from what dumpe2fs -h prints of it. The blocks kept for the system
// are no room of a job's.
func parseFileSystemSummary(said string) (*manifest.DiskUse, error) {
	fields := map[string]string{}
	for _, line := range strings.Split(said, "\n") {
		if name, value, found := strings.Cut(line, ":"); found {
			fields[name] = strings.TrimSpace(value)
		}
	}
	if state := fields["Filesystem state"]; state != "clean" || strings.Contains(fields["Filesystem features"], "needs_recovery") {
		return nil, fmt.Errorf("its file system was not unmounted well (state %q)", state)
	}
	numbers := map[string]int64{}
	for _, name := range []string{"Block count", "Reserved block count", "Free blocks", "Block size", "Inode count", "Free inodes"} {
		number, err := strconv.ParseInt(fields[name], 10, 64)
		if err != nil {
			return nil, fmt.Errorf("dumpe2fs says no %s: %q", strings.ToLower(name), fields[name])
		}
		numbers[name] = number
	}
	// What the file system takes for itself, which statfs leaves out too. Older versions of dumpe2fs don't say it.
	overhead, _ := strconv.ParseInt(fields["Overhead clusters"], 10, 64)
	blocks := numbers["Block count"] - overhead
	return &manifest.DiskUse{
		UsedBytes:  (blocks - numbers["Free blocks"]) * numbers["Block size"],
		SizeBytes:  (blocks - numbers["Reserved block count"]) * numbers["Block size"],
		UsedInodes: numbers["Inode count"] - numbers["Free inodes"],
		Inodes:     numbers["Inode count"],
	}, nil
}

// NoteUse is DiskMetered: it reads how full each running job's own disks are, and its memory (noteMemoryUse). A disk not
// mounted, as its job starts or has just ended, is left as it was.
func (c *Containers) NoteUse() {
	c.noteMemoryUse()
	c.disksMu.Lock()
	defer c.disksMu.Unlock()
	for _, disks := range c.disksOf {
		for _, disk := range disks {
			if use, mounted := c.mountedUse(disk.mountedAt); mounted {
				disk.notePeak(use)
			}
		}
	}
}

// findDisks has runner id's disks watched (NoteUse), as its volumes say them: an agent that started again finds those of
// a job that ran on.
func (c *Containers) findDisks(ctx context.Context, id string) error {
	c.disksMu.Lock()
	_, known := c.disksOf[id]
	c.disksMu.Unlock()
	if known || c.WithoutDisks {
		return nil
	}
	volumes, err := volumesOf(ctx, runnerLabel+"="+id)
	if err != nil {
		return err
	}
	disks := []*runnerDisk{}
	for _, part := range diskParts {
		volume := containerName(id) + "-" + part.name
		of, there := volumes[volume]
		if !there {
			continue
		}
		disk := &runnerDisk{file: of[1], known: manifest.GitHubRunnerDisk{Name: part.name}}
		said, err := run(ctx, nil, "docker", "volume", "inspect", "--format", `{{.Mountpoint}}{{"\n"}}{{index .Labels "`+startLabel+`"}}`, volume)
		if isMissingVolume(err) {
			continue
		}
		if err != nil {
			return err
		}
		mountedAt, start, _ := strings.Cut(strings.TrimSpace(said), "\n")
		disk.mountedAt = mountedAt
		if err := json.Unmarshal([]byte(start), &disk.known); err != nil {
			disk.known = manifest.GitHubRunnerDisk{Name: part.name, Problem: "What it held at the job's start is not known: " + err.Error()}
		}
		disks = append(disks, disk)
	}
	c.disksMu.Lock()
	defer c.disksMu.Unlock()
	if _, known := c.disksOf[id]; !known {
		set(&c.disksOf, id, disks)
	}
	return nil
}

// measureEnd is what is known of the disks of runner id, whose container ended, with what they hold now.
func (c *Containers) measureEnd(ctx context.Context, id string) []manifest.GitHubRunnerDisk {
	c.disksMu.Lock()
	defer c.disksMu.Unlock()
	var known []manifest.GitHubRunnerDisk
	for _, disk := range c.disksOf[id] {
		if disk.known.End == nil {
			problem := ""
			if disk.known.Peak == nil {
				problem = "How full it was while the job ran was not read."
			}
			end, err := readFileUse(ctx, disk.file)
			if err != nil {
				problem = strings.TrimSpace(problem + " What it held at the end could not be read: " + err.Error())
			} else {
				disk.known.End = end
				disk.notePeak(*end)
			}
			if problem != "" {
				disk.known.Problem = problem
			}
		}
		known = append(known, disk.known)
	}
	return known
}

// listFilledDisks are the files of runner id's disks that its job filled.
func (c *Containers) listFilledDisks(id string) map[string]bool {
	c.disksMu.Lock()
	defer c.disksMu.Unlock()
	filled := map[string]bool{}
	for _, disk := range c.disksOf[id] {
		if disk.known.Full {
			filled[disk.file] = true
		}
	}
	return filled
}

func (c *Containers) forgetDisks(id string) {
	c.disksMu.Lock()
	defer c.disksMu.Unlock()
	delete(c.disksOf, id)
}

// describeDisks is disks for the agent's log.
func describeDisks(disks []manifest.GitHubRunnerDisk) string {
	said := []string{}
	for _, disk := range disks {
		text := fmt.Sprintf("%s disk of %.1f GB", disk.Name, inGB(disk.SizeBytes))
		if disk.Reused {
			text += ", kept from the last job"
		} else if disk.MadeWhy != "" {
			text += ", made new (" + disk.MadeWhy + ")"
		}
		for _, moment := range []struct {
			name string
			use  *manifest.DiskUse
		}{{"at the start", disk.Start}, {"at most", disk.Peak}, {"at the end", disk.End}} {
			if moment.use != nil {
				text += fmt.Sprintf(", %.1f GB and %d files %s", inGB(moment.use.UsedBytes), moment.use.UsedInodes, moment.name)
			}
		}
		if disk.Full {
			text += ", FULL"
		}
		if disk.Problem != "" {
			text += ". " + disk.Problem
		}
		said = append(said, text)
	}
	return strings.Join(said, "; ")
}
