// Package hostvm is what a machine's host VM is, whichever hypervisor holds it: its state, the
// settings a machine gives it and the enrolment it was made for. A Windows machine's VM is made by
// package hyperv, a Mac's by package tart; the machine's agent (agent.RunMachine) drives either
// through the same methods and decides nothing differently for one or the other.
package hostvm

import (
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"strings"
)

// The platforms a host VM runs, as the machine asks Symphony for the VM's enrolment: the user data
// Symphony answers differs (cloud-init for Linux, a provisioning script for macOS).
const (
	PlatformLinux = "linux"
	PlatformMacOS = "macos"
)

// The steps of making the VM, as a driver's Create reports them to its Stage.
const (
	// StagePrepare: the VM is about to be made (its host enrolled with Symphony); its maker sets it.
	StagePrepare = "preparing_vm"
	// StageImage: the VM's image downloads (its bytes so far and in all, when known).
	StageImage = "downloading_image"
	// StageCreate: the image is on disk; the VM itself is made and started.
	StageCreate = "creating_vm"
	// StageSetUp: what every VM of the platform has is being installed in it.
	StageSetUp = "setting_up_vm"
)

// State is what the hypervisor says of the VM: whether it exists, its state (Running, Off,
// running, stopped, ...), its heartbeat (Hyper-V's integration service; empty where there is none),
// whether the guest answers on its address, and that address.
type State struct {
	Exists         bool   `json:"exists"`
	State          string `json:"state"`
	Heartbeat      string `json:"heartbeat"`
	GuestReachable bool   `json:"guest_reachable"`
	// Address is the guest's address: fixed on a Windows machine's switch, the one the Mac's NAT
	// gave it on a Mac; empty when it is not known.
	Address string `json:"address"`
	// The VM's cores, its memory and its disk's size, in GB: what it has now, which Symphony
	// compares with the settings it sent.
	CPUCores int `json:"cpu_cores"`
	MemoryGB int `json:"memory_gb"`
	DiskGB   int `json:"disk_gb"`
	// ImageDiskGB is the least disk a VM made now has, in GB: the image's on a Mac (tart clones it
	// and only grows a disk); 0 where the driver sets no floor (Hyper-V resizes its copy).
	ImageDiskGB int `json:"image_disk_gb"`
	// Unfinished: the VM, or the disk of one, was begun by this agent and never became whole (Making).
	Unfinished bool `json:"-"`
	// LeftDisk is the path of a disk that is there with no VM that has it; empty for none.
	LeftDisk string `json:"-"`
	// Stopped: a person stopped the VM, and it stays so until they start it (Stop).
	Stopped bool `json:"-"`
	// Owner is the enrolment the VM was made for: zero for a VM that names none (one made before
	// owners were written, or by hand).
	Owner Owner `json:"-"`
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

// ErrDiskShrink refuses settings whose disk is smaller than the VM's: shrinking it would cut its
// file system short.
var ErrDiskShrink = errors.New("the disk can grow but not shrink")

// ErrKept refuses to make a VM where there is one, or the disk of one, that was not left unfinished: it may
// hold data.
type ErrKept struct{ What string }

func (e *ErrKept) Error() string {
	return e.What + " is there and may hold an environment's data, so it is kept: move or delete it by hand to have a new host VM"
}

// HardwareID is the hardware ids name as one text that gives none of them away.
func HardwareID(ids ...string) string {
	sum := sha256.Sum256([]byte(strings.Join(ids, " ")))
	return hex.EncodeToString(sum[:])
}

// Owner is the enrolment a VM was made for: the machine's host (its agent's identity, new at every
// pairing) and the host VM's own host. The driver keeps it with the VM (Hyper-V in its notes, tart
// in a file beside it), so an agent tells a VM made for its own enrolment from one left by an
// earlier one (another pairing, another Symphony).
type Owner struct {
	MachineID string
	HostID    string
}

// The keys of an Owner in its one-line form.
const (
	machineKey = "symphony-machine"
	hostKey    = "symphony-host"
)

// Notes is the owner as one line of key=value pairs, which ParseOwner reads back.
func (o Owner) Notes() string {
	return machineKey + "=" + o.MachineID + " " + hostKey + "=" + o.HostID
}

// ParseOwner is the Owner notes name; a key the notes lack is empty.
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
