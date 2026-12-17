package main

import (
	"bytes"
	"context"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestALinuxVMsSetUpLeavesNoMachineID(t *testing.T) {
	bin, machineID := t.TempDir(), filepath.Join(t.TempDir(), "machine-id")
	docker := filepath.Join(bin, "docker")
	write := func(path, text string) {
		t.Helper()
		if err := os.WriteFile(path, []byte(text), 0o755); err != nil {
			t.Fatal(err)
		}
	}
	write(machineID, "0123\n")
	t.Setenv("PATH", bin+":/usr/bin:/bin")
	write(docker, "#!/bin/sh\n[ \"$1\" = compose ] || { echo no daemon; exit 1; }\n")
	var progress bytes.Buffer
	if err := setUpLinux(context.Background(), machineID, &progress); err == nil || !strings.Contains(err.Error(), "no daemon") {
		t.Fatalf("err = %v", err)
	}
	write(docker, "#!/bin/sh\n")
	if err := setUpLinux(context.Background(), machineID, &progress); err != nil {
		t.Fatal(err)
	}
	if text, err := os.ReadFile(machineID); err != nil || len(text) != 0 {
		t.Fatalf("machine id %q, %v", text, err)
	}
	if setUpLinux(context.Background(), machineID+"-missing", &progress) == nil {
		t.Fatal("no machine id file, and no error")
	}
}
