//go:build !windows

package githubrunner

import (
	"context"
	"encoding/json"
	"errors"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"

	"github.com/tonypine/symphony/host_agent/internal/manifest"
)

// sayUse has the stand-in for dumpe2fs (withDisks) print text of the disk named name.
func sayUse(t *testing.T, containers *Containers, name, text string) {
	t.Helper()
	if err := os.WriteFile(filepath.Join(filepath.Dir(containers.Firewall), name+".summary"), []byte(text), 0o600); err != nil {
		t.Fatal(err)
	}
}

// A job starts from the disk the repository's last job in the place left only while it has room, for bytes and for files; else
// from an empty one. What a disk held, or why it was made, goes with its volume.
func TestAJobNeverStartsOnADiskTooFullForIt(t *testing.T) {
	const docker, cache = "symphony-github-web-2-docker.img", "symphony-github-web-2-cache.img"
	large := func(says string) string { return strings.Replace(says, "16384", "65536", 1) }
	for name, c := range map[string]struct {
		disk, says string
		// why is why the disk is made again, "" for one that is kept.
		why string
	}{
		"Docker's with 8 GB free":               {disk: docker, says: summary(524288, 990)},
		"Docker's with less":                    {disk: docker, says: summary(390000, 990), why: "the one kept had 6.0 of its 15.3 GB free, and a job starts with 8.0"},
		"a large one of Docker's":               {disk: docker, says: large(summary(390000, 990)), why: "the one kept had 23.8 of its 61.0 GB free, and a job starts with 24.4"},
		"Docker's with too few files left":      {disk: docker, says: summary(900000, 399), why: "the one kept had room for 399000 of its 1000000 files, and a job starts with room for 400000"},
		"the caches' with 20% of it free":       {disk: cache, says: summary(200000, 200)},
		"the caches' with less":                 {disk: cache, says: summary(190000, 990), why: "the one kept had 2.9 of its 15.3 GB free, and a job starts with 3.1"},
		"one in use when the VM broke":          {disk: docker, says: strings.Replace(summary(900000, 990), "has_journal", "has_journal needs_recovery", 1), why: "could not be read: its file system was not unmounted well"},
		"one whose file system has errors":      {disk: docker, says: strings.Replace(summary(900000, 990), "clean", "clean with errors", 1), why: `could not be read: its file system was not unmounted well (state "clean with errors")`},
		"one whose summary leaves out a number": {disk: docker, says: strings.Replace(summary(900000, 990), "Free inodes", "Inodes", 1), why: "could not be read: dumpe2fs says no free inodes"},
	} {
		t.Run(name, func(t *testing.T) {
			containers, calls := fakeHost(t, dockerOK)
			disks := withDisks(t, containers, "echo /dev/loop7\n")
			keepDisks(t, disks, "symphony-github-web-2", 16, 1)
			sayUse(t, containers, c.disk, c.says)
			if err := containers.Start(context.Background(), Start{ID: "rnr_1", Repository: "web", DiskGB: 16}); err != nil {
				t.Fatal(err)
			}
			seen := calls()
			made := strings.Contains(seen, "mkfs.ext4 -q -F "+filepath.Join(disks, c.disk)+".part")
			if made != (c.why != "") || strings.Count(seen, "mkfs.ext4") > 1 {
				t.Fatalf("made again: %t\n%s", made, seen)
			}
			if c.why != "" && !strings.Contains(strings.ReplaceAll(seen, `\"`, `"`), c.why) {
				t.Fatalf("missing %q in\n%s", c.why, seen)
			}
			if !made && strings.Count(seen, `"reused":true`) != 2 {
				t.Fatalf("calls\n%s", seen)
			}
		})
	}
}

