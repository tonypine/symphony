//go:build linux || darwin

package vmsession

import (
	"context"
	"errors"
	"os"
	"os/exec"
	"os/user"
	"strconv"
	"strings"
	"sync"
	"syscall"
	"time"

	"golang.org/x/sys/unix"
)

// Supported says whether this VM opens live sessions: a Linux or a Mac's VM.
const Supported = true

// LoginShell starts user's login shell in a terminal of its own, sized cols x rows, in user's home, with no
// more of the agent's environment than a login gives: root's on a Linux VM, the operator's on a Mac's.
func LoginShell(account string) func(ctx context.Context, cols, rows int) (Terminal, error) {
	return func(_ context.Context, cols, rows int) (Terminal, error) {
		found, err := user.Lookup(account)
		if err != nil {
			return nil, err
		}
		shell := loginShellOf(found)
		pty, tty, err := openPTY()
		if err != nil {
			return nil, err
		}
		defer tty.Close()
		if err := setSize(pty, cols, rows); err != nil {
			pty.Close()
			return nil, err
		}
		uid, _ := strconv.ParseUint(found.Uid, 10, 32)
		gid, _ := strconv.ParseUint(found.Gid, 10, 32)
		command := exec.Command(shell)
		// A leading dash makes it a login shell, which reads the user's profile.
		command.Args = []string{"-" + shell[strings.LastIndex(shell, "/")+1:]}
		command.Dir = found.HomeDir
		command.Env = []string{
			"HOME=" + found.HomeDir, "USER=" + found.Username, "LOGNAME=" + found.Username, "SHELL=" + shell,
			"TERM=xterm-256color", "LANG=en_US.UTF-8", "PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:/opt/homebrew/bin",
		}
		command.Stdin, command.Stdout, command.Stderr = tty, tty, tty
		command.SysProcAttr = &syscall.SysProcAttr{Setsid: true, Setctty: true, Ctty: 0}
		if os.Getuid() == 0 && uint64(os.Getuid()) != uid {
			command.SysProcAttr.Credential = &syscall.Credential{Uid: uint32(uid), Gid: uint32(gid), Groups: groupsOf(found)}
		}
		if err := command.Start(); err != nil {
			pty.Close()
			return nil, err
		}
		terminal := &ptyTerminal{pty: pty, command: command, done: make(chan struct{})}
		go terminal.reap()
		return terminal, nil
	}
}

// loginShellOf is user's shell as the system knows it, /bin/sh when it knows none.
func loginShellOf(found *user.User) string {
	output, err := exec.Command("/usr/bin/getent", "passwd", found.Username).Output()
	if err == nil {
		fields := strings.Split(strings.TrimSpace(string(output)), ":")
		if len(fields) == 7 && fields[6] != "" {
			return fields[6]
		}
	}
	output, err = exec.Command("/usr/bin/dscl", ".", "-read", "/Users/"+found.Username, "UserShell").Output()
	if shell, ok := strings.CutPrefix(strings.TrimSpace(string(output)), "UserShell: "); err == nil && ok && shell != "" {
		return shell
	}
	return "/bin/sh"
}

func groupsOf(found *user.User) []uint32 {
	ids, _ := found.GroupIds()
	var groups []uint32
	for _, id := range ids {
		if number, err := strconv.ParseUint(id, 10, 32); err == nil {
			groups = append(groups, uint32(number))
		}
	}
	return groups
}

func setSize(pty *os.File, cols, rows int) error {
	return unix.IoctlSetWinsize(int(pty.Fd()), unix.TIOCSWINSZ, &unix.Winsize{Col: uint16(cols), Row: uint16(rows)})
}

// ptyTerminal is a shell in a pseudo-terminal.
type ptyTerminal struct {
	pty     *os.File
	command *exec.Cmd
	once    sync.Once
	status  int
	done    chan struct{}
}

func (t *ptyTerminal) reap() {
	err := t.command.Wait()
	t.status = 0
	var exit *exec.ExitError
	if errors.As(err, &exit) {
		if waited, ok := exit.Sys().(syscall.WaitStatus); ok && waited.Signaled() {
			t.status = 128 + int(waited.Signal())
		} else {
			t.status = exit.ExitCode()
		}
	}
	close(t.done)
	// What the shell left running may keep the terminal open: its end is the shell's.
	time.AfterFunc(2*time.Second, func() { t.pty.Close() })
}

func (t *ptyTerminal) Read(data []byte) (int, error)  { return t.pty.Read(data) }
func (t *ptyTerminal) Write(data []byte) (int, error) { return t.pty.Write(data) }
func (t *ptyTerminal) Resize(cols, rows int) error    { return setSize(t.pty, cols, rows) }

// Hangup sends the shell's session SIGHUP, as a closed terminal window does, and SIGKILL 5 seconds later.
func (t *ptyTerminal) Hangup() {
	t.once.Do(func() {
		pid := t.command.Process.Pid
		_ = syscall.Kill(-pid, syscall.SIGHUP)
		go func() {
			select {
			case <-t.done:
			case <-time.After(5 * time.Second):
				_ = syscall.Kill(-pid, syscall.SIGKILL)
			}
		}()
	})
}

func (t *ptyTerminal) Wait() int {
	<-t.done
	return t.status
}
