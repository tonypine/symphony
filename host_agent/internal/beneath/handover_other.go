//go:build !windows && !darwin

package beneath

import (
	"errors"
	"time"
)

// Bound bounds a walk: Entries names at most (none when 0), until Until (none when zero).
type Bound struct {
	Entries int
	Until   time.Time
}

// ErrBounded is a walk its bound stopped.
var ErrBounded = errors.New("the walk stopped at its bound")

// HandOver gives nothing off macOS: only a Mac's desktop user makes files in another user's home.
func (f *Folder) HandOver(from, uid, gid int, bound Bound) ([]string, error) {
	return nil, nil
}
