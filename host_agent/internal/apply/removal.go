package apply

import (
	"context"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"slices"
	"strings"

	"github.com/tonypine/symphony/host_agent/internal/manifest"
)

// projectLabel is the label Compose gives what it makes for a project.
const projectLabel = "com.docker.compose.project"

// projectThing is a kind of what Docker holds for a Compose project: how it is listed, a line each of id|project, and
// how those listed are removed.
type projectThing struct {
	name         string
	list, remove []string
}

// projectThings are in the order they go: a container holds its networks and volumes. A container's unnamed volumes go
// with it. A network or a volume made outside the project, as one that projects share, has no label of it and stays.
var projectThings = []projectThing{
	{"containers", []string{"ps", "--all", "--no-trunc", "--format", `{{.ID}}|{{.Label "` + projectLabel + `"}}`}, []string{"rm", "-f", "-v"}},
	{"networks", []string{"network", "ls", "--no-trunc", "--format", `{{.ID}}|{{.Label "` + projectLabel + `"}}`}, []string{"network", "rm"}},
	{"volumes", []string{"volume", "ls", "--format", `{{.Name}}|{{.Label "` + projectLabel + `"}}`}, []string{"volume", "rm"}},
}

// Remove takes the environments of m's removals off the host, each with what Docker holds of its projects, then
// the images of their volumes and their folders under Root, never another folder. A project of Projects goes only when Symphony started it; one a
// person started under its name is said and kept, volumes and all. One of TakenOver goes whoever started it. What is gone already is done. A project that
// fails keeps what is left of it, and the others go on; one m also keeps is refused.
func (a Applier) Remove(ctx context.Context, m manifest.Manifest) []manifest.RemovalReport {
	var kept []string
	for _, project := range m.Projects {
		kept = append(kept, project.Name)
	}
	for _, deploy := range m.Deploys {
		kept = append(kept, deploy.Project.Name)
	}
	for _, project := range m.Adopted {
		if !project.Remove {
			kept = append(kept, project.Project)
		}
	}
	reports := make([]manifest.RemovalReport, 0, len(m.Removals))
	for _, removal := range m.Removals {
		report := manifest.RemovalReport{ID: removal.ID, Attempt: removal.Attempt, State: manifest.RemovalDone}
		if err := a.removeProjects(ctx, removal, kept); err != nil {
			report.State, report.Error = manifest.RemovalFailed, err.Error()
		}
		reports = append(reports, report)
	}
	return reports
}

// removeProjects goes kind by kind through every project: a project's network is joined by the containers of the others.
func (a Applier) removeProjects(ctx context.Context, removal manifest.Removal, kept []string) error {
	var left []string
	var going []string
	for _, project := range append(slices.Clone(removal.Projects), removal.TakenOver...) {
		if err := checkName(project); err != nil {
			left = append(left, err.Error())
		} else if slices.Contains(kept, project) {
			left = append(left, project+": it is also a project to keep, and stays")
		} else if slices.Contains(going, project) {
		} else if err := a.startedHere(ctx, project, slices.Contains(removal.TakenOver, project)); err != nil {
			left = append(left, project+": "+err.Error())
		} else {
			going = append(going, project)
		}
	}
	// each does remove for the projects that still go, and keeps the ones it fails for.
	each := func(remove func(project string) error) {
		going = slices.DeleteFunc(going, func(project string) bool {
			err := remove(project)
			if err != nil {
				left = append(left, project+": "+err.Error())
			}
			return err != nil
		})
	}
	for _, thing := range projectThings {
		each(func(project string) error { return a.removeThings(ctx, project, thing) })
	}
	each(func(project string) error { return a.removeVolumeImages(ctx, project) })
	each(func(project string) error { return os.RemoveAll(filepath.Join(a.Root, project)) })
	each(func(project string) error {
		if err := os.Remove(a.startedRecord(project)); err != nil && !os.IsNotExist(err) {
			return err
		}
		return nil
	})
	if len(left) > 0 {
		return errors.New(strings.Join(left, "; "))
	}
	return nil
}

