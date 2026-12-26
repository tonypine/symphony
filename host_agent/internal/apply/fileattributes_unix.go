//go:build !windows

package apply

import (
	"errors"
	"os"
	"strings"

	"golang.org/x/sys/unix"
)

// attributePrefix begins the names of the attributes a program keeps on its files, as the file storage's server does. The
// others are the system's own (a security label, an access list), and a host's own to give.
const attributePrefix = "user."

// readFileAttributes are the extended attributes a program keeps on the file or folder at path.
func readFileAttributes(path string) (map[string]string, error) {
	names, err := readSized(func(into []byte) (int, error) { return unix.Llistxattr(path, into) })
	if err != nil {
		return nil, err
	}
	attributes := map[string]string{}
	for _, name := range strings.Split(string(names), "\x00") {
		if !strings.HasPrefix(name, attributePrefix) {
			continue
		}
		value, err := readSized(func(into []byte) (int, error) { return unix.Lgetxattr(path, name, into) })
		if err != nil {
			return nil, err
		}
		attributes[name] = string(value)
	}
	return attributes, nil
}

// readSized is what read gives, asked first for how long it is; one that grew in between is asked again.
func readSized(read func(into []byte) (int, error)) ([]byte, error) {
	for {
		size, err := read(nil)
		if err != nil || size == 0 {
			return nil, err
		}
		value := make([]byte, size)
		size, err = read(value)
		if errors.Is(err, unix.ERANGE) {
			continue
		}
		if err != nil {
			return nil, err
		}
		return value[:size], nil
	}
}

func setFileAttribute(path, name, value string) error {
	return unix.Lsetxattr(path, name, []byte(value), 0)
}

// setOwner gives path to the user and group it had, which only root can.
func setOwner(path string, uid, gid int) error {
	if os.Geteuid() != 0 {
		return nil
	}
	return os.Lchown(path, uid, gid)
}

// syncDisks returns once what was written is on the disk.
func syncDisks() { unix.Sync() }
