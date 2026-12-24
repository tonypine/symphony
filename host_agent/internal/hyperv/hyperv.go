// Package hyperv is a Windows machine's host VMs, driven through Hyper-V's PowerShell cmdlets: the
// machine's agent creates it from Ubuntu's cloud image with Symphony's cloud-init, gives it its own
// internal switch with a fixed subnet and NAT (never the Default Switch, whose subnet changes at
// every boot) and a static guest address, starts it with Windows, and restarts, recreates or
// reconfigures it (its cores, memory and disk: Settings) when Symphony says so.
//
// Every cmdlet goes through a Runner, so tests read the scripts a fake runner was given; nothing
// here runs on a machine without Hyper-V. A script runs as one unit and stops at its first failure
// (PowerShell.Run).
package hyperv

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"log"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/tonypine/symphony/host_agent/internal/hostvm"
	"github.com/tonypine/symphony/host_agent/internal/machine"
)

// The machine's VM network: one fixed private /24 on its own internal switch, NATed to the machine's
// network. The machine holds the gateway; each guest always has the same address, the first VM's GuestAddress.
const (
	Subnet         = "192.168.231.0/24"
	GatewayAddress = "192.168.231.1"
	GuestAddress   = "192.168.231.10"
	PrefixLength   = 24
)

// Image is a pinned cloud image: where it is and its SHA-256.
type Image struct {
	URL    string
	SHA256 string
}

// Ubuntu is the pinned Ubuntu 24.04 cloud image the host VM is made from.
var Ubuntu = Image{
	URL:    "https://cloud-images.ubuntu.com/releases/noble/release-20261017/ubuntu-24.04-server-cloudimg-amd64.img",
	SHA256: "04e8f2461a16a44e78a370284471f29616cdd9baf1893df25807b71f985b6c94",
}

// Runner runs one PowerShell script and answers its output.
type Runner interface {
	Run(ctx context.Context, script string) (string, error)
}

// Fetcher downloads image to path, checked against its SHA-256.
type Fetcher func(ctx context.Context, image Image, path string) error

// The steps of making the VM, as Create reports them to Stage (hostvm's).
const (
	StagePrepare = hostvm.StagePrepare
	StageImage   = hostvm.StageImage
	StageCreate  = hostvm.StageCreate
)

// State is what Hyper-V says of the VM (hostvm.State): its heartbeat is the integration service's
// (OkApplicationsUnknown, LostCommunication, ...), its address GuestAddress, and its Owner read
// from its notes.
type State = hostvm.State

// Owner is the enrolment a VM was made for (hostvm.Owner), kept in the VM's notes.
type Owner = hostvm.Owner

// Settings are what the machine gives the VM (hostvm.Settings).
type Settings = hostvm.Settings

// ParseOwner is the Owner the VM's notes name.
var ParseOwner = hostvm.ParseOwner

// ErrDiskShrink refuses settings whose disk is smaller than the VM's: Resize-VHD would cut its file
// system short.
var ErrDiskShrink = hostvm.ErrDiskShrink

// VM is one host VM of the machine: the first one (New), or another (Fleet.Open).
type VM struct {
	Name string
	// Address is the guest's fixed address on the switch.
	Address string
	Switch  string
	NAT     string
	// Dir holds the cloud image, the VM's disk and its cloud-init seed, which carries the host's
	// enrolment token and tailnet key: only SYSTEM and Administrators may read it (LockDown).
	Dir string
	// ImageDir holds the cloud image, which the machine's VMs share.
	ImageDir string
	// QemuImg converts the cloud image (qcow2) into a VHDX Hyper-V reads.
	QemuImg string
	Image   Image
	Run     Runner
	Fetch   Fetcher
	// FreeDiskGB is the free disk of the machine's volume with the VMs, zero when it could not be read.
	FreeDiskGB func() float64
	// Now names a seed's instance, so cloud-init runs again on a recreated disk.
	Now func() time.Time
	// Stage, when set, hears the step of making the VM Create is at (StageImage, StageCreate);
	// the image's bytes reach it from a Fetch made with DownloadReporting.
	Stage func(stage string, done, total int64)
	// Log, when set, hears what was repaired.
	Log *log.Logger
	// shared is held by one of the machine's VMs at a time, around what they share.
	shared *sharedLocks
}

