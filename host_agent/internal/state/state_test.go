package state

import (
	"os"
	"path/filepath"
	"testing"
)

func TestAnIdentityIsKeptForItsOwnerOnly(t *testing.T) {
	dir := filepath.Join(t.TempDir(), "state")
	if _, ok, err := Load(dir); ok || err != nil {
		t.Fatalf("before enrolment: ok %v err %v", ok, err)
	}
	want := Enrolled{HostID: "hst_1", Credential: "agc_1.secret"}
	if err := Save(dir, want); err != nil {
		t.Fatal(err)
	}
	got, ok, err := Load(dir)
	if !ok || err != nil || got != want {
		t.Fatalf("loaded %+v ok %v err %v", got, ok, err)
	}
	info, _ := os.Stat(filepath.Join(dir, file))
	if info.Mode().Perm() != 0o600 {
		t.Fatalf("mode %o", info.Mode().Perm())
	}

	_ = os.WriteFile(filepath.Join(dir, file), []byte("{"), 0o600)
	if _, _, err := Load(dir); err == nil {
		t.Fatal("loaded a broken file")
	}
}