// startedHere says why the project is not Symphony's to remove: a container of it that a person started, or things of
// it while no container, folder or record of the agent says Symphony started it. Nothing of it at all is no reason.
func (a Applier) startedHere(ctx context.Context, project string, takenOver bool) error {
	if takenOver {
		return nil
	}
	output, err := a.Run(ctx, "", "ps", "--all", "--no-trunc", "--filter", "label="+projectLabel+"="+project,
		"--format", `{{.Names}}|{{.Label "`+projectLabel+`"}}|{{.Label "com.docker.compose.project.working_dir"}}`)
	if err != nil {
		return fmt.Errorf("its containers could not be read: %w: %s", err, strings.TrimSpace(string(output)))
	}
	own := false
	for _, line := range strings.Split(strings.TrimSpace(string(output)), "\n") {
		parts := strings.SplitN(line, "|", 3)
		if len(parts) < 3 || parts[0] == "" || parts[1] != project {
			continue
		}
		if !sameFolder(parts[2], filepath.Join(a.Root, project)) {
			return errors.New(notStartedHere)
		}
		own = true
	}
	if own {
		return nil
	}
	// Its folder, or the record kept once its folder went with its volumes left.
	for _, mark := range []string{filepath.Join(a.Root, project), a.startedRecord(project)} {
		if _, err := os.Stat(mark); err == nil {
			return nil
		}
	}
	for _, thing := range projectThings[1:] {
		if ids, err := a.thingsOf(ctx, project, thing); err != nil {
			return err
		} else if len(ids) > 0 {
			return errors.New(notStartedHere)
		}
	}
	return nil
}

// notStartedHere is said of a project of the same name that a person started.
const notStartedHere = "a person started it, not Symphony, so it stays with its volumes"

// removeThings removes what the project has of thing. One that went by itself meanwhile is no failure.
func (a Applier) removeThings(ctx context.Context, project string, thing projectThing) error {
	ids, err := a.thingsOf(ctx, project, thing)
	if err != nil || len(ids) == 0 {
		return err
	}
	output, failure := a.Run(ctx, "", append(slices.Clone(thing.remove), ids...)...)
	if failure == nil {
		return nil
	}
	if left, err := a.thingsOf(ctx, project, thing); err == nil && len(left) == 0 {
		return nil
	}
	return fmt.Errorf("its %s could not be removed: %w: %s", thing.name, failure, strings.TrimSpace(string(output)))
}

// thingsOf are the ids of what the project has of thing. Docker filters by the label, and each line's own is compared
// again: what is removed here does not come back.
func (a Applier) thingsOf(ctx context.Context, project string, thing projectThing) ([]string, error) {
	output, err := a.Run(ctx, "", append(slices.Clone(thing.list), "--filter", "label="+projectLabel+"="+project)...)
	if err != nil {
		return nil, fmt.Errorf("its %s could not be read: %w: %s", thing.name, err, strings.TrimSpace(string(output)))
	}
	var ids []string
	for _, line := range strings.Split(strings.TrimSpace(string(output)), "\n") {
		if id, of, _ := strings.Cut(line, "|"); id != "" && of == project {
			ids = append(ids, id)
		}
	}
	return ids, nil
}

// Unnamed are the projects on the machine that m does not name: those it dropped and that are still there. One that a
// removal names is said by it.
func (a Applier) Unnamed(m manifest.Manifest) ([]string, error) {
	present, err := a.Projects()
	if err != nil {
		return nil, err
	}
	unnamed := []string{}
	for _, name := range present {
		named := slices.ContainsFunc(m.Projects, func(project manifest.Project) bool { return project.Name == name }) ||
			slices.ContainsFunc(m.Deploys, func(deploy manifest.Deploy) bool { return deploy.Project.Name == name }) ||
			slices.ContainsFunc(m.SiteData, func(data manifest.SiteData) bool { return data.Project == name }) ||
			slices.ContainsFunc(m.Removals, func(removal manifest.Removal) bool { return slices.Contains(removal.Projects, name) })
		if !named {
			unnamed = append(unnamed, name)
		}
	}
	return unnamed, nil
}
