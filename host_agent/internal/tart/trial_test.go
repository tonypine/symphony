package tart

import (
	"context"
	"log"
	"os"
	"path/filepath"
	"strconv"
	"testing"
	"time"

	"github.com/tonypine/symphony/host_agent/internal/hostvm"
)

// A trial makes a real Mac VM the way a machine's agent makes one beside its first (Fleet.Open, FetchImage, Create): the copy
// or the image, Symphony's set-up with the Mac's images folder, settings, the VM's launchd job, its enrolment as root, its owner
// and a restart. Its provisioning is what Symphony answers a machine (set-up.sh, identity.sh in
// SYMPHONY_TRIAL_PROVISIONING, a folder of the person's alone). SYMPHONY_TRIAL_VM names the VM, never the first's name;
// SYMPHONY_TRIAL_VM_DIR is the trial's own machine folder (the VM's owner and tart's log go under it). Skipped without them:
// nothing here runs in the suite.
//
// SYMPHONY_TRIAL_TART is tart's path when it is not Homebrew's (the machine agent's -tart).
//
//	SYMPHONY_TRIAL_VM=macos-trial SYMPHONY_TRIAL_VM_DIR=... SYMPHONY_TRIAL_PROVISIONING=... SYMPHONY_TRIAL_HOST_ID=hst_... \
//	  SYMPHONY_TRIAL_CPU=6 SYMPHONY_TRIAL_MEMORY_GB=12 SYMPHONY_TRIAL_DISK_GB=120 go test -count=1 -timeout 4h -v -run TestTrialMakesAMacVM ./internal/tart
func TestTrialMakesAMacVM(t *testing.T) {
	name, dir, provisioning := os.Getenv("SYMPHONY_TRIAL_VM"), os.Getenv("SYMPHONY_TRIAL_VM_DIR"), os.Getenv("SYMPHONY_TRIAL_PROVISIONING")
	if name == "" || dir == "" || provisioning == "" {
		t.Skip("a trial's helper: set SYMPHONY_TRIAL_VM, SYMPHONY_TRIAL_VM_DIR and SYMPHONY_TRIAL_PROVISIONING")
	}
	read := func(file string) string {
		text, err := os.ReadFile(filepath.Join(provisioning, file))
		if err != nil {
			t.Fatal(err)
		}
		return string(text)
	}
	number := func(variable string, otherwise int) int {
		if value, err := strconv.Atoi(os.Getenv(variable)); err == nil {
			return value
		}
		return otherwise
	}
	tartPath := os.Getenv("SYMPHONY_TRIAL_TART")
	if tartPath == "" {
		tartPath = "/opt/homebrew/bin/tart"
	}
	first := New(dir, tartPath)
	started := time.Now()
	first.Stage = func(stage string, done, total int64) {
		t.Logf("%7.1f min  %s %d/%d", time.Since(started).Minutes(), stage, done, total)
	}
	opened, err := Fleet{First: first}.Open(name, "")
	if err != nil {
		t.Fatal(err)
	}
	vm := opened.(*VM)
	vm.Stage = first.Stage
	// The set-up's and the identity's output, which the machine's agent keeps in its log.
	vm.Log = log.New(trialLog{t}, "", 0)
	ctx := context.Background()
	if err := vm.FetchImage(ctx); err != nil {
		t.Fatal(err)
	}
	t.Logf("%7.1f min  image ready", time.Since(started).Minutes())
	settings := hostvm.Settings{CPUCores: number("SYMPHONY_TRIAL_CPU", 6), MemoryGB: number("SYMPHONY_TRIAL_MEMORY_GB", 12), DiskGB: number("SYMPHONY_TRIAL_DISK_GB", 120)}
	owner := hostvm.Owner{MachineID: "trial", HostID: os.Getenv("SYMPHONY_TRIAL_HOST_ID")}
	if err := vm.Create(ctx, hostvm.Provisioning{SetUp: read("set-up.sh"), Identity: read("identity.sh")}, settings, owner); err != nil {
		t.Fatal(err)
	}
	t.Logf("%7.1f min  made %s: launchd job %s", time.Since(started).Minutes(), name, vm.label())
}

// trialLog is the test's log as a writer.
type trialLog struct{ t *testing.T }

func (l trialLog) Write(text []byte) (int, error) {
	l.t.Log(string(text))
	return len(text), nil
}
