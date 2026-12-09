// Package installui is what the installer's window shows and does, decided here on every platform
// so it is tested anywhere: the pairing code a person types (ParseCode), the steps of joining
// (Steps), read from the installed agent's own status page and never decided here, the messages
// the elevated install sends the window (Event), the window's flow (Flow), the Add/Remove Programs
// entry (Entry) and what an uninstall removes (Plan). The window itself is internal/installui/gui.
package installui

import (
	"errors"
	"strings"
)

// codeAlphabet is the characters of a pairing code: no 0/O, 1/I/L (Symphony's Pairing).
const codeAlphabet = "ABCDEFGHJKMNPQRSTUVWXYZ23456789"

// codeLength is a pairing code's characters, the dash aside.
const codeLength = 8

// ErrBadCode is a code that is not one Symphony mints.
var ErrBadCode = errors.New("A code is 8 letters and digits, like B9QT-AK8C.")

// ParseCode is the pairing code in text as Symphony shows it (XXXX-XXXX): any case, spaces and
// dashes anywhere.
func ParseCode(text string) (string, error) {
	var code strings.Builder
	for _, r := range strings.ToUpper(text) {
		switch {
		case r == '-' || r == ' ' || r == '\t':
		case strings.ContainsRune(codeAlphabet, r):
			code.WriteRune(r)
		default:
			return "", ErrBadCode
		}
	}
	if code.Len() != codeLength {
		return "", ErrBadCode
	}
	return code.String()[:4] + "-" + code.String()[4:], nil
}
