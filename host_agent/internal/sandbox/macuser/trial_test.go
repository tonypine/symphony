//go:build !windows

package macuser

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
)

// A trial on a real Mac VM loads the fence of GitHub jobs by hand, before an agent of this version runs there: this writes
// the rules the agent loads (fenceRules, the agent's ports as it has them) and the check it runs as a job's account before each
// job (fenceScript), for the uids SYMPHONY_TRIAL_FENCE_UIDS names (comma-separated), into SYMPHONY_TRIAL_FENCE_DIR. Skipped
// without them: nothing here runs in the suite.
func TestTrialWritesTheFence(t *testing.T) {
	dir, uids := os.Getenv("SYMPHONY_TRIAL_FENCE_DIR"), os.Getenv("SYMPHONY_TRIAL_FENCE_UIDS")
	if dir == "" || uids == "" {
		t.Skip("a trial's helper: set SYMPHONY_TRIAL_FENCE_DIR and SYMPHONY_TRIAL_FENCE_UIDS")
	}
	rules := fenceRules(strings.Split(uids, ","), "", append([]PortRange{DefaultProxyPorts, {First: statusPort(), Last: statusPort()}}, vmWaysIn()...)...)
	if err := os.WriteFile(filepath.Join(dir, "fence.pf"), []byte(rules), 0o644); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(dir, "check.sh"), []byte(fenceScript+"\n"), 0o755); err != nil {
		t.Fatal(err)
	}
	t.Logf("wrote fence.pf (private ranges, loopback ports %d-%d, %d, and the ways in %v closed) and check.sh in %s", DefaultProxyPorts.First, DefaultProxyPorts.Last, statusPort(), macWaysIn, dir)
}
