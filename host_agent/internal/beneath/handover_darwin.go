//go:build darwin

package beneath

import (
	"errors"
	"fmt"
	"io/fs"
	"os"
	"path/filepath"
	"slices"
	"strings"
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
// folder's. A folder's contents are given before the folder. An immutable or append-only file (chflags uchg, uappnd)
// is made neither first, since either refuses its owner every change, its removal too; its other flags stay (a
// compressed file, UF_COMPRESSED, would read empty without its own).
//
// The walk looks at the names of each folder in order, at most bound.Entries of them, until bound.Until (when set):
// past either it stops and answers ErrBounded, with Next, the first name it did not look at. A walk whose Bound.From is
// that name goes on from there, so a folder too big for one walk is given in the walks that follow. An entry that
// cannot be opened (a socket, a name gone meanwhile) is passed over; the other failures are answered together, once
// every other entry was given.
func (f *Folder) HandOver(from, uid, gid int, bound Bound) (HandedOver, error) {
	var root unix.Stat_t
	if err := unix.Fstat(f.descriptor(), &root); err != nil {
		return HandedOver{}, f.failed("stat", ".", err)
	}
	walk := &handOver{from: from, uid: uid, gid: gid, device: root.Dev, bound: bound}
	err := walk.folder(f, "", splitPath(bound.From))
	if walk.next != "" {
		err = errors.Join(fmt.Errorf("%w: %d names looked at, the next %s", ErrBounded, walk.looked, walk.next), err)
	}
	return HandedOver{Given: walk.given, Looked: walk.looked, Next: walk.next}, err
}

// Bound bounds a walk: Entries names at most (none when 0), until Until (none when zero). From, when set, is where a
// walk its bound stopped goes on (HandedOver.Next): the names before it were looked at.
type Bound struct {
	Entries int
	Until   time.Time
	From    string
}

// HandedOver is what a walk gave, how many names it looked at, and Next, the first it did not look at when its bound
// stopped it ("" when it went through).
type HandedOver struct {
	Given  []string
	Looked int
	Next   string
}

// ErrBounded is a walk its bound stopped.
var ErrBounded = errors.New("the walk stopped at its bound")

// lockingFlags are the user flags that refuse an owner a change: immutable, append-only.
const lockingFlags = unix.UF_IMMUTABLE | unix.UF_APPEND

type handOver struct {
	from, uid, gid int
	device         int32
	bound          Bound
	looked         int
	next           string
	given          []string
}

// over says whether the bound stops the walk at path, noting it as the walk's next.
func (h *handOver) over(path string) bool {
	if h.next == "" && (h.bound.Entries > 0 && h.looked >= h.bound.Entries || !h.bound.Until.IsZero() && time.Now().After(h.bound.Until)) {
		h.next = path
	}
	return h.next != ""
}

// folder walks f, at in the walk; from is the rest of the path where the walk goes on (Bound.From), nil for all of it.
func (h *handOver) folder(f *Folder, at string, from []string) error {
	names, err := f.entries()
	if err != nil {
		return f.failed("read", ".", err)
	}
	slices.Sort(names)
	var errs []error
	for _, name := range names {
		within := []string(nil)
		if len(from) > 0 {
			if name < from[0] {
				continue
			}
			if name == from[0] {
				within = from[1:]
			}
			from = nil
		}
		path := filepath.Join(at, name)
		// A folder on the way to where the walk goes on was looked at by the walk before: it is not looked at again.
		if len(within) == 0 {
			if h.over(path) {
				break
			}
			h.looked++
		}
		errs = append(errs, h.entry(f, name, path, within))
	}
	return errors.Join(errs...)
}

func (h *handOver) entry(f *Folder, name, path string, from []string) error {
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
		errs = append(errs, h.folder(&Folder{entry}, path, from))
		// A folder the bound stopped in is given by the walk that ends it.
		if h.next != "" {
			return errors.Join(errs...)
		}
	}
	if int(opened.Uid) == h.from && (folder || opened.Nlink == 1) {
		if opened.Flags&lockingFlags != 0 {
			if err := unix.Fchflags(descriptor, int(opened.Flags&^lockingFlags)); err != nil {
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

// splitPath is a walk's path as its names, nil for "".
func splitPath(path string) []string {
	if path == "" {
		return nil
	}
	return strings.Split(filepath.Clean(path), string(filepath.Separator))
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
