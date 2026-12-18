package hyperv

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"github.com/tonypine/symphony/host_agent/internal/hostvm"
	"log"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"runtime"
	"strconv"
	"strings"
	"testing"
	"time"
)

// fakeRunner records every script and answers the first answer whose key the script contains.
type fakeRunner struct {
	scripts []string
	answers map[string]string
	fail    string
}

func (f *fakeRunner) Run(_ context.Context, script string) (string, error) {
	f.scripts = append(f.scripts, script)
	if f.fail != "" && strings.Contains(script, f.fail) {
		return "", errors.New("refused")
	}
	for key, answer := range f.answers {
		if strings.Contains(script, key) {
			return answer, nil
		}
	}
	return "", nil
}

// seedRunner is a runner that reads the seed's files when the creation script runs, as the script
// copies them.
type seedRunner struct {
	fakeRunner
	dir   string
	files map[string]string
}

func (r *seedRunner) Run(ctx context.Context, script string) (string, error) {
	if strings.Contains(script, "New-VM") {
		r.files = map[string]string{}
		for _, name := range []string{"user-data", "meta-data", "network-config"} {
			data, err := os.ReadFile(filepath.Join(r.dir, "seed", name))
			if err != nil {
				return "", err
			}
			r.files[name] = string(data)
		}
	}
	return r.fakeRunner.Run(ctx, script)
}

func (f *fakeRunner) all() string { return strings.Join(f.scripts, "\n---\n") }

// settings are what the machine gives the VM in these tests, and owner the enrolment it is made for.
var (
	settings = Settings{CPUCores: 6, MemoryGB: 16, DiskGB: 100}
	owner    = Owner{MachineID: "hst_machine", HostID: "hst_vm"}
)

func testVM(t *testing.T, run Runner) (*VM, *int) {
	t.Helper()
	vm := New(t.TempDir(), run)
	vm.Now = func() time.Time { return time.Unix(1_800_000_000, 0) }
	vm.FreeDiskGB = func() float64 { return 500 }
	fetched := 0
	vm.Fetch = func(_ context.Context, image Image, path string) error {
		fetched++
		return os.WriteFile(path, []byte("qcow2"), 0o600)
	}
	return vm, &fetched
}

func TestEnsureNetworkMakesWhatIsMissing(t *testing.T) {
	run := &fakeRunner{answers: map[string]string{"Get-VMSwitch": `{"switches":0,"address":false,"nat":false}`}}
	vm, _ := testVM(t, run)
	if err := vm.EnsureNetwork(context.Background()); err != nil {
		t.Fatal(err)
	}
	if len(run.scripts) != 2 {
		t.Fatalf("scripts = %d", len(run.scripts))
	}
	create := run.scripts[1]
	for _, want := range []string{
		"New-VMSwitch -Name 'Symphony host' -SwitchType Internal",
		"New-NetIPAddress -IPAddress '192.168.231.1' -PrefixLength 24 -InterfaceIndex $adapter.InterfaceIndex",
		"New-NetNat -Name 'symphony-host-nat' -InternalIPInterfaceAddressPrefix '192.168.231.0/24'",
	} {
		if !strings.Contains(create, want) {
			t.Fatalf("missing %q in\n%s", want, create)
		}
	}
	if strings.Contains(run.all(), "Default Switch") {
		t.Fatal("the Default Switch is never used")
	}
}

func TestEnsureNetworkIsIdempotent(t *testing.T) {
	run := &fakeRunner{answers: map[string]string{"Get-VMSwitch": `{"switches":1,"address":true,"nat":true}`}}
	vm, _ := testVM(t, run)
	if err := vm.EnsureNetwork(context.Background()); err != nil {
		t.Fatal(err)
	}
	if len(run.scripts) != 1 || strings.Contains(run.all(), "New-") {
		t.Fatalf("an existing network is left as it is:\n%s", run.all())
	}

	run = &fakeRunner{answers: map[string]string{"Get-VMSwitch": `{"switches":1,"address":true,"nat":false}`}}
	vm, _ = testVM(t, run)
	if err := vm.EnsureNetwork(context.Background()); err != nil {
		t.Fatal(err)
	}
	if strings.Contains(run.all(), "New-VMSwitch") || !strings.Contains(run.all(), "New-NetNat") {
		t.Fatalf("only the NAT is made:\n%s", run.all())
	}
}

// duplicateSwitches is a machine with two switches of the VM's switch's name until one is removed.
type duplicateSwitches struct {
	fakeRunner
	after   string
	removed bool
}

