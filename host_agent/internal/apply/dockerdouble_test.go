package apply

import (
	"context"
	"errors"
	"fmt"
	"io"
	"log"
	"path/filepath"
	"slices"
	"strings"
	"testing"

	"github.com/tonypine/symphony/host_agent/internal/manifest"
)

// dockerDouble is a Docker in memory that holds what Compose projects are made of. Its filter by label answers more than
// it was asked for (every project whose name starts with the one asked), so that a test sees the agent compare itself.
type dockerDouble struct {
	containers, networks, volumes []thing
	// exit is the status each one-shot service ends with, and prints what it printed.
	exit, prints map[string]string
	// fails has each command that starts so fail with its text, and held are the ids that can't be removed.
	fails map[string]string
	held  map[string]string
	// changes are the commands that change something.
	changes []string
}

type thing struct{ id, project, service, folder, state string }

func (d *dockerDouble) run(ctx context.Context, dir string, args ...string) ([]byte, error) {
	command := strings.Join(args, " ")
	for start, said := range d.fails {
		if strings.HasPrefix(command, start) {
			if said == "never ends" {
				<-ctx.Done()
			}
			return []byte(said), errors.New("exit status 1")
		}
	}
	asked := ""
	for _, arg := range args {
		if value, found := strings.CutPrefix(arg, "label=com.docker.compose.project="); found {
			asked = value
		}
	}
	lines := func(things []thing, line func(thing) string) ([]byte, error) {
		if asked == "" {
			return nil, fmt.Errorf("%s asks for no project", command)
		}
		var all strings.Builder
		for _, one := range things {
			if strings.HasPrefix(one.project, asked) {
				all.WriteString(line(one) + "\n")
			}
		}
		return []byte(all.String()), nil
	}
	project := func(one thing) string { return one.id + "|" + one.project }
	remove := func(things *[]thing, ids []string) ([]byte, error) {
		d.changes = append(d.changes, command)
		for _, id := range ids {
			if why := d.held[id]; why != "" {
				return []byte(why), errors.New("exit status 1")
			}
			*things = slices.DeleteFunc(*things, func(one thing) bool { return one.id == id })
		}
		return nil, nil
	}
	service := func(id string) string {
		for _, one := range d.containers {
			if one.id == id {
				return one.service
			}
		}
		return ""
	}
	switch {
	case strings.HasPrefix(command, "ps --all --no-trunc --format"):
		return lines(d.containers, project)
	case strings.HasPrefix(command, "ps --all --no-trunc --filter") && strings.Contains(command, "--format {{.Names}}|"):
		return lines(d.containers, func(one thing) string { return one.id + "|" + one.project + "|" + one.folder })
	case strings.HasPrefix(command, "ps --all --no-trunc --filter"):
		// Compose's own reading of one project is exact.
		return lines(slices.DeleteFunc(slices.Clone(d.containers), func(one thing) bool { return one.project != asked }), func(one thing) string {
			return strings.Join([]string{one.id, one.id, one.service, one.folder, one.state, "Up (healthy)", "net", ""}, "|")
		})
	case strings.HasPrefix(command, "network ls"):
		return lines(d.networks, project)
	case strings.HasPrefix(command, "volume ls"):
		return lines(d.volumes, project)
	case strings.HasPrefix(command, "rm -f -v "):
		return remove(&d.containers, args[3:])
	case strings.HasPrefix(command, "network rm "):
		return remove(&d.networks, args[2:])
	case strings.HasPrefix(command, "volume rm "):
		return remove(&d.volumes, args[2:])
	case args[0] == "compose":
		d.changes = append(d.changes, command)
		if last := args[len(args)-1]; slices.Contains(args, "--no-deps") {
			d.containers = append(d.containers, thing{id: last + "-1", project: args[2], service: last, folder: dir, state: "exited"})
		}
	case args[0] == "wait":
		return []byte(d.exit[service(args[1])] + "\n"), nil
	case args[0] == "logs":
		return []byte(d.prints[service(args[len(args)-1])]), nil
	case args[0] == "stop":
		d.changes = append(d.changes, command)
	}
	return nil, nil
}

func (d *dockerDouble) applier(root string) Applier {
	return Applier{Root: root, Run: d.run, Secret: func(context.Context, string) (string, error) { return "postgres://app:hunter2@db:5432/app", nil }}
}

// deployer keeps its states in dir.
func (d *dockerDouble) deployer(t *testing.T, root, dir string) *Deployer {
	t.Helper()
	return &Deployer{
		Applier: d.applier(root), Dir: dir, Log: log.New(io.Discard, "", 0),
		Pull: func(_ context.Context, _, image string) error {
			d.changes = append(d.changes, "pull "+image)
			return nil
		},
	}
}

// ran counts the changes that start so.
func (d *dockerDouble) ran(start string) (times int) {
	for _, change := range d.changes {
		if strings.HasPrefix(change, start) {
			times++
		}
	}
	return times
}

var rolledBack = manifest.Deploy{
	ID: "dep_1", State: "live", Undo: "undo-abc", Images: []string{"ghcr.io/example/shop@sha256:1"},
	Project: manifest.Project{
		Name: "shop-production-abc", Services: []string{"web-abc"}, Files: map[string]string{"compose.yml": "{}"},
		Secrets: []manifest.Secret{{Name: "shop/production/DATABASE_URL", File: filepath.Join("secrets", "database_url")}},
	},
}
