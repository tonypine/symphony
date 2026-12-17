// Package apply converges the machine on a manifest: each project's files and secrets in its own
// folder under Root, `docker compose up` for each, and `docker compose down` for a project the
// manifest no longer has. A down never takes `-v`: an environment's data volumes outlive it. Compose knows a
// project by its name alone, so a container someone else started under a project's name (another folder's
// compose file) is told by its folder: the agent brings no project up over it, and never removes it.
package apply

import (
	"context"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"sort"
	"strings"

	"github.com/tonypine/symphony/host_agent/internal/console"
	"github.com/tonypine/symphony/host_agent/internal/manifest"
)

// Runner runs `docker` with args in dir and answers its combined output.
type Runner func(ctx context.Context, dir string, args ...string) ([]byte, error)

// Docker is the Runner of the machine's docker CLI.
func Docker(ctx context.Context, dir string, args ...string) ([]byte, error) {
	return dockerCommand(ctx, "docker", dir, args...).CombinedOutput()
}

// DockerAt is the Runner of the docker CLI at path.
func DockerAt(path string) Runner {
	return func(ctx context.Context, dir string, args ...string) ([]byte, error) {
		return dockerCommand(ctx, path, dir, args...).CombinedOutput()
	}
}

// macDockers are where a Mac's docker CLI is when it is installed, whoever's: the agent is a daemon, whose PATH
// has none of them.
var macDockers = []string{
	"/opt/homebrew/bin/docker", "/usr/local/bin/docker", "/usr/bin/docker",
	"/Users/*/.orbstack/bin/docker", "/var/root/.orbstack/bin/docker", "/Applications/OrbStack.app/Contents/MacOS/xbin/docker",
	"/Applications/Docker.app/Contents/Resources/bin/docker", "/Users/*/Applications/Docker.app/Contents/Resources/bin/docker",
}

// FindMacDocker is the path of a Mac's docker CLI, on PATH or in the usual places; empty when it has none.
func FindMacDocker() string { return findDocker(macDockers) }

func findDocker(places []string) string {
	if path, err := exec.LookPath("docker"); err == nil {
		return path
	}
	for _, place := range places {
		if found, _ := filepath.Glob(place); len(found) > 0 {
			return found[0]
		}
	}
	return ""
}

// dockerCommand is the docker CLI program with args in dir, with no window.
func dockerCommand(ctx context.Context, program, dir string, args ...string) *exec.Cmd {
	command := exec.CommandContext(ctx, program, args...)
	command.Dir = dir
	console.HideWindow(command)
	return command
}

// SecretSource answers a secret's value by its name.
type SecretSource func(ctx context.Context, name string) (string, error)

// Applier converges Root's projects on a manifest.
type Applier struct {
	Root   string
	Run    Runner
	Secret SecretSource
}

// Apply writes every project and brings it up, then takes down the projects the manifest dropped.
// fetchSecrets says to read every secret again; otherwise only a secret whose file is missing is
// read. It stops at the first project that fails, naming it.
func (a Applier) Apply(ctx context.Context, m manifest.Manifest, fetchSecrets bool) error {
	if err := privateDir(a.Root); err != nil {
		return err
	}
	wanted := map[string]bool{}
	for _, project := range m.Projects {
		if err := checkName(project.Name); err != nil {
			return err
		}
		wanted[project.Name] = true
		if err := a.write(ctx, project, fetchSecrets); err != nil {
			return fmt.Errorf("%s: %w", project.Name, err)
		}
		_, others, err := a.containers(ctx, project.Name)
		if err != nil {
			return fmt.Errorf("%s: %w", project.Name, err)
		}
		if len(others) > 0 {
			return fmt.Errorf("%s: containers the agent did not start have this project's name, and are kept: %s", project.Name, strings.Join(others, ", "))
		}
		if err := a.compose(ctx, project.Name, "up", "-d", "--remove-orphans"); err != nil {
			return fmt.Errorf("%s: %w", project.Name, err)
		}
		if err := removeDroppedFiles(filepath.Join(a.Root, project.Name), project); err != nil {
			return fmt.Errorf("%s: %w", project.Name, err)
		}
	}
	present, err := a.Projects()
	if err != nil {
		return err
	}
	for _, name := range present {
		if wanted[name] {
			continue
		}
		if err := a.takeDown(ctx, name); err != nil {
			return fmt.Errorf("%s: %w", name, err)
		}
		if err := os.RemoveAll(filepath.Join(a.Root, name)); err != nil {
			return err
		}
	}
	return nil
}

// takeDown removes the agent's containers of the project name, and its networks unless others are in it.
func (a Applier) takeDown(ctx context.Context, name string) error {
	own, others, err := a.containers(ctx, name)
	if err != nil {
		return err
	}
	if len(others) == 0 {
		return a.compose(ctx, name, "down", "--remove-orphans")
	}
	if len(own) == 0 {
		return nil
	}
	if output, err := a.Run(ctx, filepath.Join(a.Root, name), append([]string{"rm", "-f"}, own...)...); err != nil {
		return fmt.Errorf("docker rm: %w: %s", err, strings.TrimSpace(string(output)))
	}
	return nil
}