func (d *duplicateSwitches) Run(_ context.Context, script string) (string, error) {
	d.scripts = append(d.scripts, script)
	switch {
	case strings.Contains(script, "Remove-VMSwitch"):
		d.removed = true
		return "kept a, removed b\r\n", nil
	case strings.Contains(script, "ConvertTo-Json") && d.removed:
		return d.after, nil
	case strings.Contains(script, "ConvertTo-Json"):
		return `{"switches":2,"address":true,"nat":true}`, nil
	}
	return "", nil
}

// A second switch with the VM's switch's name, which New-VM refuses, goes; the one with the gateway stays.
func TestEnsureNetworkRemovesADuplicateSwitch(t *testing.T) {
	run := &duplicateSwitches{after: `{"switches":1,"address":true,"nat":true}`}
	vm, _ := testVM(t, run)
	var logged strings.Builder
	vm.Log = log.New(&logged, "", 0)
	if err := vm.EnsureNetwork(context.Background()); err != nil {
		t.Fatal(err)
	}
	if len(run.scripts) != 3 || !strings.Contains(run.scripts[1], "$_.IPAddress -eq '192.168.231.1'") ||
		!strings.Contains(run.scripts[1], "which is on none of the switches") || strings.Contains(run.all(), "New-") {
		t.Fatalf("scripts:\n%s", run.all())
	}
	if !strings.Contains(logged.String(), `had 2 switches named "Symphony host": kept a, removed b`) {
		t.Fatalf("logged %q", logged.String())
	}

	// What is missing is judged after the removal: an address that went with it is made again.
	run = &duplicateSwitches{after: `{"switches":1,"address":false,"nat":true}`}
	vm, _ = testVM(t, run)
	if err := vm.EnsureNetwork(context.Background()); err != nil {
		t.Fatal(err)
	}
	if len(run.scripts) != 4 || !strings.Contains(run.scripts[3], "New-NetIPAddress") || strings.Contains(run.all(), "New-VMSwitch") {
		t.Fatalf("scripts:\n%s", run.all())
	}

	vm, _ = testVM(t, &fakeRunner{answers: map[string]string{"ConvertTo-Json": `{"switches":2,"address":true,"nat":true}`}, fail: "Remove-VMSwitch"})
	if err := vm.EnsureNetwork(context.Background()); err == nil || !strings.Contains(err.Error(), `2 switches named "Symphony host"`) {
		t.Fatalf("a duplicate that stays is an error: %v", err)
	}
}

// What cannot be asked is an error, never taken for a piece that is not there.
func TestTheNetworkQueryHidesNoError(t *testing.T) {
	run := &fakeRunner{answers: map[string]string{"Get-VMSwitch": `{"switches":1,"address":true,"nat":true}`}}
	vm, _ := testVM(t, run)
	if err := vm.EnsureNetwork(context.Background()); err != nil {
		t.Fatal(err)
	}
	if strings.Contains(run.all(), "SilentlyContinue") {
		t.Fatalf("script = %s", run.all())
	}
}

func TestEnsureNetworkReportsWhatFails(t *testing.T) {
	vm, _ := testVM(t, &fakeRunner{fail: "Get-VMSwitch"})
	if err := vm.EnsureNetwork(context.Background()); err == nil {
		t.Fatal("a failed query is an error")
	}
	vm, _ = testVM(t, &fakeRunner{answers: map[string]string{"Get-VMSwitch": "not json"}})
	if err := vm.EnsureNetwork(context.Background()); err == nil {
		t.Fatal("an unreadable answer is an error")
	}
	run := &fakeRunner{answers: map[string]string{"Get-VMSwitch": `{"address":true,"nat":true}`}}
	vm, _ = testVM(t, run)
	if err := vm.EnsureNetwork(context.Background()); err == nil || strings.Contains(run.all(), "New-") {
		t.Fatalf("an answer without the switches makes none: %v\n%s", err, run.all())
	}
	vm, _ = testVM(t, &fakeRunner{answers: map[string]string{"Get-VMSwitch": `{"switches":0}`}, fail: "New-VMSwitch"})
	if err := vm.EnsureNetwork(context.Background()); err == nil {
		t.Fatal("a refused create is an error")
	}
}

func TestEnsureAutoStart(t *testing.T) {
	run := &fakeRunner{}
	vm, _ := testVM(t, run)
	if err := vm.EnsureAutoStart(context.Background()); err != nil {
		t.Fatal(err)
	}
	if run.scripts[0] != "Set-VM -Name 'symphony-host' -AutomaticStartAction Start -AutomaticStartDelay 0 -AutomaticStopAction ShutDown" {
		t.Fatalf("script = %s", run.scripts[0])
	}
	vm, _ = testVM(t, &fakeRunner{fail: "Set-VM"})
	if err := vm.EnsureAutoStart(context.Background()); err == nil {
		t.Fatal("a refused Set-VM is an error")
	}
}

