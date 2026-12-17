package apply

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"os"
	"path"
	"path/filepath"
	"sort"
	"strings"

	"github.com/tonypine/symphony/host_agent/internal/manifest"
)

const (
	secretsFolder = "/run/secrets/"
	// maxFiles and maxPassword bound what is read of a folder a person made and of a password's file.
	maxFiles    = 200
	maxPassword = 4 << 10
)

// inspected is the part of `docker inspect` the facts are made of; a container's environment is left out.
type inspected struct {
	ID    string `json:"Id"`
	Name  string `json:"Name"`
	Image string `json:"Image"`
	State struct {
		Status    string `json:"Status"`
		StartedAt string `json:"StartedAt"`
		Health    *struct {
			Status string `json:"Status"`
		} `json:"Health"`
	} `json:"State"`
	Config struct {
		Image  string            `json:"Image"`
		Labels map[string]string `json:"Labels"`
	} `json:"Config"`
	Mounts []struct {
		Type        string `json:"Type"`
		Name        string `json:"Name"`
		Source      string `json:"Source"`
		Destination string `json:"Destination"`
	} `json:"Mounts"`
	NetworkSettings struct {
		Networks map[string]json.RawMessage `json:"Networks"`
	} `json:"NetworkSettings"`
}

// ReadProjects is what each Compose project of names is on the host. It changes nothing.
func (a Applier) ReadProjects(ctx context.Context, names []string) ([]manifest.ProjectFacts, error) {
	facts := make([]manifest.ProjectFacts, 0, len(names))
	for _, name := range names {
		if err := checkName(name); err != nil {
			return nil, err
		}
		project, err := a.readProject(ctx, name)
		if err != nil {
			return nil, fmt.Errorf("%s: %w", name, err)
		}
		facts = append(facts, project)
	}
	return facts, nil
}

func (a Applier) readProject(ctx context.Context, name string) (manifest.ProjectFacts, error) {
	project := manifest.ProjectFacts{Name: name, Containers: []manifest.ContainerFacts{}, Files: []manifest.FileFacts{}}
	containers, err := a.inspect(ctx, name)
	if err != nil {
		return project, err
	}
	folders := map[string]bool{}
	for _, container := range containers {
		facts := container.facts()
		project.Containers = append(project.Containers, facts)
		if facts.Folder != "" {
			folders[facts.Folder] = true
		}
	}
	sort.Slice(project.Containers, func(i, j int) bool { return project.Containers[i].Name < project.Containers[j].Name })
	if project.Networks, err = a.labelled(ctx, "network", name); err != nil {
		return project, err
	}
	if project.Volumes, err = a.labelled(ctx, "volume", name); err != nil {
		return project, err
	}
	for folder := range folders {
		files, err := readFolder(folder)
		if err != nil {
			return project, err
		}
		project.Files = append(project.Files, files...)
	}
	sort.Slice(project.Files, func(i, j int) bool { return project.Files[i].Path < project.Files[j].Path })
	return project, nil
}

func (a Applier) inspect(ctx context.Context, name string) ([]inspected, error) {
	listed, err := a.listed(ctx, name)
	if err != nil || len(listed) == 0 {
		return nil, err
	}
	args := []string{"inspect"}
	for _, container := range listed {
		args = append(args, container.id)
	}
	output, err := a.Run(ctx, "", args...)
	if err != nil {
		return nil, fmt.Errorf("docker inspect: %w: %s", err, strings.TrimSpace(string(output)))
	}
	var containers []inspected
	if err := json.Unmarshal(output, &containers); err != nil {
		// Never the output: it holds the containers' environment.
		return nil, errors.New("docker inspect's answer does not read")
	}
	return containers, nil
}

