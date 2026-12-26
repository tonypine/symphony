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

// dataMeasuredEvery is how long a measure of the sites' data is good for: one reads every file of a Redis and asks
// Postgres.
const dataMeasuredEvery = 10 * time.Minute

// dataBytes measures the sites' data when the last measure is old; nil when it is not, or the host runs no site.
func (a *Agent) dataBytes(ctx context.Context) map[string]int64 {
	a.heartbeat.mu.Lock()
	fresh := time.Since(a.heartbeat.dataBytesAt) < dataMeasuredEvery
	a.heartbeat.mu.Unlock()
	if fresh || a.EnvironmentsOff {
		return nil
	}
	ctx, cancel := context.WithTimeout(ctx, contentsWithin)
	defer cancel()
	applier := a.applier
	applier.Run = a.Docker
	return applier.DataBytes(ctx)
}

// unnamedVolumes is the name volumes made without one are listed by, when no container that is there has
// them.
const unnamedVolumes = "unnamed volumes"

// contents is what lives on the host beside its runs.
func (a *Agent) contents(ctx context.Context) *manifest.HostContents {
	if a.FindDocker == nil {
		return hostContents(ctx, a.Docker)
	}
	path, err := a.FindDocker()
	if err != nil {
		return &manifest.HostContents{Error: err.Error()}
	}
	if path == "" {
		return &manifest.HostContents{Projects: []manifest.ProjectContents{}, NoDocker: true}
	}
	return hostContents(ctx, apply.DockerAt(path))
}

// hostContents is what lives on the host that Symphony's runs did not put there: the containers,
// stopped ones too, and the volumes, by the Compose project that made them, whoever started it, or by their
// own name; a volume made without a name is its container's. What docker did not say, in full and as asked,
// is an error, never an empty host, and so is a host with no docker.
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
	containers, err := listed(ctx, docker, "ps", "--all", "--no-trunc", "--format", `{{.Names}}|{{.Label "com.docker.compose.project"}}|`+ofARun+`|{{.Mounts}}`)
	if err != nil {
		return &manifest.HostContents{Error: err.Error()}
	}
	holders := map[string]listedThing{}
	for _, container := range containers {
		if !container.ofARun {
			project(container.project).Containers++
		}
		for _, mount := range strings.Split(container.more, ",") {
			holders[mount] = container
		}
	}
	volumes, err := listed(ctx, docker, "volume", "ls", "--format", `{{.Name}}|{{.Label "com.docker.compose.project"}}|`+ofARun+`|{{if eq .Labels "com.docker.volume.anonymous="}}unnamed{{end}}`)
	if err != nil {
		return &manifest.HostContents{Error: err.Error()}
	}
	for _, volume := range volumes {
		if volume.more != "" {
			volume.project = unnamedVolumes
			if holder, held := holders[volume.name]; held {
				volume.project, volume.ofARun = holder.project, holder.ofARun
			}
		}
		if !volume.ofARun {
			holder := project(volume.project)
			holder.Volumes = append(holder.Volumes, volume.name)
		}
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

type listedThing struct {
	name, project string
	ofARun        bool
	// more is the line's last field: a container's mounts, and something for a volume with no name.
	more string
}

// listed is what docker lists with args, a line each of name|project|of a run|more.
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
		if len(fields) != 4 || fields[0] == "" {
			return nil, fmt.Errorf("docker %s answered %q", args[0], line)
		}
		thing := listedThing{name: fields[0], project: fields[1], ofARun: fields[2] != "", more: fields[3]}
		if thing.project == "" {
			thing.project = thing.name
		}
		things = append(things, thing)
	}
	return things, nil
}
