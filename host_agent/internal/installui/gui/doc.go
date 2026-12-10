// Package gui is the installer's native Windows windows, in Win32 through golang.org/x/sys/windows:
// standard controls (static text, an edit field, buttons, a check box) in the system's message
// font, with common controls 6 (visual styles) from an activation context made at start, so the
// program needs no manifest resource and builds from any platform with GOOS=windows. Colours are
// the Mac app's text, surface and status colours, read from tokens.css (colors.go); everything else
// is Windows' own. What the windows show and do is decided in installui; this package only draws
// it. Only the colours build elsewhere.
package gui