// sharedLocks guard what the machine's VMs share: their network (switch, gateway address, NAT) and the image.
type sharedLocks struct{ network, image sync.Mutex }

// New is the host VM `symphony-host` under dir, on its own switch.
func New(dir string, run Runner) *VM {
	return &VM{
		Name:     hostvm.FirstName,
		Address:  GuestAddress,
		Switch:   "Symphony host",
		NAT:      "symphony-host-nat",
		Dir:      dir,
		ImageDir: dir,
		QemuImg:  `C:\Program Files\qemu\qemu-img.exe`,
		Image:    Ubuntu,
		Run:      run,
		Fetch:    Download,
		FreeDiskGB: func() float64 {
			return (&machine.Sampler{Disk: filepath.VolumeName(dir) + `\`}).Read().DiskFreeGB
		},
		Now:    time.Now,
		shared: &sharedLocks{},
	}
}

// network is which of the VM's network pieces exist, and how many switches have the VM's switch's name
// (nil when the answer does not say).
type network struct {
	Switches *int `json:"switches"`
	Address  bool `json:"address"`
	NAT      bool `json:"nat"`
}

// networkQuery asks what exists, once Hyper-V's service runs (this agent starts with Windows, as it
// does). It lists and then picks by name: asked for one name, Hyper-V answers an error both when there
// is none and when it cannot answer yet. Taken for "there is none", that makes a second switch with
// the same name.
const networkQuery = `(Get-Service -Name vmms).WaitForStatus('Running', [TimeSpan]::FromMinutes(1))
$switches = @(Get-VMSwitch | Where-Object { $_.Name -eq %s }).Count
$address = [bool]@(Get-NetIPAddress | Where-Object { $_.IPAddress -eq %s }).Count
$nat = [bool]@(Get-NetNat | Where-Object { $_.Name -eq %s }).Count
@{switches = $switches; address = $address; nat = $nat} | ConvertTo-Json -Compress`

// removeDuplicateSwitches keeps, of the switches with the VM's switch's name, the one the gateway
// address is on, puts the VM, and any other that is on one of them, on it, removes the others and says which. An
// address on none of them is an error: no switch is removed on a guess. With no such address, any one is kept.
const removeDuplicateSwitches = `$switches = @(Get-VMSwitch | Where-Object { $_.Name -eq %[1]s })
$gateway = Get-NetIPAddress | Where-Object { $_.IPAddress -eq %[2]s } | Select-Object -First 1
$keep = $switches[0]
if ($gateway) {
  $adapter = Get-NetAdapter -IncludeHidden | Where-Object { $_.InterfaceIndex -eq $gateway.InterfaceIndex } | Select-Object -First 1
  $own = Get-VMNetworkAdapter -ManagementOS | Where-Object { $adapter -and ([guid]$_.DeviceId -eq [guid]$adapter.InterfaceGuid) } | Select-Object -First 1
  $keep = $switches | Where-Object { $own -and ($_.Id -eq $own.SwitchId) } | Select-Object -First 1
  if (-not $keep) { throw "the gateway address is on interface $($gateway.InterfaceIndex) ($($gateway.InterfaceAlias)), which is on none of the switches: $($switches.Id -join ', ')" }
}
Get-VM | Get-VMNetworkAdapter | Where-Object { $_.SwitchId -ne $keep.Id -and ($_.VMName -eq %[3]s -or $switches.Id -contains $_.SwitchId) } | Connect-VMNetworkAdapter -VMSwitch $keep
$removed = @($switches | Where-Object { $_.Id -ne $keep.Id })
$removed | ForEach-Object { Remove-VMSwitch -VMSwitch $_ -Force }
"kept $($keep.Id), removed $($removed.Id -join ', ')"`

// addAddress puts the gateway address on the VM's switch's own adapter, found by its ids: Windows
// may have given the adapter another name than the switch's.
const addAddress = `$switch = Get-VMSwitch | Where-Object { $_.Name -eq %[1]s } | Select-Object -First 1
$own = Get-VMNetworkAdapter -ManagementOS | Where-Object { $_.SwitchId -eq $switch.Id } | Select-Object -First 1
$adapter = Get-NetAdapter -IncludeHidden | Where-Object { $own -and ([guid]$_.InterfaceGuid -eq [guid]$own.DeviceId) } | Select-Object -First 1
if (-not $adapter) { throw "the switch $($switch.Id) has no network adapter on this machine" }
New-NetIPAddress -IPAddress %[2]s -PrefixLength %[3]d -InterfaceIndex $adapter.InterfaceIndex | Out-Null`

// EnsureNetwork makes what is missing of the VM's switch, the machine's gateway address on it and
// the NAT of its subnet, removes a second switch of the same name, and leaves what exists.
func (v *VM) EnsureNetwork(ctx context.Context) error {
	v.shared.network.Lock()
	defer v.shared.network.Unlock()
	found, err := v.network(ctx)
	if err != nil {
		return err
	}
	if count := *found.Switches; count > 1 {
		output, err := v.Run.Run(ctx, fmt.Sprintf(removeDuplicateSwitches, quote(v.Switch), quote(GatewayAddress), quote(v.Name)))
		if err != nil {
			return fmt.Errorf("the host VM's network has %d switches named %q: %w", count, v.Switch, err)
		}
		if v.Log != nil {
			v.Log.Printf("the host VM's network had %d switches named %q: %s", count, v.Switch, strings.TrimSpace(output))
		}
		// What is missing is judged on the network as the removal left it.
		if found, err = v.network(ctx); err != nil {
			return err
		}
	}
	var lines []string
	if *found.Switches == 0 {
		lines = append(lines, fmt.Sprintf("New-VMSwitch -Name %s -SwitchType Internal | Out-Null", quote(v.Switch)))
	}
	if !found.Address {
		lines = append(lines, fmt.Sprintf(addAddress, quote(v.Switch), quote(GatewayAddress), PrefixLength))
	}
	if !found.NAT {
		lines = append(lines, fmt.Sprintf("New-NetNat -Name %s -InternalIPInterfaceAddressPrefix %s | Out-Null", quote(v.NAT), quote(Subnet)))
	}
	if len(lines) == 0 {
		return nil
	}
	if _, err := v.Run.Run(ctx, strings.Join(lines, "\n")); err != nil {
		return fmt.Errorf("the host VM's network: %w", err)
	}
	return nil
}

func (v *VM) network(ctx context.Context) (network, error) {
	output, err := v.Run.Run(ctx, fmt.Sprintf(networkQuery, quote(v.Switch), quote(GatewayAddress), quote(v.NAT)))
	if err != nil {
		return network{}, fmt.Errorf("the host VM's network: %w", err)
	}
	var found network
	if err := json.Unmarshal([]byte(strings.TrimSpace(output)), &found); err != nil {
		return network{}, fmt.Errorf("the host VM's network: %q: %w", output, err)
	}
	if found.Switches == nil {
		return network{}, fmt.Errorf("the host VM's network: %q does not say how many switches there are", output)
	}
	return found, nil
}

// EnsureAutoStart has Hyper-V start the VM with Windows and shut it down with it.
func (v *VM) EnsureAutoStart(ctx context.Context) error {
	if _, err := v.Run.Run(ctx, fmt.Sprintf("Set-VM -Name %s -AutomaticStartAction Start -AutomaticStartDelay 0 -AutomaticStopAction ShutDown", quote(v.Name))); err != nil {
		return fmt.Errorf("the host VM's auto start: %w", err)
	}
	return nil
}

// LockDown makes Dir readable by SYSTEM and Administrators only, as the installer makes the agent's
// folder, whatever folder the agent was given: asserted at every start, before a seed is written.
func (v *VM) LockDown(ctx context.Context) error {
	if err := os.MkdirAll(v.Dir, 0o700); err != nil {
		return fmt.Errorf("the host VM's folder: %w", err)
	}
	return LockDownFolder(ctx, v.Run, v.Dir, "the host VM's folder")
}

// LockDownFolder makes dir (what names it) readable by SYSTEM and Administrators only, its
// inherited access removed. They are named by their SIDs, which hold on a Windows in any language
// (the group is "Administradores" on a Portuguese one); an icacls that fails is an error.
func LockDownFolder(ctx context.Context, run Runner, dir, what string) error {
	script := fmt.Sprintf(`icacls %s /inheritance:r /grant:r '*S-1-5-18:(OI)(CI)F' '*S-1-5-32-544:(OI)(CI)F' | Out-Null
if ($LASTEXITCODE -ne 0) { throw "icacls could not lock down %s" }`, quote(dir), what)
	if _, err := run.Run(ctx, script); err != nil {
		return fmt.Errorf("locking down %s: %w", what, err)
	}
	return nil
}

// Inspect is the VM's state as Hyper-V sees it, its cores, memory and disk, the enrolment it was
// made for (its notes) and whether the guest answers a ping: one JSON document whether the VM
// exists or not. The VM is picked from the list, so an error is never read as "no VM".
func (v *VM) Inspect(ctx context.Context) (State, error) {
	output, err := v.Run.Run(ctx, fmt.Sprintf(`$vm = Get-VM | Where-Object { $_.Name -eq %s } | Select-Object -First 1
if ($vm) {
  $reachable = [bool](Test-Connection -ComputerName %s -Count 1 -Quiet -ErrorAction SilentlyContinue)
  $disk = Get-VHD -Path %s -ErrorAction SilentlyContinue
  $diskGB = if ($disk) { [int]($disk.Size / 1GB) } else { 0 }
  @{exists = $true; state = "$($vm.State)"; heartbeat = "$($vm.Heartbeat)"; guest_reachable = $reachable; cpu_cores = $vm.ProcessorCount; memory_gb = [int]($vm.MemoryStartup / 1GB); disk_gb = $diskGB; notes = "$($vm.Notes)"} | ConvertTo-Json -Compress
} else {
  '{"exists":false}'
}`,
		quote(v.Name), quote(v.Address), quote(v.disk())))
	if err != nil {
		return State{}, fmt.Errorf("the host VM's state: %w", err)
	}
	var found struct {
		State
		Notes string `json:"notes"`
	}
	if err := json.Unmarshal([]byte(strings.TrimSpace(output)), &found); err != nil {
		return State{}, fmt.Errorf("the host VM's state: %q: %w", output, err)
	}
	found.State.Owner = ParseOwner(found.Notes)
	found.State.Unfinished = v.making().Unfinished()
	found.State.Stopped = v.stop().Noted()
	if found.State.Exists {
		found.State.Address = v.Address
	} else if _, err := os.Stat(v.disk()); !errors.Is(err, os.ErrNotExist) {
		found.State.LeftDisk = v.disk()
	}
	return found.State, nil
}

// Create makes the VM with settings for owner: its disk, the copy of a VM set up before or the cloud image, set up first
// (setUp), a cloud-init seed disk with provisioning's Identity and its static address, the VM on its switch, owner in
// its notes, started with Windows, then started. The seed's files are removed once the step ends, built or not; the
// seed disk stays until the host has enrolled (RemoveSeed).
//
// A disk already there is replaced only when the making of its VM never ended (hostvm.Making); any other is
// kept (hostvm.ErrKept).
func (v *VM) Create(ctx context.Context, provisioning hostvm.Provisioning, settings Settings, owner Owner) error {
	if _, err := os.Stat(v.disk()); !errors.Is(err, os.ErrNotExist) && !v.making().Unfinished() {
		return &hostvm.ErrKept{What: "a host VM's disk, " + v.disk() + ","}
	}
	if err := v.noteAddress(); err != nil {
		return err
	}
	if err := errors.Join(v.making().Begin(), v.stop().Forget()); err != nil {
		return err
	}
	if err := v.create(ctx, provisioning, settings, owner); err != nil {
		return err
	}
	return v.making().End()
}

func (v *VM) create(ctx context.Context, provisioning hostvm.Provisioning, settings Settings, owner Owner) error {
	if err := os.MkdirAll(v.seedDir(), 0o700); err != nil {
		return err
	}
	defer os.RemoveAll(v.seedDir())
	if err := v.FetchImage(ctx); err != nil {
		return err
	}
	disk := v.diskFromImage()
	switch {
	case v.holdsCopy():
		disk = v.diskFromCopy()
	case provisioning.SetUp != "":
		if err := v.setUp(ctx, provisioning.SetUp, settings); err != nil {
			return err
		}
		// The disk that was set up is the VM's.
		disk = ""
	}
	v.stage(StageCreate, 0, 0)
	if err := v.writeSeed(provisioning.Identity); err != nil {
		return fmt.Errorf("the cloud-init seed: %w", err)
	}
	script := strings.Join([]string{
		disk + fmt.Sprintf("Resize-VHD -Path %s -SizeBytes %dGB", quote(v.disk()), settings.DiskGB),
		v.newSeedDisk(),
		v.newVM(settings),
		"# Last: a VM that names its owner is whole.",
		fmt.Sprintf("Set-VM -Name %s -Notes %s", quote(v.Name), quote(owner.Notes())),
	}, "\n")
	if _, err := v.Run.Run(ctx, script); err != nil {
		return fmt.Errorf("creating the host VM: %w", err)
	}
	return nil
}

// diskFromImage makes the VM's disk of the cloud image.
func (v *VM) diskFromImage() string {
	return fmt.Sprintf(`Remove-Item -Force -ErrorAction SilentlyContinue %[1]s
& %[2]s convert -O vhdx -o subformat=dynamic %[3]s %[1]s
if ($LASTEXITCODE -ne 0) { throw "qemu-img could not convert the cloud image" }
fsutil sparse setflag %[1]s 0 | Out-Null
if ($LASTEXITCODE -ne 0) { throw "fsutil could not make the disk sparse" }
`, quote(v.disk()), quote(v.QemuImg), quote(v.imagePath()))
}

// newSeedDisk makes the seed disk cloud-init reads, of the seed's files.
func (v *VM) newSeedDisk() string {
	return fmt.Sprintf(`Remove-Item -Force -ErrorAction SilentlyContinue %[1]s
New-VHD -Path %[1]s -SizeBytes 64MB -Dynamic | Out-Null
$number = (Mount-VHD -Path %[1]s -Passthru | Get-Disk).Number
Initialize-Disk -Number $number -PartitionStyle MBR
$partition = New-Partition -DiskNumber $number -UseMaximumSize -AssignDriveLetter
Format-Volume -Partition $partition -FileSystem FAT32 -NewFileSystemLabel 'CIDATA' -Confirm:$false | Out-Null
$drive = ($partition | Get-Partition).DriveLetter + ':\'
Copy-Item -Path (Join-Path %[2]s '*') -Destination $drive
Dismount-VHD -Path %[1]s
`, quote(v.seedDisk()), quote(v.seedDir()))
}

// newVM makes the VM of its disk and its seed disk, and starts it.
func (v *VM) newVM(settings Settings) string {
	return fmt.Sprintf(`New-VM -Name %[1]s -Generation 2 -MemoryStartupBytes %[2]dGB -VHDPath %[3]s -SwitchName %[4]s | Out-Null
Set-VM -Name %[1]s -ProcessorCount %[5]d -StaticMemory -AutomaticCheckpointsEnabled $false -AutomaticStartAction Start -AutomaticStartDelay 0 -AutomaticStopAction ShutDown
Set-VMFirmware -VMName %[1]s -SecureBootTemplate MicrosoftUEFICertificateAuthority
Add-VMHardDiskDrive -VMName %[1]s -Path %[6]s
Start-VM -Name %[1]s`, quote(v.Name), settings.MemoryGB, quote(v.disk()), quote(v.Switch), settings.CPUCores, quote(v.seedDisk()))
}

// FetchImage has what a new VM is made from: the copy of one set up before, or the cloud image, downloaded once and
// checked against its SHA-256. It refuses on a machine with too little disk for it. The machine fetches it before it asks Symphony for the VM's enrolment, so the host's
// first boot is not timed while the image downloads.
func (v *VM) FetchImage(ctx context.Context) error {
	v.shared.image.Lock()
	defer v.shared.image.Unlock()
	if v.holdsCopy() {
		return hostvm.CheckRoom(v.FreeDiskGB(), copyNeedsGB)
	}
	if err := hostvm.CheckRoom(v.FreeDiskGB(), setUpNeedsGB); err != nil {
		return err
	}
	image := v.imagePath()
	if _, err := os.Stat(image); err == nil {
		return nil
	}
	if err := os.MkdirAll(v.ImageDir, 0o700); err != nil {
		return fmt.Errorf("the host VM's folder: %w", err)
	}
	v.stage(StageImage, 0, 0)
	if err := v.Fetch(ctx, v.Image, image); err != nil {
		return fmt.Errorf("the cloud image: %w", err)
	}
	return nil
}

func (v *VM) imagePath() string {
	return filepath.Join(v.ImageDir, "ubuntu-"+v.Image.SHA256[:12]+".img")
}

// GuestPlatform is the platform the VM runs: Ubuntu, Linux.
func (v *VM) GuestPlatform() string { return hostvm.PlatformLinux }

func (v *VM) stage(name string, done, total int64) {
	if v.Stage != nil {
		v.Stage(name, done, total)
	}
}

// shutdownSeconds is how long a guest has to shut down by itself before it is turned off: systemd gives each of
// its services 90 s, Docker with a database in it among them. Symphony counts it in the VM's boot
// window (HostVm's @boot_seconds).
const shutdownSeconds = 180

// shutDown has the guest shut down, when it still answers (its heartbeat, or a ping). One that does not answer, or
// does not end in time, is turned off: what runs on it recovers as from a power cut.
func (v *VM) shutDown() string {
	return fmt.Sprintf(`$vm = Get-VM -Name %[1]s
$answers = "$($vm.Heartbeat)" -like 'Ok*' -or (Test-Connection -ComputerName %[2]s -Count 1 -Quiet -ErrorAction SilentlyContinue)
if ($vm.State -eq 'Running' -and $answers) { Stop-VM -Name %[1]s -Force -AsJob | Wait-Job -Timeout %[3]d | Out-Null }
if ((Get-VM -Name %[1]s).State -ne 'Off') {
  try { Stop-VM -Name %[1]s -TurnOff -Force -ErrorAction Stop }
  catch { if ((Get-VM -Name %[1]s).State -ne 'Off') { throw "the VM did not shut down and could not be turned off: $_" } }
}`, quote(v.Name), quote(v.Address), shutdownSeconds)
}

// Restart shuts the VM down (shutDown) and starts it again.
func (v *VM) Restart(ctx context.Context) error {
	if _, err := v.Run.Run(ctx, v.shutDown()+"\nStart-VM -Name "+quote(v.Name)); err != nil {
		return fmt.Errorf("restarting the host VM: %w", err)
	}
	return nil
}

// Stop shuts the VM down (shutDown) and has it stay so when Windows starts. One that could not be stopped starts
// with Windows again.
func (v *VM) Stop(ctx context.Context) error {
	script := fmt.Sprintf("Set-VM -Name %s -AutomaticStartAction Nothing\n%s", quote(v.Name), v.shutDown())
	if _, err := v.Run.Run(ctx, script); err != nil {
		return errors.Join(fmt.Errorf("stopping the host VM: %w", err), v.EnsureAutoStart(context.WithoutCancel(ctx)))
	}
	return v.stop().Note()
}

// Start starts a VM that was stopped, and has Windows start it again.
func (v *VM) Start(ctx context.Context) error {
	if err := v.EnsureAutoStart(ctx); err != nil {
		return err
	}
	if _, err := v.Run.Run(ctx, fmt.Sprintf("if ((Get-VM -Name %[1]s).State -ne 'Running') { Start-VM -Name %[1]s }", quote(v.Name))); err != nil {
		return fmt.Errorf("starting the host VM: %w", err)
	}
	return v.stop().Forget()
}

// SetOwner writes owner in the notes of the VM: one an earlier pairing made, which Symphony says is this
// one's. It is whole then.
func (v *VM) SetOwner(ctx context.Context, owner Owner) error {
	script := fmt.Sprintf("Get-VM | Where-Object { $_.Name -eq %s } | Set-VM -Notes %s", quote(v.Name), quote(owner.Notes()))
	if _, err := v.Run.Run(ctx, script); err != nil {
		return fmt.Errorf("the host VM's notes: %w", err)
	}
	return v.Finished()
}

// Hardware is which machine this is: its board's UUID and its Windows' own id, so neither a board that has no
// UUID of its own nor a copied Windows reads as another machine.
func (v *VM) Hardware(ctx context.Context) (string, error) {
	output, err := v.Run.Run(ctx, `"$((Get-CimInstance Win32_ComputerSystemProduct).UUID) $((Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Cryptography').MachineGuid)"`)
	if err != nil {
		return "", fmt.Errorf("the machine's hardware: %w", err)
	}
	ids := strings.Fields(output)
	if len(ids) != 2 {
		return "", fmt.Errorf("the machine's hardware: %q", output)
	}
	return hostvm.HardwareID(ids...), nil
}

// Finished says the VM is whole, whatever a making that was cut short left noted.
func (v *VM) Finished() error { return v.making().End() }

// Recreate removes the VM and its disks, whatever they hold, and creates it again with provisioning and
// settings for owner. Its caller has Symphony's yes (agent.recreate), asked right before.
func (v *VM) Recreate(ctx context.Context, provisioning hostvm.Provisioning, settings Settings, owner Owner) error {
	if err := v.making().Begin(); err != nil {
		return err
	}
	if _, err := v.Run.Run(ctx, v.removal()); err != nil {
		return fmt.Errorf("removing the host VM: %w", err)
	}
	return v.Create(ctx, provisioning, settings, owner)
}

// removal turns the VM off and removes it, its disk and its seed disk.
func (v *VM) removal() string {
	return fmt.Sprintf(`Get-VM | Where-Object { $_.Name -eq %[1]s } | ForEach-Object {
  Stop-VM -VM $_ -TurnOff -Force -ErrorAction SilentlyContinue
  Remove-VM -VM $_ -Force
}
Remove-Item -Force -ErrorAction SilentlyContinue %[2]s, %[3]s`,
		quote(v.Name), quote(v.disk()), quote(v.seedDisk()))
}

// Delete removes the VM, its disks and its files here, its address with them. The image, the set-up's copy and the
// machine's network stay, for its other VMs.
func (v *VM) Delete(ctx context.Context) error {
	script := v.removal() + fmt.Sprintf(`
if (Test-Path -Path %[1]s) { throw ("the VM's disk could not be deleted: " + %[1]s) }`, quote(v.disk()))
	if _, err := v.Run.Run(ctx, script); err != nil {
		return fmt.Errorf("deleting the host VM: %w", err)
	}
	if err := errors.Join(os.RemoveAll(v.seedDir()), hostvm.RemoveFiles(v.Dir, v.Name)); err != nil {
		return fmt.Errorf("deleting the host VM: %w", err)
	}
	return nil
}

// Reconfigure gives the VM settings: it shuts the VM down, sets its cores and its memory, grows its
// disk when settings' is larger, and starts it again, whatever failed on the way. A disk smaller
// than the VM's is refused before anything is touched (ErrDiskShrink). The disk grows, but the
// guest's file system takes the new space only once cloud-init's growpart runs at the next boot.
func (v *VM) Reconfigure(ctx context.Context, settings Settings) error {
	disk := v.disk()
	output, err := v.Run.Run(ctx, fmt.Sprintf("(Get-VHD -Path %s).Size", quote(disk)))
	if err != nil {
		return fmt.Errorf("the host VM's disk: %w", err)
	}
	size, err := strconv.ParseInt(strings.TrimSpace(output), 10, 64)
	if err != nil {
		return fmt.Errorf("the host VM's disk: %q: %w", output, err)
	}
	wanted := int64(settings.DiskGB) << 30
	if wanted < size {
		return fmt.Errorf("reconfiguring the host VM: %w (%d GB now)", ErrDiskShrink, size>>30)
	}
	resize := ""
	if wanted > size {
		resize = fmt.Sprintf("\n  Resize-VHD -Path %s -SizeBytes %dGB", quote(disk), settings.DiskGB)
	}
	script := fmt.Sprintf(`Stop-VM -Name %[1]s -Force
try {
  Set-VM -Name %[1]s -ProcessorCount %[2]d
  Set-VMMemory -VMName %[1]s -StartupBytes %[3]dGB%[4]s
} finally {
  Start-VM -Name %[1]s
}`, quote(v.Name), settings.CPUCores, settings.MemoryGB, resize)
	if _, err := v.Run.Run(ctx, script); err != nil {
		return fmt.Errorf("reconfiguring the host VM: %w", err)
	}
	return nil
}

// RemoveSeed detaches the cloud-init seed disk from the VM and deletes it, once the VM's host has
// enrolled: it holds the enrolment token and tailnet key. Nothing to do when there is none.
func (v *VM) RemoveSeed(ctx context.Context) error {
	if _, err := os.Stat(v.seedDisk()); errors.Is(err, os.ErrNotExist) {
		return nil
	}
	script := fmt.Sprintf(`Get-VMHardDiskDrive -VMName %[1]s | Where-Object { $_.Path -eq %[2]s } | Remove-VMHardDiskDrive
Remove-Item -Force %[2]s`, quote(v.Name), quote(v.seedDisk()))
	if _, err := v.Run.Run(ctx, script); err != nil {
		return fmt.Errorf("removing the host VM's seed: %w", err)
	}
	return nil
}

func (v *VM) disk() string { return filepath.Join(v.Dir, v.Name+".vhdx") }

func (v *VM) making() hostvm.Making { return hostvm.MakingIn(v.Dir, v.Name) }

func (v *VM) stop() hostvm.Stop { return hostvm.StopIn(v.Dir, v.Name) }

func (v *VM) seedDir() string { return filepath.Join(v.Dir, "seed") }

func (v *VM) seedDisk() string { return filepath.Join(v.Dir, "seed.vhdx") }

// writeSeed writes cloud-init's NoCloud files: Symphony's user-data, a meta-data whose instance id
// is new each time, and the static address on the VM's switch.
func (v *VM) writeSeed(userData string) error {
	metaData := "instance-id: " + v.Name + "-" + strconv.FormatInt(v.Now().Unix(), 10) + "\nlocal-hostname: " + v.Name + "\n"
	files := map[string]string{
		"user-data":      userData,
		"meta-data":      metaData,
		"network-config": NetworkConfig(v.Address),
	}
	for name, content := range files {
		if err := os.WriteFile(filepath.Join(v.seedDir(), name), []byte(content), 0o600); err != nil {
			return err
		}
	}
	return nil
}

// NetworkConfig is cloud-init's network config (version 2): the guest's static address on the VM's
// switch, the machine as its gateway.
func NetworkConfig(address string) string {
	return fmt.Sprintf(`version: 2
ethernets:
  primary:
    match:
      driver: hv_netvsc
    set-name: eth0
    addresses: [%s/%d]
    routes:
      - to: default
        via: %s
    nameservers:
      addresses: [1.1.1.1, 8.8.8.8]
`, address, PrefixLength, GatewayAddress)
}

// quote is a PowerShell single-quoted string: a quote inside is doubled.
func quote(text string) string { return "'" + strings.ReplaceAll(text, "'", "''") + "'" }
