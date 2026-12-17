package gui

import (
	"os"
	"path/filepath"
	"unsafe"

	"golang.org/x/sys/windows"
)

var (
	user32   = windows.NewLazySystemDLL("user32.dll")
	gdi32    = windows.NewLazySystemDLL("gdi32.dll")
	kernel32 = windows.NewLazySystemDLL("kernel32.dll")
	comctl32 = windows.NewLazySystemDLL("comctl32.dll")

	procRegisterClassExW              = user32.NewProc("RegisterClassExW")
	procCreateWindowExW               = user32.NewProc("CreateWindowExW")
	procDefWindowProcW                = user32.NewProc("DefWindowProcW")
	procGetMessageW                   = user32.NewProc("GetMessageW")
	procTranslateMessage              = user32.NewProc("TranslateMessage")
	procDispatchMessageW              = user32.NewProc("DispatchMessageW")
	procIsDialogMessageW              = user32.NewProc("IsDialogMessageW")
	procPostQuitMessage               = user32.NewProc("PostQuitMessage")
	procPostMessageW                  = user32.NewProc("PostMessageW")
	procSendMessageW                  = user32.NewProc("SendMessageW")
	procShowWindow                    = user32.NewProc("ShowWindow")
	procSetWindowTextW                = user32.NewProc("SetWindowTextW")
	procGetWindowTextW                = user32.NewProc("GetWindowTextW")
	procGetWindowTextLengthW          = user32.NewProc("GetWindowTextLengthW")
	procEnableWindow                  = user32.NewProc("EnableWindow")
	procDestroyWindow                 = user32.NewProc("DestroyWindow")
	procLoadCursorW                   = user32.NewProc("LoadCursorW")
	procLoadIconW                     = user32.NewProc("LoadIconW")
	procSystemParametersInfoW         = user32.NewProc("SystemParametersInfoW")
	procGetSystemMetrics              = user32.NewProc("GetSystemMetrics")
	procAdjustWindowRectEx            = user32.NewProc("AdjustWindowRectEx")
	procSetFocus                      = user32.NewProc("SetFocus")
	procInvalidateRect                = user32.NewProc("InvalidateRect")
	procGetDC                         = user32.NewProc("GetDC")
	procReleaseDC                     = user32.NewProc("ReleaseDC")
	procSetProcessDpiAwarenessContext = user32.NewProc("SetProcessDpiAwarenessContext")
	procSetProcessDPIAware            = user32.NewProc("SetProcessDPIAware")
	procMessageBoxW                   = user32.NewProc("MessageBoxW")

	procCreateFontIndirectW = gdi32.NewProc("CreateFontIndirectW")
	procCreateSolidBrush    = gdi32.NewProc("CreateSolidBrush")
	procSetTextColor        = gdi32.NewProc("SetTextColor")
	procSetBkColor          = gdi32.NewProc("SetBkColor")
	procGetDeviceCaps       = gdi32.NewProc("GetDeviceCaps")

	procGetModuleHandleW = kernel32.NewProc("GetModuleHandleW")
	procCreateActCtxW    = kernel32.NewProc("CreateActCtxW")
	procActivateActCtx   = kernel32.NewProc("ActivateActCtx")

	procInitCommonControlsEx = comctl32.NewProc("InitCommonControlsEx")
)

// Window styles, messages and the rest of Win32's numbers used here.
const (
	wsOverlapped  = 0x00000000
	wsCaption     = 0x00C00000
	wsSysMenu     = 0x00080000
	wsMinimizeBox = 0x00020000
	wsChild       = 0x40000000
	wsVisible     = 0x10000000
	wsTabStop     = 0x00010000
	wsExClient    = 0x00000200

	esAutoHScroll = 0x0080
	esUppercase   = 0x0008
	esReadOnly    = 0x0800

	ssRight       = 0x0002
	ssNoPrefix    = 0x0080
	ssEndEllipsis = 0x4000

	bsPushButton    = 0x0000
	bsDefPushButton = 0x0001
	bsAutoCheckBox  = 0x0003

	wmDestroy        = 0x0002
	wmClose          = 0x0010
	wmSetFont        = 0x0030
	wmCommand        = 0x0111
	wmCtlColorStatic = 0x0138
	wmApp            = 0x8000
	bmGetCheck       = 0x00F0
	bmSetStyle       = 0x00F4
	emLimitText      = 0x00C5
	emSetReadOnly    = 0x00CF
	emSetCueBanner   = 0x1501

	idOK     = 1
	idCancel = 2
	idAction = 3

	swHide = 0
	swShow = 5

	colorWindow         = 5
	idcArrow            = 32512
	idiApplication      = 32512
	spiNonClientMetrics = 0x0029
	logPixelsY          = 90
	smCxScreen          = 0
	smCyScreen          = 1
	mbIconError         = 0x10

	iccStandardClasses = 0x00004000
)

