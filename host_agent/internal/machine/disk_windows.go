package machine

import (
	"os"

	"golang.org/x/sys/windows"
)

// disk is the size of the volume holding path ("/": the system drive) and how much of it is used,
// in bytes.
func disk(path string) (total, used uint64, ok bool) {
	if path == "/" {
		path = os.Getenv("SystemDrive") + `\`
	}
	name, err := windows.UTF16PtrFromString(path)
	if err != nil {
		return 0, 0, false
	}
	var available, free uint64
	if err := windows.GetDiskFreeSpaceEx(name, &available, &total, &free); err != nil {
		return 0, 0, false
	}
	return total, total - free, true
}

// AllocatedBytes is what the file of info takes of the disk, counted as its whole size.
func AllocatedBytes(info os.FileInfo) int64 { return info.Size() }

// MountedUse is false: a Windows machine mounts no job's disk.
func MountedUse(string) (FileSystemUse, bool) { return FileSystemUse{}, false }
