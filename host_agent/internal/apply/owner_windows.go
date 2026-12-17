package apply

import "io/fs"

// owner is nobody on Windows, which runs no environment.
func owner(fs.FileInfo) (uid, gid int) { return -1, -1 }
