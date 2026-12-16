package agent

import (
	"context"
	"encoding/binary"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/tonypine/symphony/host_agent/internal/channel"
	"github.com/tonypine/symphony/host_agent/internal/installer"
)

// The uninstaller Add/Remove Programs runs is the installer's copy: an updated agent brings it to its own
// build, once, and a download that is not whole leaves the copy as it was.
func TestTheInstalledUninstallerFollowsTheAgentsBuild(t *testing.T) {
	address := "https://symphony.example/agent"
	whole := binary.BigEndian.AppendUint32([]byte("MZ new"+address), uint32(len(address)))
	whole = append(whole, installer.AddressMarker...)
	served, asked := []byte("half a down"), 0
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		asked++
		if r.URL.Path != "/join/windows/installer.exe" {
			t.Errorf("asked %s", r.URL.Path)
		}
		_, _ = w.Write(served)
	}))
	defer server.Close()
	program := filepath.Join(t.TempDir(), installer.SetupProgram)
	client := channel.New(server.URL+"/agent", "agc_1.secret")
	a := &Agent{SetupProgram: program, Digest: "build2", client: client}
	ctx := context.Background()

	// Where the installer put no copy there is none to replace.
	if err := a.refreshSetupProgram(ctx); err != nil || asked != 0 {
		t.Fatalf("%v, asked %d", err, asked)
	}
	if err := os.WriteFile(program, []byte("MZ old"), 0o755); err != nil {
		t.Fatal(err)
	}
	content := func() string {
		data, _ := os.ReadFile(program)
		return string(data)
	}
	if err := a.refreshSetupProgram(ctx); err == nil || !strings.Contains(err.Error(), "stays as it was") || content() != "MZ old" {
		t.Fatalf("%v, %q", err, content())
	}
	served = whole
	for range 2 {
		if err := a.refreshSetupProgram(ctx); err != nil || content() != string(whole) || asked != 2 {
			t.Fatalf("%v, %q, asked %d", err, content(), asked)
		}
	}
	a.Digest = "build3"
	if err := a.refreshSetupProgram(ctx); err != nil || asked != 3 {
		t.Fatalf("%v, asked %d", err, asked)
	}
}
