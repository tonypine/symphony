//go:build unix

package buildstore

import (
	"errors"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"time"
)

// cleanMark, in a kept folder, says that only clean builds of the source tree it names wrote there. Another clean build of
// that tree (a second build number, say) goes on from it: nothing in it came from other sources.
const cleanMark = ".symphony-clean"

// keptFolders are the compiler's own folders of a build on a machine of jobs, where each job starts from a fresh checkout:
// saved per branch after a build and put back before the next, so a build of changed sources compiles the change alone. A
// branch's first build starts from the default branch's. A compiler's folder holds its own absolute path, so they are kept
// per checkout folder, and per version of the tools.
type keptFolders struct {
	store    Store
	build    Build
	key      buildKey
	base     string
	branches []string
}

func (s Store) keptFolders(build Build, key buildKey) keptFolders {
	kept := keptFolders{store: s, build: build, key: key}
	if s.KeptDir == "" || len(build.Kept) == 0 {
		return kept
	}
	place, _ := hashOf([]string{key.root, key.toolsHash})
	kept.base = filepath.Join(s.KeptDir, place)
	kept.branches = branches(key.root)
	return kept
}

// prepare puts the folders back, or empties them for a clean build of another tree than theirs, and gives the sources the times the folders know.
func (k keptFolders) prepare() error {
	for _, folder := range k.build.Kept {
		path := filepath.Join(k.build.Dir, folder)
		mark := filepath.Join(path, cleanMark)
		if tree, err := os.ReadFile(mark); k.build.Clean && (err != nil || string(tree) != k.key.tree) {
			if err := os.RemoveAll(path); err != nil {
				return err
			}
		}
		// It is clean again once a clean build ends.
		if err := os.Remove(mark); err != nil && !errors.Is(err, os.ErrNotExist) {
			return err
		}
	}
	if k.base == "" {
		return nil
	}
	stampSources(k.key)
	if k.build.Clean {
		return nil
	}
	for _, folder := range k.build.Kept {
		target := filepath.Join(k.build.Dir, folder)
		if _, err := os.Lstat(target); err == nil {
			continue // an earlier step of this job made it
		}
		for _, branch := range k.branches {
			saved := k.saved(branch, folder)
			if _, err := os.Lstat(saved); errors.Is(err, os.ErrNotExist) {
				continue
			}
			if err := replaceWithCopy(saved, target); err != nil {
				return err
			}
			now := k.store.Now()
			_ = os.Chtimes(filepath.Dir(saved), now, now)
			break
		}
	}
	return nil
}

func (k keptFolders) save() error {
	if k.build.Clean {
		for _, folder := range k.build.Kept {
			path := filepath.Join(k.build.Dir, folder)
			if _, err := os.Lstat(path); err != nil {
				continue
			}
			if err := os.WriteFile(filepath.Join(path, cleanMark), []byte(k.key.tree), 0o644); err != nil {
				return err
			}
		}
	}
	if k.base == "" {
		return nil
	}
	for _, folder := range k.build.Kept {
		source := filepath.Join(k.build.Dir, folder)
		if _, err := os.Lstat(source); errors.Is(err, os.ErrNotExist) {
			continue
		}
		saved := k.saved(k.branches[0], folder)
		if err := replaceWithCopy(source, saved); err != nil {
			return err
		}
		now := k.store.Now()
		_ = os.Chtimes(filepath.Dir(saved), now, now)
	}
	return nil
}

func (k keptFolders) saved(branch, folder string) string {
	name, _ := hashOf([]string{branch})
	path, _ := hashOf([]string{k.build.Dir, folder})
	return filepath.Join(k.base, name, path)
}

// branches are the branch a job builds and the one it starts from: GitHub's own words on its runners, else git's.
func branches(root string) []string {
	own := os.Getenv("GITHUB_HEAD_REF")
	if own == "" {
		own = os.Getenv("GITHUB_REF_NAME")
	}
	if own == "" {
		own, _ = gitOutput(root, nil, "rev-parse", "--abbrev-ref", "HEAD")
	}
	base := os.Getenv("GITHUB_BASE_REF")
	if base == "" {
		head, _ := gitOutput(root, nil, "rev-parse", "--abbrev-ref", "origin/HEAD")
		base = strings.TrimPrefix(head, "origin/")
	}
	if base == "" || base == "HEAD" {
		base = "main"
	}
	return []string{own, base}
}

// stampSources gives each source a time made from its content. Compilers tell what changed by the files' times, and a
// checkout gives every file its own; so the same content has the same time whichever job wrote it.
func stampSources(key buildKey) {
	for _, file := range key.files {
		if len(file.blob) < 7 {
			continue
		}
		seconds, err := strconv.ParseInt(file.blob[:7], 16, 64)
		if err != nil {
			continue
		}
		at := time.Unix(1_500_000_000+seconds, 0)
		_ = os.Chtimes(filepath.Join(key.root, file.path), at, at)
	}
}
