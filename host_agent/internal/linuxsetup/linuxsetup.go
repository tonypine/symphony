// Package linuxsetup gives a new Linux host VM what every one has, once, before it is any host's (`symphony-agent
// set-up`): nothing here is of one host, so it holds no token and no key. It is safe to run again: a step skips what
// is there. Ubuntu's updates are installed here and nowhere else: a VM never updates itself under what it runs.
package linuxsetup

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strings"

	"github.com/tonypine/symphony/host_agent/internal/download"
)

// The Sysbox a GitHub job's container runs under (package githubrunner): its Docker is the job's own, and the container
// has no privilege on the VM. The digests are the ones its release names.
const sysboxVersion = "0.7.2"

var sysboxSHA256 = map[string]string{
	"amd64": "50cde0e1124c2f028792ca66ab6b3949730ec38768dca1ef93d669802275ddd9",
	"arm64": "b565c1ae4fbd4df4892e771edf121e4308db5b4699402b45768d00cda52ea2e9",
}

// packages are Ubuntu's: Docker with Compose for the sites and the sandboxes.
var packages = []string{"docker.io", "docker-compose-v2"}

// What apt reads last, so it wins over Ubuntu's own setting: nothing is updated by itself. An update restarts the
// services it touches (containerd among them) under whatever runs, so a VM has the updates its copy was set up with,
// and gets newer ones with a newer copy.
const noAutomaticUpdates = `APT::Periodic::Update-Package-Lists "0";
APT::Periodic::Unattended-Upgrade "0";
`

// The timers that start apt by themselves.
var updateTimers = []string{"apt-daily.timer", "apt-daily-upgrade.timer"}

// SetUp sets a VM up. The fields are a test's to change.
type SetUp struct {
	// WithoutSysbox leaves Sysbox out, for a machine that can't have it: it then takes no GitHub job.
	WithoutSysbox bool
	// MachineIDPath, NoAutomaticUpdatesPath and SysboxURL default to the system's and to Sysbox's release.
	MachineIDPath, NoAutomaticUpdatesPath, SysboxURL string
	HTTP                                             *http.Client
}

// Run runs each step and says on progress when it begins and what it did, as one may take minutes; the first that fails ends
// it, named, with what it printed.
func (s SetUp) Run(ctx context.Context, progress io.Writer) error {
	for _, step := range []struct {
		name string
		run  func(context.Context) (string, error)
	}{
		{"the system's updates", s.installUpdatesOnce},
		{"Docker", s.ensureDocker},
		{"Sysbox", s.ensureSysbox},
		{"the machine id", s.forgetMachineID},
	} {
		fmt.Fprintf(progress, "started: %s\n", step.name)
		did, err := step.run(ctx)
		if err != nil {
			return fmt.Errorf("%s: %w", step.name, err)
		}
		fmt.Fprintln(progress, did)
	}
	return nil
}

// installUpdatesOnce installs every update Ubuntu has now and turns its automatic ones off, the timers first so that
// none starts beside this. What tells it was done is the setting itself, written last.
func (s SetUp) installUpdatesOnce(ctx context.Context) (string, error) {
	path := s.NoAutomaticUpdatesPath
	if path == "" {
		path = "/etc/apt/apt.conf.d/99-symphony-no-automatic-updates"
	}
	if _, err := os.Stat(path); err == nil {
		return "skipped: updates (installed when it was set up, automatic ones off)", nil
	}
	if _, err := command(ctx, "systemctl", append([]string{"mask", "--now"}, updateTimers...)...); err != nil {
		return "", err
	}
	if _, err := command(ctx, "apt-get", "-o", "DPkg::Lock::Timeout=300", "update"); err != nil {
		return "", err
	}
	if _, err := command(ctx, "apt-get", "-o", "DPkg::Lock::Timeout=300", "-o", "Dpkg::Options::=--force-confold", "dist-upgrade", "-y"); err != nil {
		return "", err
	}
	return "installed: every update, and automatic updates off", os.WriteFile(path, []byte(noAutomaticUpdates), 0o644)
}

