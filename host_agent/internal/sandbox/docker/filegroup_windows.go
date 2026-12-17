package docker

import "os"

// fileGroup is the group that owns a file: Windows has none a container takes.
func fileGroup(os.FileInfo) (uint32, bool) { return 0, false }