func TestInspect(t *testing.T) {
	answer := `{"exists":true,"state":"Running","heartbeat":"OkApplicationsUnknown","guest_reachable":true,"cpu_cores":4,"memory_gb":8,"disk_gb":100,"notes":"symphony-machine=hst_machine symphony-host=hst_vm"}`
	run := &fakeRunner{answers: map[string]string{"Get-VM": answer + "\r\n"}}
	vm, _ := testVM(t, run)
	state, err := vm.Inspect(context.Background())
	if err != nil {
		t.Fatal(err)
	}
	if state != (State{Exists: true, State: "Running", Heartbeat: "OkApplicationsUnknown", GuestReachable: true, Address: GuestAddress, CPUCores: 4, MemoryGB: 8, DiskGB: 100, Owner: owner}) {
		t.Fatalf("state = %+v", state)
	}
	if state.Settings() != (Settings{CPUCores: 4, MemoryGB: 8, DiskGB: 100}) {
		t.Fatalf("settings = %+v", state.Settings())
	}
	if !strings.Contains(run.scripts[0], "Test-Connection -ComputerName '192.168.231.10'") ||
		!strings.Contains(run.scripts[0], "cpu_cores = $vm.ProcessorCount") ||
		!strings.Contains(run.scripts[0], "memory_gb = [int]($vm.MemoryStartup / 1GB)") ||
		!strings.Contains(run.scripts[0], `notes = "$($vm.Notes)"`) ||
		!strings.Contains(run.scripts[0], "Get-VHD -Path '"+filepath.Join(vm.Dir, vm.Name+".vhdx")+"'") {
		t.Fatalf("script = %s", run.scripts[0])
	}

	// A missing VM is one JSON document: the script branches, it never returns early (a `return`
	// would end only its own line if the script were read line by line).
	if strings.Contains(run.scripts[0], "return") || !strings.Contains(run.scripts[0], "} else {\n  '{\"exists\":false}'\n}") {
		t.Fatalf("script = %s", run.scripts[0])
	}
	vm, _ = testVM(t, &fakeRunner{answers: map[string]string{"Get-VM": "{\"exists\":false}\r\n"}})
	if state, err := vm.Inspect(context.Background()); err != nil || state != (State{}) {
		t.Fatalf("state = %+v, %v", state, err)
	}
	vm, _ = testVM(t, &fakeRunner{fail: "Get-VM"})
	if _, err := vm.Inspect(context.Background()); err == nil {
		t.Fatal("a refused Get-VM is an error")
	}
	vm, _ = testVM(t, &fakeRunner{answers: map[string]string{"Get-VM": "WARNING"}})
	if _, err := vm.Inspect(context.Background()); err == nil {
		t.Fatal("an unreadable answer is an error")
	}
}

// A VM's notes name the enrolment it was made for; notes that name none (a VM made by hand, or
// before owners were written) are no one's.
func TestTheVMsNotesNameItsOwner(t *testing.T) {
	for notes, want := range map[string]Owner{
		owner.Notes():              owner,
		"":                         {},
		"made by hand for a test":  {},
		"symphony-machine=hst_old": {MachineID: "hst_old"},
		"symphony-host=hst_vm\r\nsymphony-machine=hst_machine": owner,
	} {
		if got := ParseOwner(notes); got != want {
			t.Fatalf("ParseOwner(%q) = %+v, want %+v", notes, got, want)
		}
	}
	// A VM without notes is no one's.
	vm, _ := testVM(t, &fakeRunner{answers: map[string]string{"Get-VM": `{"exists":true,"state":"Running","notes":""}`}})
	if state, err := vm.Inspect(context.Background()); err != nil || state.Owner != (Owner{}) {
		t.Fatalf("state = %+v, %v", state, err)
	}
}

