package tart

import (
	"context"
	"errors"
	"fmt"
	"path/filepath"
	"slices"
	"strings"

	"github.com/tonypine/symphony/host_agent/internal/hostvm"
)

// A VM is set up once for each image and set-up version: what that takes (half an hour and more, Xcode among it) is
// kept as a copy, a stopped tart VM of its own, made before the VM has anything of a host: no token, no address, no
// key of Symphony's. The next VM is cloned from it, on the same disk blocks until either changes.

// copyPrefix starts the names of the copies, and of nothing else: a copy of an older set-up is deleted by it. A host VM
// can't have such a name, for its dots (hostvm.CheckName).
const copyPrefix = "symphony.set-up."

const (
	// copyNeedsGB is the free disk a VM cloned from a copy needs: what its tickets write.
	copyNeedsGB = 20
	// setUpNeedsGB is what one made from the image needs: Xcode unpacked, its archive beside it, and the above.
	setUpNeedsGB = 45
)

// AnyCopy is, of the VMs named names, the set-up's copy a VM can be brought up to this build's set-up from: this build's own
// (CopyName), else one of an earlier set-up or image, for the set-up's steps skip what is done; "" with none.
func AnyCopy(names []string, image string) string {
	any := ""
	for _, name := range slices.Sorted(slices.Values(names)) {
		if name == CopyName(image) {
			return name
		}
		if strings.HasPrefix(name, copyPrefix) {
			any = name
		}
	}
	return any
}

// ShareImages is tart's option that gives a VM the Mac's images folder, to read, where the set-up looks for Xcode.
func ShareImages(folder string) string { return "--dir=" + imagesShare + ":" + folder + ":ro" }

// ImagesFolder is the images folder of the person whose home is home.
func ImagesFolder(home string) string {
	return filepath.Join(home, "Library", "Application Support", "Symphony", "images")
}

// imagesShare is the name the guest sees the Mac's images folder under: /Volumes/My Shared Files/images.
const imagesShare = "images"

// copyName is the copy of this image and this set-up.
func (v *VM) copyName() string { return CopyName(v.Image) }

// CopyName is the name of the set-up's copy of image (a VM tart holds once a host VM was set up from it), for this build's
// set-up: a copy of another set-up is not it. Job VMs are cloned from it too (package jobvm).
func CopyName(image string) string {
	image = image[strings.LastIndexAny(image, ":@")+1:]
	return copyPrefix + image[:min(len(image), 12)] + "." + hostvm.SetUpVersion("darwin")
}

func (v *VM) holdsCopy(ctx context.Context) (bool, error) {
	vms, err := v.localVMs(ctx)
	return slices.ContainsFunc(vms, func(vm listed) bool { return vm.Name == v.copyName() }), err
}

// source is what the VM is cloned from, and whether it is then to be set up: the copy, or the image.
func (v *VM) source(ctx context.Context, provisioning hostvm.Provisioning) (source string, setsUp bool, err error) {
	copied, err := v.holdsCopy(ctx)
	if err != nil || copied {
		return v.copyName(), false, err
	}
	return v.Image, provisioning.SetUp != "", nil
}

// cloneSource clones the VM from its source (source), under the copy's lock: the copy is not deleted meanwhile.
func (v *VM) cloneSource(ctx context.Context, provisioning hostvm.Provisioning) (source string, setsUp bool, err error) {
	v.copying.Lock()
	defer v.copying.Unlock()
	source, setsUp, err = v.source(ctx, provisioning)
	if err != nil {
		return "", false, err
	}
	if _, err := v.Run.Run(ctx, "", v.Tart, "clone", source, v.Name); err != nil {
		return "", false, fmt.Errorf("creating the host VM: %w", err)
	}
	return source, setsUp, nil
}

// xcodeFile is the archive of the Xcode a VM gets, in ImagesDir.
func (v *VM) xcodeFile() (string, error) {
	found, _ := filepath.Glob(filepath.Join(v.ImagesDir, "Xcode_"+hostvm.XcodeVersion+"*.xip"))
	if len(found) == 0 {
		return "", fmt.Errorf("Xcode_%s_Apple_silicon.xip is not in %s: download it from developer.apple.com/download/all",
			hostvm.XcodeVersion, v.ImagesDir)
	}
	return found[0], nil
}

// setUp runs script, Symphony's set-up, in the VM as it was cloned from the image, with the Mac's images folder
// readable in it, shuts the VM down and keeps the copy (kept). The disk stays the image's, so a VM of any size starts
// from the copy. A copy that can't be kept costs the next VM its set-up, not this one.
func (v *VM) setUp(ctx context.Context, script string, settings hostvm.Settings) (kept bool, err error) {
	v.stage(hostvm.StageSetUp, 0, 0)
	settings.DiskGB = 0
	if err := v.set(ctx, settings); err != nil {
		return false, fmt.Errorf("setting up the host VM: %w", err)
	}
	// Not kept alive: the guest shuts itself down at the end, and is copied as it is then.
	command := []string{v.Tart, "run", "--no-graphics", ShareImages(v.ImagesDir), v.Name}
	if err := v.writeJobText(jobText(command, v.label(), v.runLog(), false)); err != nil {
		return false, fmt.Errorf("setting up the host VM: %w", err)
	}
	if err := v.startJob(ctx); err != nil {
		return false, fmt.Errorf("setting up the host VM: %w", err)
	}
	if err := v.awaitGuest(ctx); err != nil {
		return false, err
	}
	output, err := v.Run.Run(ctx, script, v.Tart, "exec", "-i", v.Name, "/usr/bin/sudo", "-n", "/bin/sh", "-s")
	if err != nil {
		return false, fmt.Errorf("setting up the host VM: %w", err)
	}
	v.logf("set up the host VM:\n%s", strings.TrimRight(output, "\n"))
	v.shutDownGuest(ctx)
	v.stopVM(ctx)
	if err := v.keepCopy(ctx); err != nil {
		v.logf("the host VM's set-up is not kept for the next one: %v", err)
		return false, nil
	}
	return true, nil
}

// keepCopy clones the VM into the copy, and deletes the copies of other set-ups.
func (v *VM) keepCopy(ctx context.Context) error {
	v.copying.Lock()
	defer v.copying.Unlock()
	if _, err := v.Run.Run(ctx, "", v.Tart, "clone", v.Name, v.copyName()); err != nil {
		return err
	}
	vms, err := v.localVMs(ctx)
	if err != nil {
		return err
	}
	for _, vm := range vms {
		if strings.HasPrefix(vm.Name, copyPrefix) && vm.Name != v.copyName() {
			if _, deleteErr := v.Run.Run(ctx, "", v.Tart, "delete", vm.Name); deleteErr != nil {
				err = errors.Join(err, deleteErr)
			}
		}
	}
	return err
}
