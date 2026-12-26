package apply

import (
	"context"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strconv"
	"strings"
	"time"

	"github.com/tonypine/symphony/host_agent/internal/capacity"
	"github.com/tonypine/symphony/host_agent/internal/console"
	"github.com/tonypine/symphony/host_agent/internal/machine"
	"github.com/tonypine/symphony/host_agent/internal/manifest"
)

// A volume with a size limit is an ext4 file system in an image file of that size, in the agent's state folder beside
// Root: <volumes>/<project>/<service>.ext4. Its space is reserved as it is made, so that what a service stores never
// takes the disk its site's database writes on. The agent mounts it on the folder <service> beside it, since Docker
// mounts no image file, and the Docker volume binds the folder `data` inside that mount: while the image is not mounted
// there is no such folder, and Docker refuses to start the container rather than have it write on the host's own disk.
//
// An image that is there is never formatted and never made smaller, and goes only with its project's volumes.

const (
	imageSuffix = ".ext4"
	// partSuffix ends an image that is being made, and growingSuffix the mark of one whose file system does not fill it yet.
	partSuffix    = ".part"
	growingSuffix = ".growing"
	// volumeFolder is the folder in a mounted image that is the Docker volume.
	volumeFolder = "data"
	// stoppedMark is the file that says a site left the project's data here, stopped.
	stoppedMark = "stopped"
	mountInfo   = "/proc/self/mountinfo"
	loopControl = "/dev/loop-control"
)

// volumePrograms are the host's programs that volumes with a size limit need.
var volumePrograms = []string{"fallocate", "mkfs.ext4", "mount", "umount", "losetup", "resize2fs"}

// ProgramRunner runs one of the host's programs and answers its combined output.
type ProgramRunner func(ctx context.Context, program string, args ...string) ([]byte, error)

// RunHostProgram is the ProgramRunner of the machine.
func RunHostProgram(ctx context.Context, program string, args ...string) ([]byte, error) {
	command := exec.CommandContext(ctx, program, args...)
	command.WaitDelay = 5 * time.Second
	console.HideWindow(command)
	return command.CombinedOutput()
}

// ReadFileStorageReadiness is whether this host can make volumes with a size limit, and the disk it has to give them.
func ReadFileStorageReadiness() *manifest.FileStorageReadiness {
	readiness := &manifest.FileStorageReadiness{Reason: getLackForVolumes(runtime.GOOS, exec.LookPath, loopControl), RoomGB: readDiskRoomMB() >> 10}
	readiness.Ready = readiness.Reason == ""
	return readiness
}

// getLackForVolumes is what a host lacks to make volumes with a size limit, empty for nothing.
func getLackForVolumes(system string, findProgram func(string) (string, error), loopControl string) string {
	if system != "linux" {
		return "it does not run Linux"
	}
	for _, program := range volumePrograms {
		if _, err := findProgram(program); err != nil {
			return "it has no " + program + " program"
		}
	}
	if _, err := os.Stat(loopControl); err != nil {
		return "it has no loop devices"
	}
	return ""
}

// readDiskRoomMB is what is free of the host's disk less what has to stay free of it.
func readDiskRoomMB() int {
	return getDiskRoomMB(machine.DiskGB(), machine.DiskFreeGB())
}

func getDiskRoomMB(diskGB, freeGB float64) int {
	return max(0, int((freeGB-capacity.DiskFloorGB(diskGB))*1024))
}

func (a Applier) diskRoomMB() int {
	if a.DiskRoomMB != nil {
		return a.DiskRoomMB()
	}
	return readDiskRoomMB()
}

// volumesFolder has a folder for each project with a volume of a limited size.
func (a Applier) volumesFolder(project string) string {
	return filepath.Join(filepath.Dir(a.Root), "volumes", project)
}

func (a Applier) volumeImage(project, service string) string {
	return filepath.Join(a.volumesFolder(project), service+imageSuffix)
}

func (a Applier) volumeMount(project, service string) string {
	return filepath.Join(a.volumesFolder(project), service)
}

// ensureVolumes has the volumes of project with a size limit there and mounted, before its containers start.
func (a Applier) ensureVolumes(ctx context.Context, project manifest.Project) error {
	for _, volume := range project.Volumes {
		if err := a.ensureVolume(ctx, project.Name, volume); err != nil {
			return fmt.Errorf("the volume %s: %w", volume.Name, err)
		}
	}
	if len(project.Volumes) == 0 {
		return nil
	}
	return removeIfThere(filepath.Join(a.volumesFolder(project.Name), stoppedMark))
}

func (a Applier) ensureVolume(ctx context.Context, project string, volume manifest.Volume) error {
	if err := checkName(volume.Service); err != nil {
		return err
	}
	if volume.Name == "" || volume.SizeLimitMB <= 0 {
		return errors.New("it has no name or no size limit")
	}
	image := a.volumeImage(project, volume.Service)
	if _, err := os.Stat(image); errors.Is(err, os.ErrNotExist) {
		if err := a.makeImage(ctx, image, volume.SizeLimitMB); err != nil {
			return err
		}
	} else if err != nil {
		return err
	}
	if err := a.mountImage(ctx, project, volume.Service); err != nil {
		return err
	}
	return a.ensureDockerVolume(ctx, project, volume)
}

