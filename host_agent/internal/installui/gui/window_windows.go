package gui

import (
	"runtime"
	"sync"
	"unsafe"

	"golang.org/x/sys/windows"
)

// Colours, as COLORREF (0x00BBGGRR): the Mac app's light tokens (tokens.css).
const (
	colorPrimary   = 0x001D1616 // --text-primary #16161d
	colorSecondary = 0x006E5C5C // --text-secondary #5c5c6e
	colorTertiary  = 0x00A89898 // --text-tertiary #9898a8
	colorWorking   = 0x00FF8C1D // --status-working #1d8cff
	colorDone      = 0x0057A918 // --status-done #18a957
	colorProblem   = 0x004C3AEC // --status-problem #ec3a4c
	colorYou       = 0x00008AF0 // --status-you #f08a00
	colorWhite     = 0x00FFFFFF // --surface-content
)

// window is one top-level window of standard controls, laid out in device-independent pixels.
type window struct {
	hwnd      uintptr
	instance  uintptr
	font      uintptr
	heading   uintptr
	dpi       int32
	brush     uintptr
	nextID    int
	colors    map[uintptr]uint32
	commands  map[int]func()
	onClose   func()
	onRefresh func()
}

// The one window of the process: the window procedure finds it here.
var (
	current     *window
	currentLock sync.Mutex
)

// newWindow makes a window titled title whose client area is width by height DIPs, centred on the
// screen; it shows once open runs.
func newWindow(title string, width, height int32) *window {
	runtime.LockOSThread()
	useVisualStyles()
	w := &window{nextID: 100, colors: map[uintptr]uint32{}, commands: map[int]func(){}}
	w.instance, _, _ = procGetModuleHandleW.Call(0)
	screen, _, _ := procGetDC.Call(0)
	dpi, _, _ := procGetDeviceCaps.Call(screen, logPixelsY)
	procReleaseDC.Call(0, screen)
	w.dpi = int32(dpi)
	if w.dpi == 0 {
		w.dpi = 96
	}
	w.font, w.heading = systemFonts()
	w.brush, _, _ = procCreateSolidBrush.Call(colorWhite)

	currentLock.Lock()
	current = w
	currentLock.Unlock()
	class := utf16("SymphonyAgentSetup")
	cursor, _, _ := procLoadCursorW.Call(0, idcArrow)
	icon, _, _ := procLoadIconW.Call(0, idiApplication)
	wc := wndClassEx{wndProc: windows.NewCallback(windowProc), instance: w.instance, cursor: cursor, icon: icon, iconSm: icon, background: w.brush, className: class}
	wc.size = uint32(unsafe.Sizeof(wc))
	procRegisterClassExW.Call(uintptr(unsafe.Pointer(&wc)))

	style := uintptr(wsOverlapped | wsCaption | wsSysMenu | wsMinimizeBox)
	frame := rect{right: w.scale(width), bottom: w.scale(height)}
	procAdjustWindowRectEx.Call(uintptr(unsafe.Pointer(&frame)), style, 0, 0)
	outerWidth, outerHeight := frame.right-frame.left, frame.bottom-frame.top
	screenWidth, _, _ := procGetSystemMetrics.Call(smCxScreen)
	screenHeight, _, _ := procGetSystemMetrics.Call(smCyScreen)
	x, y := (int32(screenWidth)-outerWidth)/2, (int32(screenHeight)-outerHeight)/2
	w.hwnd, _, _ = procCreateWindowExW.Call(0, uintptr(unsafe.Pointer(class)), uintptr(unsafe.Pointer(utf16(title))), style,
		uintptr(x), uintptr(y), uintptr(outerWidth), uintptr(outerHeight), 0, 0, w.instance, 0)
	return w
}

// systemFonts is Windows' message font (Segoe UI) and a larger, semibold one for the heading.
func systemFonts() (uintptr, uintptr) {
	var metrics nonClientMetrics
	metrics.size = uint32(unsafe.Sizeof(metrics))
	procSystemParametersInfoW.Call(spiNonClientMetrics, uintptr(metrics.size), uintptr(unsafe.Pointer(&metrics)), 0)
	font, _, _ := procCreateFontIndirectW.Call(uintptr(unsafe.Pointer(&metrics.messageFont)))
	heading := metrics.messageFont
	heading.height = heading.height * 3 / 2
	heading.weight = 600
	bold, _, _ := procCreateFontIndirectW.Call(uintptr(unsafe.Pointer(&heading)))
	return font, bold
}

func (w *window) scale(dips int32) int32 { return dips * w.dpi / 96 }

// control makes a child control of class at x, y, width, height DIPs, in text colour color.
func (w *window) control(class, text string, style uintptr, exStyle uintptr, x, y, width, height int32, color uint32) (uintptr, int) {
	w.nextID++
	return w.controlWithID(w.nextID, class, text, style, exStyle, x, y, width, height, color), w.nextID
}

