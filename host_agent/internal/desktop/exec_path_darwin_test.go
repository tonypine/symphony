//go:build darwin

package desktop

import (
	"os"
	"path/filepath"
	"testing"
)

func TestTheExecPathIsReadPastArgcUpToTheFirstNul(t *testing.T) {
	buffer := append([]byte{2, 0, 0, 0}, []byte("/Users/sym-1/My App\x00\x00\x00sleeper\x0030\x00")...)
	if path, err := execPathOfProcargs(buffer); err != nil || path != "/Users/sym-1/My App" {
		t.Fatalf("read %q, %v", path, err)
	}
	for _, buffer := range [][]byte{{1, 0}, {1, 0, 0, 0}, {1, 0, 0, 0, 0}, append([]byte{1, 0, 0, 0}, "no nul"...)} {
		if _, err := execPathOfProcargs(buffer); err == nil {
			t.Fatalf("%q gave a path", buffer)
		}
	}
}

func TestProcPIDPathAnswersTheAbsoluteExecutableOfAPid(t *testing.T) {
	self, err := os.Executable()
	if err != nil {
		t.Skip(err)
	}
	want, err := filepath.EvalSymlinks(self)
	if err != nil {
		t.Fatal(err)
	}
	if path, err := procPIDPath(os.Getpid()); err != nil || path != want {
		t.Fatalf("proc_pidpath of the test answered %q, %v; want %q", path, err, want)
	}
	if path, err := procPIDPath(-1); err == nil {
		t.Fatalf("proc_pidpath of no process answered %q", path)
	}
}
