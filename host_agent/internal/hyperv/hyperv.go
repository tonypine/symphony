// Package hyperv is a Windows machine's host VM, driven through Hyper-V's PowerShell cmdlets: the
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
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"time"
)

// The host VM's network: one fixed private /24 on the machine's own internal switch, NATed to the
// machine's network. The machine holds the gateway; the guest always has the same address.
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

// The steps of making the VM, as Create reports them to Stage.
const (
	// StagePrepare: the VM is about to be made (its host enrolled with Symphony); its maker sets it.
	StagePrepare = "preparing_vm"
	// StageImage: the cloud image downloads (its bytes so far and in all).
	StageImage = "downloading_image"
	// StageCreate: the image is on disk; the VM's disks and the VM itself are made and started.
	StageCreate = "creating_vm"
)

// State is what Hyper-V says of the VM: whether it exists, its state (Running, Off, ...), its
// heartbeat integration service (OkApplicationsUnknown, LostCommunication, ...) and whether the
// guest answers on its static address.
type State struct {
	Exists         bool   `json:"exists"`
	State          string `json:"state"`
	Heartbeat      string `json:"heartbeat"`
	GuestReachable bool   `json:"guest_reachable"`
	// The VM's cores, its startup memory and its disk's size, in GB: what it has now, which Symphony
	// compares with the settings it sent.
	CPUCores int `json:"cpu_cores"`
	MemoryGB int `json:"memory_gb"`
	DiskGB   int `json:"disk_gb"`
	// Owner is the enrolment the VM was made for, read from its notes: zero for a VM whose notes
	// name none (one made before owners were written, or by hand).
	Owner Owner `json:"-"`
}

// Owner is the enrolment a VM was made for: the machine's host (its agent's identity, new at every
// pairing) and the host VM's own host. Create writes it into the VM's notes, so an agent tells a VM
// made for its own enrolment from one left by an earlier one (another pairing, another Symphony).
type Owner struct {
	MachineID string
	HostID    string
}

// The keys of an Owner in the VM's notes.
const (
	machineKey = "symphony-machine"
	hostKey    = "symphony-host"
)

// notes is owner as the VM's notes hold it: one line of key=value pairs.
func (o Owner) notes() string {
	return machineKey + "=" + o.MachineID + " " + hostKey + "=" + o.HostID
}

// ParseOwner is the Owner the VM's notes name; a key the notes lack is empty.
func ParseOwner(notes string) Owner {
	var owner Owner
	for _, field := range strings.Fields(notes) {
		key, value, _ := strings.Cut(field, "=")
		switch key {
		case machineKey:
			owner.MachineID = value
		case hostKey:
			owner.HostID = value
		}
	}
	return owner
}

// Settings are the cores, memory and disk the VM has now.
func (s State) Settings() Settings {
	return Settings{CPUCores: s.CPUCores, MemoryGB: s.MemoryGB, DiskGB: s.DiskGB}
}

// Settings are what the machine gives the VM: its cores, its memory and its disk, in GB. Symphony
// keeps them; the VM is made and reconfigured with them.
type Settings struct {
	CPUCores int `json:"cpu_cores"`
	MemoryGB int `json:"memory_gb"`
	DiskGB   int `json:"disk_gb"`
}

// ErrDiskShrink refuses settings whose disk is smaller than the VM's: Resize-VHD would cut its file
// system short.
var ErrDiskShrink = errors.New("the disk can grow but not shrink")

// VM is the machine's host VM.
type VM struct {
	Name   string
	Switch string
	NAT    string
	// Dir holds the cloud image, the VM's disk and its cloud-init seed, which carries the host's
	// enrolment token and tailnet key: only SYSTEM and Administrators may read it (LockDown).
	Dir string
	// QemuImg converts the cloud image (qcow2) into a VHDX Hyper-V reads.
	QemuImg string
	Image   Image
	Run     Runner
	Fetch   Fetcher
	// Now names a seed's instance, so cloud-init runs again on a recreated disk.
	Now func() time.Time
	// Stage, when set, hears the step of making the VM Create is at (StageImage, StageCreate);
	// the image's bytes reach it from a Fetch made with DownloadReporting.
	Stage func(stage string, done, total int64)
}

// New is the host VM `symphony-host` under dir, on its own switch.
func New(dir string, run Runner) *VM {
	return &VM{
		Name:    "symphony-host",
		Switch:  "Symphony host",
		NAT:     "symphony-host-nat",
		Dir:     dir,
		QemuImg: `C:\Program Files\qemu\qemu-img.exe`,
		Image:   Ubuntu,
		Run:     run,
		Fetch:   Download,
		Now:     time.Now,
	}
}

// network is which of the VM's network pieces exist.
type network struct {
	Switch  bool `json:"switch"`
	Address bool `json:"address"`
	NAT     bool `json:"nat"`
}

