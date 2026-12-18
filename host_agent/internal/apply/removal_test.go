package apply

import (
	"context"
	"os"
	"path/filepath"
	"reflect"
	"slices"
	"strings"
	"testing"

	"github.com/tonypine/symphony/host_agent/internal/manifest"
)

// twoEnvironments has shop-pre, its deploy and one project a person started elsewhere, beside shop-preview, whose name
// shop-pre begins, and the network every site shares.
func twoEnvironments(t *testing.T) (*dockerDouble, Applier) {
	t.Helper()
	docker := &dockerDouble{fails: map[string]string{}, held: map[string]string{}}
	a := docker.applier(t.TempDir())
	for _, project := range []string{"shop-pre", "shop-pre-abc", "shop-preview", "shop-preview-abc"} {
		docker.containers = append(docker.containers,
			thing{id: project + "-web-1", project: project, folder: filepath.Join(a.Root, project), state: "running"},
			thing{id: project + "-migrate-1", project: project, folder: filepath.Join(a.Root, project), state: "exited"})
		docker.networks = append(docker.networks, thing{id: project + "_default", project: project})
		docker.volumes = append(docker.volumes, thing{id: project + "_data", project: project})
		if err := os.MkdirAll(filepath.Join(a.Root, project, "secrets"), 0o700); err != nil {
			t.Fatal(err)
		}
	}
	docker.networks = append(docker.networks, thing{id: "symphony_edge"})
	return docker, a
}

func ids(things []thing) (ids []string) {
	for _, one := range things {
		ids = append(ids, one.id)
	}
	return ids
}

func removalOf(projects ...string) manifest.Manifest {
	return manifest.Manifest{Deploys: []manifest.Deploy{}, Removals: []manifest.Removal{{ID: "env_1", Projects: projects}}}
}

func TestARemovalTakesExactlyTheProjectsItNamesAndCanBeRepeated(t *testing.T) {
	docker, a := twoEnvironments(t)
	done := []manifest.RemovalReport{{ID: "env_1", State: manifest.RemovalDone}}
	if reports := a.Remove(context.Background(), removalOf("shop-pre", "shop-pre-abc")); !reflect.DeepEqual(reports, done) {
		t.Fatalf("reports %+v", reports)
	}
	for what, test := range map[string]struct {
		left []thing
		want []string
	}{
		"containers": {docker.containers, []string{"shop-preview-web-1", "shop-preview-migrate-1", "shop-preview-abc-web-1", "shop-preview-abc-migrate-1"}},
		"networks":   {docker.networks, []string{"shop-preview_default", "shop-preview-abc_default", "symphony_edge"}},
		"volumes":    {docker.volumes, []string{"shop-preview_data", "shop-preview-abc_data"}},
	} {
		if !reflect.DeepEqual(ids(test.left), test.want) {
			t.Errorf("%s left %v", what, ids(test.left))
		}
	}
	if projects, _ := a.Projects(); !reflect.DeepEqual(projects, []string{"shop-preview", "shop-preview-abc"}) {
		t.Fatalf("projects %v", projects)
	}
	// A project's network is free only once the containers of all are gone.
	if kinds := strings.Join(docker.changes, "\n"); strings.LastIndex(kinds, "rm -f -v") > strings.Index(kinds, "network rm") || strings.LastIndex(kinds, "network rm") > strings.Index(kinds, "volume rm") {
		t.Fatalf("order:\n%s", kinds)
	}

	docker.changes = nil
	if reports := a.Remove(context.Background(), removalOf("shop-pre", "shop-pre-abc")); !reflect.DeepEqual(reports, done) || len(docker.changes) != 0 {
		t.Fatalf("again: %+v, %v", reports, docker.changes)
	}
}

