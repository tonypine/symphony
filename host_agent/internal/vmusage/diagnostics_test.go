package vmusage

import (
	"bytes"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func TestTheLastDiagnosticsWrittenSinceTheVMStartedArePrinted(t *testing.T) {
	folder, started := t.TempDir(), time.Now().Add(-time.Hour)
	write := func(name, text string, at time.Time) {
		path := filepath.Join(folder, name)
		if err := os.WriteFile(path, []byte(text), 0o600); err != nil {
			t.Fatal(err)
		}
		if err := os.Chtimes(path, at, at); err != nil {
			t.Fatal(err)
		}
	}
	write("image.diag", "the image's", started.Add(-time.Minute))
	write("crash.ips", "no .diag", time.Now())
	for i := range maxDiagnosticsOfVM + 2 {
		write(fmt.Sprintf("mds_%02d.diag", i), strings.Repeat("x", maxDiagnosticsBytes+5), started.Add(time.Duration(i+1)*time.Minute))
	}
	var printed bytes.Buffer
	if err := printDiagnostics(&printed, folder, started); err != nil {
		t.Fatal(err)
	}
	found, err := parseDiagnostics("vm", printed.String())
	if err != nil || len(found) != maxDiagnosticsOfVM || found[0].Name != "mds_11.diag" || found[9].Name != "mds_02.diag" || len(found[0].Text) != maxDiagnosticsBytes {
		t.Fatalf("found %d, %v", len(found), err)
	}
	printed.Reset()
	if err := printDiagnostics(&printed, filepath.Join(folder, "none"), started); err != nil || strings.TrimSpace(printed.String()) != "[]" {
		t.Fatalf("a VM with no diagnostics prints %q, %v", printed.String(), err)
	}
}
