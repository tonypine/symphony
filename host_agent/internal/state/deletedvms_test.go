package state

import (
	"errors"
	"os"
	"path/filepath"
	"testing"
)

func TestADeletedVMIsRememberedByTheNextAgent(t *testing.T) {
	dir := t.TempDir()
	vms := &DeletedVMs{Dir: dir}
	if _, deleted, err := vms.Find("symphony-host"); deleted || err != nil {
		t.Fatalf("%t %v", deleted, err)
	}
	first := DeletedVM{HostID: "hst_vm", StepID: "vms_1", Gone: true}
	if err := errors.Join(vms.Keep("symphony-host", first), vms.Keep("ios", DeletedVM{HostID: "hst_ios"}), vms.Forget("ios")); err != nil {
		t.Fatal(err)
	}
	next := &DeletedVMs{Dir: dir}
	if found, deleted, err := next.Find("symphony-host"); found != first || !deleted || err != nil {
		t.Fatalf("%+v %t %v", found, deleted, err)
	}
	if all, err := next.All(); err != nil || len(all) != 1 {
		t.Fatalf("%v %v", all, err)
	}
}

// What can't be read is never taken for "none was deleted", and is not written over.
func TestUnreadableDeletedVMsAreAnError(t *testing.T) {
	dir := t.TempDir()
	if err := os.WriteFile(filepath.Join(dir, deletedVMsFile), []byte("{"), 0o600); err != nil {
		t.Fatal(err)
	}
	vms := &DeletedVMs{Dir: dir}
	if _, _, err := vms.Find("ios"); err == nil {
		t.Fatal("found")
	}
	if _, err := vms.All(); err == nil {
		t.Fatal("all")
	}
	if err := vms.Keep("ios", DeletedVM{}); err == nil {
		t.Fatal("kept")
	}
}

func TestADeletedVMThatCannotBeKeptIsAnError(t *testing.T) {
	file := filepath.Join(t.TempDir(), "file")
	if err := os.WriteFile(file, nil, 0o600); err != nil {
		t.Fatal(err)
	}
	vms := &DeletedVMs{Dir: file, known: map[string]DeletedVM{}}
	if err := vms.Keep("ios", DeletedVM{}); err == nil {
		t.Fatal("kept")
	}
	if _, deleted, _ := vms.Find("ios"); deleted {
		t.Fatal("said to be deleted, and not kept")
	}
}
