package agent

import (
	"context"
	"crypto/sha256"
	"encoding/binary"
	"encoding/hex"
	"io"
	"log"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"testing"
	"time"

	"github.com/tonypine/symphony/host_agent/internal/channel"
	"github.com/tonypine/symphony/host_agent/internal/installer"
)

// The uninstaller Add/Remove Programs runs is the installer's copy: the agent brings it to the program Symphony
// says it serves, and nothing else: one cut short, or another, leaves the copy as it was and is tried again.
func TestTheInstalledUninstallerFollowsWhatSymphonyServes(t *testing.T) {
	served := func(program string) []byte {
		address := "https://symphony.example/agent"
		data := binary.BigEndian.AppendUint32([]byte(program+address), uint32(len(address)))
		return append(data, installer.AddressMarker...)
	}
	digest := func(program string) string {
		sum := sha256.Sum256([]byte(program))
		return hex.EncodeToString(sum[:])
	}
	answer, asked := []byte("MZ half"), 0
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		asked++
		if r.URL.Path != "/join/windows/installer.exe" {
			t.Errorf("asked %s", r.URL.Path)
		}
		_, _ = w.Write(answer)
	}))
	defer server.Close()
	defer func(previous time.Duration) { PrepareRetry = previous }(PrepareRetry)
	PrepareRetry = 0
	program := filepath.Join(t.TempDir(), installer.SetupProgram)
	a := &Agent{SetupProgram: program, client: channel.New(server.URL+"/agent", "agc_1.secret"), Log: log.New(io.Discard, "", 0)}
	keep := func(want string) string {
		a.keepSetupProgram(context.Background(), want)
		a.machine.work.Wait()
		data, _ := os.ReadFile(program)
		return string(data)
	}

	// Where the installer put no copy, or Symphony says none, there is nothing to replace.
	if got := keep(digest("MZ new")); got != "" || asked != 0 {
		t.Fatalf("%q, asked %d", got, asked)
	}
	old := string(served("MZ old"))
	if err := os.WriteFile(program, []byte(old), 0o755); err != nil {
		t.Fatal(err)
	}
	if got := keep(""); got != old || asked != 0 {
		t.Fatalf("%q, asked %d", got, asked)
	}

	if got := keep(digest("MZ new")); got != old || asked != 1 {
		t.Fatalf("half a download: %q, asked %d", got, asked)
	}
	answer = served("MZ another")
	if got := keep(digest("MZ new")); got != old || asked != 2 {
		t.Fatalf("another program: %q, asked %d", got, asked)
	}
	PrepareRetry = time.Hour
	a.machine.setup.next = time.Now().Add(time.Hour)
	if got := keep(digest("MZ new")); got != old || asked != 2 {
		t.Fatalf("before its next try: %q, asked %d", got, asked)
	}
	a.machine.setup.next = time.Time{}
	answer = served("MZ new")
	for range 2 {
		if got := keep(digest("MZ new")); got != string(answer) || asked != 3 {
			t.Fatalf("%q, asked %d", got, asked)
		}
	}
}
