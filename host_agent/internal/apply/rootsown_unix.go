//go:build !windows

package apply

import (
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"syscall"
)

// maxLinks is how many links a path may go through.
const maxLinks = 40

// adminGroup is macOS's administrators.
const adminGroup = 80

// writers says who, besides root, may write what the agent runs as root.
type writers struct {
	// adminFolder is Homebrew's: an administrator's to write, with everything in it. Empty for none.
	adminFolder string
	isAdmin     func(uid uint32) bool
}

// resolve is the file path leads to, when no one else can write it: neither the file, nor a link to it, nor
// any folder above one of them. A file with no such folder cannot be swapped between this look and its run.
func (w writers) resolve(path string) (string, error) {
	if !filepath.IsAbs(path) {
		return "", fmt.Errorf("%s is not an absolute path", path)
	}
	at, left, links := "/", strings.Split(path, "/"), 0
	if err := w.check(at); err != nil {
		return "", err
	}
	for len(left) > 0 {
		part := left[0]
		left = left[1:]
		switch part {
		case "", ".":
			continue
		case "..":
			at = filepath.Dir(at)
			continue
		}
		next := filepath.Join(at, part)
		info, err := os.Lstat(next)
		if err != nil {
			return "", err
		}
		if info.Mode()&os.ModeSymlink != 0 {
			if links++; links > maxLinks {
				return "", fmt.Errorf("%s goes through too many links", path)
			}
			target, err := os.Readlink(next)
			if err != nil {
				return "", err
			}
			if filepath.IsAbs(target) {
				at = "/"
			}
			left = append(strings.Split(target, "/"), left...)
			continue
		}
		if err := w.check(next); err != nil {
			return "", err
		}
		at = next
	}
	info, err := os.Lstat(at)
	if err != nil {
		return "", err
	}
	if !info.Mode().IsRegular() {
		return "", fmt.Errorf("%s is not a file", at)
	}
	return at, nil
}

func (w writers) check(path string) error {
	info, err := os.Lstat(path)
	if err != nil {
		return err
	}
	stat, ok := info.Sys().(*syscall.Stat_t)
	if !ok {
		return errors.New("who can write " + path + " is not known")
	}
	if !w.only(path, stat.Uid, stat.Gid, info.Mode().Perm()) {
		return fmt.Errorf("someone other than root can write %s", path)
	}
	return nil
}

// only says whether no one but root, or an administrator in adminFolder, can write path.
func (w writers) only(path string, uid, gid uint32, mode os.FileMode) bool {
	adminToo := w.adminFolder != "" && (path == w.adminFolder || strings.HasPrefix(path, w.adminFolder+"/"))
	switch {
	case uid != 0 && !(adminToo && w.isAdmin(uid)):
		return false
	case mode&0o020 != 0 && gid != 0 && !(adminToo && gid == adminGroup):
		return false
	}
	return mode&0o002 == 0
}