func (c inspected) facts() manifest.ContainerFacts {
	facts := manifest.ContainerFacts{
		ID: c.ID, Name: strings.TrimPrefix(c.Name, "/"), Service: c.Config.Labels["com.docker.compose.service"],
		Folder: c.Config.Labels["com.docker.compose.project.working_dir"], Image: c.Config.Image, ImageID: c.Image,
		State: c.State.Status, StartedAt: c.State.StartedAt, Networks: []string{}, Volumes: []string{}, Secrets: []string{},
	}
	if c.State.Health != nil {
		facts.Health = c.State.Health.Status
	}
	for network := range c.NetworkSettings.Networks {
		facts.Networks = append(facts.Networks, network)
	}
	for _, mount := range c.Mounts {
		if mount.Type == "volume" {
			facts.Volumes = append(facts.Volumes, mount.Name)
		} else if secret, ok := strings.CutPrefix(mount.Destination, secretsFolder); ok {
			facts.Secrets = append(facts.Secrets, secret)
		}
	}
	sort.Strings(facts.Networks)
	sort.Strings(facts.Volumes)
	sort.Strings(facts.Secrets)
	return facts
}

func (a Applier) labelled(ctx context.Context, kind, project string) ([]string, error) {
	output, err := a.Run(ctx, "", kind, "ls", "--filter", "label=com.docker.compose.project="+project, "--format", "{{.Name}}")
	if err != nil {
		return nil, fmt.Errorf("docker %s ls: %w: %s", kind, err, strings.TrimSpace(string(output)))
	}
	names := append([]string{}, strings.Fields(string(output))...)
	sort.Strings(names)
	return names, nil
}

// readFolder is every file under folder, by name, size, mode and owner. No link is followed and no file
// opened.
func readFolder(folder string) ([]manifest.FileFacts, error) {
	var files []manifest.FileFacts
	err := filepath.WalkDir(folder, func(path string, entry fs.DirEntry, err error) error {
		if err != nil {
			return err
		}
		if len(files) == maxFiles {
			return fmt.Errorf("%s holds more than %d files", folder, maxFiles)
		}
		info, err := entry.Info()
		if err != nil {
			return err
		}
		size := info.Size()
		if entry.IsDir() {
			size = 0
		}
		uid, gid := owner(info)
		files = append(files, manifest.FileFacts{Path: path, Size: size, Mode: fmt.Sprintf("%04o", info.Mode().Perm()), UID: uid, GID: gid})
		return nil
	})
	return files, err
}

// ReadPasswords reads the password files of a project's services: the one each service has mounted
// under /run/secrets, by the name secrets gives for it. It answers them by service.
func (a Applier) ReadPasswords(ctx context.Context, project string, secrets map[string]string) (map[string]string, error) {
	if err := checkName(project); err != nil {
		return nil, err
	}
	containers, err := a.inspect(ctx, project)
	if err != nil {
		return nil, err
	}
	passwords := map[string]string{}
	for service, secret := range secrets {
		source := ""
		for _, container := range containers {
			for _, mount := range container.Mounts {
				if container.Config.Labels["com.docker.compose.service"] == service && mount.Destination == path.Join(secretsFolder, secret) {
					source = mount.Source
				}
			}
		}
		if source == "" {
			return nil, fmt.Errorf("%s has no file mounted at %s%s", service, secretsFolder, secret)
		}
		if passwords[service], err = readPassword(source); err != nil {
			return nil, fmt.Errorf("%s's password: %w", service, err)
		}
	}
	return passwords, nil
}

func readPassword(file string) (string, error) {
	info, err := os.Lstat(file)
	if err != nil {
		return "", err
	}
	if !info.Mode().IsRegular() {
		return "", fmt.Errorf("%s is not a file", file)
	}
	opened, err := os.Open(file)
	if err != nil {
		return "", err
	}
	defer opened.Close()
	data, err := io.ReadAll(io.LimitReader(opened, maxPassword))
	password := strings.TrimRight(string(data), "\r\n")
	if err == nil && password == "" {
		err = fmt.Errorf("%s is empty", file)
	}
	return password, err
}
