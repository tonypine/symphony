//go:build !windows

package macuser

import (
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strconv"
	"syscall"
)

// ExecAsUser is the agent's own `as-user <uid> <gid> -- <program> [arguments...]`: run as root
// (under `launchctl asuser`), it becomes the user, with its primary group and the groups it is a
// member of (userGroups), as a login does, and executes program with the environment it was given. The sandbox's runner and the desktop jobs start through it, so their
// variables pass from process to process and are never on a command line.
func ExecAsUser(args []string) error {
	uid, gid, argv, err := parseAsUser(args)
	if err != nil {
		return err
	}
	if err := userGroups(uid, gid); err != nil {
		return fmt.Errorf("as-user: groups: %w", err)
	}
	if err := syscall.Setgid(gid); err != nil {
		return fmt.Errorf("as-user: group: %w", err)
	}
	if err := syscall.Setuid(uid); err != nil {
		return fmt.Errorf("as-user: user: %w", err)
	}
	return syscall.Exec(argv[0], argv, os.Environ())
}

// parseAsUser reads `<uid> <gid> -- <program> [arguments...]`; root and a program by a relative
// path are refused.
func parseAsUser(args []string) (uid, gid int, argv []string, err error) {
	if len(args) < 4 || args[2] != "--" {
		return 0, 0, nil, errors.New("usage: as-user <uid> <gid> -- <program> [arguments...]")
	}
	uid, err = strconv.Atoi(args[0])
	if err != nil || uid <= 0 {
		return 0, 0, nil, fmt.Errorf("as-user: %q is not a user's id", args[0])
	}
	gid, err = strconv.Atoi(args[1])
	if err != nil || gid < 0 {
		return 0, 0, nil, fmt.Errorf("as-user: %q is not a group's id", args[1])
	}
	argv = args[3:]
	if !filepath.IsAbs(argv[0]) {
		return 0, 0, nil, fmt.Errorf("as-user: %q is not an absolute path", argv[0])
	}
	return uid, gid, argv, nil
}
