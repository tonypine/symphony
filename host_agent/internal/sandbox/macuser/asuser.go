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

// ExecAsUser is the agent's own `as-user <uid> <gid> [--dir <folder>] -- <program> [arguments...]`: run as root
// (under `launchctl asuser`), it becomes the user, with its primary group and the groups it is a member of
// (userGroups), as a login does, changes into folder as the user, and executes program with the environment it was
// given. The sandbox's runner and the desktop jobs start through it, so their variables pass from process to process
// and are never on a command line. The folder is entered only once it is the user, so a folder swapped for a link
// after it was checked leads the command nowhere the user may not go (another sandbox's home): root, which would
// follow the link anywhere, never enters it.
func ExecAsUser(args []string) error {
	uid, gid, dir, argv, err := parseAsUser(args)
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
	if dir != "" {
		if err := syscall.Chdir(dir); err != nil {
			return fmt.Errorf("as-user: the folder %s: %w", dir, err)
		}
	}
	return syscall.Exec(argv[0], argv, os.Environ())
}

// parseAsUser reads `<uid> <gid> [--dir <folder>] -- <program> [arguments...]`; root, and a folder or a program by a
// relative path, are refused.
func parseAsUser(args []string) (uid, gid int, dir string, argv []string, err error) {
	usage := errors.New("usage: as-user <uid> <gid> [--dir <folder>] -- <program> [arguments...]")
	if len(args) < 4 {
		return 0, 0, "", nil, usage
	}
	uid, err = strconv.Atoi(args[0])
	if err != nil || uid <= 0 {
		return 0, 0, "", nil, fmt.Errorf("as-user: %q is not a user's id", args[0])
	}
	gid, err = strconv.Atoi(args[1])
	if err != nil || gid < 0 {
		return 0, 0, "", nil, fmt.Errorf("as-user: %q is not a group's id", args[1])
	}
	rest := args[2:]
	if rest[0] == "--dir" {
		if len(rest) < 4 || !filepath.IsAbs(rest[1]) {
			return 0, 0, "", nil, fmt.Errorf("as-user: --dir takes a folder by its absolute path: %w", usage)
		}
		dir, rest = rest[1], rest[2:]
	}
	if len(rest) < 2 || rest[0] != "--" {
		return 0, 0, "", nil, usage
	}
	argv = rest[1:]
	if !filepath.IsAbs(argv[0]) {
		return 0, 0, "", nil, fmt.Errorf("as-user: %q is not an absolute path", argv[0])
	}
	return uid, gid, dir, argv, nil
}

// asUserIn is the arguments after the agent's `as-user` that run a program as uid and gid in folder (ExecAsUser),
// "--" last: the program and its arguments follow. A command started so is given "/" as its own folder: root never enters
// folder.
func asUserIn(uid, gid, folder string) []string {
	return []string{uid, gid, "--dir", folder, "--"}
}
