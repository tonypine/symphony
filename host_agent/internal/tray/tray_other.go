//go:build !windows

package tray

import "errors"

// Run is the tray icon, which only a Windows machine shows.
func Run(string) error {
	return errors.New("the tray icon runs on Windows only")
}
