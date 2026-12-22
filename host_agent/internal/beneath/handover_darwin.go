//go:build darwin

package beneath

import (
	"errors"
	"io/fs"
	"os"
	"path/filepath"

	"golang.org/x/sys/unix"
)

// HandOver gives uid and gid everything in the folder, at any depth, that belongs to from: files, folders and links
// (the link itself, never what it leads to). It answers the paths it gave, from the folder.
//
// Whoever writes in the folder may swap any name in it at any moment, so nothing is given by its name: each entry is
// opened through no link (a link is opened as the link, O_SYMLINK), and what was opened is checked and given through
// its descriptor (fchown). A name swapped meanwhile is given only if what it is now passes the same checks. A file with
// another name (a hard link) is left as it is: that name may be outside the folder, someone else's file. A folder's
// contents are given before the folder, so while they are, a folder of from's is still only from's to change.
//
// An entry that cannot be opened (a socket, a name gone meanwhile) is passed over; the other failures are answered
// together, after every other entry was given.
func (f *Folder) HandOver(from, uid, gid int) ([]string, error) {
	var given []string
	err := f.handOver(from, uid, gid, "", &given)
	return given, err
}

func (f *Folder) handOver(from, uid, gid int, at string, given *[]string) error {
	entries, err := f.entries()
	if err != nil {
		return f.failed("read", ".", err)
	}
	var errs []error
	for _, name := range entries {
		path := filepath.Join(at, name)
		descriptor, err := unix.Openat(f.descriptor(), name, unix.O_RDONLY|unix.O_SYMLINK|unix.O_NONBLOCK|unix.O_CLOEXEC, 0)
		if err != nil {
			if !passedOver(err) {
				errs = append(errs, f.failed("open", name, err))
			}
			continue
		}
		entry := os.NewFile(uintptr(descriptor), f.path(name))
		var status unix.Stat_t
		if err := unix.Fstat(descriptor, &status); err != nil {
			entry.Close()
			errs = append(errs, f.failed("stat", name, err))
			continue
		}
		folder := status.Mode&unix.S_IFMT == unix.S_IFDIR
		if folder {
			errs = append(errs, (&Folder{entry}).handOver(from, uid, gid, path, given))
		}
		if int(status.Uid) == from && (folder || status.Nlink == 1) {
			if err := unix.Fchown(descriptor, uid, gid); err != nil {
				errs = append(errs, f.failed("chown", name, err))
			} else {
				*given = append(*given, path)
			}
		}
		entry.Close()
	}
	return errors.Join(errs...)
}

// entries are the names in the folder, read through its descriptor from the start.
func (f *Folder) entries() ([]string, error) {
	descriptor, err := unix.Dup(f.descriptor())
	if err != nil {
		return nil, err
	}
	listing := os.NewFile(uintptr(descriptor), f.file.Name())
	defer listing.Close()
	if _, err := listing.Seek(0, 0); err != nil {
		return nil, err
	}
	return listing.Readdirnames(-1)
}

// passedOver: what is not there any more, or cannot be opened at all (a socket), has nothing to give.
func passedOver(err error) bool {
	return errors.Is(err, fs.ErrNotExist) || errors.Is(err, unix.EOPNOTSUPP) || errors.Is(err, unix.ENXIO)
}
