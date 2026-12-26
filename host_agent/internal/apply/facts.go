package apply

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"os"
	"path"
	"path/filepath"
	"slices"
	"sort"
	"strconv"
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
	HostConfig struct {
		Memory int64 `json:"Memory"`
	} `json:"HostConfig"`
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

// inspectFormat prints the fields of inspected, a line a container: what is not asked for, such as a container's
// environment, is in no answer and so in no error.
const inspectFormat = `{"Id":{{json .Id}},"Name":{{json .Name}},"Image":{{json .Image}},"State":{{json .State}},` +
	`"HostConfig":{"Memory":{{json .HostConfig.Memory}}},"Config":{"Image":{{json .Config.Image}},"Labels":{{json .Config.Labels}}},"Mounts":{{json .Mounts}},"NetworkSettings":{"Networks":{{json .NetworkSettings.Networks}}}}`

// dataChecks open each data service as a deploy's app will: over its network, as the user and the database
// Symphony's connection address names, with the password of its file. No password is in a command.
var dataChecks = map[string]string{
	"postgres": `PGPASSWORD="$(cat /run/secrets/postgres_password)" PGCONNECT_TIMEOUT=5 psql -h "$(hostname -i | cut -d' ' -f1)" -U app -d app -tAc 'select 1' 2>&1 | grep -v '^1$'; true`,
	"redis":    `REDISCLI_AUTH="$(cat /run/secrets/redis_password)" timeout 5 redis-cli --no-auth-warning -h "$(hostname -i | cut -d' ' -f1)" ping 2>&1 | grep -v '^PONG$'; true`,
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

// dataSizes print how many bytes each data service holds; a file storage's are read on the host.
var dataSizes = map[string]string{
	postgresService: `psql -X -U app -d app -tAc "SELECT pg_database_size('app')"`,
	redisService:    `echo $(($(du -sk /data | cut -f1) * 1024))`,
}

// PutDataSizes adds to each data service of projects how much it holds; one that can't say is left without.
func (a Applier) PutDataSizes(ctx context.Context, projects []manifest.ProjectFacts) {
	for _, project := range projects {
		for i, container := range project.Containers {
			if container.State != "running" {
				continue
			}
			if bytes, said := a.dataBytes(ctx, dataService{project.Name, container.Service, container.ID}); said {
				project.Containers[i].DataBytes = &bytes
			}
		}
	}
}

// DataBytes is how much the data of each Compose project that runs on the host holds, but for a run's own. A service
// that can't say is left out, and so is its project when none can.
func (a Applier) DataBytes(ctx context.Context) map[string]int64 {
	output, err := a.Run(ctx, "", "ps", "--no-trunc", "--filter", "label=com.docker.compose.project", "--format",
		`{{.ID}}|{{.Label "com.docker.compose.project"}}|{{.Label "com.docker.compose.service"}}|{{.Label "symphony.ticket"}}`)
	if err != nil {
		return nil
	}
	held := map[string]int64{}
	for _, line := range strings.Split(strings.TrimSpace(string(output)), "\n") {
		fields := strings.Split(line, "|")
		if len(fields) != 4 || fields[3] != "" {
			continue
		}
		if bytes, said := a.dataBytes(ctx, dataService{fields[1], fields[2], fields[0]}); said {
			held[fields[1]] += bytes
		}
	}
	return held
}

// dataBytes is how much the data service holds; false for another service and for one that can't say.
func (a Applier) dataBytes(ctx context.Context, of dataService) (int64, bool) {
	if of.name == fileStorageService {
		data, err := a.fileStorageData(of.project)
		if err != nil {
			return 0, false
		}
		bytes, err := measureFiles(ctx, filepath.Join(data, bucketsFolder))
		return bytes, err == nil
	}
	size, known := dataSizes[of.name]
	if !known {
		return 0, false
	}
	output, err := a.Run(ctx, "", "exec", of.container, "sh", "-c", size)
	if err != nil {
		return 0, false
	}
	bytes, err := strconv.ParseInt(strings.TrimSpace(string(output)), 10, 64)
	return bytes, err == nil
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
		if check, known := dataChecks[facts.Service]; known && facts.State == "running" {
			facts.Check = a.check(ctx, facts.ID, check)
		}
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

func (a Applier) check(ctx context.Context, id, script string) string {
	output, err := a.Run(ctx, "", "exec", id, "sh", "-c", script)
	said := strings.ReplaceAll(strings.TrimSpace(string(output)), "\n", "; ")
	switch {
	case said != "":
		return said
	case err != nil:
		return err.Error()
	default:
		return manifest.ServesApp
	}
}

// inspect is every container of the project name but the one-off ones.
func (a Applier) inspect(ctx context.Context, name string) ([]inspected, error) {
	all, err := a.listed(ctx, name)
	listed := serving(all)
	if err != nil || len(listed) == 0 {
		return nil, err
	}
	args := []string{"inspect", "--type", "container", "--format", inspectFormat}
	for _, container := range listed {
		args = append(args, container.id)
	}
	output, err := a.Run(ctx, "", args...)
	if err != nil {
		return nil, fmt.Errorf("docker inspect: %w: %s", err, strings.Join(complaints(output), "; "))
	}
	var containers []inspected
	decoder := json.NewDecoder(bytes.NewReader(output))
	for decoder.More() {
		var container inspected
		if err := decoder.Decode(&container); err != nil {
			return nil, errors.New("docker inspect's answer does not read")
		}
		containers = append(containers, container)
	}
	return containers, nil
}

// complaints are the lines of a failed inspect's output that are no container.
func complaints(output []byte) []string {
	lines := strings.Split(strings.TrimSpace(string(output)), "\n")
	return slices.DeleteFunc(lines, func(line string) bool { return line == "" || strings.HasPrefix(line, "{") })
}

func (c inspected) facts() manifest.ContainerFacts {
	facts := manifest.ContainerFacts{
		ID: c.ID, Name: strings.TrimPrefix(c.Name, "/"), Service: c.Config.Labels["com.docker.compose.service"],
		Folder: c.Config.Labels["com.docker.compose.project.working_dir"], Image: c.Config.Image, ImageID: c.Image,
		State: c.State.Status, StartedAt: c.State.StartedAt, Networks: []string{}, Volumes: []string{}, Secrets: []string{},
		MemoryMB: int(c.HostConfig.Memory >> 20),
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