func TestCreate(t *testing.T) {
	run := &seedRunner{}
	vm, fetched := testVM(t, run)
	run.dir = vm.Dir
	if err := vm.Create(context.Background(), hostvm.Provisioning{Identity: "#cloud-config\n"}, settings, owner); err != nil {
		t.Fatal(err)
	}
	if err := vm.Create(context.Background(), hostvm.Provisioning{Identity: "#cloud-config\n"}, settings, owner); err != nil {
		t.Fatal(err)
	}
	if *fetched != 1 {
		t.Fatalf("the image is downloaded once, then kept: %d", *fetched)
	}
	script := run.scripts[0]
	for _, want := range []string{
		"& 'C:\\Program Files\\qemu\\qemu-img.exe' convert -O vhdx -o subformat=dynamic",
		"fsutil sparse setflag",
		"if ($LASTEXITCODE -ne 0) { throw \"fsutil could not make the disk sparse\" }",
		"Resize-VHD -Path",
		"-SizeBytes 100GB",
		"-NewFileSystemLabel 'CIDATA'",
		"New-VM -Name 'symphony-host' -Generation 2 -MemoryStartupBytes 16GB",
		"-SwitchName 'Symphony host'",
		"-ProcessorCount 6 -StaticMemory -AutomaticCheckpointsEnabled $false -AutomaticStartAction Start",
		"-AutomaticStopAction ShutDown",
		"-SecureBootTemplate MicrosoftUEFICertificateAuthority",
		// Named last: a VM that names its owner is whole.
		"Start-VM -Name 'symphony-host'\n# Last: a VM that names its owner is whole.\nSet-VM -Name 'symphony-host' -Notes 'symphony-machine=hst_machine symphony-host=hst_vm'",
	} {
		if !strings.Contains(script, want) {
			t.Fatalf("missing %q in\n%s", want, script)
		}
	}
	if strings.Count(script, "-Notes") != 1 {
		t.Fatalf("named before it started:\n%s", script)
	}
	read := func(name string) string { return run.files[name] }
	if read("user-data") != "#cloud-config\n" {
		t.Fatal("the user-data is Symphony's")
	}
	if read("meta-data") != "instance-id: symphony-host-1800000000\nlocal-hostname: symphony-host\n" {
		t.Fatalf("meta-data = %q", read("meta-data"))
	}
	if !strings.Contains(read("network-config"), "addresses: [192.168.231.10/24]") || !strings.Contains(read("network-config"), "via: 192.168.231.1") {
		t.Fatalf("network-config = %s", read("network-config"))
	}
	// The seed's files hold the host's enrolment token: gone once the seed disk is built.
	if _, err := os.Stat(filepath.Join(vm.Dir, "seed")); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("the seed's files are kept: %v", err)
	}
}

// A step is one script: a failure in it fails the step, and the step runs nothing after it.
func TestAFailedScriptAbortsItsStep(t *testing.T) {
	run := &fakeRunner{fail: "New-VM"}
	vm, _ := testVM(t, run)
	if err := vm.Create(context.Background(), hostvm.Provisioning{Identity: "#cloud-config\n"}, settings, owner); err == nil || !strings.Contains(err.Error(), "creating the host VM") {
		t.Fatalf("err = %v", err)
	}
	if len(run.scripts) != 1 {
		t.Fatalf("scripts:\n%s", run.all())
	}
	if _, err := os.Stat(filepath.Join(vm.Dir, "seed")); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("a failed creation keeps the seed's files: %v", err)
	}

	run = &fakeRunner{fail: "Remove-VM"}
	vm, _ = testVM(t, run)
	if err := vm.Recreate(context.Background(), hostvm.Provisioning{Identity: "x"}, settings, owner); err == nil || len(run.scripts) != 1 {
		t.Fatalf("err = %v, scripts:\n%s", err, run.all())
	}
}

func TestLockDownLeavesTheFolderToSystemAndAdministrators(t *testing.T) {
	run := &fakeRunner{}
	vm, _ := testVM(t, run)
	vm.Dir = filepath.Join(vm.Dir, "vm")
	if err := vm.LockDown(context.Background()); err != nil {
		t.Fatal(err)
	}
	if info, err := os.Stat(vm.Dir); err != nil || !info.IsDir() {
		t.Fatalf("the folder is made: %v", err)
	}
	want := "icacls '" + vm.Dir + "' /inheritance:r /grant:r '*S-1-5-18:(OI)(CI)F' '*S-1-5-32-544:(OI)(CI)F' | Out-Null\n" +
		"if ($LASTEXITCODE -ne 0) { throw \"icacls could not lock down the host VM's folder\" }"
	if run.scripts[0] != want {
		t.Fatalf("script = %s", run.scripts[0])
	}

	vm, _ = testVM(t, &fakeRunner{fail: "icacls"})
	if err := vm.LockDown(context.Background()); err == nil {
		t.Fatal("a refused icacls is an error")
	}
	vm, _ = testVM(t, &fakeRunner{})
	vm.Dir = filepath.Join(vm.Dir, "file")
	os.WriteFile(vm.Dir, nil, 0o600)
	if err := vm.LockDown(context.Background()); err == nil {
		t.Fatal("a folder that cannot be made is an error")
	}
}

