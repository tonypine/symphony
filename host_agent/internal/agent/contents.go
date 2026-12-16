package agent

import (
	"context"
	"fmt"
	"sort"
	"strings"
	"time"

	"github.com/tonypine/symphony/host_agent/internal/apply"
	"github.com/tonypine/symphony/host_agent/internal/manifest"
)

// contentsWithin is how long docker has to say what the host holds.
const contentsWithin = 20 * time.Second

// hostContents is what lives on the host that Symphony's runs did not put there: the containers,
// stopped ones too, and the named volumes, by the Compose project that made them, whoever started it,
// or by their own name. What docker did not say, in full and as asked, is an error, never an empty host.
func hostContents(ctx context.Context, docker apply.Runner) *manifest.HostContents {
	ctx, cancel := context.WithTimeout(ctx, contentsWithin)
	defer cancel()
	projects := map[string]*manifest.ProjectContents{}
	project := func(name string) *manifest.ProjectContents {
		if projects[name] == nil {
			projects[name] = &manifest.ProjectContents{Name: name}
		}
		return projects[name]
	}
	containers, err := listed(ctx, docker, "ps", "--all", "--no-trunc", "--format", `{{.Names}}|{{.Label "com.docker.compose.project"}}|`+ofARun)
	if err != nil {
		return &manifest.HostContents{Error: err.Error()}
	}
	for _, container := range containers {
		project(container.project).Containers++
	}
	volumes, err := listed(ctx, docker, "volume", "ls", "--format", `{{.Name}}|{{.Label "com.docker.compose.project"}}|`+ofARun+`{{if eq .Labels "com.docker.volume.anonymous="}}anonymous{{end}}`)
	if err != nil {
		return &manifest.HostContents{Error: err.Error()}
	}
	for _, volume := range volumes {
		holder := project(volume.project)
		holder.Volumes = append(holder.Volumes, volume.name)
	}
	contents := &manifest.HostContents{Projects: make([]manifest.ProjectContents, 0, len(projects))}
	for _, held := range projects {
		sort.Strings(held.Volumes)
		contents.Projects = append(contents.Projects, *held)
	}
	sort.Slice(contents.Projects, func(i, j int) bool { return contents.Projects[i].Name < contents.Projects[j].Name })
	return contents
}

// ofARun prints something for what a ticket's sandbox is made of (sandbox/docker's labels): a
// recreate loses it, and says so by its run.
const ofARun = `{{.Label "symphony.ticket"}}{{.Label "symphony.runtime-fill"}}`

type listedThing struct{ name, project string }

// listed is what docker lists with args, a line each of name|project|not kept, without those a run
// made and the unnamed volumes.
func listed(ctx context.Context, docker apply.Runner, args ...string) ([]listedThing, error) {
	output, err := docker(ctx, "", args...)
	if err != nil {
		return nil, fmt.Errorf("docker %s: %w: %s", args[0], err, strings.TrimSpace(string(output)))
	}
	var things []listedThing
	for _, line := range strings.Split(strings.TrimSpace(string(output)), "\n") {
		if line == "" {
			continue
		}
		fields := strings.Split(line, "|")
		if len(fields) != 3 || fields[0] == "" {
			return nil, fmt.Errorf("docker %s answered %q", args[0], line)
		}
		if fields[2] != "" {
			continue
		}
		thing := listedThing{name: fields[0], project: fields[1]}
		if thing.project == "" {
			thing.project = thing.name
		}
		things = append(things, thing)
	}
	return things, nil
}
