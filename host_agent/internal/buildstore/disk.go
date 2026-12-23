//go:build unix

package buildstore

import (
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"sort"
	"strings"
	"syscall"
	"time"
)

const (
	// unusedAfter is how long a build or a branch's folders stay without a use.
	unusedAfter = 14 * 24 * time.Hour
	// minFreeBytes is the free space under which the least recently used go too.
	minFreeBytes = 20 << 30
	// abandonedAfter is when what a stopped job left half made is certain to have no maker.
	abandonedAfter = 6 * time.Hour
)

// FreeBytes is the free space of path's disk.
func FreeBytes(path string) (uint64, error) {
	var disk syscall.Statfs_t
	if err := syscall.Statfs(path, &disk); err != nil {
		return 0, err
	}
	return uint64(disk.Bavail) * uint64(disk.Bsize), nil
}

type keptPath struct {
	path string
	used time.Time
	lock string
}

// prune drops what no job used for long and, while the disk is short of space, the least recently used builds and branches'
// folders. A build another job is taking or making is left alone: its lock is held. A disk still short of space after it is
// named, since what fails next on a full disk seldom says so.
func (s Store) prune() {
	now := s.Now()
	kept := []keptPath{}
	for _, entry := range children(s.Dir) {
		name := filepath.Base(entry.path)
		switch {
		case strings.HasPrefix(name, ".making-"):
			if now.Sub(entry.used) > abandonedAfter {
				_ = os.RemoveAll(entry.path)
			}
		case !strings.HasPrefix(name, "."):
			entry.lock = filepath.Join(s.Dir, "."+name+".lock")
			kept = append(kept, entry)
		}
	}
	if s.KeptDir != "" {
		for _, place := range children(s.KeptDir) {
			kept = append(kept, children(place.path)...)
		}
	}
	sort.Slice(kept, func(one, other int) bool { return kept[one].used.Before(kept[other].used) })
	for _, entry := range kept {
		if now.Sub(entry.used) <= unusedAfter {
			free, err := s.FreeBytes(s.Dir)
			if err != nil || free >= minFreeBytes {
				return
			}
		}
		s.drop(entry)
	}
	if free, err := s.FreeBytes(s.Dir); err == nil && free < minFreeBytes {
		s.note("the disk has %d GB free, less than the %d GB a build may need, and no kept build is left to remove", free>>30, minFreeBytes>>30)
	}
}

func (s Store) drop(entry keptPath) {
	if entry.lock != "" {
		lock, held := tryAcquire(entry.lock, syscall.LOCK_EX)
		if !held {
			return
		}
		defer lock.release()
		defer os.Remove(entry.lock)
	}
	// The record goes first, so a drop stopped half way leaves no build that looks whole.
	_ = os.Remove(filepath.Join(entry.path, recordName))
	if err := os.RemoveAll(entry.path); err != nil {
		s.note("%s could not be removed: %v", entry.path, err)
	}
}

func children(dir string) []keptPath {
	entries, _ := os.ReadDir(dir)
	found := []keptPath{}
	for _, entry := range entries {
		if facts, err := entry.Info(); err == nil && facts.IsDir() {
			found = append(found, keptPath{path: filepath.Join(dir, entry.Name()), used: facts.ModTime()})
		}
	}
	return found
}

// fileLock is an flock(2) on a file of its own, which ends with the process that holds it.
type fileLock struct{ file *os.File }

func (l fileLock) release() { _ = l.file.Close() }

func acquire(path string, how int, onWait func()) (fileLock, error) {
	if lock, held := tryAcquire(path, how); held {
		return lock, nil
	}
	onWait()
	for {
		file, err := os.OpenFile(path, os.O_CREATE|os.O_RDWR, 0o644)
		if err != nil {
			return fileLock{}, err
		}
		for err = syscall.EINTR; err == syscall.EINTR; {
			err = syscall.Flock(int(file.Fd()), how)
		}
		if err != nil {
			file.Close()
			return fileLock{}, fmt.Errorf("%s: %w", path, err)
		}
		if stillAt(file, path) {
			return fileLock{file}, nil
		}
		file.Close()
	}
}

func tryAcquire(path string, how int) (fileLock, bool) {
	file, err := os.OpenFile(path, os.O_CREATE|os.O_RDWR, 0o644)
	if err != nil {
		return fileLock{}, false
	}
	if syscall.Flock(int(file.Fd()), how|syscall.LOCK_NB) != nil || !stillAt(file, path) {
		file.Close()
		return fileLock{}, false
	}
	return fileLock{file}, true
}

// stillAt says whether path is still the open file: a prune removes a lock's file with its build, and a lock on a removed
// file holds nobody back.
func stillAt(file *os.File, path string) bool {
	opened, err := file.Stat()
	if err != nil {
		return false
	}
	current, err := os.Stat(path)
	return err == nil && os.SameFile(opened, current)
}

// replaceWithCopy puts a copy of source at target: made beside it, then moved in.
func replaceWithCopy(source, target string) error {
	parent := filepath.Dir(target)
	if err := os.MkdirAll(parent, 0o755); err != nil {
		return err
	}
	making, err := os.MkdirTemp(parent, ".symphony-build-")
	if err != nil {
		return err
	}
	defer os.RemoveAll(making)
	copied := filepath.Join(making, "copy")
	if err := copyTree(source, copied); err != nil {
		return err
	}
	if err := os.RemoveAll(target); err != nil {
		return err
	}
	return os.Rename(copied, target)
}

// copyTree copies a file or folder with its links, modes and times, sharing the disk's blocks where the file system can.
func copyTree(source, target string) error {
	attempts := [][]string{{"-a", "--reflink=auto"}}
	if runtime.GOOS == "darwin" {
		attempts = [][]string{{"-cRp"}, {"-Rp"}}
	}
	var problem error
	for _, options := range attempts {
		output, err := exec.Command("/bin/cp", append(options, source, target)...).CombinedOutput()
		if err == nil {
			return nil
		}
		problem = fmt.Errorf("copying %s: %s", source, strings.TrimSpace(string(output)+" "+err.Error()))
		if err := os.RemoveAll(target); err != nil {
			return err
		}
	}
	return problem
}