// ranJob is a runner that ran its job on two disks, 12 and 4 GB, whose labels say start; docker says it exited.
func ranJob(t *testing.T, start string) (*Containers, string) {
	t.Helper()
	containers, _ := fakeHost(t, "")
	disks := withDisks(t, containers, "exit 0\n")
	keepDisks(t, disks, "symphony-github-web-1", 16, 1)
	text := `#!/bin/sh
case "$1 $2" in
"ps --all") echo a ;;
"container inspect") echo '[{"Config":{"Labels":{"symphony.github-runner":"rnr_1"}},"State":{"Status":"'$(cat "$(dirname "$0")/status")'"}}]' ;;
"volume ls") echo symphony-github-rnr_1-docker symphony-github-rnr_1-cache ;;
"volume inspect") part=${5##*-}
  case "$4" in
  *Mountpoint*) echo "/volumes/$part"; [ $part = docker ] && echo '` + start + `' || echo '{"name":"cache","size_bytes":4294967296,"reused":true}' ;;
  *) echo "rnr_1 ` + disks + `/symphony-github-web-1-$part.img" ;;
  esac ;;
esac
exit 0
`
	if err := os.WriteFile(filepath.Join(filepath.Dir(containers.Firewall), "docker"), []byte(text), 0o755); err != nil {
		t.Fatal(err)
	}
	setStatus(t, containers, "running")
	return containers, disks
}

func setStatus(t *testing.T, containers *Containers, status string) {
	t.Helper()
	if err := os.WriteFile(filepath.Join(filepath.Dir(containers.Firewall), "status"), []byte(status), 0o600); err != nil {
		t.Fatal(err)
	}
}

func listOne(t *testing.T, containers *Containers) Found {
	t.Helper()
	found, err := containers.List(context.Background())
	if err != nil || len(found) != 1 {
		t.Fatalf("found %+v, err = %v", found, err)
	}
	return found[0]
}

// A docker build that runs out of room gives it back as it fails: what the disk held at most says it was full, not its end.
// The disk goes with the runner, and the one that had room stays.
func TestADiskAJobFilledIsSaidWithItsEndAndGoesWithIt(t *testing.T) {
	containers, disks := ranJob(t, `{"name":"docker","size_bytes":12884901888,"reused":true,"start":{"used_bytes":3,"size_bytes":1000,"used_inodes":1,"inodes":100}}`)
	use := func(usedPercent, usedThousandsOfInodes int64) manifest.DiskUse {
		return manifest.DiskUse{UsedBytes: usedPercent * 10000 * 16384, SizeBytes: 1000000 * 16384, UsedInodes: usedThousandsOfInodes * 1000, Inodes: 1000000}
	}
	uses := map[string]manifest.DiskUse{"/volumes/docker": use(96, 50), "/volumes/cache": use(94, 50)}
	containers.MountedUse = func(path string) (manifest.DiskUse, bool) { use, mounted := uses[path]; return use, mounted }
	if running := listOne(t, containers); !running.Running || running.Disks != nil {
		t.Fatalf("%+v", running)
	}
	containers.NoteUse()
	uses["/volumes/docker"] = use(10, 60)
	containers.NoteUse()
	delete(uses, "/volumes/docker")
	containers.NoteUse()

	setStatus(t, containers, "exited")
	sayUse(t, containers, "symphony-github-web-1-docker.img", summary(700000, 900))
	ended := listOne(t, containers)
	if len(ended.Disks) != 2 {
		t.Fatalf("%+v", ended)
	}
	docker, cache := ended.Disks[0], ended.Disks[1]
	if !docker.Full || !docker.Reused || docker.Problem != "" || docker.SizeBytes != 12<<30 || docker.Start.UsedBytes != 3 ||
		*docker.Peak != use(96, 100) || *docker.End != use(30, 100) {
		said, _ := json.Marshal(docker)
		t.Fatalf("%s", said)
	}
	if cache.Full || cache.Name != "cache" {
		t.Fatalf("%+v", cache)
	}
	if err := containers.Remove(context.Background(), "rnr_1"); err != nil {
		t.Fatal(err)
	}
	if _, err := os.Stat(filepath.Join(disks, "symphony-github-web-1-docker.img")); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("err = %v: the disk the job filled is kept", err)
	}
	if fileSize(t, filepath.Join(disks, "symphony-github-web-1-cache.img")) != 4<<30 {
		t.Fatal("the disk with room is gone")
	}
}

