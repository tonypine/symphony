package hyperv

import (
	"context"
	"io"
	"testing"

	"github.com/tonypine/symphony/host_agent/internal/console"
)

// PowerShell is started with no window on the person's screen, the script on its standard input.
func TestPowerShellStartsWithNoWindow(t *testing.T) {
	command := PowerShell{}.command(context.Background(), "Get-VM")
	if !console.Hidden(command) || command.Args[0] != "powershell.exe" {
		t.Fatalf("command = %+v", command)
	}
	if script, _ := io.ReadAll(command.Stdin); string(script) != "Get-VM" {
		t.Fatalf("stdin = %q", script)
	}
}
