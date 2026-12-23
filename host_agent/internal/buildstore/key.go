//go:build unix

package buildstore

import (
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"sort"
	"strings"
	"sync"
)

// keyVersion changes when what a kept build is, or what its key is made from, does.
const keyVersion = 1

type buildKey struct {
	hash string
	// root is the working copy's top folder, toolsHash the tools' versions alone, branch the one checked out.
	root, toolsHash string
	// tree is the whole working copy's, whatever the build's inputs.
	tree  string
	files []trackedFile
}

type trackedFile struct{ blob, path string }

// keyOf is the build's key: the sources, the platform, the tools' versions and what the build is asked to do.
func (s Store) keyOf(build Build) (buildKey, error) {
	root, err := gitOutput(build.Dir, nil, "rev-parse", "--show-toplevel")
	if err != nil {
		return buildKey{}, fmt.Errorf("%s is in no git repository", build.Dir)
	}
	dir, err := filepath.EvalSymlinks(build.Dir)
	if err != nil {
		return buildKey{}, err
	}
	folder, err := filepath.Rel(root, dir)
	if err != nil {
		return buildKey{}, err
	}
	if err := clearable(root, dir, build); err != nil {
		return buildKey{}, err
	}
	tree, sources, files, err := sourcesOf(root, folder, build)
	if err != nil {
		return buildKey{}, err
	}
	variables := map[string]*string{}
	for _, name := range build.Env {
		variables[name] = nil
		if value, set := os.LookupEnv(name); set {
			variables[name] = &value
		}
	}
	tools := append([]string{runtime.GOOS + "/" + runtime.GOARCH, systemVersion()}, s.Tools(build.Dir)...)
	toolsHash, err := hashOf(tools)
	if err != nil {
		return buildKey{}, err
	}
	hash, err := hashOf(map[string]any{
		"version": keyVersion, "sources": sources, "tools": tools, "folder": folder,
		"command": build.Command, "artifacts": build.Artifacts, "env": variables,
	})
	return buildKey{hash: hash, root: root, toolsHash: toolsHash, tree: tree, files: files}, err
}

// clearable fails when what build leaves, or its compiler keeps, is not its own to clear before it: it holds files the
// repository tracks, whose uncommitted changes would be lost, or a link leads it out of the working copy.
func clearable(root, dir string, build Build) error {
	for _, path := range append(append([]string{}, build.Artifacts...), build.Kept...) {
		tracked, err := gitOutput(dir, nil, "ls-files", "--", ":(literal)"+path)
		if err != nil {
			return err
		}
		if tracked != "" {
			return fmt.Errorf("%s holds files the repository tracks", path)
		}
		// The nearest folder above it that is there: the rest is made by the build.
		parent := filepath.Dir(filepath.Join(dir, path))
		real, err := filepath.EvalSymlinks(parent)
		for errors.Is(err, os.ErrNotExist) {
			parent = filepath.Dir(parent)
			real, err = filepath.EvalSymlinks(parent)
		}
		if err != nil {
			return err
		}
		if inside, err := filepath.Rel(root, real); err != nil || !filepath.IsLocal(inside) {
			return fmt.Errorf("%s is outside the repository, through a link", path)
		}
	}
	return nil
}

func hashOf(value any) (string, error) {
	contents, err := json.Marshal(value)
	if err != nil {
		return "", err
	}
	sum := sha256.Sum256(contents)
	return hex.EncodeToString(sum[:16]), nil
}

// sourcesOf is what the build is made from: the git tree of the working copy as it is now, uncommitted and untracked files
// included and ignored ones left out, and, for a build with inputs, their objects in it. It is written with an index and an object
// folder of its own, so the repository's are untouched. What the build itself leaves is no source of it.
func sourcesOf(root, folder string, build Build) (string, []string, []trackedFile, error) {
	scratch, err := os.MkdirTemp("", "symphony-build-")
	if err != nil {
		return "", nil, nil, err
	}
	defer os.RemoveAll(scratch)
	index, objects := filepath.Join(scratch, "index"), filepath.Join(scratch, "objects")
	if err := os.Mkdir(objects, 0o700); err != nil {
		return "", nil, nil, err
	}
	places, err := gitOutput(root, nil, "rev-parse", "--path-format=absolute", "--git-path", "index", "--git-path", "objects")
	if err != nil {
		return "", nil, nil, err
	}
	own, shared, _ := strings.Cut(places, "\n")
	if err := copyIndex(own, index); err != nil {
		return "", nil, nil, err
	}
	env := []string{"GIT_INDEX_FILE=" + index, "GIT_OBJECT_DIRECTORY=" + objects, "GIT_ALTERNATE_OBJECT_DIRECTORIES=" + shared}
	if _, err := gitOutput(root, env, "add", "--all", "--", ":/"); err != nil {
		return "", nil, nil, err
	}
	left := []string{"rm", "-r", "--cached", "--quiet", "--ignore-unmatch", "--force", "--"}
	for _, path := range append(append([]string{}, build.Artifacts...), build.Kept...) {
		left = append(left, ":(top,literal)"+filepath.Join(folder, path))
	}
	if _, err := gitOutput(root, env, left...); err != nil {
		return "", nil, nil, err
	}
	if err := unchangedSubmodules(root); err != nil {
		return "", nil, nil, err
	}
	files, err := trackedFiles(root, env)
	if err != nil {
		return "", nil, nil, err
	}
	tree, err := gitOutput(root, env, "write-tree")
	if err != nil {
		return "", nil, nil, err
	}
	if len(build.Inputs) == 0 {
		return tree, []string{tree}, files, nil
	}
	sources := []string{}
	for _, input := range build.Inputs {
		path := filepath.Join(folder, input)
		object, err := gitOutput(root, env, "rev-parse", "--verify", "--quiet", tree+":"+path)
		if err != nil {
			object = "absent"
		}
		sources = append(sources, path+" "+object)
	}
	sort.Strings(sources)
	return tree, sources, files, nil
}