type wndClassEx struct {
	size       uint32
	style      uint32
	wndProc    uintptr
	clsExtra   int32
	wndExtra   int32
	instance   uintptr
	icon       uintptr
	cursor     uintptr
	background uintptr
	menuName   *uint16
	className  *uint16
	iconSm     uintptr
}

type point struct{ x, y int32 }

type msg struct {
	hwnd    uintptr
	message uint32
	wParam  uintptr
	lParam  uintptr
	time    uint32
	pt      point
	private uint32
}

type rect struct{ left, top, right, bottom int32 }

type logFont struct {
	height, width, escapement, orientation, weight      int32
	italic, underline, strikeOut, charSet, outPrecision byte
	clipPrecision, quality, pitchAndFamily              byte
	faceName                                            [32]uint16
}

type nonClientMetrics struct {
	size                                   uint32
	borderWidth, scrollWidth, scrollHeight int32
	captionWidth, captionHeight            int32
	captionFont                            logFont
	smCaptionWidth, smCaptionHeight        int32
	smCaptionFont                          logFont
	menuWidth, menuHeight                  int32
	menuFont, statusFont, messageFont      logFont
	paddedBorderWidth                      int32
}

type actCtx struct {
	size                  uint32
	flags                 uint32
	source                *uint16
	processorArchitecture uint16
	langID                uint16
	assemblyDirectory     *uint16
	resourceName          *uint16
	applicationName       *uint16
	module                uintptr
}

type initCommonControls struct {
	size uint32
	icc  uint32
}

// manifest asks for common controls 6, the controls with Windows' visual styles.
const manifest = `<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<assembly xmlns="urn:schemas-microsoft-com:asm.v1" manifestVersion="1.0">
  <dependency><dependentAssembly>
    <assemblyIdentity type="win32" name="Microsoft.Windows.Common-Controls" version="6.0.0.0" processorArchitecture="*" publicKeyToken="6595b64144ccf1df" language="*"/>
  </dependentAssembly></dependency>
</assembly>`

// useVisualStyles activates common controls 6 for this thread's windows, from a manifest written
// to the temporary folder (a program built without resources has none of its own), and makes the
// process DPI aware so its text is sharp.
func useVisualStyles() {
	// DPI_AWARENESS_CONTEXT_SYSTEM_AWARE is -2; Windows before 10 1703 has only SetProcessDPIAware.
	if procSetProcessDpiAwarenessContext.Find() == nil {
		systemAware := ^uintptr(1)
		procSetProcessDpiAwarenessContext.Call(systemAware)
	} else {
		procSetProcessDPIAware.Call()
	}
	path := filepath.Join(os.TempDir(), "symphony-agent-setup.manifest")
	if err := os.WriteFile(path, []byte(manifest), 0o644); err == nil {
		source, _ := windows.UTF16PtrFromString(path)
		context := actCtx{source: source}
		context.size = uint32(unsafe.Sizeof(context))
		if handle, _, _ := procCreateActCtxW.Call(uintptr(unsafe.Pointer(&context))); handle != uintptr(windows.InvalidHandle) {
			var cookie uintptr
			procActivateActCtx.Call(handle, uintptr(unsafe.Pointer(&cookie)))
		}
	}
	controls := initCommonControls{icc: iccStandardClasses}
	controls.size = uint32(unsafe.Sizeof(controls))
	procInitCommonControlsEx.Call(uintptr(unsafe.Pointer(&controls)))
}

func utf16(text string) *uint16 {
	pointer, _ := windows.UTF16PtrFromString(text)
	return pointer
}

func sendMessage(hwnd uintptr, message uint32, wParam, lParam uintptr) uintptr {
	result, _, _ := procSendMessageW.Call(hwnd, uintptr(message), wParam, lParam)
	return result
}

func setText(hwnd uintptr, text string) {
	if getText(hwnd) != text {
		procSetWindowTextW.Call(hwnd, uintptr(unsafe.Pointer(utf16(text))))
	}
}

func getText(hwnd uintptr) string {
	length, _, _ := procGetWindowTextLengthW.Call(hwnd)
	buffer := make([]uint16, length+1)
	procGetWindowTextW.Call(hwnd, uintptr(unsafe.Pointer(&buffer[0])), length+1)
	return windows.UTF16ToString(buffer)
}

func enable(hwnd uintptr, on bool) {
	value := uintptr(0)
	if on {
		value = 1
	}
	procEnableWindow.Call(hwnd, value)
}

func show(hwnd uintptr, on bool) {
	command := uintptr(swHide)
	if on {
		command = swShow
	}
	procShowWindow.Call(hwnd, command)
}

func redraw(hwnd uintptr) { procInvalidateRect.Call(hwnd, 0, 1) }

// alert is a message box for an error before any window opens.
func alert(text string) {
	procMessageBoxW.Call(0, uintptr(unsafe.Pointer(utf16(text))), uintptr(unsafe.Pointer(utf16("Symphony"))), mbIconError)
}

func uintptrOf(pointer *uint16) uintptr { return uintptr(unsafe.Pointer(pointer)) }

func boolean(value bool) uintptr {
	if value {
		return 1
	}
	return 0
}
