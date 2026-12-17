package apply

import (
	"context"
	"os"
	"path/filepath"
	"testing"

	"github.com/tonypine/symphony/host_agent/internal/console"
)

// docker is started with no window on a Windows machine's screen.
func TestDockerStartsWithNoWindow(t *testing.T) {
	command := dockerCommand(context.Background(), "docker", "/srv/project", "compose", "up", "-d")
	if !console.Hidden(command) || command.Dir != "/srv/project" {
		t.Fatalf("command = %+v", command)
	}
}

// Docker on PATH, else the first of the usual places, for whichever user.
func TestAMacsDockerIsLookedForInTheUsualPlaces(t *testing.T) {
	root := t.TempDir()
	t.Setenv("PATH", filepath.Join(root, "bin"))
	places := []string{filepath.Join(root, "brew", "docker"), filepath.Join(root, "Users", "*", ".orbstack", "bin", "docker")}
	if found := findDocker(places); found != "" {
		t.Fatalf("found %s", found)
	}
	install := func(path string) string {
		_ = os.MkdirAll(filepath.Dir(path), 0o755)
		if err := os.WriteFile(path, []byte("#!/bin/sh\necho \"$@\"\n"), 0o755); err != nil {
			t.Fatal(err)
		}
		return path
	}
	orbstack := install(filepath.Join(root, "Users", "tony", ".orbstack", "bin", "docker"))
	if found := findDocker(places); found != orbstack {
		t.Fatalf("found %s", found)
	}
	if output, err := DockerAt(orbstack)(context.Background(), root, "ps"); err != nil || string(output) != "ps\n" {
		t.Fatalf("%s, %v", output, err)
	}
	onPath := install(filepath.Join(root, "bin", "docker"))
	if found := findDocker(places); found != onPath {
		t.Fatalf("found %s", found)
	}
}