// makeImage makes an empty file system of sizeMB in the file image, which is not there. It has its name only once it is
// whole and on the disk.
func (a Applier) makeImage(ctx context.Context, image string, sizeMB int) error {
	if err := a.checkRoom(sizeMB); err != nil {
		return err
	}
	for _, folder := range []string{filepath.Dir(filepath.Dir(image)), filepath.Dir(image)} {
		if err := privateDir(folder); err != nil {
			return err
		}
	}
	part := image + partSuffix
	if err := removeIfThere(part); err != nil {
		return err
	}
	err := a.runProgram(ctx, "fallocate", "-l", sizeInBytes(sizeMB), part)
	if err == nil {
		// Without nodiscard mkfs gives the space that was just reserved back.
		err = a.runProgram(ctx, "mkfs.ext4", "-q", "-F", "-m", "0", "-E", "nodiscard,lazy_itable_init=0,lazy_journal_init=0", part)
	}
	if err == nil {
		err = syncFile(part)
	}
	if err == nil {
		err = os.Rename(part, image)
	}
	if err != nil {
		return errors.Join(err, removeIfThere(part))
	}
	return nil
}

// checkRoom is why the host's disk can't give neededMB more.
func (a Applier) checkRoom(neededMB int) error {
	if room := a.diskRoomMB(); neededMB > room {
		return fmt.Errorf("the host has %.1f GB of disk to give, and it needs %.1f GB: lower its size limit or free some of the disk",
			float64(room)/1024, float64(neededMB)/1024)
	}
	return nil
}

func sizeInBytes(sizeMB int) string { return strconv.FormatInt(int64(sizeMB)<<20, 10) }

// mountImage mounts the image of the project's service, unless it is, and has the folder of the Docker volume in it.
func (a Applier) mountImage(ctx context.Context, project, service string) error {
	folder := a.volumeMount(project, service)
	device, err := a.deviceMountedAt(folder)
	if err != nil {
		return err
	}
	if device == "" {
		if err := privateDir(folder); err != nil {
			return err
		}
		if err := a.runProgram(ctx, "mount", "-t", "ext4", "-o", "loop,nodev,nosuid,noexec", a.volumeImage(project, service), folder); err != nil {
			return err
		}
		if device, err = a.deviceMountedAt(folder); err != nil {
			return err
		}
		if device == "" {
			return errors.New("mount said nothing, and its image is not mounted")
		}
	}
	return os.MkdirAll(filepath.Join(folder, volumeFolder), 0o755)
}

// ensureDockerVolume makes the Docker volume of an image, or fails when one of its name is something else's.
func (a Applier) ensureDockerVolume(ctx context.Context, project string, volume manifest.Volume) error {
	bound := filepath.Join(a.volumeMount(project, volume.Service), volumeFolder)
	output, err := a.Run(ctx, "", "volume", "inspect", "--format", `{{index .Options "device"}}`, volume.Name)
	said := strings.TrimSpace(string(output))
	if err != nil {
		if !strings.Contains(strings.ToLower(said), "no such volume") {
			return fmt.Errorf("docker volume inspect: %w: %s", err, said)
		}
		output, err = a.Run(ctx, "", "volume", "create", "--driver", "local", "--opt", "type=none", "--opt", "o=bind", "--opt", "device="+bound,
			"--label", projectLabel+"="+project, volume.Name)
		if err != nil {
			return fmt.Errorf("docker volume create: %w: %s", err, strings.TrimSpace(string(output)))
		}
		return nil
	}
	if said != bound {
		return errors.New("Docker has another volume of this name, which is kept: remove it by hand once nothing needs what it holds")
	}
	return nil
}

// growVolumes gives each volume of project whose size limit is above its size the rest, while its container runs. One
// that stopped halfway goes on: each of the steps is harmless to do again.
func (a Applier) growVolumes(ctx context.Context, project manifest.Project) error {
	for _, volume := range project.Volumes {
		if err := a.growVolume(ctx, project.Name, volume); err != nil {
			return fmt.Errorf("the volume %s could not grow: %w", volume.Name, err)
		}
	}
	return nil
}

func (a Applier) growVolume(ctx context.Context, project string, volume manifest.Volume) error {
	image := a.volumeImage(project, volume.Service)
	info, err := os.Stat(image)
	if err != nil {
		return err
	}
	growing := image + growingSuffix
	limit := int64(volume.SizeLimitMB) << 20
	if info.Size() < limit {
		if err := a.checkRoom(int((limit - info.Size()) >> 20)); err != nil {
			return err
		}
		if err := os.WriteFile(growing, nil, 0o600); err != nil {
			return err
		}
		if err := a.runProgram(ctx, "fallocate", "-l", sizeInBytes(volume.SizeLimitMB), image); err != nil {
			return err
		}
	} else if _, err := os.Stat(growing); errors.Is(err, os.ErrNotExist) {
		return nil
	} else if err != nil {
		return err
	}
	device, err := a.deviceMountedAt(a.volumeMount(project, volume.Service))
	if err != nil {
		return err
	}
	if device == "" {
		return errors.New("its image is not mounted")
	}
	if err := a.runProgram(ctx, "losetup", "-c", device); err != nil {
		return err
	}
	if err := a.runProgram(ctx, "resize2fs", device); err != nil {
		return err
	}
	return os.Remove(growing)
}

