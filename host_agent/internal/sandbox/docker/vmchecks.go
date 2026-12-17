package docker

import (
	"archive/tar"
	"bytes"
	"context"
	"fmt"
	"os"
	"strings"

	"github.com/tonypine/symphony/host_agent/internal/vmcheck"
)

// vmCheckImage is the image of the container the check runs, of the agent's own program: nothing is downloaded.
const vmCheckImage = "symphony-vm-check:local"

// VMChecks are what a new Linux host VM shows before it takes work: that a container runs, and that its screen is not
// open. agent is the agent's own program.
func (d *Driver) VMChecks(agent string) []vmcheck.Check {
	return []vmcheck.Check{
		vmcheck.ScreenPortClosed(),
		{Failing: "A container can't be started", Run: func(ctx context.Context) error { return checkContainer(ctx, agent) }},
	}
}

func checkContainer(ctx context.Context, agent string) error {
	program, err := os.ReadFile(agent)
	if err != nil {
		return err
	}
	var files bytes.Buffer
	archive := tar.NewWriter(&files)
	if err := archive.WriteHeader(&tar.Header{Name: "agent", Mode: 0o755, Size: int64(len(program))}); err != nil {
		return err
	}
	if _, err := archive.Write(program); err != nil {
		return err
	}
	if err := archive.Close(); err != nil {
		return err
	}
	if output, err := run(ctx, nil, files.Bytes(), "import", "-", vmCheckImage); err != nil {
		return fmt.Errorf("making an image: %w: %s", err, strings.TrimSpace(string(output)))
	}
	defer func() { _, _ = run(context.WithoutCancel(ctx), nil, nil, "image", "rm", "--force", vmCheckImage) }()
	if output, err := runCombined(ctx, "run", "--rm", "--network", "none", vmCheckImage, "/agent", "-help"); err != nil {
		return fmt.Errorf("running a container: %w: %s", err, strings.TrimSpace(string(output)))
	}
	return nil
}
