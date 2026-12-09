package installui

import (
	"path/filepath"
	"strings"

	"github.com/tonypine/symphony/host_agent/internal/installer"
)

// UninstallKey is the agent's Add/Remove Programs entry under HKEY_LOCAL_MACHINE.
const UninstallKey = `Software\Microsoft\Windows\CurrentVersion\Uninstall\SymphonyAgent`

// The installer's arguments.
const (
	// ArgUninstall opens the uninstall window.
	ArgUninstall = "uninstall"
	// ArgUninstallCopy is the uninstall window started from a copy in the temporary folder, so the
	// agent's folder can go.
	ArgUninstallCopy = "uninstall-copy"
	// ArgElevatedInstall and ArgElevatedUninstall are the steps run as administrator, with the
	// events file's path after them (and ArgWithVM for an uninstall that removes the host VM).
	ArgElevatedInstall   = "elevated-install"
	ArgElevatedUninstall = "elevated-uninstall"
	ArgWithVM            = "with-vm"
)

// Value is one value of the entry: a string, or a DWORD when IsNumber.
type Value struct {
	Name     string
	Text     string
	Number   uint32
	IsNumber bool
}

// Entry is the values of the agent's Add/Remove Programs entry, for the agent installed in dir at
// version (left out when unknown): its uninstall runs the installer's copy there
// (installer.SetupProgram) with ArgUninstall.
func Entry(dir, version string) []Value {
	setup := filepath.Join(dir, installer.SetupProgram)
	values := []Value{
		{Name: "DisplayName", Text: "Symphony agent"},
		{Name: "Publisher", Text: "Symphony"},
		{Name: "InstallLocation", Text: dir},
		{Name: "DisplayIcon", Text: filepath.Join(dir, "symphony-agent.exe")},
		{Name: "UninstallString", Text: quoted(setup) + " " + ArgUninstall},
		{Name: "NoModify", Number: 1, IsNumber: true},
		{Name: "NoRepair", Number: 1, IsNumber: true},
	}
	if version = strings.TrimSpace(version); version != "" {
		values = append(values, Value{Name: "DisplayVersion", Text: version})
	}
	return values
}

func quoted(path string) string { return `"` + path + `"` }
