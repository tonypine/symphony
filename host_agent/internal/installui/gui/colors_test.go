package gui

import (
	"os"
	"path/filepath"
	"testing"
)

func TestColorsAreReadFromTheTokens(t *testing.T) {
	css := ":root {\n  --status-done: light-dark(#18a957, #3bd47c);\n  --surface-content: #ffffff;\n}\n@media (prefers-contrast: more) { :root { --status-done: light-dark(#0b8a43, #5fe397); } }"
	for name, want := range map[string]uint32{"--status-done": 0x0057A918, "--surface-content": 0x00FFFFFF} {
		if got, err := tokenColor(css, name); err != nil || got != want {
			t.Fatalf("%s = %#08x, %v; want %#08x", name, got, err, want)
		}
	}
	if _, err := tokenColor(css, "--status-you"); err == nil {
		t.Fatal("a token tokens.css lacks is an error")
	}
}

// The windows take the catalog's own values: the embedded copy webui serves is the catalog's.
func TestTheWindowsColorsAreTheCatalogs(t *testing.T) {
	catalog, err := os.ReadFile(filepath.Join("..", "..", "..", "..", "docs", "design", "catalog", "tokens.css"))
	if err != nil {
		t.Fatal(err)
	}
	for name, color := range map[string]uint32{
		"--text-primary": colorPrimary, "--text-secondary": colorSecondary, "--text-tertiary": colorTertiary,
		"--status-working": colorWorking, "--status-done": colorDone, "--status-problem": colorProblem,
		"--status-you": colorYou, "--surface-content": colorSurface,
	} {
		if want, err := tokenColor(string(catalog), name); err != nil || color != want {
			t.Fatalf("%s = %#08x, catalog %#08x (%v)", name, color, want, err)
		}
	}
}
