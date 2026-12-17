package apply

import (
	"context"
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
