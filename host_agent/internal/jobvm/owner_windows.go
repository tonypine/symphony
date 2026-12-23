package jobvm

import "io/fs"

// rootSetUID is false: a Windows machine has no job VMs.
func rootSetUID(fs.FileInfo) bool { return false }
