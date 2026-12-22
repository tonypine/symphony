//go:build !windows && !darwin

package beneath

import (
	"errors"
	"time"
)

// Bound bounds a walk: Entries names at most (none when 0), until Until (none when zero). From, when set, is where a
// walk its bound stopped goes on (HandedOver.Next).
type Bound struct {
	Entries int
	Until   time.Time
	From    string
}

// HandedOver is what a walk gave, how many names it looked at, and the first it did not look at.
type HandedOver struct {
	Given  []string
	Looked int
	Next   string
}

// ErrBounded is a walk its bound stopped.
var ErrBounded = errors.New("the walk stopped at its bound")

// HandOver gives nothing off macOS: only a Mac's desktop user makes files in another user's home.
func (f *Folder) HandOver(from, uid, gid int, bound Bound) (HandedOver, error) {
	return HandedOver{}, nil
}
