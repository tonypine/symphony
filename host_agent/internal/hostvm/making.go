package hostvm

import (
	"errors"
	"fmt"
	"os"
	"path/filepath"
)

// Making is the file that is there while the VM is being made: written before anything of it is, removed
// once it is whole. The agent replaces or deletes only a VM, or a disk, that has it; anything else may hold
// data and is kept, whatever its state or its notes are.
type Making struct{ Path string }

// MakingIn is the Making of the VM called name whose folder is dir.
func MakingIn(dir, name string) Making { return Making{filepath.Join(dir, name+".making")} }

// Begin says the VM is being made from now on.
func (m Making) Begin() error {
	if err := os.MkdirAll(filepath.Dir(m.Path), 0o700); err != nil {
		return fmt.Errorf("noting that the host VM is being made: %w", err)
	}
	if err := os.WriteFile(m.Path, []byte("The host VM is being made: what there is of it can be replaced.\n"), 0o600); err != nil {
		return fmt.Errorf("noting that the host VM is being made: %w", err)
	}
	return nil
}

// Unfinished says whether the VM was begun and never became whole.
func (m Making) Unfinished() bool {
	_, err := os.Stat(m.Path)
	return err == nil
}

// End says the VM is whole.
func (m Making) End() error {
	if err := os.Remove(m.Path); err != nil && !errors.Is(err, os.ErrNotExist) {
		return fmt.Errorf("noting that the host VM is made: %w", err)
	}
	return nil
}
