// Package state keeps what the agent must remember across restarts: the host Symphony made for
// it and its credential, in one file only root reads.
package state

import (
	"encoding/json"
	"errors"
	"os"
	"path/filepath"
)

// Enrolled is the agent's identity once its token was traded.
type Enrolled struct {
	HostID     string `json:"host_id"`
	Credential string `json:"agent_credential"`
}

const file = "credential.json"

// Load is the identity stored in dir; ok is false before enrolment.
func Load(dir string) (enrolled Enrolled, ok bool, err error) {
	data, err := os.ReadFile(filepath.Join(dir, file))
	if errors.Is(err, os.ErrNotExist) {
		return Enrolled{}, false, nil
	}
	if err != nil {
		return Enrolled{}, false, err
	}
	if err := json.Unmarshal(data, &enrolled); err != nil {
		return Enrolled{}, false, err
	}
	return enrolled, enrolled.Credential != "", nil
}

// Save stores the identity in dir, readable by its owner only.
func Save(dir string, enrolled Enrolled) error {
	return write(dir, file, enrolled)
}

// write puts value in dir's file called name, in the place of the one before, readable by its owner only.
func write(dir, name string, value any) error {
	if err := os.MkdirAll(dir, 0o700); err != nil {
		return err
	}
	data, err := json.Marshal(value)
	if err != nil {
		return err
	}
	path := filepath.Join(dir, name)
	temporary := path + ".tmp"
	if err := os.WriteFile(temporary, data, 0o600); err != nil {
		return err
	}
	return os.Rename(temporary, path)
}
