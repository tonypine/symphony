package usage

import "io/fs"

// onDisk is the file's length: no Windows host runs environments, so nothing is measured here.
func onDisk(info fs.FileInfo) uint64 { return uint64(info.Size()) }
