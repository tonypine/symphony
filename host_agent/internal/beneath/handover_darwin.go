//go:build darwin

package beneath

import (
	"errors"
	"fmt"
	"io/fs"
	"os"
	"path/filepath"
	"time"

	"golang.org/x/sys/unix"
)

// HandOver gives uid and gid everything in the folder, at any depth, that belongs to from: files, folders and links
// (the link itself, never what it leads to). It answers the paths it gave, from the folder.
//
// Whoever writes in the folder may swap any name in it at any moment, so nothing is given by its name. Each name is
// looked at first (fstatat, the link itself): only a folder, or an entry of from's, is opened, through no link (a link
// as the link, O_SYMLINK), and what was opened must be what was looked at (its device and inode) before it is given
// through its descriptor (fchown). A file with another name (a hard link) is left as it is: that name may be outside
// the folder, someone else's. Nothing on another device is looked into or given: a mount in the folder is not the
// folder's. A folder's contents are given before the folder. The user flags of what is given are cleared first: an
// immutable file (chflags uchg) would refuse its owner every change, its removal too.
//
// The walk looks at most bound.Entries names and ends at bound.Until (when set): past either it stops and answers
// ErrBounded with what it gave. An entry that cannot be opened (a socket, a name gone meanwhile) is passed over; the
// other failures are answered together, once every other entry was given.
func (f *Folder) HandOver(from, uid, gid int, bound Bound) ([]string, error) {
	var root unix.Stat_t
	if err := unix.Fstat(f.descriptor(), &root); err != nil {
		return nil, f.failed("stat", ".", err)
	}
	walk := &handOver{from: from, uid: uid, gid: gid, device: root.Dev, bound: bound}
	err := walk.folder(f, "")
	if walk.bounded {
		err = errors.Join(fmt.Errorf("%w: %d names looked at", ErrBounded, walk.looked), err)
	}
	return walk.given, err
}

// Bound bounds a walk: Entries names at most (none when 0), until Until (none when zero).
type Bound struct {
	Entries int
	Until   time.Time
}

// ErrBounded is a walk its bound stopped.
var ErrBounded = errors.New("the walk stopped at its bound")

type handOver struct {
	from, uid, gid int
	device         int32
	bound          Bound
	looked         int
	bounded        bool
	given          []string
}

func (h *handOver) over() bool {
	if h.bounded {
		return true
	}
	h.looked++
	h.bounded = h.bound.Entries > 0 && h.looked > h.bound.Entries || !h.bound.Until.IsZero() && time.Now().After(h.bound.Until)
	return h.bounded
}

func (h *handOver) folder(f *Folder, at string) error {
	names, err := f.entries()
	if err != nil {
		return f.failed("read", ".", err)
	}
	var errs []error
	for _, name := range names {
		if h.over() {
			break
		}
		errs = append(errs, h.entry(f, name, filepath.Join(at, name)))
	}
	return errors.Join(errs...)
}

func (h *handOver) entry(f *Folder, name, path string) error {
	var named unix.Stat_t
	if err := unix.Fstatat(f.descriptor(), name, &named, unix.AT_SYMLINK_NOFOLLOW); err != nil {
		if passedOver(err) {
			return nil
		}
		return f.failed("stat", name, err)
	}
	folder := named.Mode&unix.S_IFMT == unix.S_IFDIR
	mine := int(named.Uid) == h.from && (folder || named.Nlink == 1)
	if named.Dev != h.device || !folder && !mine {
		return nil
	}
	flags := unix.O_RDONLY | unix.O_NONBLOCK | unix.O_CLOEXEC | unix.O_SYMLINK
	if folder {
		flags = openFolder
	}
	descriptor, err := unix.Openat(f.descriptor(), name, flags, 0)
	if err != nil {
		if passedOver(err) || errors.Is(err, unix.ELOOP) || errors.Is(err, unix.ENOTDIR) {
			return nil
		}
		return f.failed("open", name, err)
	}
	entry := os.NewFile(uintptr(descriptor), f.path(name))
	defer entry.Close()
	var opened unix.Stat_t
	if err := unix.Fstat(descriptor, &opened); err != nil {
		return f.failed("stat", name, err)
	}
	// Swapped between the look and the open: not what was looked at, so nothing of it is given.
	if opened.Dev != named.Dev || opened.Ino != named.Ino {
		return nil
	}
	var errs []error
	if folder {
		errs = append(errs, h.folder(&Folder{entry}, path))
	}
	if int(opened.Uid) == h.from && (folder || opened.Nlink == 1) {
		if opened.Flags&unix.UF_SETTABLE != 0 {
			if err := unix.Fchflags(descriptor, int(opened.Flags&^unix.UF_SETTABLE)); err != nil {
				return errors.Join(append(errs, f.failed("chflags", name, err))...)
			}
		}
		if err := unix.Fchown(descriptor, h.uid, h.gid); err != nil {
			errs = append(errs, f.failed("chown", name, err))
		} else {
			h.given = append(h.given, path)
		}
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
