package jobvm

import (
	"context"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strings"
)

// cacheVolumeName is the name of the cache disk's volume, which macOS mounts at CacheVolume.
const cacheVolumeName = "SymphonyCache"

// cacheDisk is repository's cache disk on the Mac.
func (m *Machine) cacheDisk(repository string) string {
	return filepath.Join(m.Dir, "job-caches", repository+".img")
}

// ensureCacheDisk is repository's cache disk, made when the Mac has none: a raw sparse image of sizeGB, formatted APFS
// on the Mac, as a disk formatted inside a VM is not mounted by the next one. It is made beside its place and moved in
// once formatted, so a disk there is whole.
func (m *Machine) ensureCacheDisk(ctx context.Context, repository string, sizeGB int) (string, error) {
	disk := m.cacheDisk(repository)
	if _, err := os.Stat(disk); err == nil {
		return disk, nil
	}
	if err := os.MkdirAll(filepath.Dir(disk), 0o700); err != nil {
		return "", fmt.Errorf("the job VMs' cache disks: %w", err)
	}
	partial := disk + ".partial"
	if err := m.makeCacheDisk(ctx, partial, sizeGB); err != nil {
		return "", errors.Join(fmt.Errorf("The cache disk of %s could not be made: %w", repository, err), removeIfThere(partial))
	}
	if err := os.Rename(partial, disk); err != nil {
		return "", fmt.Errorf("The cache disk of %s could not be made: %w", repository, err)
	}
	return disk, nil
}

func (m *Machine) makeCacheDisk(ctx context.Context, path string, sizeGB int) error {
	file, err := os.OpenFile(path, os.O_RDWR|os.O_CREATE|os.O_TRUNC, 0o600)
	if err != nil {
		return err
	}
	err = file.Truncate(int64(sizeGB) << 30)
	if closeErr := file.Close(); err == nil {
		err = closeErr
	}
	if err != nil {
		return err
	}
	attached, err := m.Run.Run(ctx, nil, m.Hdiutil, "attach", "-nomount", "-imagekey", "diskimage-class=CRawDiskImage", path)
	if err != nil {
		return err
	}
	device := ""
	for _, field := range strings.Fields(attached) {
		if strings.HasPrefix(field, "/dev/disk") {
			device = field
			break
		}
	}
	if device == "" {
		return fmt.Errorf("hdiutil attach named no device: %s", tail(attached, 500))
	}
	_, eraseErr := m.Run.Run(ctx, nil, m.Diskutil, "eraseDisk", "APFS", cacheVolumeName, "GPT", device)
	_, detachErr := m.Run.Run(context.WithoutCancel(ctx), nil, m.Hdiutil, "detach", device)
	return errors.Join(eraseErr, detachErr)
}

func removeIfThere(path string) error {
	if err := os.Remove(path); err != nil && !errors.Is(err, os.ErrNotExist) {
		return err
	}
	return nil
}
