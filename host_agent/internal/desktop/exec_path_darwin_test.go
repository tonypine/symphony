//go:build darwin

package desktop

import "testing"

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
