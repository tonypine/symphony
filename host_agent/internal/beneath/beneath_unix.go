//go:build !windows

// Package beneath works in folders that someone other than the agent writes: a sandbox's, a user's home. A folder
// is opened, step by step and through no link, and what is made, given away or removed in it is so through what is
// open: never by its path again, which may name something else by then.
package beneath

import (
	"errors"
	"fmt"
	"io"
	"io/fs"
	"net"
	"os"
	"path/filepath"
	"slices"
	"strings"

	"golang.org/x/sys/unix"
)

// Folder is an open folder.
type Folder struct{ file *os.File }

// Open opens root, a folder only the agent's own user can swap (so it may be a link of the system's, as macOS's
// /tmp), then each of steps in the one before. A step that is a link, or anything else that is no folder, is an
// error, and so is one that is not there (fs.ErrNotExist).
func Open(root string, steps ...string) (*Folder, error) {
	descriptor, err := unix.Open(root, openFolder&^unix.O_NOFOLLOW, 0)
	if err != nil {
		return nil, &fs.PathError{Op: "open", Path: root, Err: err}
	}
	folder := &Folder{os.NewFile(uintptr(descriptor), root)}
	for _, step := range steps {
		next, err := folder.open(step)
		folder.Close()
		if err != nil {
			return nil, err
		}
		folder = next
	}
	return folder, nil
}

const openFolder = unix.O_RDONLY | unix.O_DIRECTORY | unix.O_NOFOLLOW | unix.O_CLOEXEC

func (f *Folder) open(name string) (*Folder, error) {
	if err := f.checkName(name); err != nil {
		return nil, err
	}
	descriptor, err := unix.Openat(f.descriptor(), name, openFolder, 0)
	if err != nil {
		if errors.Is(err, unix.ENOTDIR) || errors.Is(err, unix.ELOOP) {
			return nil, fmt.Errorf("%s is not a folder", f.path(name))
		}
		return nil, f.failed("open", name, err)
	}
	return &Folder{os.NewFile(uintptr(descriptor), f.path(name))}, nil
}

// Make opens the folder name, made (0700) when nothing is there.
func (f *Folder) Make(name string) (folder *Folder, made bool, err error) {
	if err := f.checkName(name); err != nil {
		return nil, false, err
	}
	err = unix.Mkdirat(f.descriptor(), name, 0o700)
	if err != nil && !errors.Is(err, fs.ErrExist) {
		return nil, false, f.failed("mkdir", name, err)
	}
	made = err == nil
	folder, err = f.open(name)
	return folder, made, err
}

// Create opens a new file, for the agent's user alone; a name already there is refused.
func (f *Folder) Create(name string) (*os.File, error) {
	if err := f.checkName(name); err != nil {
		return nil, err
	}
	descriptor, err := unix.Openat(f.descriptor(), name, unix.O_WRONLY|unix.O_CREAT|unix.O_EXCL|unix.O_NOFOLLOW|unix.O_CLOEXEC, 0o600)
	if err != nil {
		return nil, f.failed("create", name, err)
	}
	return os.NewFile(uintptr(descriptor), f.path(name)), nil
}

// Owner is the user the folder belongs to.
func (f *Folder) Owner() (int, error) {
	var status unix.Stat_t
	if err := unix.Fstat(f.descriptor(), &status); err != nil {
		return 0, f.failed("stat", ".", err)
	}
	return int(status.Uid), nil
}

// Read reads the file name, of limit bytes at most. It must be a plain file that belongs to one of owners (anyone
// when there are none) and has no other name: whoever writes in the folder may not own what a name there leads to.
func (f *Folder) Read(name string, owners []int, limit int64) ([]byte, error) {
	if err := f.checkName(name); err != nil {
		return nil, err
	}
	descriptor, err := unix.Openat(f.descriptor(), name, unix.O_RDONLY|unix.O_NOFOLLOW|unix.O_NONBLOCK|unix.O_CLOEXEC, 0)
	if err != nil {
		return nil, f.failed("open", name, err)
	}
	file := os.NewFile(uintptr(descriptor), f.path(name))
	defer file.Close()
	var status unix.Stat_t
	if err := unix.Fstat(descriptor, &status); err != nil {
		return nil, f.failed("stat", name, err)
	}
	switch {
	case status.Mode&unix.S_IFMT != unix.S_IFREG:
		return nil, fmt.Errorf("%s is not a file", file.Name())
	case status.Nlink != 1:
		return nil, fmt.Errorf("%s has another name", file.Name())
	case len(owners) > 0 && !slices.Contains(owners, int(status.Uid)):
		return nil, fmt.Errorf("%s belongs to user %d, not to %s", file.Name(), status.Uid, strings.Trim(fmt.Sprint(owners), "[]"))
	}
	contents, err := io.ReadAll(io.LimitReader(file, limit+1))
	if err == nil && int64(len(contents)) > limit {
		err = fmt.Errorf("%s is larger than %d bytes", file.Name(), limit)
	}
	if err != nil {
		return nil, err
	}
	return contents, nil
}