func TestRemoveSeedDetachesAndDeletesTheSeedDisk(t *testing.T) {
	run := &fakeRunner{}
	vm, _ := testVM(t, run)
	if err := vm.RemoveSeed(context.Background()); err != nil || len(run.scripts) != 0 {
		t.Fatalf("no seed, nothing to do: %v %v", err, run.scripts)
	}
	seed := filepath.Join(vm.Dir, "seed.vhdx")
	os.WriteFile(seed, nil, 0o600)
	if err := vm.RemoveSeed(context.Background()); err != nil {
		t.Fatal(err)
	}
	want := "Get-VMHardDiskDrive -VMName 'symphony-host' | Where-Object { $_.Path -eq '" + seed + "' } | Remove-VMHardDiskDrive\n" +
		"Remove-Item -Force '" + seed + "'"
	if run.scripts[0] != want {
		t.Fatalf("script = %s", run.scripts[0])
	}
	vm.Run = &fakeRunner{fail: "Remove-VMHardDiskDrive"}
	if err := vm.RemoveSeed(context.Background()); err == nil {
		t.Fatal("a refused removal is an error")
	}
}

func TestCreateReportsWhatFails(t *testing.T) {
	vm, _ := testVM(t, &fakeRunner{fail: "New-VM"})
	if err := vm.Create(context.Background(), hostvm.Provisioning{Identity: "x"}, settings, owner); err == nil {
		t.Fatal("a refused New-VM is an error")
	}
	vm, _ = testVM(t, &fakeRunner{})
	vm.Fetch = func(context.Context, Image, string) error { return errors.New("offline") }
	if err := vm.Create(context.Background(), hostvm.Provisioning{Identity: "x"}, settings, owner); err == nil || !strings.Contains(err.Error(), "offline") {
		t.Fatalf("err = %v", err)
	}
	vm, _ = testVM(t, &fakeRunner{})
	vm.Dir = filepath.Join(vm.Dir, "file")
	os.WriteFile(vm.Dir, nil, 0o600)
	if err := vm.Create(context.Background(), hostvm.Provisioning{Identity: "x"}, settings, owner); err == nil {
		t.Fatal("a folder that cannot be made is an error")
	}
}

// The guest shuts down by itself when it answers; only what is not off then is turned off.
func TestRestartTurnsTheVMOffAndOn(t *testing.T) {
	run := &fakeRunner{}
	vm, _ := testVM(t, run)
	if err := vm.Restart(context.Background()); err != nil {
		t.Fatal(err)
	}
	at := -1
	for _, want := range []string{
		`"$($vm.Heartbeat)" -like 'Ok*' -or (Test-Connection -ComputerName '192.168.231.10'`,
		"-and $answers) { Stop-VM -Name 'symphony-host' -Force -AsJob | Wait-Job -Timeout 180",
		"if ((Get-VM -Name 'symphony-host').State -ne 'Off') {\n  try { Stop-VM -Name 'symphony-host' -TurnOff -Force -ErrorAction Stop }",
		"-ne 'Off') { throw \"the VM did not shut down and could not be turned off: $_\" }",
		"\nStart-VM -Name 'symphony-host'",
	} {
		next := strings.Index(run.scripts[0], want)
		if next <= at {
			t.Fatalf("missing, or out of order: %q in\n%s", want, run.scripts[0])
		}
		at = next
	}
	vm, _ = testVM(t, &fakeRunner{fail: "Start-VM"})
	if err := vm.Restart(context.Background()); err == nil {
		t.Fatal("a refused start is an error")
	}
}

func TestRecreateRemovesTheVMThenMakesItAgain(t *testing.T) {
	run := &fakeRunner{}
	vm, _ := testVM(t, run)
	if err := vm.Recreate(context.Background(), hostvm.Provisioning{Identity: "#cloud-config\n"}, settings, owner); err != nil {
		t.Fatal(err)
	}
	if len(run.scripts) != 2 {
		t.Fatalf("scripts:\n%s", run.all())
	}
	// The VM is picked from the list: an error of Get-VM is never read as "no VM".
	if !strings.Contains(run.scripts[0], "Get-VM | Where-Object { $_.Name -eq 'symphony-host' }") ||
		!strings.Contains(run.scripts[0], "Remove-VM -VM $_ -Force") || !strings.Contains(run.scripts[0], "symphony-host.vhdx") {
		t.Fatalf("remove = %s", run.scripts[0])
	}
	if !strings.Contains(run.scripts[1], "New-VM") || !strings.Contains(run.scripts[1], "-Notes 'symphony-machine=hst_machine symphony-host=hst_vm'") {
		t.Fatalf("create = %s", run.scripts[1])
	}

	for _, fail := range []string{"Remove-VM", "New-VM"} {
		vm, _ = testVM(t, &fakeRunner{fail: fail})
		if err := vm.Recreate(context.Background(), hostvm.Provisioning{Identity: "x"}, settings, owner); err == nil {
			t.Fatalf("a refused %s is an error", fail)
		}
	}
}

