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
// whether the host VM goes too, and as what the person was told it is.
type Invocation struct {
	Mode   Mode
	Events string
	VM     VMRemoval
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
		return Invocation{Mode: ModeElevatedUninstall, Events: args[1], VM: vmRemoval(args[2:])}
	}
	return Invocation{Mode: ModeInstall}
}

// vmRemoval reads the host VM's removal from what follows the events file; anything else keeps the VM.
func vmRemoval(args []string) VMRemoval {
	if len(args) < 2 || args[0] != ArgWithVM {
		return KeepVM
	}
	removal := VMRemoval{What: args[1]}
	if len(args) >= 3 {
		removal.Others = args[2]
	}
	switch removal.What {
	case RemoveNoVM.What, RemoveEmptyVM.What, EraseVM.What:
		return removal
	}
	return KeepVM
}