// EnsureNetwork makes what is missing of the VM's switch, the machine's gateway address on it and
// the NAT of its subnet, and leaves what exists.
func (v *VM) EnsureNetwork(ctx context.Context) error {
	output, err := v.Run.Run(ctx, fmt.Sprintf(`$switch = [bool](Get-VMSwitch -Name %s -ErrorAction SilentlyContinue)
$address = [bool](Get-NetIPAddress -IPAddress %s -ErrorAction SilentlyContinue)
$nat = [bool](Get-NetNat -Name %s -ErrorAction SilentlyContinue)
@{switch = $switch; address = $address; nat = $nat} | ConvertTo-Json -Compress`,
		quote(v.Switch), quote(GatewayAddress), quote(v.NAT)))
	if err != nil {
		return fmt.Errorf("the host VM's network: %w", err)
	}
	var found network
	if err := json.Unmarshal([]byte(strings.TrimSpace(output)), &found); err != nil {
		return fmt.Errorf("the host VM's network: %q: %w", output, err)
	}
	var lines []string
	if !found.Switch {
		lines = append(lines, fmt.Sprintf("New-VMSwitch -Name %s -SwitchType Internal | Out-Null", quote(v.Switch)))
	}
	if !found.Address {
		lines = append(lines, fmt.Sprintf("New-NetIPAddress -IPAddress %s -PrefixLength %d -InterfaceAlias %s | Out-Null",
			quote(GatewayAddress), PrefixLength, quote("vEthernet ("+v.Switch+")")))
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
	script := fmt.Sprintf(`icacls %s /inheritance:r /grant:r '*S-1-5-18:(OI)(CI)F' '*S-1-5-32-544:(OI)(CI)F' | Out-Null
if ($LASTEXITCODE -ne 0) { throw "icacls could not lock down the host VM's folder" }`, quote(v.Dir))
	if _, err := v.Run.Run(ctx, script); err != nil {
		return fmt.Errorf("locking down the host VM's folder: %w", err)
	}
	return nil
}

// Inspect is the VM's state as Hyper-V sees it, its cores, memory and disk, the enrolment it was
// made for (its notes) and whether the guest answers a ping: one JSON document whether the VM
// exists or not.
func (v *VM) Inspect(ctx context.Context) (State, error) {
	output, err := v.Run.Run(ctx, fmt.Sprintf(`$vm = Get-VM -Name %s -ErrorAction SilentlyContinue
if ($vm) {
  $reachable = [bool](Test-Connection -ComputerName %s -Count 1 -Quiet -ErrorAction SilentlyContinue)
  $disk = Get-VHD -Path %s -ErrorAction SilentlyContinue
  $diskGB = if ($disk) { [int]($disk.Size / 1GB) } else { 0 }
  @{exists = $true; state = "$($vm.State)"; heartbeat = "$($vm.Heartbeat)"; guest_reachable = $reachable; cpu_cores = $vm.ProcessorCount; memory_gb = [int]($vm.MemoryStartup / 1GB); disk_gb = $diskGB; notes = "$($vm.Notes)"} | ConvertTo-Json -Compress
} else {
  '{"exists":false}'
}`,
		quote(v.Name), quote(GuestAddress), quote(filepath.Join(v.Dir, v.Name+".vhdx"))))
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
	return found.State, nil
}

// Create makes the VM with settings for owner: the cloud image (downloaded once, checked), converted
// into its disk, a cloud-init seed disk with userData and its static address, the VM on its switch,
// owner in its notes, started with Windows, then started. The seed's files are removed once the step ends, built or not; the
// seed disk stays until the host has enrolled (RemoveSeed).
func (v *VM) Create(ctx context.Context, userData string, settings Settings, owner Owner) error {
	if err := os.MkdirAll(v.seedDir(), 0o700); err != nil {
		return err
	}
	defer os.RemoveAll(v.seedDir())
	image := filepath.Join(v.Dir, "ubuntu-"+v.Image.SHA256[:12]+".img")
	if _, err := os.Stat(image); err != nil {
		v.stage(StageImage, 0, 0)
		if err := v.Fetch(ctx, v.Image, image); err != nil {
			return fmt.Errorf("the cloud image: %w", err)
		}
	}
	v.stage(StageCreate, 0, 0)
	if err := v.writeSeed(userData); err != nil {
		return fmt.Errorf("the cloud-init seed: %w", err)
	}
	disk := filepath.Join(v.Dir, v.Name+".vhdx")
	seed := v.seedDisk()
	script := fmt.Sprintf(`Remove-Item -Force -ErrorAction SilentlyContinue %[1]s, %[2]s
& %[3]s convert -O vhdx -o subformat=dynamic %[4]s %[1]s
if ($LASTEXITCODE -ne 0) { throw "qemu-img could not convert the cloud image" }
fsutil sparse setflag %[1]s 0 | Out-Null
if ($LASTEXITCODE -ne 0) { throw "fsutil could not make the disk sparse" }
Resize-VHD -Path %[1]s -SizeBytes %[5]dGB

New-VHD -Path %[2]s -SizeBytes 64MB -Dynamic | Out-Null
$number = (Mount-VHD -Path %[2]s -Passthru | Get-Disk).Number
Initialize-Disk -Number $number -PartitionStyle MBR
$partition = New-Partition -DiskNumber $number -UseMaximumSize -AssignDriveLetter
Format-Volume -Partition $partition -FileSystem FAT32 -NewFileSystemLabel 'CIDATA' -Confirm:$false | Out-Null
$drive = ($partition | Get-Partition).DriveLetter + ':\'
Copy-Item -Path (Join-Path %[6]s '*') -Destination $drive
Dismount-VHD -Path %[2]s

New-VM -Name %[7]s -Generation 2 -MemoryStartupBytes %[8]dGB -VHDPath %[1]s -SwitchName %[9]s | Out-Null
Set-VM -Name %[7]s -ProcessorCount %[10]d -StaticMemory -AutomaticCheckpointsEnabled $false -AutomaticStartAction Start -AutomaticStartDelay 0 -AutomaticStopAction ShutDown -Notes %[11]s
Set-VMFirmware -VMName %[7]s -SecureBootTemplate MicrosoftUEFICertificateAuthority
Add-VMHardDiskDrive -VMName %[7]s -Path %[2]s
Start-VM -Name %[7]s`,
		quote(disk), quote(seed), quote(v.QemuImg), quote(image), settings.DiskGB, quote(v.seedDir()),
		quote(v.Name), settings.MemoryGB, quote(v.Switch), settings.CPUCores, quote(owner.notes()))
	if _, err := v.Run.Run(ctx, script); err != nil {
		return fmt.Errorf("creating the host VM: %w", err)
	}
	return nil
}

func (v *VM) stage(name string, done, total int64) {
	if v.Stage != nil {
		v.Stage(name, done, total)
	}
}

// Restart turns the VM off and starts it again: a silent guest may not shut down by itself, and
// the VM holds nothing a hard stop loses.
func (v *VM) Restart(ctx context.Context) error {
	script := fmt.Sprintf(`Stop-VM -Name %[1]s -TurnOff -Force -ErrorAction SilentlyContinue
Start-VM -Name %[1]s`, quote(v.Name))
	if _, err := v.Run.Run(ctx, script); err != nil {
		return fmt.Errorf("restarting the host VM: %w", err)
	}
	return nil
}

// Recreate removes the VM and its disks and creates it again with userData and settings for owner:
// the runs' work is pushed or in sandboxes Symphony recorded as lost. It replaces a VM made for
// another enrolment as well.
func (v *VM) Recreate(ctx context.Context, userData string, settings Settings, owner Owner) error {
	script := fmt.Sprintf(`if (Get-VM -Name %[1]s -ErrorAction SilentlyContinue) {
  Stop-VM -Name %[1]s -TurnOff -Force -ErrorAction SilentlyContinue
  Remove-VM -Name %[1]s -Force
}
Remove-Item -Force -ErrorAction SilentlyContinue %[2]s, %[3]s`,
		quote(v.Name), quote(filepath.Join(v.Dir, v.Name+".vhdx")), quote(v.seedDisk()))
	if _, err := v.Run.Run(ctx, script); err != nil {
		return fmt.Errorf("removing the host VM: %w", err)
	}
	if err := v.EnsureNetwork(ctx); err != nil {
		return err
	}
	return v.Create(ctx, userData, settings, owner)
}

// Reconfigure gives the VM settings: it shuts the VM down, sets its cores and its memory, grows its
// disk when settings' is larger, and starts it again, whatever failed on the way. A disk smaller
// than the VM's is refused before anything is touched (ErrDiskShrink). The disk grows, but the
// guest's file system takes the new space only once cloud-init's growpart runs at the next boot.
func (v *VM) Reconfigure(ctx context.Context, settings Settings) error {
	disk := filepath.Join(v.Dir, v.Name+".vhdx")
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

func (v *VM) seedDir() string { return filepath.Join(v.Dir, "seed") }

func (v *VM) seedDisk() string { return filepath.Join(v.Dir, "seed.vhdx") }

// writeSeed writes cloud-init's NoCloud files: Symphony's user-data, a meta-data whose instance id
// is new each time, and the static address on the VM's switch.
func (v *VM) writeSeed(userData string) error {
	metaData := "instance-id: " + v.Name + "-" + strconv.FormatInt(v.Now().Unix(), 10) + "\nlocal-hostname: " + v.Name + "\n"
	files := map[string]string{
		"user-data":      userData,
		"meta-data":      metaData,
		"network-config": NetworkConfig(),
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
func NetworkConfig() string {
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
`, GuestAddress, PrefixLength, GatewayAddress)
}

// quote is a PowerShell single-quoted string: a quote inside is doubled.
func quote(text string) string { return "'" + strings.ReplaceAll(text, "'", "''") + "'" }