func TestAProjectTakenOverLosesItsContainersAndKeepsItsFiles(t *testing.T) {
	docker, a := twoEnvironments(t)
	folder := t.TempDir()
	if err := os.WriteFile(filepath.Join(folder, "compose.yml"), nil, 0o600); err != nil {
		t.Fatal(err)
	}
	docker.containers = append(docker.containers, thing{id: "by-hand-db-1", project: "by-hand", folder: folder, state: "running"})
	docker.volumes = append(docker.volumes, thing{id: "by-hand_data", project: "by-hand"})
	// shop-pre's folder went before its containers did.
	if err := os.RemoveAll(filepath.Join(a.Root, "shop-pre")); err != nil {
		t.Fatal(err)
	}
	m := removalOf("shop-pre")
	m.Removals[0].TakenOver = []string{"by-hand"}
	if reports := a.Remove(context.Background(), m); reports[0].State != manifest.RemovalDone {
		t.Fatalf("reports %+v", reports)
	}
	for _, left := range append(ids(docker.containers), ids(docker.volumes)...) {
		if strings.HasPrefix(left, "by-hand") || strings.HasPrefix(left, "shop-pre-web") || left == "shop-pre_data" {
			t.Errorf("%s is left", left)
		}
	}
	if _, err := os.Stat(filepath.Join(folder, "compose.yml")); err != nil {
		t.Fatal(err)
	}
}

// Symphony's own data project, taken down with its volumes kept and its folder gone, is still Symphony's to remove.
func TestSymphonysOwnLeftoverVolumesAreRemoved(t *testing.T) {
	docker := &dockerDouble{fails: map[string]string{}, held: map[string]string{}}
	a := docker.applier(filepath.Join(t.TempDir(), "projects"))
	m := manifest.Manifest{Projects: []manifest.Project{{Name: "shop-staging", Files: map[string]string{"compose.yml": "{}"}}}}
	if err := a.Apply(context.Background(), m, false); err != nil {
		t.Fatal(err)
	}
	docker.volumes = append(docker.volumes, thing{id: "shop-staging_postgres", project: "shop-staging"})
	// Dropped: down without its volumes, then its folder.
	if err := a.Apply(context.Background(), manifest.Manifest{}, false); err != nil {
		t.Fatal(err)
	}
	if _, err := os.Stat(filepath.Join(a.Root, "shop-staging")); !os.IsNotExist(err) {
		t.Fatalf("its folder: %v", err)
	}
	if report := a.Remove(context.Background(), removalOf("shop-staging"))[0]; report.State != manifest.RemovalDone {
		t.Fatalf("report %+v", report)
	}
	if len(docker.volumes) != 0 {
		t.Fatalf("volumes left %v", ids(docker.volumes))
	}
	if _, err := os.Stat(a.startedRecord("shop-staging")); !os.IsNotExist(err) {
		t.Fatalf("the record stays: %v", err)
	}
}

// A person's project that has the name of one the manifest gives is not started, and gets no record: its volumes stay
// a person's.
func TestAPersonsProjectOfTheSameNameIsNotRecordedAsTheAgents(t *testing.T) {
	docker := &dockerDouble{fails: map[string]string{}, held: map[string]string{}}
	a := docker.applier(filepath.Join(t.TempDir(), "projects"))
	docker.containers = append(docker.containers, thing{id: "shop-staging-db-1", project: "shop-staging", folder: t.TempDir(), state: "running"})
	docker.volumes = append(docker.volumes, thing{id: "shop-staging_data", project: "shop-staging"})
	m := manifest.Manifest{Projects: []manifest.Project{{Name: "shop-staging", Files: map[string]string{"compose.yml": "{}"}}}}
	if err := a.Apply(context.Background(), m, false); err == nil || !strings.Contains(err.Error(), notStartedHere) {
		t.Fatalf("applied: %v", err)
	}
	if _, err := os.Stat(a.startedRecord("shop-staging")); !os.IsNotExist(err) {
		t.Fatalf("recorded: %v", err)
	}
	// Their containers gone, their volumes are still theirs.
	docker.containers = nil
	if report := a.Remove(context.Background(), removalOf("shop-staging"))[0]; report.State != manifest.RemovalFailed {
		t.Fatalf("report %+v", report)
	}
	if !slices.Contains(ids(docker.volumes), "shop-staging_data") {
		t.Fatal("their volume went")
	}
}

