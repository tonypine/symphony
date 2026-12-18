package usage

import (
	"context"
	"errors"
	"io/fs"
	"math"
	"path/filepath"
)

// measureStorage measures the disk under the volumes of containers. A service whose volumes could not all be read keeps
// its last figure, or none.
func (m *Meter) measureStorage(ctx context.Context, containers []container) {
	for _, one := range containers {
		if len(one.volumes) == 0 {
			continue
		}
		used, err := m.volumesSize(ctx, one.volumes)
		if ctx.Err() != nil {
			return
		}
		if errors.Is(err, errGone) {
			continue
		}
		m.storageFailures.tell("the storage of "+one.service, err)
		if err != nil {
			continue
		}
		m.mu.Lock()
		// Rounded up: a volume with anything in it is not empty.
		m.storage[one.service] = int(math.Ceil(float64(used) / (1 << 20)))
		m.mu.Unlock()
	}
}

func (m *Meter) volumesSize(ctx context.Context, volumes []string) (uint64, error) {
	var total uint64
	for _, volume := range volumes {
		folder, err := m.engine.mountpoint(ctx, volume)
		if err != nil {
			return 0, err
		}
		if folder == "" {
			return 0, errors.New("the volume " + volume + " is on no folder of the host")
		}
		used, err := diskUsed(ctx, folder)
		if err != nil {
			return 0, err
		}
		total += used
	}
	return total, nil
}

// diskUsed is the disk the files under folder take. A file that goes while it is walked, as a database's
// do, counts for nothing; a folder that is not there is an error.
func diskUsed(ctx context.Context, folder string) (uint64, error) {
	var total uint64
	err := filepath.WalkDir(folder, func(path string, entry fs.DirEntry, err error) error {
		if ctx.Err() != nil {
			return ctx.Err()
		}
		if err == nil {
			var info fs.FileInfo
			if info, err = entry.Info(); err == nil {
				total += onDisk(info)
			}
		}
		if path != folder && errors.Is(err, fs.ErrNotExist) {
			return nil
		}
		return err
	})
	return total, err
}
