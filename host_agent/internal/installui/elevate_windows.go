package installui

import (
	"context"
	"errors"
	"os"
	"runtime"
	"strings"
	"syscall"
	"time"
	"unsafe"

	"golang.org/x/sys/windows"
)

var (
	shell32                 = windows.NewLazySystemDLL("shell32.dll")
	procShellExecuteExW     = shell32.NewProc("ShellExecuteExW")
	procGetForegroundWindow = windows.NewLazySystemDLL("user32.dll").NewProc("GetForegroundWindow")
	errNotAdministrator     = errors.New("Windows did not give the installer administrator rights. Try again and answer Yes.")
	errorCancelled          = syscall.Errno(1223) // ERROR_CANCELLED: the person answered No.
)

// shellExecuteInfo is SHELLEXECUTEINFOW.
type shellExecuteInfo struct {
	size          uint32
	mask          uint32
	window        uintptr
	verb          *uint16
	file          *uint16
	parameters    *uint16
	directory     *uint16
	show          int32
	instApp       uintptr
	idList        uintptr
	class         *uint16
	classKey      uintptr
	hotKey        uint32
	iconOrMonitor uintptr
	process       windows.Handle
}

const (
	seeMaskNoCloseProcess = 0x00000040
	seeMaskNoAsync        = 0x00000100
	swHide                = 0
)

// runElevated starts program with args as administrator, hidden (it opens no window of its own),
// and answers its process: Windows asks the person once (UAC), over the window in front (the
// installer's, whose Install was just pressed).
func runElevated(program string, args []string) (windows.Handle, error) {
	// The shell may hand the request to COM: this thread is initialised for it, and stays this one.
	runtime.LockOSThread()
	defer runtime.UnlockOSThread()
	if err := windows.CoInitializeEx(0, windows.COINIT_APARTMENTTHREADED|windows.COINIT_DISABLE_OLE1DDE); err == nil {
		defer windows.CoUninitialize()
	}
	quoted := make([]string, len(args))
	for i, arg := range args {
		quoted[i] = windows.EscapeArg(arg)
	}
	verb, _ := windows.UTF16PtrFromString("runas")
	file, err := windows.UTF16PtrFromString(program)
	if err != nil {
		return 0, err
	}
	parameters, err := windows.UTF16PtrFromString(strings.Join(quoted, " "))
	if err != nil {
		return 0, err
	}
	owner, _, _ := procGetForegroundWindow.Call()
	info := shellExecuteInfo{mask: seeMaskNoCloseProcess | seeMaskNoAsync, window: owner, verb: verb, file: file, parameters: parameters, show: swHide}
	info.size = uint32(unsafe.Sizeof(info))
	if ok, _, callErr := procShellExecuteExW.Call(uintptr(unsafe.Pointer(&info))); ok == 0 {
		if errors.Is(callErr, errorCancelled) {
			return 0, errNotAdministrator
		}
		return 0, callErr
	}
	if info.process == 0 {
		return 0, errors.New("Windows started no installer process.")
	}
	return info.process, nil
}

// elevated runs the installer at self as administrator with step and its arguments, and follows
// the events it appends to a file in the person's temporary folder until it exits.
func elevated(ctx context.Context, self, step string, extra []string, report func(Event)) error {
	file, err := os.CreateTemp("", "symphony-agent-*.events")
	if err != nil {
		return err
	}
	path := file.Name()
	file.Close()
	defer os.Remove(path)
	process, err := runElevated(self, append([]string{step, path}, extra...))
	if err != nil {
		return err
	}
	defer windows.CloseHandle(process)
	ended := make(chan struct{})
	go func() {
		_, _ = windows.WaitForSingleObject(process, windows.INFINITE)
		close(ended)
	}()
	return Follow(ctx, &Tail{Path: path}, ended, 300*time.Millisecond, report)
}

// ElevatedInstaller is the install the window runs: the installer at self, as administrator.
func ElevatedInstaller(self string) Installer {
	return func(ctx context.Context, report func(Event)) error {
		return elevated(ctx, self, ArgElevatedInstall, nil, report)
	}
}

// ElevatedUninstaller is the uninstall the window runs: the installer at self, as administrator.
func ElevatedUninstaller(self string) Uninstaller {
	return func(ctx context.Context, vm VMRemoval, report func(Event)) error {
		var extra []string
		if vm != KeepVM {
			extra = []string{ArgWithVM, vm.What}
			if vm.Others != "" {
				extra = append(extra, vm.Others)
			}
		}
		return elevated(ctx, self, ArgElevatedUninstall, extra, report)
	}
}
