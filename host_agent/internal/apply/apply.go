// Package apply converges the machine on a manifest: each project's files and secrets in its own
// folder under Root, `docker compose up` for each, and `docker compose down` for a project the
// manifest no longer has. A down never takes `-v`: an environment's data volumes outlive it, until Symphony
// removes the environment (Remove). Compose knows a
// project by its name alone, so a container someone else started under a project's name (another folder's
// compose file) is told by its folder: the agent brings no project up over it, and never removes it.
package apply

import (
	"context"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"sort"
	"strings"
	"time"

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

// dockerCommand is the docker CLI program with args in dir, with no window.
func dockerCommand(ctx context.Context, program, dir string, args ...string) *exec.Cmd {
	command := exec.CommandContext(ctx, program, args...)
	command.Dir = dir
	// A plugin docker started may keep its output open past docker's end.
	command.WaitDelay = 5 * time.Second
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
	// Keep are projects Apply leaves as they are, though the manifest has none of them.
	Keep []string
	// RunProgram runs the host's programs that make, mount and grow the volumes with a size limit (RunHostProgram).
	RunProgram ProgramRunner
	// DiskRoomMB is the host's disk that volumes may still take, and MountInfo the file that says what is mounted: the
	// machine's own when nil and empty.
	DiskRoomMB func() int
	MountInfo  string
}

// Apply makes the networks, writes every project and brings it up, then takes down the projects the
// manifest dropped; a deploy's project is the Deployer's to bring up, and stays while the manifest has it, as does
// the data of a site that moved away.
// fetchSecrets says to read every secret again; otherwise only a secret whose file is missing is
// read. A project that fails is named in a ProjectsError and the others are applied all the same, so that one
// project (a moving site's maintenance page whose image can't be pulled) keeps no other from running.
func (a Applier) Apply(ctx context.Context, m manifest.Manifest, fetchSecrets bool) error {
	if err := privateDir(a.Root); err != nil {
		return err
	}
	// The projects of an agent from before it kept the record: a folder of its own says it started them.
	present, err := a.Projects()
	if err != nil {
		return err
	}
	for _, name := range present {
		if err := a.recordStarted(name); err != nil {
			return err
		}
	}
	if err := a.EnsureNetworks(ctx, m.Networks); err != nil {
		return err
	}
	wanted := map[string]bool{}
	for _, name := range a.Keep {
		wanted[name] = true
	}
	for _, deploy := range m.Deploys {
		wanted[deploy.Project.Name] = true
	}
	for _, data := range m.SiteData {
		wanted[data.Project] = true
	}
	for _, project := range m.Projects {
		if err := checkName(project.Name); err != nil {
			return err
		}
		wanted[project.Name] = true
	}
	failed := map[string]error{}
	for _, project := range m.Projects {
		if err := a.applyProject(ctx, project, fetchSecrets); err != nil {
			failed[project.Name] = err
		}
	}
	present, err = a.Projects()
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
	if len(failed) > 0 {
		return &ProjectsError{Failed: failed}
	}
	return nil
}

func (a Applier) applyProject(ctx context.Context, project manifest.Project, fetchSecrets bool) error {
	if err := a.write(ctx, project, fetchSecrets); err != nil {
		return err
	}
	_, others, err := a.containers(ctx, project.Name)
	if err != nil {
		return err
	}
	if len(others) > 0 {
		return fmt.Errorf("containers the agent did not start have this project's name, and are kept: %s", strings.Join(others, ", "))
	}
	if err := a.ensureVolumes(ctx, project); err != nil {
		return err
	}
	if err := a.up(ctx, project); err != nil {
		return err
	}
	if err := removeDroppedFiles(filepath.Join(a.Root, project.Name), project); err != nil {
		return err
	}
	// Last: a volume that can't grow keeps the project running as it is.
	return a.growVolumes(ctx, project)
}

// ProjectsError is why some projects of a manifest could not be kept, by project; the others were.
type ProjectsError struct {
	Failed map[string]error
}

// Error names each project that failed and why, a line each, in the order of their names.
func (e *ProjectsError) Error() string {
	names := make([]string, 0, len(e.Failed))
	for name := range e.Failed {
		names = append(names, name)
	}
	sort.Strings(names)
	lines := make([]string, 0, len(names))
	for _, name := range names {
		lines = append(lines, name+": "+e.Failed[name].Error())
	}
	return strings.Join(lines, "\n")
}

// BlockingDeploy is what of applying the projects (err, as Apply answered it) keeps a deploy whose data is the
// project data from starting: the failure of that project, or of the host's projects as a whole; nil for nothing.
func BlockingDeploy(err error, data string) error {
	var failed *ProjectsError
	if errors.As(err, &failed) {
		if cause, ok := failed.Failed[data]; ok {
			return fmt.Errorf("%s: %w", data, cause)
		}
		return nil
	}
	return err
}

// PullAhead pulls each of images the machine does not have yet, so that a project that will need one has it by
// then. Each failure is named; one does not keep the others from being pulled.
func (a Applier) PullAhead(ctx context.Context, images []string) error {
	var failures []error
	for _, image := range images {
		if _, err := a.Run(ctx, "", "image", "inspect", "--format", "{{.Id}}", image); err == nil {
			continue
		}
		if output, err := a.Run(ctx, "", "pull", image); err != nil {
			failures = append(failures, fmt.Errorf("%s could not be pulled: %w: %s", image, err, strings.TrimSpace(string(output))))
		}
	}
	return errors.Join(failures...)
}

// up starts the project's services and removes the containers it no longer names: at once, or, for a project
// that keeps them until then, at the first pass that finds its own services healthy.
func (a Applier) up(ctx context.Context, project manifest.Project) error {
	if project.KeepUntilHealthy {
		if err := a.compose(ctx, project.Name, "up", "-d"); err != nil {
			return err
		}
		health, err := a.Health(ctx, map[string][]string{project.Name: project.Services})
		if err != nil {
			return err
		}
		for _, service := range project.Services {
			if health[project.Name+"/"+service] != Healthy {
				return nil
			}
		}
	}
	return a.compose(ctx, project.Name, "up", "-d", "--remove-orphans")
}

// takeDown removes the agent's containers of the project name, and its networks unless others are in it.
func (a Applier) takeDown(ctx context.Context, name string) error {
	own, others, err := a.containers(ctx, name)
	if err != nil {
		return err
	}
	if len(others) == 0 {
		// Every profile: a deploy's migration is in one of its own, so that no `up` runs it again.
		return a.composeWith(ctx, name, []string{"--profile", "*"}, "down", "--remove-orphans")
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

// startedRecord is the file that says the agent started the project name: it stays after the project's folder went
// while Docker still holds its volumes, and goes only with them. It is in the agent's state folder, beside Root, so it
// outlives a restart and goes with a copy of the machine.
func (a Applier) startedRecord(name string) string {
	return filepath.Join(filepath.Dir(a.Root), "started", name)
}

func (a Applier) recordStarted(name string) error {
	if err := privateDir(filepath.Dir(a.startedRecord(name))); err != nil {
		return err
	}
	return os.WriteFile(a.startedRecord(name), nil, 0o600)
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
	// The first time: a person's project of the same name is never recorded as the agent's.
	if _, err := os.Stat(a.startedRecord(project.Name)); os.IsNotExist(err) {
		if err := a.startedHere(ctx, project.Name, false); err != nil {
			return err
		}
	}
	if err := a.recordStarted(project.Name); err != nil {
		return err
	}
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
	return a.composeWith(ctx, project, nil, args...)
}

func (a Applier) composeWith(ctx context.Context, project string, options []string, args ...string) error {
	full := append(append([]string{"compose", "-p", project}, options...), args...)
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
