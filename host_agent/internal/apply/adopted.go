package apply

import (
	"context"
	"errors"
	"fmt"
	"slices"
	"strings"

	"github.com/tonypine/symphony/host_agent/internal/manifest"
)

// listedContainer is a container as `docker ps` lists it.
type listedContainer struct {
	id, name, service, folder, state, status string
	networks                                 []string
}

// listed are the containers of the Compose project name, stopped ones too, whoever started them.
func (a Applier) listed(ctx context.Context, name string) ([]listedContainer, error) {
	output, err := a.Run(ctx, "", "ps", "--all", "--no-trunc", "--filter", "label=com.docker.compose.project="+name,
		"--format", `{{.ID}}|{{.Names}}|{{.Label "com.docker.compose.service"}}|{{.Label "com.docker.compose.project.working_dir"}}|{{.State}}|{{.Status}}|{{.Networks}}`)
	if err != nil {
		return nil, fmt.Errorf("docker ps: %w: %s", err, strings.TrimSpace(string(output)))
	}
	var containers []listedContainer
	for _, line := range strings.Split(strings.TrimSpace(string(output)), "\n") {
		if line == "" {
			continue
		}
		fields := strings.Split(line, "|")
		if len(fields) != 7 {
			return nil, fmt.Errorf("docker ps answered %q", line)
		}
		containers = append(containers, listedContainer{fields[0], fields[1], fields[2], fields[3], fields[4], fields[5], strings.Split(fields[6], ",")})
	}
	return containers, nil
}

// containerOf is the container of service in project name, the zero one when it has none.
func (a Applier) containerOf(ctx context.Context, name, service string) (listedContainer, error) {
	containers, err := a.listed(ctx, name)
	for _, container := range containers {
		if container.service == service {
			return container, err
		}
	}
	return listedContainer{}, err
}

// EnsureNetworks makes the networks the host lacks.
func (a Applier) EnsureNetworks(ctx context.Context, names []string) error {
	for _, name := range names {
		output, err := a.Run(ctx, "", "network", "ls", "--filter", "name=^"+name+"$", "--format", "{{.Name}}")
		if err == nil && strings.TrimSpace(string(output)) == "" {
			output, err = a.Run(ctx, "", "network", "create", name)
		}
		if err != nil {
			return fmt.Errorf("the network %s: %w: %s", name, err, strings.TrimSpace(string(output)))
		}
	}
	return nil
}

// Adopt brings each adopted project to what it says, and answers what became of it.
func (a Applier) Adopt(ctx context.Context, adopted []manifest.Adopted) []manifest.AdoptedReport {
	var reports []manifest.AdoptedReport
	for _, project := range adopted {
		report := manifest.AdoptedReport{Project: project.Project, State: manifest.AdoptedKept}
		adopt := a.keep
		if project.Remove {
			report.State, adopt = manifest.AdoptedRemoved, a.remove
		}
		if err := adopt(ctx, project); err != nil {
			report.State, report.Error = manifest.AdoptedFailed, err.Error()
		}
		reports = append(reports, report)
	}
	return reports
}

// keep starts again what stopped of the project's services, makes the ones that are gone from the
// project's own compose file, and puts its containers on the networks it must join. A container that is
// there is never made anew, so its data's container never restarts for it.
func (a Applier) keep(ctx context.Context, project manifest.Adopted) error {
	containers, err := a.ofFolder(ctx, project)
	if err != nil {
		return err
	}
	for _, service := range project.Services {
		at := slices.IndexFunc(containers, func(container listedContainer) bool { return container.service == service })
		switch {
		case at < 0:
			if output, err := a.Run(ctx, project.Folder, "compose", "-p", project.Project, "up", "-d", "--no-recreate", service); err != nil {
				return fmt.Errorf("%s: %w: %s", service, err, strings.TrimSpace(string(output)))
			}
		case containers[at].state == "exited" || containers[at].state == "created":
			if output, err := a.Run(ctx, "", "start", containers[at].id); err != nil {
				return fmt.Errorf("%s: %w: %s", service, err, strings.TrimSpace(string(output)))
			}
		}
	}
	for _, join := range project.Joins {
		for _, container := range containers {
			if container.service != join.Service || slices.Contains(container.networks, join.Network) {
				continue
			}
			args := []string{"network", "connect"}
			if join.Alias != "" {
				args = append(args, "--alias", join.Alias)
			}
			if output, err := a.Run(ctx, "", append(args, join.Network, container.id)...); err != nil {
				return fmt.Errorf("%s on %s: %w: %s", join.Service, join.Network, err, strings.TrimSpace(string(output)))
			}
		}
	}
	return nil
}

// removeGrace is how long, in seconds, a removed project's containers have to end what they serve.
const removeGrace = "30"

// remove takes the project's containers and networks away. Its volumes and its folder stay.
func (a Applier) remove(ctx context.Context, project manifest.Adopted) error {
	containers, err := a.ofFolder(ctx, project)
	if err != nil {
		return err
	}
	var ids []string
	for _, container := range containers {
		ids = append(ids, container.id)
	}
	if len(ids) > 0 {
		for _, args := range [][]string{{"stop", "-t", removeGrace}, {"rm"}} {
			if output, err := a.Run(ctx, "", append(args, ids...)...); err != nil {
				return fmt.Errorf("docker %s: %w: %s", args[0], err, strings.TrimSpace(string(output)))
			}
		}
	}
	output, err := a.Run(ctx, "", "network", "ls", "--filter", "label=com.docker.compose.project="+project.Project, "--format", "{{.Name}}")
	for _, network := range strings.Fields(string(output)) {
		if err == nil {
			output, err = a.Run(ctx, "", "network", "rm", network)
		}
	}
	if err != nil {
		return fmt.Errorf("its networks: %w: %s", err, strings.TrimSpace(string(output)))
	}
	return nil
}

// ofFolder are the containers of the adopted project, refused when one was started from another folder: it
// is then not the project that was adopted.
func (a Applier) ofFolder(ctx context.Context, project manifest.Adopted) ([]listedContainer, error) {
	if err := checkName(project.Project); err != nil {
		return nil, err
	}
	if project.Folder == "" {
		return nil, errors.New("an adopted project names the folder it was started from")
	}
	containers, err := a.listed(ctx, project.Project)
	if err != nil {
		return nil, err
	}
	for _, container := range containers {
		if !sameFolder(container.folder, project.Folder) {
			return nil, fmt.Errorf("%s was started from %s, not from %s", container.name, container.folder, project.Folder)
		}
	}
	return containers, nil
}
