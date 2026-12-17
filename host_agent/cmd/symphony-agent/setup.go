package main

import (
	"context"
	"errors"
	"flag"
	"fmt"
	"io"
	"os"
	"os/exec"
	"time"

	"github.com/tonypine/symphony/host_agent/internal/hostvm"
	"github.com/tonypine/symphony/host_agent/internal/vmcheck"
)

// setUpTimeout bounds the set-up of a VM: unpacking Xcode and building WebDriverAgentMac are most of it.
const setUpTimeout = 90 * time.Minute

// setUp is `symphony-agent set-up [-config-dir dir] [-images dir]`, run once as root in a new host VM before it is any
// host's: what every VM of its platform has. It ends with the mark that has the VM pass its checks before it takes
// work (vmcheck), and prints and fails as provisionDesktop.
func setUp(args []string, progress, failures io.Writer) error {
	flags := flag.NewFlagSet("set-up", flag.ContinueOnError)
	flags.SetOutput(failures)
	configDir := flags.String("config-dir", "/etc/symphony-agent", "the agent's config folder")
	images := flags.String("images", "/Volumes/My Shared Files/images", "macOS: the machine's folder with the Xcode's archive")
	if err := flags.Parse(args); err != nil {
		return err
	}
	ctx, cancel := context.WithTimeout(context.Background(), setUpTimeout)
	defer cancel()
	err := setUpPlatform(ctx, *images, progress)
	if err == nil {
		err = vmcheck.Mark(*configDir)
	}
	if err != nil {
		fmt.Fprintf(failures, "error: %v\n", err)
		return err
	}
	fmt.Fprintf(progress, "set up: %s\n", hostvm.SetUpVersion())
	return nil
}

// setUpLinux ends the set-up of a Linux VM, whose packages cloud-init installed: Docker answers, and the VM has no
// machine id, which systemd makes anew at the next start, so no two VMs made of the copy share one.
func setUpLinux(ctx context.Context, machineIDPath string, progress io.Writer) error {
	if output, err := exec.CommandContext(ctx, "docker", "compose", "version").CombinedOutput(); err != nil {
		return fmt.Errorf("docker compose: %w: %s", err, output)
	}
	if output, err := exec.CommandContext(ctx, "docker", "info").CombinedOutput(); err != nil {
		return fmt.Errorf("docker: %w: %s", err, output)
	}
	fmt.Fprintln(progress, "skipped: docker (installed)")
	if err := os.Truncate(machineIDPath, 0); err != nil {
		return errors.Join(errors.New("the machine id"), err)
	}
	fmt.Fprintln(progress, "installed: no machine id")
	return nil
}
