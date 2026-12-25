package main

import (
	"bytes"
	"log"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/tonypine/symphony/host_agent/internal/trust"
)

func TestTheDesktopUserOptionIsTheFlagThenTheConfigFile(t *testing.T) {
	config := t.TempDir()
	if got := desktopUserOption("", config); got != "" {
		t.Fatalf("none: %q", got)
	}
	_ = os.WriteFile(filepath.Join(config, "desktop-user"), []byte("runner\n"), 0o644)
	if got := desktopUserOption("", config); got != "runner" {
		t.Fatalf("the file: %q", got)
	}
	if got := desktopUserOption(" admin ", config); got != "admin" {
		t.Fatalf("the flag wins: %q", got)
	}
}

func TestTheSandboxesBundleIsWrittenOnlyWithACA(t *testing.T) {
	var logs bytes.Buffer
	logger := log.New(&logs, "", 0)
	config := t.TempDir()
	none, _ := trust.Load(config)
	if got := caBundle(logger, none, config); got != "" {
		t.Fatalf("no CA: %q", got)
	}
	// A CA whose system bundle is missing is logged, and the sandboxes keep the system's roots.
	withCA := &trust.Trust{CA: []byte("-----BEGIN CERTIFICATE-----\n")}
	old := trust.SystemBundles
	trust.SystemBundles = []string{"/nonexistent"}
	defer func() { trust.SystemBundles = old }()
	if got := caBundle(logger, withCA, config); got != "" || !strings.Contains(logs.String(), "cannot verify Symphony's certificate") {
		t.Fatalf("%q %s", got, logs.String())
	}
	trust.SystemBundles = old
	if got := caBundle(logger, withCA, config); got != filepath.Join(config, trust.BundleFile) {
		t.Fatalf("%q %s", got, logs.String())
	}
}

func TestTheAgentsVersionIsItsProgramsDigestUnlessTheBuildWasNamed(t *testing.T) {
	digest := "3f9c01ab72de5566778899aabbccddeeff00112233445566778899aabbccddee"
	for _, c := range []struct{ name, digest, want string }{
		{"", digest, "3f9c01ab72de"},
		{"e2e-next", digest, "e2e-next"},
		{"", "", "unknown"},
	} {
		if got := programVersion(c.name, c.digest); got != c.want {
			t.Errorf("programVersion(%q, %q) = %q, want %q", c.name, c.digest, got, c.want)
		}
	}
}