// controlWithID is control with its command id.
func (w *window) controlWithID(id int, class, text string, style uintptr, exStyle uintptr, x, y, width, height int32, color uint32) uintptr {
	hwnd, _, _ := procCreateWindowExW.Call(exStyle, uintptr(unsafe.Pointer(utf16(class))), uintptr(unsafe.Pointer(utf16(text))),
		wsChild|wsVisible|style, uintptr(w.scale(x)), uintptr(w.scale(y)), uintptr(w.scale(width)), uintptr(w.scale(height)), w.hwnd, uintptr(id), w.instance, 0)
	sendMessage(hwnd, wmSetFont, w.font, 1)
	w.colors[hwnd] = color
	return hwnd
}

// label is a one-line text.
func (w *window) label(text string, x, y, width int32, color uint32, extra uintptr) uintptr {
	hwnd, _ := w.control("STATIC", text, ssNoPrefix|ssEndEllipsis|extra, 0, x, y, width, 20, color)
	return hwnd
}

// paragraph is text that wraps over the lines of height.
func (w *window) paragraph(x, y, width, height int32, color uint32) uintptr {
	hwnd, _ := w.control("STATIC", "", ssNoPrefix, 0, x, y, width, height, color)
	return hwnd
}

// headingLabel is the window's heading.
func (w *window) headingLabel(text string, x, y, width int32) uintptr {
	hwnd, _ := w.control("STATIC", text, ssNoPrefix, 0, x, y, width, 30, colorPrimary)
	sendMessage(hwnd, wmSetFont, w.heading, 1)
	return hwnd
}

// button is a push button with command id (idOK: the default, which Enter presses; idCancel:
// the one Escape presses); act runs when it is pressed.
func (w *window) button(id int, text string, x, y, width int32, act func()) uintptr {
	style := uintptr(wsTabStop | bsPushButton)
	if id == idOK {
		style = wsTabStop | bsDefPushButton
	}
	hwnd := w.controlWithID(id, "BUTTON", text, style, 0, x, y, width, 28, colorPrimary)
	w.commands[id] = act
	return hwnd
}

// checkBox is a check box, unticked; toggled runs when the person ticks or unticks it.
func (w *window) checkBox(text string, x, y, width int32, toggled func()) uintptr {
	hwnd, id := w.control("BUTTON", text, wsTabStop|bsAutoCheckBox, 0, x, y, width, 22, colorPrimary)
	w.commands[id] = toggled
	return hwnd
}

func checked(hwnd uintptr) bool { return sendMessage(hwnd, bmGetCheck, 0, 0) == 1 }

// edit is a one-line text field.
func (w *window) edit(x, y, width int32, style uintptr) uintptr {
	hwnd, _ := w.control("EDIT", "", wsTabStop|esAutoHScroll|style, wsExClient, x, y, width, 24, colorPrimary)
	return hwnd
}

// setColor changes a control's text colour.
func (w *window) setColor(hwnd uintptr, color uint32) {
	if w.colors[hwnd] != color {
		w.colors[hwnd] = color
		redraw(hwnd)
	}
}

// refresh has onRefresh run on the window's thread: safe from any goroutine.
func (w *window) refresh() { procPostMessageW.Call(w.hwnd, wmApp, 0, 0) }

// close closes the window, which ends open.
func (w *window) close() { procDestroyWindow.Call(w.hwnd) }

// open shows the window and runs its messages until it closes.
func (w *window) open() {
	procShowWindow.Call(w.hwnd, swShow)
	if w.onRefresh != nil {
		w.onRefresh()
	}
	var m msg
	for {
		result, _, _ := procGetMessageW.Call(uintptr(unsafe.Pointer(&m)), 0, 0, 0)
		if int32(result) <= 0 {
			return
		}
		// Tab between controls, Enter for the default button, Escape for Close.
		if handled, _, _ := procIsDialogMessageW.Call(w.hwnd, uintptr(unsafe.Pointer(&m))); handled != 0 {
			continue
		}
		procTranslateMessage.Call(uintptr(unsafe.Pointer(&m)))
		procDispatchMessageW.Call(uintptr(unsafe.Pointer(&m)))
	}
}

func windowProc(hwnd, message, wParam, lParam uintptr) uintptr {
	currentLock.Lock()
	w := current
	currentLock.Unlock()
	if w != nil {
		switch message {
		case wmCommand:
			id := int(wParam & 0xFFFF)
			if act := w.commands[id]; act != nil {
				act()
				return 0
			}
			if id == idCancel && w.onClose != nil {
				w.onClose()
				return 0
			}
		case wmCtlColorStatic:
			color, ok := w.colors[lParam]
			if !ok {
				color = colorPrimary
			}
			procSetTextColor.Call(wParam, uintptr(color))
			procSetBkColor.Call(wParam, colorWhite)
			return w.brush
		case wmApp:
			if w.onRefresh != nil {
				w.onRefresh()
			}
			return 0
		case wmClose:
			if w.onClose != nil {
				w.onClose()
			}
			return 0
		case wmDestroy:
			procPostQuitMessage.Call(0)
			return 0
		}
	}
	result, _, _ := procDefWindowProcW.Call(hwnd, message, wParam, lParam)
	return result
}
