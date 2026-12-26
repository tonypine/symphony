package agent

import (
	"context"
	"errors"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestTheAgentRestoresTheVolumesUntilAllAreMounted(t *testing.T) {
	a, logs := setup(t, &symphony{manifest: `{"id":"hmf_1","projects":[]}`}, &docker{})
	if err := a.Start(context.Background()); err != nil {
		t.Fatal(err)
	}
	folder := filepath.Join(a.StateDir, "volumes", "shop-preview")
	mounts := filepath.Join(t.TempDir(), "mountinfo")
	if err := errors.Join(os.MkdirAll(folder, 0o700), os.WriteFile(filepath.Join(folder, "file-storage.ext4"), nil, 0o600), os.WriteFile(mounts, nil, 0o600)); err != nil {
		t.Fatal(err)
	}
	a.applier.Run = func(context.Context, string, ...string) ([]byte, error) { return nil, nil }
	a.applier.MountInfo = mounts
	tries := 0
	a.applier.RunProgram = func(_ context.Context, program string, args ...string) ([]byte, error) {
		if tries++; tries < 3 {
			return []byte("no free loop device"), errors.New("exit status 32")
		}
		mounted, err := filepath.EvalSymlinks(args[len(args)-1])
		if err != nil {
			return nil, err
		}
		return nil, os.WriteFile(mounts, []byte("90 22 7:3 / "+mounted+" rw - ext4 /dev/loop3 rw\n"), 0o600)
	}
	a.restoreVolumes(context.Background())
	if said := "the volumes at the agent's start: the volume of file-storage of shop-preview: mount: exit status 32: no free loop device"; tries != 3 || strings.Count(logs.String(), said) != 1 {
		t.Fatalf("%d tries, log %s", tries, logs)
	}
	if _, err := os.Stat(filepath.Join(folder, "file-storage", "data")); err != nil {
		t.Fatal(err)
	}
}

func TestTheReportSaysWhetherTheHostCanHoldFileStorage(t *testing.T) {
	fake := &symphony{manifest: siteManifest}
	a, _ := siteAgent(t, fake)
	a.Pass(context.Background())
	readiness := fake.reports[len(fake.reports)-1].FileStorage
	if readiness == nil || readiness.Ready != (readiness.Reason == "") {
		t.Fatalf("readiness %+v", readiness)
	}
}
