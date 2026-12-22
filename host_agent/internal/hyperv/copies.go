package hyperv

import (
	"context"
	"errors"
	"fmt"
	"os"
	"path/filepath"

	"github.com/tonypine/symphony/host_agent/internal/hostvm"
)

// A VM is set up once for each image and set-up version: its disk is kept as a copy as it is then, before the VM has
// anything of a host, and the next VM's disk is made of it.

// copyPrefix starts the names of the copies' files in ImageDir.
const copyPrefix = "set-up-"

const (
	// setUpDiskGB is the disk a VM is set up with, under the least one may have: a VM's own only grows from it.
	setUpDiskGB = 20
	// copyNeedsGB is the free disk a VM made of a copy needs, and setUpNeedsGB one made of the image: the copy as well.
	copyNeedsGB  = 20
	setUpNeedsGB = 30
	// setUpMinutes is how long a set-up may take before it counts as one that hangs.
	setUpMinutes = 30
)

func (v *VM) copyPath() string {
	return filepath.Join(v.ImageDir, copyPrefix+v.Image.SHA256[:12]+"-"+hostvm.SetUpVersion("linux")+".vhdx")
}

func (v *VM) holdsCopy() bool {
	_, err := os.Stat(v.copyPath())
	return !errors.Is(err, os.ErrNotExist)
}

// diskFromCopy makes the VM's disk of the copy.
func (v *VM) diskFromCopy() string {
	return fmt.Sprintf("Copy-Item -Force -Path %s -Destination %s\n", quote(v.copyPath()), quote(v.disk()))
}

// setUpSaid is the file of the seed disk the set-up leaves its end in, before it turns the VM off: setUpDone, or the step
// that failed and what it printed.
const (
	setUpSaid = "set-up.txt"
	setUpDone = "done"
)

// setUp makes the VM's disk of the image and has a VM set it up with userData, Symphony's set-up, which turns that VM off
// once it ended, well or not, and says which on the seed disk (setUpSaid). setUpMinutes are only for one that hangs. What is left is the disk, and a copy of it. A copy that can't be kept costs the next VM its
// set-up, not this one.
func (v *VM) setUp(ctx context.Context, userData string, settings Settings) error {
	v.stage(hostvm.StageSetUp, 0, 0)
	if err := v.writeSeed(userData); err != nil {
		return fmt.Errorf("the cloud-init seed: %w", err)
	}
	script := v.diskFromImage() + fmt.Sprintf("Resize-VHD -Path %s -SizeBytes %dGB\n", quote(v.disk()), setUpDiskGB) +
		v.newSeedDisk() + v.newVM(settings) + fmt.Sprintf(`
$until = (Get-Date).AddMinutes(%[2]d)
while ((Get-VM -Name %[1]s).State -ne 'Off') {
  if ((Get-Date) -gt $until) { throw "the VM's set-up did not end in %[2]d minutes" }
  Start-Sleep -Seconds 5
}
$drive = (Mount-VHD -Path %[3]s -ReadOnly -Passthru | Get-Disk | Get-Partition | Where-Object DriveLetter | Select-Object -First 1).DriveLetter
$said = if ($drive) { Get-Content -Raw -ErrorAction SilentlyContinue -Path ($drive + ':\%[4]s') }
Dismount-VHD -Path %[3]s
if (-not $said) { throw 'the VM turned itself off and did not say how its set-up went' }
if ($said.Trim() -ne '%[5]s') { throw $said.Trim() }
# Its disk stays: the host VM is made of it.
Remove-VM -Name %[1]s -Force`, quote(v.Name), setUpMinutes, quote(v.seedDisk()), setUpSaid, setUpDone)
	if _, err := v.Run.Run(ctx, script); err != nil {
		return fmt.Errorf("setting up the host VM: %w", err)
	}
	if err := v.keepCopy(ctx); err != nil && v.Log != nil {
		v.Log.Printf("the host VM's set-up is not kept for the next one: %v", err)
	}
	return nil
}

// keepCopy copies the VM's disk, under its name only once it is whole, and removes the copies of other set-ups.
func (v *VM) keepCopy(ctx context.Context) error {
	v.shared.image.Lock()
	defer v.shared.image.Unlock()
	copied := v.copyPath()
	_, err := v.Run.Run(ctx, fmt.Sprintf(`Copy-Item -Force -Path %[1]s -Destination %[2]s
Move-Item -Force -Path %[2]s -Destination %[3]s
Get-ChildItem -Path %[4]s -Filter %[5]s | Where-Object { $_.FullName -ne %[3]s } | Remove-Item -Force`,
		quote(v.disk()), quote(copied+".part"), quote(copied), quote(v.ImageDir), quote(copyPrefix+"*")))
	return err
}