// What a disk held at most is kept for its bytes and its files each, and less than 5% free of either is full.
func TestWhenADiskIsFull(t *testing.T) {
	disk := &runnerDisk{}
	disk.notePeak(manifest.DiskUse{UsedBytes: 950, SizeBytes: 1000, UsedInodes: 10, Inodes: 100})
	disk.notePeak(manifest.DiskUse{UsedBytes: 20, SizeBytes: 1000, UsedInodes: 95, Inodes: 100})
	if disk.known.Full || *disk.known.Peak != (manifest.DiskUse{UsedBytes: 950, SizeBytes: 1000, UsedInodes: 95, Inodes: 100}) {
		t.Fatalf("%+v of %+v", disk.known, disk.known.Peak)
	}
	disk.notePeak(manifest.DiskUse{UsedBytes: 20, SizeBytes: 1000, UsedInodes: 96, Inodes: 100})
	if !disk.known.Full {
		t.Fatal("no files left, and not full")
	}
	// A file system that counts no files has no fewer of them left.
	if hasLessFree(0, 0, fullFreePercent) {
		t.Fatal("full of nothing")
	}
}

// What could not be read of a disk is said with the runner's end, which is reported all the same.
func TestADiskThatCantBeReadIsSaidSo(t *testing.T) {
	containers, _ := ranJob(t, "")
	setStatus(t, containers, "exited")
	sayUse(t, containers, "symphony-github-web-1-docker.img", "")
	docker := listOne(t, containers).Disks[0]
	for _, want := range []string{"was not read", "at the end could not be read: its file system was not unmounted well"} {
		if docker.Name != "docker" || docker.End != nil || docker.Full || !strings.Contains(docker.Problem, want) {
			t.Fatalf("missing %q in %+v", want, docker)
		}
	}
	if said := describeDisks([]manifest.GitHubRunnerDisk{docker}); !strings.Contains(said, docker.Problem) {
		t.Fatalf("%q", said)
	}
}

// Another runner's end removes its volumes while a start reads them all: the start goes on.
func TestAVolumeRemovedSinceItWasListedStopsNoStart(t *testing.T) {
	containers, calls := fakeHost(t, `case "$1 $2" in
"network inspect") echo 3f1c9a7be2d04c5a8e6b1f2a3c4d5e6f7a8b9c0d1e2f3a4b5c6d7e8f9a0b1c2d ;;
"volume ls") echo symphony-github-rnr_9-docker ;;
"volume inspect") echo "Error response from daemon: get symphony-github-rnr_9-docker: no such volume" >&2; exit 1 ;;
"cp -") cat > /dev/null ;;
esac
exit 0
`)
	withDisks(t, containers, "echo /dev/loop7\n")
	if err := containers.Start(context.Background(), Start{ID: "rnr_1", Repository: "web", DiskGB: 16}); err != nil || !strings.Contains(calls(), "docker start") {
		t.Fatalf("err = %v, calls\n%s", err, calls())
	}
	if err := containers.findDisks(context.Background(), "rnr_9"); err != nil {
		t.Fatal(err)
	}
	// Docker that doesn't answer is no volume gone.
	fakeHost(t, `[ "$1 $2" = "volume ls" ] && echo one && exit 0
echo no daemon >&2; exit 1
`)
	if _, err := volumesOf(context.Background(), runnerLabel); err == nil {
		t.Fatal("a volume that can't be read is taken for one that is gone")
	}
}

// With the file system's own programs, where the machine has them: a disk just made is nearly empty and reads so.
func TestARealDiskJustMadeHasRoom(t *testing.T) {
	for _, program := range []string{"mkfs.ext4", "dumpe2fs"} {
		if _, err := exec.LookPath(program); err != nil {
			t.Skip("takes e2fsprogs")
		}
	}
	file, ctx := filepath.Join(t.TempDir(), "docker.img"), context.Background()
	made, err := prepareDisk(ctx, "docker", file, 1<<30, neededRoom{percent: 40})
	if err != nil || made.Reused || made.Problem != "" || made.MadeWhy != "none was kept" {
		t.Fatalf("%+v, err = %v", made, err)
	}
	if use := made.Start; use.SizeBytes < 800<<20 || use.SizeBytes > 1<<30 || use.UsedBytes < 0 || use.UsedBytes > 100<<20 || use.Inodes < 10000 || use.UsedInodes > 100 {
		t.Fatalf("%+v", made.Start)
	}
	if kept, err := prepareDisk(ctx, "docker", file, 1<<30, neededRoom{percent: 40}); err != nil || !kept.Reused || *kept.Start != *made.Start {
		t.Fatalf("%+v, err = %v", kept, err)
	}
}
