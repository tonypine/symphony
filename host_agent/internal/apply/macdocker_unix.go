//go:build !windows

package apply

import (
	"fmt"
	"os/exec"
	"os/user"
	"path/filepath"
	"slices"
	"strconv"
)

// homebrew is the folder Homebrew's administrator writes, on Apple silicon.
const homebrew = "/opt/homebrew"

// macDockers are where a Mac's docker CLI is when it is installed, whoever's: the agent is a daemon, whose PATH
// has none of them.
var macDockers = []string{
	"/opt/homebrew/bin/docker", "/usr/local/bin/docker", "/usr/bin/docker",
	"/Users/*/.orbstack/bin/docker", "/var/root/.orbstack/bin/docker", "/Applications/OrbStack.app/Contents/MacOS/xbin/docker",
	"/Applications/Docker.app/Contents/Resources/bin/docker", "/Users/*/Applications/Docker.app/Contents/Resources/bin/docker",
}

// FindMacDocker is the docker CLI a Mac's agent, root, may run: on PATH or in the usual places, and one only root
// can write, or an administrator in Homebrew's folder; empty when the Mac has none. One found only where
// someone else can write, a ticket's run in its own home among them, is never run: that it is there is the
// error. desktopUser, empty for the agent's own, is the user a ticket's desktop tests run as: when it is an
// administrator, Homebrew's folder is a ticket's to write.
func FindMacDocker(desktopUser string) (string, error) {
	allowed := writers{adminFolder: homebrew, isAdmin: isAdmin}
	if desktopUser != "" && isAdminNamed(desktopUser) {
		allowed.adminFolder = ""
	}
	return findDocker(macDockers, allowed)
}

func findDocker(places []string, allowed writers) (string, error) {
	var candidates []string
	if path, err := exec.LookPath("docker"); err == nil {
		candidates = append(candidates, path)
	}
	for _, place := range places {
		found, _ := filepath.Glob(place)
		candidates = append(candidates, found...)
	}
	var refused error
	for _, candidate := range candidates {
		path, err := allowed.resolve(candidate)
		if err == nil {
			return path, nil
		}
		if refused == nil {
			refused = fmt.Errorf("docker is at %s, which the agent does not run as root: %w", candidate, err)
		}
	}
	return "", refused
}

func isAdmin(uid uint32) bool {
	found, err := user.LookupId(strconv.FormatUint(uint64(uid), 10))
	return err == nil && inAdminGroup(found)
}

// isAdminNamed takes a user whose groups cannot be read for an administrator.
func isAdminNamed(name string) bool {
	found, err := user.Lookup(name)
	return err != nil || !groupsRead(found) || inAdminGroup(found)
}

func groupsRead(found *user.User) bool {
	groups, err := found.GroupIds()
	return err == nil && len(groups) > 0
}

func inAdminGroup(found *user.User) bool {
	groups, err := found.GroupIds()
	return err == nil && slices.Contains(groups, strconv.Itoa(adminGroup))
}