// A person's project that has the name of one Symphony would have started is said, and nothing of it goes: not its
// containers, not its volumes.
func TestAPersonsProjectOfTheSameNameIsNeverRemoved(t *testing.T) {
	docker, a := twoEnvironments(t)
	elsewhere := t.TempDir()
	docker.containers = append(docker.containers, thing{id: "shop-staging-db-1", project: "shop-staging", folder: elsewhere, state: "running"})
	docker.volumes = append(docker.volumes, thing{id: "shop-staging_data", project: "shop-staging"}, thing{id: "shop-old_data", project: "shop-old"})
	m := removalOf("shop-staging", "shop-old", "shop-gone", "shop-pre")
	m.Removals[0].Attempt = 3
	report := a.Remove(context.Background(), m)[0]
	if report.State != manifest.RemovalFailed || report.Attempt != 3 ||
		report.Error != "shop-staging: "+notStartedHere+"; shop-old: "+notStartedHere {
		t.Fatalf("report %+v", report)
	}
	for _, kept := range []string{"shop-staging-db-1", "shop-staging_data", "shop-old_data"} {
		if !slices.Contains(append(ids(docker.containers), ids(docker.volumes)...), kept) {
			t.Errorf("%s went", kept)
		}
	}
	if slices.Contains(ids(docker.volumes), "shop-pre_data") {
		t.Error("shop-pre, Symphony's, stays")
	}
}

func TestARemovalThatFailsSaysWhyAndGoesOnFromThere(t *testing.T) {
	docker, a := twoEnvironments(t)
	docker.held["shop-pre_data"] = "volume is in use"
	m := removalOf("shop-pre", "shop-pre-abc", "../shop-preview", "shop-preview")
	m.Projects = []manifest.Project{{Name: "shop-preview"}}
	report := a.Remove(context.Background(), m)[0]
	for _, said := range []string{"shop-pre: its volumes could not be removed: exit status 1: volume is in use", `"../shop-preview" is not a folder name`, "shop-preview: it is also a project to keep, and stays"} {
		if report.State != manifest.RemovalFailed || !strings.Contains(report.Error, said) {
			t.Fatalf("report %+v lacks %q", report, said)
		}
	}
	if projects, _ := a.Projects(); !reflect.DeepEqual(projects, []string{"shop-pre", "shop-preview", "shop-preview-abc"}) || !slices.Contains(ids(docker.volumes), "shop-preview_data") {
		t.Fatalf("projects %v", projects)
	}

	delete(docker.held, "shop-pre_data")
	docker.fails["ps"] = "Cannot connect to the Docker daemon"
	if report := a.Remove(context.Background(), removalOf("shop-pre"))[0]; !strings.Contains(report.Error, "its containers could not be read: exit status 1: Cannot connect") {
		t.Fatalf("report %+v", report)
	}
	delete(docker.fails, "ps")
	if report := a.Remove(context.Background(), removalOf("shop-pre"))[0]; report.State != manifest.RemovalDone {
		t.Fatalf("report %+v", report)
	}
	if projects, _ := a.Projects(); !reflect.DeepEqual(projects, []string{"shop-preview", "shop-preview-abc"}) {
		t.Fatalf("projects %v", projects)
	}
}

func TestUnnamedAreTheProjectsAManifestDropped(t *testing.T) {
	_, a := twoEnvironments(t)
	m := removalOf("shop-pre")
	m.Projects = []manifest.Project{{Name: "shop-preview"}}
	m.Deploys = []manifest.Deploy{{Project: manifest.Project{Name: "shop-preview-abc"}}}
	if unnamed, err := a.Unnamed(m); err != nil || !reflect.DeepEqual(unnamed, []string{"shop-pre-abc"}) {
		t.Fatalf("unnamed %v, %v", unnamed, err)
	}

	// What a site that moved away left here stays until a person has it removed: it is not on its way out.
	m.SiteData = []manifest.SiteData{{ID: "mov_1", Project: "shop-pre-abc", State: manifest.SiteDataStopped}}
	if unnamed, err := a.Unnamed(m); err != nil || len(unnamed) != 0 {
		t.Fatalf("with the data a site left: unnamed %v, %v", unnamed, err)
	}
}