// RestoreVolumes mounts, at the agent's start, every image on the disk that is not mounted, and starts the containers
// that could not start for it: Docker starts them at the host's own start, before the agent. It asks nothing of
// Symphony. The data a site left here stopped stays so.
func (a Applier) RestoreVolumes(ctx context.Context) error {
	images, err := filepath.Glob(a.volumeImage("*", "*"))
	if err != nil {
		return err
	}
	var failures []error
	for _, image := range images {
		project, service := filepath.Base(filepath.Dir(image)), strings.TrimSuffix(filepath.Base(image), imageSuffix)
		if err := a.restoreVolume(ctx, project, service); err != nil {
			failures = append(failures, fmt.Errorf("the volume of %s of %s: %w", service, project, err))
		}
	}
	return errors.Join(failures...)
}

func (a Applier) restoreVolume(ctx context.Context, project, service string) error {
	if _, err := os.Stat(filepath.Join(a.volumesFolder(project), stoppedMark)); err == nil {
		return nil
	}
	if err := a.mountImage(ctx, project, service); err != nil {
		return err
	}
	container, err := a.containerOf(ctx, project, service)
	if err != nil || container.state != "exited" || !sameFolder(container.folder, filepath.Join(a.Root, project)) {
		return err
	}
	if output, err := a.Run(ctx, "", "start", container.id); err != nil {
		return fmt.Errorf("its container could not start: %w: %s", err, strings.TrimSpace(string(output)))
	}
	return nil
}

// markStopped has RestoreVolumes leave the project's volumes as they are, until the project is applied again.
func (a Applier) markStopped(project string) error {
	if _, err := os.Stat(a.volumesFolder(project)); errors.Is(err, os.ErrNotExist) {
		return nil
	}
	return os.WriteFile(filepath.Join(a.volumesFolder(project), stoppedMark), nil, 0o600)
}

// removeVolumeImages unmounts and deletes the images of project, once its Docker volumes are gone.
func (a Applier) removeVolumeImages(ctx context.Context, project string) error {
	folder := a.volumesFolder(project)
	if _, err := os.Stat(folder); errors.Is(err, os.ErrNotExist) {
		return nil
	}
	images, err := filepath.Glob(a.volumeImage(project, "*"))
	if err != nil {
		return err
	}
	for _, image := range images {
		mounted := strings.TrimSuffix(image, imageSuffix)
		device, err := a.deviceMountedAt(mounted)
		if err != nil {
			return err
		}
		if device != "" {
			if err := a.runProgram(ctx, "umount", mounted); err != nil {
				return fmt.Errorf("its volume could not be unmounted: %w", err)
			}
		}
		// Not with what is in it: a folder that something is still mounted on is no empty one, and stops the removal.
		if err := removeIfThere(mounted); err != nil {
			return err
		}
		if err := removeIfThere(image); err != nil {
			return err
		}
	}
	return os.RemoveAll(folder)
}

// deviceMountedAt is the device mounted at folder, empty for none.
func (a Applier) deviceMountedAt(folder string) (string, error) {
	path := a.MountInfo
	if path == "" {
		path = mountInfo
	}
	mounts, err := os.ReadFile(path)
	if err != nil {
		return "", fmt.Errorf("what is mounted on the host could not be read: %w", err)
	}
	if resolved, err := filepath.EvalSymlinks(folder); err == nil {
		folder = resolved
	}
	device := ""
	for _, line := range strings.Split(string(mounts), "\n") {
		// The folder is the fifth field; the device is the second after a lone dash, which a varying number come before.
		mount, source, found := strings.Cut(line, " - ")
		fields, sources := strings.Fields(mount), strings.Fields(source)
		if found && len(fields) > 4 && len(sources) > 1 && unescapeMount.Replace(fields[4]) == folder {
			device = sources[1]
		}
	}
	return device, nil
}

// unescapeMount undoes the kernel's writing of a folder's name in mountinfo.
var unescapeMount = strings.NewReplacer(`\040`, " ", `\011`, "\t", `\012`, "\n", `\134`, `\`)

func (a Applier) runProgram(ctx context.Context, program string, args ...string) error {
	output, err := a.RunProgram(ctx, program, args...)
	if err != nil {
		return fmt.Errorf("%s: %w: %s", program, err, strings.TrimSpace(string(output)))
	}
	return nil
}

// syncFile returns once what was written to path is on the disk.
func syncFile(path string) error {
	file, err := os.OpenFile(path, os.O_RDWR, 0)
	if err != nil {
		return err
	}
	return errors.Join(file.Sync(), file.Close())
}

// removeIfThere removes a file or an empty folder; one already gone is no error.
func removeIfThere(path string) error {
	if err := os.Remove(path); err != nil && !errors.Is(err, os.ErrNotExist) {
		return err
	}
	return nil
}
