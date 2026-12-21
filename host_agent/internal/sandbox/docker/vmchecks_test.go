package docker

import (
	"context"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestANewVMRunsAContainerOfItsAgent(t *testing.T) {
	f := setup(t)
	agent := filepath.Join(t.TempDir(), "symphony-agent")
	if err := os.WriteFile(agent, []byte("program"), 0o755); err != nil {
		t.Fatal(err)
	}
	checks := f.driver.VMChecks(agent)
	container := checks[len(checks)-1]
	if err := container.Run(context.Background()); err != nil {
		t.Fatal(err)
	}
	want := []string{"import - " + vmCheckImage, "run --rm --network none " + vmCheckImage + " /agent -help", "image rm --force " + vmCheckImage}
	if seen := strings.Join(f.commandLines(t), "\n"); seen != strings.Join(want, "\n") {
		t.Fatalf("docker\n%s", seen)
	}
	if err := f.driver.VMChecks(agent + "-missing")[1].Run(context.Background()); err == nil {
		t.Fatal("no program, and the check passes")
	}
	t.Setenv("PATH", t.TempDir())
	if err := container.Run(context.Background()); err == nil || !strings.Contains(err.Error(), "making an image") {
		t.Fatalf("err = %v", err)
	}
}