// copyIndex copies the repository's index, which carries the files' times, so only what changed is read again. The copy keeps
// the index's own time: git reads a file again when its time is not before the index's, and a copy with a later one would
// hide a change of the same length made within the second the index was written.
func copyIndex(own, index string) error {
	facts, err := os.Stat(own)
	if errors.Is(err, os.ErrNotExist) {
		return nil
	}
	if err != nil {
		return err
	}
	// The time is read before the contents: an index written in between then looks older than it is, which only costs reads.
	contents, err := os.ReadFile(own)
	if err != nil {
		return err
	}
	if err := os.WriteFile(index, contents, 0o600); err != nil {
		return err
	}
	return os.Chtimes(index, facts.ModTime(), facts.ModTime())
}

// unchangedSubmodules fails when a submodule has changes of its own: the tree names its commit alone.
func unchangedSubmodules(root string) error {
	if _, err := os.Stat(filepath.Join(root, ".gitmodules")); errors.Is(err, os.ErrNotExist) {
		return nil
	}
	status, err := gitOutput(root, nil, "status", "--porcelain=v2", "--ignore-submodules=none")
	if err != nil {
		return err
	}
	for _, line := range strings.Split(status, "\n") {
		if fields := strings.Fields(line); len(fields) > 2 && strings.HasPrefix(fields[2], "S") && strings.ContainsAny(fields[2][1:], "MU") {
			return fmt.Errorf("the submodule %s has changes of its own", fields[len(fields)-1])
		}
	}
	return nil
}

func trackedFiles(root string, env []string) ([]trackedFile, error) {
	listing, err := gitOutput(root, env, "ls-files", "--stage", "-z")
	if err != nil {
		return nil, err
	}
	files := []trackedFile{}
	for _, line := range strings.Split(listing, "\x00") {
		facts, path, found := strings.Cut(line, "\t")
		// A regular file: 100644 or 100755. A link has no time of its own to set, and a submodule is a folder.
		if fields := strings.Fields(facts); found && len(fields) == 3 && strings.HasPrefix(fields[0], "100") {
			files = append(files, trackedFile{blob: fields[1], path: path})
		}
	}
	return files, nil
}

func gitOutput(dir string, env []string, arguments ...string) (string, error) {
	command := exec.Command("git", arguments...)
	command.Dir, command.Env = dir, append(os.Environ(), env...)
	var problem strings.Builder
	command.Stderr = &problem
	output, err := command.Output()
	if err != nil {
		return "", fmt.Errorf("git %s: %s", arguments[0], strings.TrimSpace(problem.String()+" "+err.Error()))
	}
	return strings.TrimRight(string(output), "\n"), nil
}

// toolQuestions are the build tools whose version a build may depend on, each with how it says it. One that is not on the
// PATH is not asked. A repository that pins a tool exactly has the pin in its tree too; "node 22" there is not a version.
var toolQuestions = [][]string{
	{"node", "--version"}, {"npm", "--version"}, {"pnpm", "--version"}, {"yarn", "--version"}, {"bun", "--version"}, {"deno", "--version"},
	{"go", "env", "GOVERSION"}, {"cargo", "--version"}, {"rustc", "--version"}, {"python3", "--version"}, {"ruby", "--version"},
	{"elixir", "--version"}, {"javac", "--version"}, {"dotnet", "--version"}, {"php", "--version"}, {"flutter", "--version", "--machine"},
	{"clang", "--version"}, {"gcc", "-dumpfullversion"}, {"swift", "--version"},
}

// ToolVersions are the versions of the build tools on the PATH, as they answer in dir (a version manager's shims answer by
// the folder's pins).
func ToolVersions(dir string) []string {
	answers := make([]string, len(toolQuestions))
	var asked sync.WaitGroup
	for index, question := range toolQuestions {
		if _, err := exec.LookPath(question[0]); err != nil {
			continue
		}
		asked.Add(1)
		go func() {
			defer asked.Done()
			command := exec.Command(question[0], question[1:]...)
			command.Dir = dir
			// Its error stream is left out: a tool warns there of things that are no part of its version.
			output, err := command.Output()
			if err != nil {
				// A shim of a tool the folder pins no version of: the build has none either.
				output = []byte("none")
			}
			answers[index] = question[0] + ": " + strings.TrimSpace(string(output))
		}()
	}
	asked.Wait()
	found := []string{}
	for _, answer := range answers {
		if answer != "" {
			found = append(found, answer)
		}
	}
	return found
}

// systemVersion is the system a build runs on: macOS's version, or a Linux distribution's name and version.
func systemVersion() string {
	if runtime.GOOS == "darwin" {
		output, _ := exec.Command("/usr/bin/sw_vers", "-productVersion").Output()
		return strings.TrimSpace(string(output))
	}
	contents, _ := os.ReadFile("/etc/os-release")
	facts := []string{}
	for _, line := range strings.Split(string(contents), "\n") {
		if strings.HasPrefix(line, "ID=") || strings.HasPrefix(line, "VERSION_ID=") {
			facts = append(facts, line)
		}
	}
	return strings.Join(facts, " ")
}
