//go:build !windows

package runtimecache

import "github.com/tonypine/symphony/host_agent/internal/beneath"

// readMade reads the file name a fill made in folder, refused unless it is a plain file with no other name.
func readMade(folder, name string) ([]byte, error) {
	opened, err := beneath.Open(folder)
	if err != nil {
		return nil, err
	}
	defer opened.Close()
	return opened.Read(name, beneath.AnyOwner, maxVersionList)
}