// Reconfigure stops the VM, sets its cores and memory, grows its disk, and starts it again, in that
// order; a smaller disk is refused before anything is touched.
func TestReconfigureStopsSetsGrowsAndStartsInOrder(t *testing.T) {
	run := &fakeRunner{answers: map[string]string{"Get-VHD": "107374182400\r\n"}}
	vm, _ := testVM(t, run)
	if err := vm.Reconfigure(context.Background(), Settings{CPUCores: 8, MemoryGB: 24, DiskGB: 200}); err != nil {
		t.Fatal(err)
	}
	if len(run.scripts) != 2 || !strings.Contains(run.scripts[0], "(Get-VHD -Path '"+filepath.Join(vm.Dir, "symphony-host.vhdx")+"').Size") {
		t.Fatalf("scripts:\n%s", run.all())
	}
	script := run.scripts[1]
	steps := []string{
		"Stop-VM -Name 'symphony-host' -Force",
		"Set-VM -Name 'symphony-host' -ProcessorCount 8",
		"Set-VMMemory -VMName 'symphony-host' -StartupBytes 24GB",
		"Resize-VHD -Path '" + filepath.Join(vm.Dir, "symphony-host.vhdx") + "' -SizeBytes 200GB",
		"} finally {\n  Start-VM -Name 'symphony-host'",
	}
	last := -1
	for _, step := range steps {
		at := strings.Index(script, step)
		if at <= last {
			t.Fatalf("%q is missing or out of order in\n%s", step, script)
		}
		last = at
	}

	// The same disk is not resized.
	run = &fakeRunner{answers: map[string]string{"Get-VHD": "107374182400"}}
	vm, _ = testVM(t, run)
	if err := vm.Reconfigure(context.Background(), Settings{CPUCores: 4, MemoryGB: 8, DiskGB: 100}); err != nil {
		t.Fatal(err)
	}
	if strings.Contains(run.all(), "Resize-VHD") {
		t.Fatalf("an unchanged disk is resized:\n%s", run.all())
	}
}

func TestReconfigureNeverShrinksTheDisk(t *testing.T) {
	run := &fakeRunner{answers: map[string]string{"Get-VHD": "107374182400"}}
	vm, _ := testVM(t, run)
	err := vm.Reconfigure(context.Background(), Settings{CPUCores: 4, MemoryGB: 8, DiskGB: 99})
	if !errors.Is(err, ErrDiskShrink) || !strings.Contains(err.Error(), "100 GB now") {
		t.Fatalf("err = %v", err)
	}
	if len(run.scripts) != 1 || strings.Contains(run.all(), "Stop-VM") {
		t.Fatalf("a refused shrink touches the VM:\n%s", run.all())
	}
}

func TestReconfigureReportsWhatFails(t *testing.T) {
	for name, run := range map[string]*fakeRunner{
		"the disk's size":    {fail: "Get-VHD"},
		"an unreadable size": {answers: map[string]string{"Get-VHD": "WARNING"}},
		"the set":            {answers: map[string]string{"Get-VHD": "107374182400"}, fail: "Set-VM"},
	} {
		vm, _ := testVM(t, run)
		if err := vm.Reconfigure(context.Background(), settings); err == nil {
			t.Fatalf("%s: a failure is an error", name)
		}
	}
}

func TestQuote(t *testing.T) {
	if quote("it's") != "'it''s'" {
		t.Fatal(quote("it's"))
	}
}

func TestDownloadKeepsOnlyTheImageItExpects(t *testing.T) {
	body := []byte("cloud image")
	sum := sha256.Sum256(body)
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/missing" {
			http.NotFound(w, r)
			return
		}
		w.Write(body)
	}))
	defer server.Close()
	dir := t.TempDir()
	path := filepath.Join(dir, "image.img")

	if err := Download(context.Background(), Image{URL: server.URL + "/image", SHA256: hex.EncodeToString(sum[:])}, path); err != nil {
		t.Fatal(err)
	}
	if data, _ := os.ReadFile(path); string(data) != "cloud image" {
		t.Fatal("the image is kept")
	}

	other := filepath.Join(dir, "other.img")
	if err := Download(context.Background(), Image{URL: server.URL + "/image", SHA256: "00"}, other); err == nil {
		t.Fatal("a wrong SHA-256 is refused")
	}
	if _, err := os.Stat(other); err == nil {
		t.Fatal("a refused image is not kept")
	}
	if _, err := os.Stat(other + ".part"); err == nil {
		t.Fatal("nor its part")
	}
	if err := Download(context.Background(), Image{URL: server.URL + "/missing"}, other); err == nil {
		t.Fatal("a 404 is an error")
	}
	if err := Download(context.Background(), Image{URL: "http://127.0.0.1:1/x"}, other); err == nil {
		t.Fatal("an unreachable server is an error")
	}
	if err := Download(context.Background(), Image{URL: "::"}, other); err == nil {
		t.Fatal("a bad URL is an error")
	}
	if err := Download(context.Background(), Image{URL: server.URL + "/image", SHA256: "00"}, filepath.Join(dir, "none", "x.img")); err == nil {
		t.Fatal("a folder that does not exist is an error")
	}
}

