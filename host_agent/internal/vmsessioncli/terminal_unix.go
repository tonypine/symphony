//go:build linux || darwin

package vmsessioncli

import (
	"os"
	"os/signal"
	"syscall"

	"golang.org/x/sys/unix"
)

// Console is the process's own terminal on its standard input.
type Console struct {
	resized chan struct{}
}

// NewConsole watches the terminal's size (SIGWINCH).
func NewConsole() *Console {
	console := &Console{resized: make(chan struct{}, 1)}
	signals := make(chan os.Signal, 1)
	signal.Notify(signals, syscall.SIGWINCH)
	go func() {
		for range signals {
			select {
			case console.resized <- struct{}{}:
			default:
			}
		}
	}()
	return console
}

// Size is the terminal's columns and rows; 80 x 24 when standard input is no terminal.
func (c *Console) Size() (int, int) {
	size, err := unix.IoctlGetWinsize(int(os.Stdin.Fd()), unix.TIOCGWINSZ)
	if err != nil || size.Col == 0 || size.Row == 0 {
		return 80, 24
	}
	return int(size.Col), int(size.Row)
}

// Raw puts the terminal in raw mode: every key goes to the shell, Ctrl-C included.
func (c *Console) Raw() (func(), error) {
	fd := int(os.Stdin.Fd())
	saved, err := unix.IoctlGetTermios(fd, getTermios)
	if err != nil {
		return nil, err
	}
	raw := *saved
	raw.Iflag &^= unix.IGNBRK | unix.BRKINT | unix.PARMRK | unix.ISTRIP | unix.INLCR | unix.IGNCR | unix.ICRNL | unix.IXON
	raw.Oflag &^= unix.OPOST
	raw.Lflag &^= unix.ECHO | unix.ECHONL | unix.ICANON | unix.ISIG | unix.IEXTEN
	raw.Cflag &^= unix.CSIZE | unix.PARENB
	raw.Cflag |= unix.CS8
	raw.Cc[unix.VMIN], raw.Cc[unix.VTIME] = 1, 0
	if err := unix.IoctlSetTermios(fd, setTermios, &raw); err != nil {
		return nil, err
	}
	return func() { _ = unix.IoctlSetTermios(fd, setTermios, saved) }, nil
}

// Resized is told each time the terminal's size changes.
func (c *Console) Resized() <-chan struct{} { return c.resized }
