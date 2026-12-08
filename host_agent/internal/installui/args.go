package installui

// Mode is what one run of the installer does.
type Mode int

// The installer's modes.
const (
	// ModeInstall: the install window (no arguments: opened from the download or the Start menu).
	ModeInstall Mode = iota
	// ModeUninstall: copy the installer to the temporary folder and open the uninstall window from
	// there (Add/Remove Programs).
	ModeUninstall
	// ModeUninstallWindow: the uninstall window, from that copy.
	ModeUninstallWindow
	// ModeElevatedInstall and ModeElevatedUninstall: the steps run as administrator, hidden.
	ModeElevatedInstall
	ModeElevatedUninstall
)

// Invocation is a run of the installer: its mode, and for an elevated step the events file and
// whether the host VM goes too.
type Invocation struct {
	Mode   Mode
	Events string
	WithVM bool
}

// ParseArgs is the invocation args (the arguments after the program) ask for; anything else opens
// the install window.
func ParseArgs(args []string) Invocation {
	if len(args) == 0 {
		return Invocation{Mode: ModeInstall}
	}
	switch {
	case args[0] == ArgUninstall:
		return Invocation{Mode: ModeUninstall}
	case args[0] == ArgUninstallCopy:
		return Invocation{Mode: ModeUninstallWindow}
	case args[0] == ArgElevatedInstall && len(args) >= 2:
		return Invocation{Mode: ModeElevatedInstall, Events: args[1]}
	case args[0] == ArgElevatedUninstall && len(args) >= 2:
		return Invocation{Mode: ModeElevatedUninstall, Events: args[1], WithVM: len(args) >= 3 && args[2] == ArgWithVM}
	}
	return Invocation{Mode: ModeInstall}
}