func TestDownloadReportingTellsTheBytesAsTheyArrive(t *testing.T) {
	body := []byte(strings.Repeat("cloud image ", 10_000))
	sum := sha256.Sum256(body)
	chunked := false
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if chunked {
			w.(http.Flusher).Flush() // no Content-Length: the size is unknown
		} else {
			w.Header().Set("Content-Length", strconv.Itoa(len(body)))
		}
		w.Write(body)
	}))
	defer server.Close()
	for _, unknown := range []bool{false, true} {
		chunked = unknown
		var seen [][2]int64
		fetch := DownloadReporting(func(done, total int64) { seen = append(seen, [2]int64{done, total}) })
		if err := fetch(context.Background(), Image{URL: server.URL, SHA256: hex.EncodeToString(sum[:])}, filepath.Join(t.TempDir(), "image.img")); err != nil {
			t.Fatal(err)
		}
		total := int64(len(body))
		if unknown {
			total = 0
		}
		last := seen[len(seen)-1]
		if len(seen) < 2 || seen[0] != [2]int64{0, total} || last != [2]int64{int64(len(body)), total} {
			t.Fatalf("unknown size %v: first %v, last %v of %d", unknown, seen[0], last, len(seen))
		}
	}
}

// Create tells Stage the step it is at: the download only when the image is not on disk yet.
func TestCreateTellsItsStages(t *testing.T) {
	vm, _ := testVM(t, &fakeRunner{})
	var stages []string
	vm.Stage = func(stage string, _, _ int64) { stages = append(stages, stage) }
	for i := 0; i < 2; i++ {
		if err := vm.Create(context.Background(), hostvm.Provisioning{Identity: "x"}, settings, owner); err != nil {
			t.Fatal(err)
		}
	}
	if strings.Join(stages, " ") != StageImage+" "+StageCreate+" "+StageCreate {
		t.Fatalf("stages %v", stages)
	}
}

func TestPowerShellRunsTheScriptFromItsStandardInput(t *testing.T) {
	if runtime.GOOS == "windows" {
		t.Skip("the fake PowerShell is a shell script")
	}
	dir := t.TempDir()
	fake := filepath.Join(dir, "powershell")
	os.WriteFile(fake, []byte("#!/bin/sh\necho \"$@\"\ncat\n[ \"$FAIL\" = 1 ] && exit 3\nexit 0\n"), 0o755)

	output, err := PowerShell{Path: fake}.Run(context.Background(), "Get-VM")
	if err != nil {
		t.Fatal(err)
	}
	// The script is one script block read whole from standard input, never `-Command -`, which
	// would run it line by line.
	if output != "-NoProfile -NonInteractive -WindowStyle Hidden -ExecutionPolicy Bypass -Command "+wholeScript+"\nGet-VM" {
		t.Fatalf("output = %q", output)
	}
	for _, want := range []string{"$ErrorActionPreference = 'Stop'", "[scriptblock]::Create([Console]::In.ReadToEnd())", "exit 1"} {
		if !strings.Contains(wholeScript, want) {
			t.Fatalf("missing %q in %s", want, wholeScript)
		}
	}
	t.Setenv("FAIL", "1")
	if _, err := (PowerShell{Path: fake}).Run(context.Background(), "Get-VM"); err == nil || !strings.Contains(err.Error(), "Get-VM") {
		t.Fatalf("err = %v", err)
	}
	if _, err := (PowerShell{}).Run(context.Background(), "x"); err == nil && runtime.GOOS != "windows" {
		t.Fatal("no powershell.exe here")
	}
	if tail(strings.Repeat("a", 3000), 10) != strings.Repeat("a", 10) {
		t.Fatal("tail")
	}
}