func (s SetUp) ensureDocker(ctx context.Context) (string, error) {
	did := "skipped: docker (installed)"
	if _, err := command(ctx, "docker", "compose", "version"); err != nil {
		if _, err := command(ctx, "apt-get", "-o", "DPkg::Lock::Timeout=300", "update"); err != nil {
			return "", err
		}
		if _, err := command(ctx, "apt-get", append([]string{"-o", "DPkg::Lock::Timeout=300", "install", "-y"}, packages...)...); err != nil {
			return "", err
		}
		if _, err := command(ctx, "systemctl", "enable", "--now", "docker"); err != nil {
			return "", err
		}
		did = "installed: " + strings.Join(packages, ", ")
	}
	_, err := command(ctx, "docker", "info")
	return did, err
}

func (s SetUp) ensureSysbox(ctx context.Context) (string, error) {
	if s.WithoutSysbox {
		return "skipped: Sysbox (left out)", nil
	}
	if said, err := command(ctx, "dpkg-query", "-W", "-f", "${Version}", "sysbox-ce"); err == nil && strings.HasPrefix(said, sysboxVersion) {
		return "skipped: Sysbox " + sysboxVersion + " (installed)", nil
	}
	folder, err := os.MkdirTemp("", "sysbox")
	if err != nil {
		return "", err
	}
	defer os.RemoveAll(folder)
	archive := filepath.Join(folder, "sysbox-ce.deb")
	if err := s.fetchSysbox(ctx, archive); err != nil {
		return "", err
	}
	// apt installs what the package needs beside it, and the package has Docker know the runtime.
	if _, err := command(ctx, "apt-get", "-o", "DPkg::Lock::Timeout=300", "install", "-y", archive); err != nil {
		return "", err
	}
	if said, err := command(ctx, "docker", "info", "--format", "{{json .Runtimes}}"); err != nil || !strings.Contains(said, "sysbox-runc") {
		return "", errors.Join(fmt.Errorf("docker does not know its runtime: %s", said), err)
	}
	return "installed: Sysbox " + sysboxVersion, nil
}

func (s SetUp) fetchSysbox(ctx context.Context, path string) error {
	want, ok := sysboxSHA256[runtime.GOARCH]
	if !ok {
		return fmt.Errorf("there is none for %s", runtime.GOARCH)
	}
	url := s.SysboxURL
	if url == "" {
		url = fmt.Sprintf("https://github.com/nestybox/sysbox/releases/download/v%[1]s/sysbox-ce_%[1]s.linux_%[2]s.deb", sysboxVersion, runtime.GOARCH)
	}
	client := s.HTTP
	if client == nil {
		client = http.DefaultClient
	}
	return download.Guarded(ctx, 0, "Sysbox's download", func(ctx context.Context, moved func()) error {
		request, err := http.NewRequestWithContext(ctx, http.MethodGet, url, nil)
		if err != nil {
			return err
		}
		response, err := client.Do(request)
		if err != nil {
			return err
		}
		defer response.Body.Close()
		if response.StatusCode != http.StatusOK {
			return fmt.Errorf("%s answered %s", url, response.Status)
		}
		file, err := os.Create(path)
		if err != nil {
			return err
		}
		defer file.Close()
		sum := sha256.New()
		if _, err := io.Copy(io.MultiWriter(file, sum), download.Progress{Reader: response.Body, Moved: moved}); err != nil {
			return err
		}
		if got := hex.EncodeToString(sum.Sum(nil)); got != want {
			return fmt.Errorf("%s has SHA-256 %s, not %s", url, got, want)
		}
		return file.Close()
	})
}

// forgetMachineID leaves the VM without one, which systemd makes anew at the next start: no two VMs made of the copy
// share one.
func (s SetUp) forgetMachineID(context.Context) (string, error) {
	path := s.MachineIDPath
	if path == "" {
		path = "/etc/machine-id"
	}
	return "installed: no machine id", os.Truncate(path, 0)
}

// command runs a program and answers what it printed; its error holds the last of it.
func command(ctx context.Context, name string, args ...string) (string, error) {
	run := exec.CommandContext(ctx, name, args...)
	run.Env = append(os.Environ(), "DEBIAN_FRONTEND=noninteractive")
	output, err := run.CombinedOutput()
	if err != nil {
		said := strings.TrimSpace(string(output))
		return string(output), fmt.Errorf("%s %s: %w: %s", name, strings.Join(args, " "), err, said[max(0, len(said)-2000):])
	}
	return string(output), nil
}
