package vmusage

import (
	"encoding/json"
	"errors"
	"io"
	"maps"
	"os"
	"path/filepath"
	"regexp"
	"slices"
	"strings"
	"time"

	"github.com/tonypine/symphony/host_agent/internal/manifest"
)

// DiagnosticsCommand is the command of the agent's program that prints a VM's diagnostics as JSON.
const DiagnosticsCommand = "read-diagnostics"

// diagnosticReports is where macOS writes a report of a program that passed a limit of processor or disk writes (.diag).
const diagnosticReports = "/Library/Logs/DiagnosticReports"

// The most diagnostics of a VM that are read, the last first, and the most of each.
const (
	maxDiagnosticsOfVM  = 10
	maxDiagnosticsBytes = 32 << 10
)

// PrintDiagnostics is DiagnosticsCommand: the reports written since the VM started, as those before are the image's.
func PrintDiagnostics(out io.Writer) error {
	return printDiagnostics(out, diagnosticReports, bootTime())
}

func printDiagnostics(out io.Writer, folder string, since time.Time) error {
	entries, err := os.ReadDir(folder)
	if err != nil && !errors.Is(err, os.ErrNotExist) {
		return err
	}
	written := map[string]time.Time{}
	for _, entry := range entries {
		if info, err := entry.Info(); err == nil && info.Mode().IsRegular() && filepath.Ext(entry.Name()) == ".diag" && info.ModTime().After(since) {
			written[entry.Name()] = info.ModTime()
		}
	}
	names := slices.SortedFunc(maps.Keys(written), func(one, two string) int { return written[two].Compare(written[one]) })
	found := []manifest.VMDiagnostic{}
	for _, name := range names[:min(maxDiagnosticsOfVM, len(names))] {
		text, err := readStart(filepath.Join(folder, name))
		if err != nil {
			return err
		}
		found = append(found, manifest.VMDiagnostic{Name: name, Text: strings.ToValidUTF8(text, "?")})
	}
	return json.NewEncoder(out).Encode(found)
}

// readStart is the first maxDiagnosticsBytes of a file: a report says what passed its limit first.
func readStart(path string) (string, error) {
	file, err := os.Open(path)
	if err != nil {
		return "", err
	}
	defer file.Close()
	text, err := io.ReadAll(io.LimitReader(file, maxDiagnosticsBytes))
	return string(text), err
}

// diagnosticName is a report's name as macOS writes it; it names a file at Symphony.
var diagnosticName = regexp.MustCompile(`^[A-Za-z0-9_][A-Za-z0-9_. -]{0,199}\.diag$`)

// parseDiagnostics reads what DiagnosticsCommand printed in vm. Nothing a VM says is trusted: what is no report is left out.
func parseDiagnostics(vm, printed string) ([]manifest.VMDiagnostic, error) {
	var said []manifest.VMDiagnostic
	if err := json.Unmarshal([]byte(printed), &said); err != nil {
		return nil, err
	}
	var found []manifest.VMDiagnostic
	for _, one := range said[:min(maxDiagnosticsOfVM, len(said))] {
		if diagnosticName.MatchString(one.Name) {
			found = append(found, manifest.VMDiagnostic{VM: vm, Name: one.Name, Text: strings.ToValidUTF8(one.Text[:min(maxDiagnosticsBytes, len(one.Text))], "")})
		}
	}
	return found, nil
}