// FetchImage downloads the image once, before the VM's enrolment is asked for: a second fetch, and
// the Create after it, keep the image on disk. The VM runs Linux.
func TestFetchImageDownloadsOnce(t *testing.T) {
	vm, _ := testVM(t, &fakeRunner{})
	fetches := 0
	fetch := vm.Fetch
	vm.Fetch = func(ctx context.Context, image Image, path string) error { fetches++; return fetch(ctx, image, path) }
	for i := 0; i < 2; i++ {
		if err := vm.FetchImage(context.Background()); err != nil {
			t.Fatal(err)
		}
	}
	if err := vm.Create(context.Background(), hostvm.Provisioning{Identity: "x"}, settings, owner); err != nil {
		t.Fatal(err)
	}
	if fetches != 1 {
		t.Fatalf("fetched %d times", fetches)
	}
	if vm.GuestPlatform() != "linux" {
		t.Fatalf("platform %q", vm.GuestPlatform())
	}
	vm.Fetch = func(context.Context, Image, string) error { return errors.New("offline") }
	os.Remove(vm.imagePath())
	if err := vm.FetchImage(context.Background()); err == nil || !strings.Contains(err.Error(), "the cloud image: offline") {
		t.Fatalf("err = %v", err)
	}
	vm.Dir = filepath.Join(vm.Dir, "seed.vhdx", "x")
	os.WriteFile(filepath.Join(filepath.Dir(vm.Dir)), nil, 0o600)
	if err := vm.FetchImage(context.Background()); err == nil {
		t.Fatal("a folder that cannot be made is an error")
	}
}

// A disk left with no VM that has it (Hyper-V's list was reset, the VM was removed and its disk kept) may hold
// data: it is kept, unless the making of its VM never ended.
func TestCreateKeepsADiskThatIsThere(t *testing.T) {
	run := &fakeRunner{answers: map[string]string{"exists = $true": `{"exists":false}`}}
	vm, _ := testVM(t, run)
	if err := os.WriteFile(vm.disk(), []byte("a database"), 0o600); err != nil {
		t.Fatal(err)
	}
	state, err := vm.Inspect(context.Background())
	if err != nil || state.LeftDisk != vm.disk() || state.Unfinished {
		t.Fatalf("state %+v, %v", state, err)
	}
	var kept *hostvm.ErrKept
	if err := vm.Create(context.Background(), hostvm.Provisioning{Identity: "u"}, settings, owner); !errors.As(err, &kept) || strings.Contains(run.all(), "Remove-Item") {
		t.Fatalf("err = %v, scripts:\n%s", err, run.all())
	}

	_ = vm.making().Begin()
	if state, _ := vm.Inspect(context.Background()); !state.Unfinished {
		t.Fatalf("state %+v", state)
	}
	if err := vm.Create(context.Background(), hostvm.Provisioning{Identity: "u"}, settings, owner); err != nil || vm.making().Unfinished() {
		t.Fatalf("err = %v", err)
	}
}

// A making that fails leaves its note, so the next one may go over what it left; a recreate writes it before
// it removes anything.
func TestAMakingCutShortStaysNoted(t *testing.T) {
	for _, fail := range []string{"New-VM", "Remove-VM"} {
		vm, _ := testVM(t, &fakeRunner{fail: fail})
		if err := vm.Recreate(context.Background(), hostvm.Provisioning{Identity: "u"}, settings, owner); err == nil || !vm.making().Unfinished() {
			t.Fatalf("%s: err = %v", fail, err)
		}
		if err := vm.Finished(); err != nil || vm.making().Unfinished() {
			t.Fatalf("%s: %v", fail, err)
		}
	}
}

func TestSetOwnerWritesTheVMsNotes(t *testing.T) {
	run := &fakeRunner{}
	vm, _ := testVM(t, run)
	_ = vm.making().Begin()
	if err := vm.SetOwner(context.Background(), owner); err != nil || vm.making().Unfinished() || !strings.Contains(run.all(), "Set-VM -Notes 'symphony-machine=hst_machine symphony-host=hst_vm'") {
		t.Fatalf("%v: %s", err, run.all())
	}
	run.fail = "Set-VM"
	if err := vm.SetOwner(context.Background(), owner); err == nil {
		t.Fatal("notes that can't be written are an error")
	}
}

func TestHardwareIsTheBoardAndItsWindows(t *testing.T) {
	ask := func(run *fakeRunner) (string, error) {
		vm, _ := testVM(t, run)
		return vm.Hardware(context.Background())
	}
	one, err := ask(&fakeRunner{answers: map[string]string{"MachineGuid": "UUID-1 GUID-1\r\n"}})
	other, _ := ask(&fakeRunner{answers: map[string]string{"MachineGuid": "UUID-1 GUID-2\r\n"}})
	if err != nil || one == "" || one == other || strings.Contains(one, "UUID-1") {
		t.Fatalf("%q, %q, %v", one, other, err)
	}
	for _, run := range []*fakeRunner{{fail: "MachineGuid"}, {answers: map[string]string{"MachineGuid": " GUID-1"}}} {
		if id, err := ask(run); err == nil || id != "" {
			t.Fatalf("%q, %v", id, err)
		}
	}
}
