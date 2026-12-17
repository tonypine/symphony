package runtimecache

import (
	"os"
	"path/filepath"
)

// readMade reads the file name in folder: Windows runs no fill.
func readMade(folder, name string) ([]byte, error) { return os.ReadFile(filepath.Join(folder, name)) }
