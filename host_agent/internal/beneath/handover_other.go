//go:build !windows && !darwin

package beneath

// HandOver gives nothing off macOS: only a Mac's desktop user makes files in another user's home.
func (f *Folder) HandOver(from, uid, gid int) ([]string, error) {
	return nil, nil
}