// Replace writes contents to name (0600), in place of what was there, once own gave the new file to its owner.
func (f *Folder) Replace(name string, contents []byte, own func(*os.File) error) error {
	next := name + ".next"
	if err := f.Remove(next); err != nil {
		return err
	}
	file, err := f.Create(next)
	if err != nil {
		return err
	}
	_, err = file.Write(contents)
	if err == nil {
		err = own(file)
	}
	if err = errors.Join(err, file.Close()); err == nil {
		if err = unix.Renameat(f.descriptor(), next, f.descriptor(), name); err == nil {
			return nil
		}
		err = f.failed("rename", name, err)
	}
	return errors.Join(err, f.Remove(next))
}

// Remove removes name, whatever it is but a folder; a link itself, not what it leads to. Nothing there is no error.
func (f *Folder) Remove(name string) error {
	if err := f.checkName(name); err != nil {
		return err
	}
	if err := unix.Unlinkat(f.descriptor(), name, 0); err != nil && !errors.Is(err, fs.ErrNotExist) {
		return f.failed("remove", name, err)
	}
	return nil
}

// File is the folder itself, for its owner to be changed.
func (f *Folder) File() *os.File { return f.file }

// Close closes the folder.
func (f *Folder) Close() error { return f.file.Close() }

func (f *Folder) descriptor() int { return int(f.file.Fd()) }

func (f *Folder) path(name string) string { return filepath.Join(f.file.Name(), name) }

func (f *Folder) failed(doing, name string, err error) error {
	return &fs.PathError{Op: doing, Path: f.path(name), Err: err}
}

func (f *Folder) checkName(name string) error {
	if name == "" || name == "." || name == ".." || strings.ContainsAny(name, "/\x00") {
		return fmt.Errorf("%q is no name in %s", name, f.file.Name())
	}
	return nil
}

// Listen listens on a Unix socket at path, in a folder someone else writes whose own folder is the agent's alone.
// The socket is made in that one, where ready gives it its owner or its mode, and only then moved to path, in place
// of what was there.
func Listen(path string, ready func(socket string) error) (net.Listener, error) {
	folder, name := filepath.Dir(path), filepath.Base(path)
	root := filepath.Dir(folder)
	into, err := Open(root, filepath.Base(folder))
	if err != nil {
		return nil, err
	}
	defer into.Close()
	// As long as path: a socket's path has room for about a hundred bytes.
	staged := filepath.Join(root, filepath.Base(folder)+"@"+name)
	if err := os.Remove(staged); err != nil && !errors.Is(err, fs.ErrNotExist) {
		return nil, err
	}
	listener, err := net.ListenUnix("unix", &net.UnixAddr{Name: staged, Net: "unix"})
	if err != nil {
		return nil, err
	}
	// Moved, it is no longer where the listener would remove it.
	listener.SetUnlinkOnClose(false)
	err = ready(staged)
	if err == nil {
		err = into.Remove(name)
	}
	if err == nil {
		if err = unix.Renameat(unix.AT_FDCWD, staged, into.descriptor(), name); err != nil {
			err = into.failed("move", name, err)
		}
	}
	if err != nil {
		listener.Close()
		_ = os.Remove(staged)
		return nil, err
	}
	return &movedListener{UnixListener: listener, path: path}, nil
}

// movedListener removes its socket where it was moved to.
type movedListener struct {
	*net.UnixListener
	path string
}

func (l *movedListener) Close() error {
	err := l.UnixListener.Close()
	if errors.Is(err, net.ErrClosed) {
		return err
	}
	folder := filepath.Dir(l.path)
	if from, openErr := Open(filepath.Dir(folder), filepath.Base(folder)); openErr == nil {
		_ = from.Remove(filepath.Base(l.path))
		from.Close()
	}
	return err
}