// containers are those of the Compose project name, stopped ones too: the agent's own, started from the
// project's folder, and everyone else's.
func (a Applier) containers(ctx context.Context, name string) (own, others []string, err error) {
	output, err := a.Run(ctx, filepath.Join(a.Root, name), "ps", "--all", "--filter", "label=com.docker.compose.project="+name,
		"--format", `{{.Names}}|{{.Label "com.docker.compose.project.working_dir"}}`)
	if err != nil {
		return nil, nil, fmt.Errorf("docker ps: %w: %s", err, strings.TrimSpace(string(output)))
	}
	for _, line := range strings.Split(strings.TrimSpace(string(output)), "\n") {
		container, folder, _ := strings.Cut(line, "|")
		switch {
		case container == "":
		case sameFolder(folder, filepath.Join(a.Root, name)):
			own = append(own, container)
		default:
			others = append(others, container)
		}
	}
	return own, others, nil
}

// sameFolder says whether both name one folder, through links too.
func sameFolder(one, other string) bool {
	resolved := func(path string) string {
		if real, err := filepath.EvalSymlinks(path); err == nil {
			return real
		}
		return filepath.Clean(path)
	}
	return one != "" && resolved(one) == resolved(other)
}

// Projects are the projects on the machine: a folder each under Root.
func (a Applier) Projects() ([]string, error) {
	entries, err := os.ReadDir(a.Root)
	if os.IsNotExist(err) {
		return nil, nil
	}
	if err != nil {
		return nil, err
	}
	var names []string
	for _, entry := range entries {
		if entry.IsDir() {
			names = append(names, entry.Name())
		}
	}
	sort.Strings(names)
	return names, nil
}

// write puts the project's files in its folder, and its secrets in their files. The secrets'
// folder is the root's alone (0700); a secret file is readable by all (0644) because Compose
// bind-mounts it as it is, and a service that reads it after dropping root (postgres) must open it.
func (a Applier) write(ctx context.Context, project manifest.Project, fetchSecrets bool) error {
	dir := filepath.Join(a.Root, project.Name)
	if err := privateDir(dir); err != nil {
		return err
	}
	for name, content := range project.Files {
		path, err := inside(dir, name)
		if err != nil {
			return err
		}
		if err := writeFile(path, content, 0o600); err != nil {
			return err
		}
	}
	for _, secret := range project.Secrets {
		path, err := inside(dir, secret.File)
		if err != nil {
			return err
		}
		if _, err := os.Stat(path); err == nil && !fetchSecrets {
			continue
		}
		value, err := a.Secret(ctx, secret.Name)
		if err != nil {
			return fmt.Errorf("secret %s: %w", secret.Name, err)
		}
		if err := privateDir(filepath.Dir(path)); err != nil {
			return err
		}
		if err := writeFile(path, value, 0o644); err != nil {
			return err
		}
	}
	return nil
}

// removeDroppedFiles deletes the files in the project's folder that the project no longer names,
// such as the secret of a service the environment dropped. It runs after `up`, once no container
// mounts them.
func removeDroppedFiles(dir string, project manifest.Project) error {
	named := map[string]bool{}
	for name := range project.Files {
		named[filepath.Join(dir, name)] = true
	}
	for _, secret := range project.Secrets {
		named[filepath.Join(dir, secret.File)] = true
	}
	return filepath.WalkDir(dir, func(path string, entry os.DirEntry, err error) error {
		if err != nil {
			return err
		}
		if entry.IsDir() || named[path] {
			return nil
		}
		return os.Remove(path)
	})
}

func (a Applier) compose(ctx context.Context, project string, args ...string) error {
	full := append([]string{"compose", "-p", project}, args...)
	output, err := a.Run(ctx, filepath.Join(a.Root, project), full...)
	if err != nil {
		return fmt.Errorf("docker compose %s: %w: %s", args[0], err, strings.TrimSpace(string(output)))
	}
	return nil
}

// privateDir makes dir, or keeps it, readable by its owner only.
func privateDir(dir string) error {
	if err := os.MkdirAll(dir, 0o700); err != nil {
		return err
	}
	return os.Chmod(dir, 0o700)
}

// writeFile replaces path's content through a temporary file, so a reader never sees half of it.
func writeFile(path, content string, mode os.FileMode) error {
	temporary := path + ".tmp"
	if err := os.WriteFile(temporary, []byte(content), mode); err != nil {
		return err
	}
	if err := os.Chmod(temporary, mode); err != nil {
		return err
	}
	return os.Rename(temporary, path)
}

// inside is name joined under dir, refused when it would leave dir.
func inside(dir, name string) (string, error) {
	path := filepath.Join(dir, name)
	if name == "" || filepath.IsAbs(name) || !strings.HasPrefix(path, dir+string(filepath.Separator)) {
		return "", fmt.Errorf("file %q is outside the project", name)
	}
	return path, nil
}

// checkName refuses a project name that is not one folder.
func checkName(name string) error {
	if name == "" || name == "." || name == ".." || strings.ContainsAny(name, `/\`) {
		return fmt.Errorf("project name %q is not a folder name", name)
	}
	return nil
}
