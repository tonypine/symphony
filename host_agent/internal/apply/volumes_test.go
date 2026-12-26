//go:build !windows

package apply

import (
	"context"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"reflect"
	"slices"
	"strconv"
	"strings"
	"testing"

	"github.com/tonypine/symphony/host_agent/internal/manifest"
)

// storageHost is a host whose programs and Docker are doubles: an image is a file, what it holds a folder beside the
// agent's state that is at the mount only while the image is mounted, and the server a word of whether it refuses writes.
type storageHost struct {
	dockerDouble
	t         *testing.T
	applier   Applier
	mountInfo string
	// programs are the host's programs that ran, and programFails has one of a name fail with its text.
	programs     []string
	programFails map[string]string
	// disks are the folders of what the images hold, by image, and devices what each volume's name is bound to.
	disks, devices map[string]string
	// refuses is whether the server that runs was started read-only; stubborn has it never be.
	refuses, stubborn bool
	// bucketFails is what the server says of the bucket it does not make.
	bucketFails string
	roomMB      int
}

const (
	previewProject = "shop-preview"
	previewVolume  = "shop-preview_file-storage_data"
)

func newStorageHost(t *testing.T) *storageHost {
	t.Helper()
	root, err := filepath.EvalSymlinks(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	h := &storageHost{t: t, mountInfo: filepath.Join(root, "mountinfo"), programFails: map[string]string{}, disks: map[string]string{}, devices: map[string]string{}, roomMB: 100 << 10}
	h.writeMounts([]string{"22 1 8:1 / / rw,relatime shared:1 - ext4 /dev/sda1 rw"})
	h.applier = h.dockerDouble.applier(filepath.Join(root, "state", "projects"))
	h.applier.Run, h.applier.RunProgram, h.applier.MountInfo = h.runDocker, h.runProgram, h.mountInfo
	h.applier.DiskRoomMB = func() int { return h.roomMB }
	return h
}

func (h *storageHost) mounts() []string {
	content, err := os.ReadFile(h.mountInfo)
	if err != nil {
		h.t.Fatal(err)
	}
	return strings.Split(strings.TrimSpace(string(content)), "\n")
}

func (h *storageHost) writeMounts(lines []string) {
	if err := os.WriteFile(h.mountInfo, []byte(strings.Join(lines, "\n")+"\n"), 0o600); err != nil {
		h.t.Fatal(err)
	}
}

func (h *storageHost) runProgram(_ context.Context, program string, args ...string) ([]byte, error) {
	h.programs = append(h.programs, program)
	if said := h.programFails[program]; said != "" {
		return []byte(said), errors.New("exit status 1")
	}
	var err error
	last := args[len(args)-1]
	switch program {
	case "fallocate":
		size, _ := strconv.ParseInt(args[1], 10, 64)
		var file *os.File
		if file, err = os.OpenFile(last, os.O_CREATE|os.O_RDWR, 0o600); err == nil {
			err = errors.Join(file.Truncate(size), file.Close())
		}
	case "mkfs.ext4":
		h.disks[strings.TrimSuffix(last, partSuffix)] = h.t.TempDir()
	case "mount":
		disk := h.disks[args[len(args)-2]]
		if disk == "" {
			return []byte("wrong fs type"), errors.New("exit status 32")
		}
		if err = os.Remove(last); err == nil {
			err = os.Rename(disk, last)
		}
		h.writeMounts(append(h.mounts(), "90 22 7:3 / "+last+" rw,nosuid,nodev,noexec,relatime shared:9 - ext4 /dev/loop3 rw"))
	case "umount":
		for image := range h.disks {
			if strings.TrimSuffix(image, imageSuffix) == last {
				err = errors.Join(os.Rename(last, h.disks[image]), os.Mkdir(last, 0o700))
			}
		}
		h.writeMounts(slices.DeleteFunc(h.mounts(), func(line string) bool { return strings.Contains(line, " "+last+" ") }))
	}
	return nil, err
}

// restartHost has nothing mounted, and every container stopped by that, as Docker leaves them.
func (h *storageHost) restartHost() {
	for image := range h.disks {
		if _, err := h.runProgram(context.Background(), "umount", strings.TrimSuffix(image, imageSuffix)); err != nil {
			h.t.Fatal(err)
		}
	}
	for i := range h.containers {
		h.containers[i].state = "exited"
	}
	h.programs, h.changes = nil, nil
}

func (h *storageHost) runDocker(ctx context.Context, dir string, args ...string) ([]byte, error) {
	command := strings.Join(args, " ")
	last := args[len(args)-1]
	setState := func(state string) {
		h.changes = append(h.changes, command)
		for i := range h.containers {
			if h.containers[i].id == last {
				h.containers[i].state = state
			}
		}
		if state == "running" && last == "files-1" {
			_, err := os.Stat(filepath.Join(h.data(), readOnlyMark))
			h.refuses = err == nil && !h.stubborn
		}
	}
	switch {
	case strings.HasPrefix(command, "volume inspect"):
		if device, there := h.devices[last]; there {
			return []byte(device + "\n"), nil
		}
		return []byte("Error response from daemon: get " + last + ": no such volume"), errors.New("exit status 1")
	case strings.HasPrefix(command, "volume create"):
		h.changes = append(h.changes, command)
		for _, arg := range args {
			if device, found := strings.CutPrefix(arg, "device="); found {
				h.devices[last] = device
			}
		}
		h.volumes = append(h.volumes, thing{id: last, project: previewProject})
		return []byte(last), nil
	case strings.HasPrefix(command, "volume ls") && args[len(args)-1] == "{{.Name}}":
		return []byte(strings.Join(ids(h.volumes), "\n")), nil
	case args[0] == "start", args[0] == "restart":
		setState("running")
		return nil, nil
	case args[0] == "stop":
		setState("exited")
		return nil, nil
	case strings.HasPrefix(command, "inspect --format {{.State.Status}}"):
		return []byte("running healthy\n"), nil
	case args[0] == "rm" && args[1] != "-f":
		h.containers = slices.DeleteFunc(h.containers, func(one thing) bool { return one.id == last })
		return nil, nil
	case args[0] == "exec" && strings.Contains(command, "VGW_READ_ONLY"):
		if h.refuses {
			return []byte("refuses\n"), nil
		}
		return []byte("takes\n"), nil
	case args[0] == "exec" && strings.Contains(command, "create-bucket"):
		h.changes = append(h.changes, "create-bucket")
		if h.bucketFails != "" {
			return []byte(h.bucketFails), errors.New("exit status 1")
		}
		return nil, os.MkdirAll(filepath.Join(h.data(), bucketsFolder, fileStorageBucket), 0o755)
	}
	return h.dockerDouble.run(ctx, dir, args...)
}

func (h *storageHost) data() string {
	return filepath.Join(h.applier.volumeMount(previewProject, fileStorageService), volumeFolder)
}

func (h *storageHost) image() string {
	return h.applier.volumeImage(previewProject, fileStorageService)
}

func previewOf(sizeLimitMB int) manifest.Project {
	return manifest.Project{Name: previewProject, Services: []string{fileStorageService}, Files: map[string]string{"compose.yml": "{}"},
		Volumes: []manifest.Volume{{Name: previewVolume, Service: fileStorageService, SizeLimitMB: sizeLimitMB}}}
}

// apply has the preview environment on the host, its server running.
func (h *storageHost) apply(sizeLimitMB int) {
	h.t.Helper()
	if err := h.applier.Apply(context.Background(), manifest.Manifest{Projects: []manifest.Project{previewOf(sizeLimitMB)}}, false); err != nil {
		h.t.Fatal(err)
	}
	if len(h.containers) == 0 {
		h.containers = []thing{{id: "files-1", project: previewProject, service: fileStorageService, folder: filepath.Join(h.applier.Root, previewProject), state: "running"}}
	}
}

func (h *storageHost) put(name, content string) {
	h.t.Helper()
	path := filepath.Join(h.data(), bucketsFolder, name)
	if err := errors.Join(os.MkdirAll(filepath.Dir(path), 0o755), os.WriteFile(path, []byte(content), 0o644)); err != nil {
		h.t.Fatal(err)
	}
}

func (h *storageHost) read(name string) string {
	content, err := os.ReadFile(filepath.Join(h.data(), bucketsFolder, name))
	if err != nil {
		return err.Error()
	}
	return string(content)
}

func exists(path string) bool {
	_, err := os.Lstat(path)
	return err == nil
}

func TestAVolumeWithASizeLimitIsMadeOnceAndNeverFormattedAgain(t *testing.T) {
	h := newStorageHost(t)
	h.apply(200)
	if want := []string{"fallocate", "mkfs.ext4", "mount"}; !reflect.DeepEqual(h.programs, want) {
		t.Fatalf("programs %v", h.programs)
	}
	if info, err := os.Stat(h.image()); err != nil || info.Size() != 200<<20 {
		t.Fatalf("image %v, %v", info, err)
	}
	made := "volume create --driver local --opt type=none --opt o=bind --opt device=" + h.data() + " --label com.docker.compose.project=" + previewProject + " " + previewVolume
	if len(h.changes) != 2 || h.changes[0] != made || !strings.HasPrefix(h.changes[1], "compose -p shop-preview up -d") {
		t.Fatalf("changes %v", h.changes)
	}
	h.put("files/a", "kept")
	h.apply(200)
	if len(h.programs) != 3 || h.ran("volume create") != 1 || h.read("files/a") != "kept" {
		t.Fatalf("again: programs %v, changes %v", h.programs, h.changes)
	}

	// Docker lost the volume, and the host restarted: the image is what holds the files.
	h.restartHost()
	h.devices, h.volumes = map[string]string{}, nil
	h.apply(200)
	if want := []string{"mount"}; !reflect.DeepEqual(h.programs, want) || h.read("files/a") != "kept" {
		t.Fatalf("after a restart: programs %v, holds %q", h.programs, h.read("files/a"))
	}
}

func TestAVolumeThatCannotBeMadeLeavesNoImageAndStartsNothing(t *testing.T) {
	for program, want := range map[string]string{
		"fallocate": "the volume " + previewVolume + ": fallocate: exit status 1: it broke",
		"mkfs.ext4": "the volume " + previewVolume + ": mkfs.ext4: exit status 1: it broke",
		"mount":     "the volume " + previewVolume + ": mount: exit status 1: it broke",
	} {
		h := newStorageHost(t)
		h.programFails[program] = "it broke"
		err := h.applier.Apply(context.Background(), manifest.Manifest{Projects: []manifest.Project{previewOf(200)}}, false)
		if err == nil || err.Error() != previewProject+": "+want {
			t.Errorf("%s: %v", program, err)
		}
		if exists(h.image()+partSuffix) || exists(h.image()) != (program == "mount") || len(h.changes) != 0 {
			t.Errorf("%s: image %t, changes %v", program, exists(h.image()), h.changes)
		}
		// Nothing of a volume is ever made on the host's own disk, where Docker would then write.
		if exists(h.data()) {
			t.Errorf("%s: %s is there with nothing mounted", program, h.data())
		}
		delete(h.programFails, program)
		h.apply(200)
	}
}

func TestAMountThatDidNotHappenIsAnError(t *testing.T) {
	h := newStorageHost(t)
	run := h.applier.RunProgram
	h.applier.RunProgram = func(ctx context.Context, program string, args ...string) ([]byte, error) {
		if program == "mount" {
			return nil, nil
		}
		return run(ctx, program, args...)
	}
	err := h.applier.ensureVolumes(context.Background(), previewOf(200))
	if err == nil || !strings.Contains(err.Error(), "its image is not mounted") || exists(h.data()) {
		t.Fatalf("%v, data there %t", err, exists(h.data()))
	}
}

func TestAVolumeTheHostHasNoRoomForIsRefusedBeforeAnythingIsReserved(t *testing.T) {
	h := newStorageHost(t)
	h.roomMB = 1536
	err := h.applier.ensureVolumes(context.Background(), previewOf(5120))
	if err == nil || !strings.Contains(err.Error(), "the host has 1.5 GB of disk to give, and it needs 5.0 GB: lower its size limit or free some of the disk") || len(h.programs) != 0 {
		t.Fatalf("%v, programs %v", err, h.programs)
	}
	h.apply(1024)
	h.roomMB = 100
	err = h.applier.growVolumes(context.Background(), previewOf(2048))
	if info, _ := os.Stat(h.image()); err == nil || !strings.Contains(err.Error(), "could not grow: the host has 0.1 GB") || info.Size() != 1024<<20 {
		t.Fatalf("%v, image of %d", err, info.Size())
	}
}

func TestAnotherVolumeOfTheNameIsKeptAndSaid(t *testing.T) {
	h := newStorageHost(t)
	h.devices[previewVolume] = ""
	err := h.applier.ensureVolumes(context.Background(), previewOf(200))
	if err == nil || !strings.Contains(err.Error(), "Docker has another volume of this name") || len(h.changes) != 0 {
		t.Fatalf("%v, changes %v", err, h.changes)
	}
}

func TestAVolumeGrowsWhileItRunsAndNeverShrinks(t *testing.T) {
	h := newStorageHost(t)
	h.apply(200)
	h.put("files/a", "kept")
	h.programs = nil

	h.apply(400)
	if want := []string{"fallocate", "losetup", "resize2fs"}; !reflect.DeepEqual(h.programs, want) || h.ran("stop") != 0 {
		t.Fatalf("programs %v, changes %v", h.programs, h.changes)
	}
	h.programs = nil
	for _, sizeLimitMB := range []int{400, 100} {
		h.apply(sizeLimitMB)
		if info, _ := os.Stat(h.image()); len(h.programs) != 0 || info.Size() != 400<<20 {
			t.Fatalf("to %d MB: programs %v, image of %d", sizeLimitMB, h.programs, info.Size())
		}
	}
	if h.read("files/a") != "kept" {
		t.Fatal("the file went")
	}
}

func TestAVolumeThatStoppedGrowingHalfwayGoesOn(t *testing.T) {
	for _, program := range []string{"fallocate", "losetup", "resize2fs"} {
		h := newStorageHost(t)
		h.apply(200)
		h.programFails[program] = "it broke"
		err := h.applier.Apply(context.Background(), manifest.Manifest{Projects: []manifest.Project{previewOf(400)}}, false)
		if err == nil || !strings.Contains(err.Error(), "could not grow: "+program) || h.ran("compose") != 2 {
			t.Fatalf("%s: %v, changes %v", program, err, h.changes)
		}
		delete(h.programFails, program)
		h.programs = nil
		h.apply(400)
		if len(h.programs) < 2 || h.programs[len(h.programs)-1] != "resize2fs" {
			t.Fatalf("%s: programs %v", program, h.programs)
		}
		h.programs = nil
		if h.apply(400); len(h.programs) != 0 {
			t.Fatalf("%s: programs %v once it had grown", program, h.programs)
		}
	}
}

func TestTheVolumesAreMountedAndTheirContainersStartedAtTheAgentsStart(t *testing.T) {
	h := newStorageHost(t)
	if err := h.applier.RestoreVolumes(context.Background()); err != nil {
		t.Fatalf("a host with none: %v", err)
	}
	h.apply(200)
	h.put("files/a", "kept")
	h.restartHost()
	if exists(h.data()) {
		t.Fatal("the data is there with nothing mounted")
	}
	for range 2 {
		if err := h.applier.RestoreVolumes(context.Background()); err != nil {
			t.Fatal(err)
		}
	}
	if want := []string{"start files-1"}; !reflect.DeepEqual(h.changes, want) || !reflect.DeepEqual(h.programs, []string{"mount"}) || h.read("files/a") != "kept" {
		t.Fatalf("changes %v, programs %v", h.changes, h.programs)
	}

	// One image that does not mount is said, and Docker's part of the others is done.
	h.restartHost()
	h.programFails["mount"] = "it broke"
	if err := h.applier.RestoreVolumes(context.Background()); err == nil || err.Error() != "the volume of file-storage of shop-preview: mount: exit status 1: it broke" || len(h.changes) != 0 {
		t.Fatalf("%v, changes %v", err, h.changes)
	}
}

func TestAContainerAPersonStartedIsNotStartedWithTheVolumes(t *testing.T) {
	h := newStorageHost(t)
	h.apply(200)
	h.restartHost()
	h.containers[0].folder = t.TempDir()
	if err := h.applier.RestoreVolumes(context.Background()); err != nil || len(h.changes) != 0 {
		t.Fatalf("%v, changes %v", err, h.changes)
	}
}

func TestTheDataASiteLeftStoppedStaysSoAtTheAgentsStart(t *testing.T) {
	h := newStorageHost(t)
	h.apply(200)
	stopped := []manifest.SiteData{{ID: "mov_1", Project: previewProject, Services: []string{fileStorageService}, State: manifest.SiteDataStopped}}
	if reports := h.applier.SiteData(context.Background(), stopped, nil); reports[0].State != manifest.SiteDataStopped {
		t.Fatalf("reports %+v", reports)
	}
	h.restartHost()
	if err := h.applier.RestoreVolumes(context.Background()); err != nil || len(h.changes)+len(h.programs) != 0 {
		t.Fatalf("%v, changes %v, programs %v", err, h.changes, h.programs)
	}
	// Once the project is applied again it is the host's own again.
	h.apply(200)
	h.restartHost()
	if err := h.applier.RestoreVolumes(context.Background()); err != nil || h.ran("start") != 1 {
		t.Fatalf("%v, changes %v", err, h.changes)
	}
	// A project with no such volume gets no folder for the mark.
	if err := h.applier.markStopped("shop-other"); err != nil || exists(h.applier.volumesFolder("shop-other")) {
		t.Fatalf("%v", err)
	}
}

func TestARemovalUnmountsAndDeletesTheImages(t *testing.T) {
	remove := map[string]func(h *storageHost) string{
		"the environment": func(h *storageHost) string {
			return h.applier.Remove(context.Background(), removalOf(previewProject))[0].Error
		},
		"the data a site left": func(h *storageHost) string {
			return h.applier.SiteData(context.Background(), []manifest.SiteData{{ID: "mov_1", Project: previewProject, State: manifest.SiteDataRemoved}}, nil)[0].Error
		},
	}
	for what, remove := range remove {
		for _, mounted := range []bool{true, false} {
			h := newStorageHost(t)
			h.apply(200)
			h.put("files/a", "gone")
			h.containers[0].state = "exited"
			if !mounted {
				h.restartHost()
			}
			if said := remove(h); said != "" {
				t.Fatalf("%s: %s", what, said)
			}
			if exists(h.applier.volumesFolder(previewProject)) || len(h.volumes) != 0 || len(h.mounts()) != 1 {
				t.Fatalf("%s: volumes %v, mounts %v", what, h.volumes, h.mounts())
			}
			if said := remove(h); said != "" {
				t.Fatalf("%s again: %s", what, said)
			}
		}
	}
}

func TestARemovalThatCannotUnmountKeepsTheImageAndSaysWhy(t *testing.T) {
	h := newStorageHost(t)
	h.apply(200)
	h.put("files/a", "kept")
	h.programFails["umount"] = "target is busy"
	report := h.applier.Remove(context.Background(), removalOf(previewProject))[0]
	if report.Error != "shop-preview: its volume could not be unmounted: umount: exit status 1: target is busy" || !exists(h.image()) || h.read("files/a") != "kept" {
		t.Fatalf("report %+v", report)
	}
	delete(h.programFails, "umount")
	if report := h.applier.Remove(context.Background(), removalOf(previewProject))[0]; report.State != manifest.RemovalDone || exists(h.image()) {
		t.Fatalf("report %+v", report)
	}
}

func TestAHostSaysWhatItLacksForFileStorage(t *testing.T) {
	loops := filepath.Join(t.TempDir(), "loop-control")
	if err := os.WriteFile(loops, nil, 0o600); err != nil {
		t.Fatal(err)
	}
	lacking := func(missing string) func(string) (string, error) {
		return func(program string) (string, error) {
			if program == missing {
				return "", errors.New("not found")
			}
			return "/usr/sbin/" + program, nil
		}
	}
	for _, test := range []struct{ system, missing, loops, want string }{
		{"linux", "", loops, ""},
		{"darwin", "", loops, "it does not run Linux"},
		{"linux", "mkfs.ext4", loops, "it has no mkfs.ext4 program"},
		{"linux", "", loops + "-gone", "it has no loop devices"},
	} {
		if got := getLackForVolumes(test.system, lacking(test.missing), test.loops); got != test.want {
			t.Errorf("%+v: %q", test, got)
		}
	}
	// 100 GB keep 12.5 GB free.
	for freeGB, want := range map[float64]int{42.5: 30 << 10, 12: 0} {
		if room := getDiskRoomMB(100, freeGB); room != want {
			t.Errorf("%.1f GB free: %d MB", freeGB, room)
		}
	}
	readiness := ReadFileStorageReadiness()
	if readiness.Ready != (readiness.Reason == "") || readiness.RoomGB < 0 {
		t.Errorf("readiness %+v", readiness)
	}
}

func TestAFolderWithASpaceIsFoundAmongTheMounts(t *testing.T) {
	h := newStorageHost(t)
	h.writeMounts([]string{`90 22 7:3 / /srv/a\040b rw - ext4 /dev/loop7 rw`, "half a line"})
	if device, err := h.applier.deviceMountedAt("/srv/a b"); err != nil || device != "/dev/loop7" {
		t.Fatalf("%q, %v", device, err)
	}
	h.applier.MountInfo = h.mountInfo + "-gone"
	if _, err := h.applier.deviceMountedAt("/srv/a b"); err == nil || !strings.Contains(err.Error(), "what is mounted on the host could not be read") {
		t.Fatal(fmt.Sprint(err))
	}
}
