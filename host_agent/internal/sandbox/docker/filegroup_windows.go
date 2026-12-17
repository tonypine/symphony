package docker

import (
	"errors"
	"os"
)

// userOfProcess is not known on Windows, whose agent has no sandbox.
func userOfProcess(int) (int, error) { return 0, errors.New("Windows runs no sandbox") }

// fileGroup is the group that owns a file: Windows has none a container takes.
func fileGroup(os.FileInfo) (uint32, bool) { return 0, false }
