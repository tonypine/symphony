//go:build !windows

package linuxsetup

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"testing"
)

type vm struct {
	setUp SetUp
	bin   string
}

// newVM has stand-ins for the system's programs, each noting how it was called.
func newVM(t *testing.T) vm {
	t.Helper()
	root := t.TempDir()
	v := vm{bin: filepath.Join(root, "bin"), setUp: SetUp{MachineIDPath: filepath.Join(root, "machine-id"), NoAutomaticUpdatesPath: filepath.Join(root, "no-automatic-updates")}}
	if err := os.MkdirAll(v.bin, 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(v.setUp.MachineIDPath, []byte("0123\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	t.Setenv("PATH", v.bin+":/usr/bin:/bin")
	v.program(t, "docker", `case "$*" in *Runtimes*) echo '{"runc":{},"sysbox-runc":{}}' ;; esac`)
	v.program(t, "dpkg-query", "exit 1")
	v.program(t, "apt-get", "")
	v.program(t, "systemctl", "")
	archive := []byte("the package")
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) { _, _ = w.Write(archive) }))
	t.Cleanup(server.Close)
	v.setUp.SysboxURL = server.URL
	sum, known := sha256.Sum256(archive), sysboxSHA256[runtime.GOARCH]
	sysboxSHA256[runtime.GOARCH] = hex.EncodeToString(sum[:])
	t.Cleanup(func() { sysboxSHA256[runtime.GOARCH] = known })
	return v
}

func (v vm) program(t *testing.T, name, body string) {
	t.Helper()
	text := "#!/bin/sh\necho " + name + " \"$*\" >> " + filepath.Join(v.bin, "calls") + "\n" + body + "\n"
	if err := os.WriteFile(filepath.Join(v.bin, name), []byte(text), 0o755); err != nil {
		t.Fatal(err)
	}
}

func (v vm) calls() string {
	text, _ := os.ReadFile(filepath.Join(v.bin, "calls"))
	return string(text)
}

func TestANewVMGetsItsUpdatesOnceThenDockerSysboxAndNoMachineID(t *testing.T) {
	v := newVM(t)
	v.program(t, "docker", `case "$*" in "compose version") exit 1 ;; *Runtimes*) echo sysbox-runc ;; esac`)
	var progress bytes.Buffer
	if err := v.setUp.Run(context.Background(), &progress); err != nil {
		t.Fatal(err)
	}
	if said := progress.String(); !strings.HasPrefix(said, "started: the system's updates\ninstalled: every update, and automatic updates off\nstarted: Docker\n") {
		t.Fatalf("progress\n%s", said)
	}
	at := 0
	for _, want := range []string{"systemctl mask --now apt-daily.timer apt-daily-upgrade.timer", "dist-upgrade -y", "install -y docker.io docker-compose-v2", "systemctl enable --now docker", "sysbox-ce.deb"} {
		next := strings.Index(v.calls()[at:], want)
		if next < 0 {
			t.Fatalf("missing %q, in this order, in\n%s", want, v.calls())
		}
		at += next
	}
	if text, err := os.ReadFile(v.setUp.NoAutomaticUpdatesPath); err != nil || !strings.Contains(string(text), `APT::Periodic::Unattended-Upgrade "0";`) {
		t.Fatalf("automatic updates %q, %v", text, err)
	}
	if text, err := os.ReadFile(v.setUp.MachineIDPath); err != nil || len(text) != 0 {
		t.Fatalf("machine id %q, %v", text, err)
	}
}

func TestWhatIsThereIsNotInstalledAgain(t *testing.T) {
	v := newVM(t)
	v.program(t, "dpkg-query", "echo "+sysboxVersion+"-0")
	if err := os.WriteFile(v.setUp.NoAutomaticUpdatesPath, []byte(noAutomaticUpdates), 0o644); err != nil {
		t.Fatal(err)
	}
	var progress bytes.Buffer
	if err := v.setUp.Run(context.Background(), &progress); err != nil || strings.Contains(v.calls(), "apt-get") {
		t.Fatalf("err = %v, calls\n%s", err, v.calls())
	}
	v.program(t, "dpkg-query", "exit 1")
	v.setUp.WithoutSysbox = true
	if err := v.setUp.Run(context.Background(), &progress); err != nil || strings.Contains(v.calls(), "apt-get") {
		t.Fatalf("err = %v, calls\n%s", err, v.calls())
	}
}

func TestAStepThatFailsIsNamedWithWhatItPrinted(t *testing.T) {
	for _, test := range []struct {
		name, want string
		breaks     func(vm) vm
	}{
		{"the timers", "the system's updates: systemctl mask --now apt-daily.timer apt-daily-upgrade.timer: exit status 1: no systemd", func(v vm) vm {
			v.program(t, "systemctl", "echo no systemd; exit 1")
			return v
		}},
		{"the updates' list", "the system's updates: apt-get -o DPkg::Lock::Timeout=300 update: exit status 100: no network", func(v vm) vm {
			v.program(t, "apt-get", "echo no network; exit 100")
			return v
		}},
		{"an update", "dist-upgrade -y: exit status 100: broken", func(v vm) vm {
			v.program(t, "apt-get", `case "$*" in *dist-upgrade*) echo broken; exit 100 ;; esac`)
			return v
		}},
		{"apt", "Docker: apt-get -o DPkg::Lock::Timeout=300 update: exit status 100: no network", func(v vm) vm {
			if err := os.WriteFile(v.setUp.NoAutomaticUpdatesPath, nil, 0o644); err != nil {
				t.Fatal(err)
			}
			v.program(t, "docker", "exit 1")
			v.program(t, "apt-get", "echo no network; exit 100")
			return v
		}},
		{"the daemon", "Docker: docker info: exit status 1: no daemon", func(v vm) vm {
			v.program(t, "docker", `[ "$1" = compose ] || { echo no daemon; exit 1; }`)
			return v
		}},
		{"another archive", "Sysbox: ", func(v vm) vm {
			sysboxSHA256[runtime.GOARCH] = "0000"
			return v
		}},
		{"no archive", "answered 404", func(v vm) vm {
			server := httptest.NewServer(http.NotFoundHandler())
			t.Cleanup(server.Close)
			v.setUp.SysboxURL = server.URL
			return v
		}},
		{"a runtime docker does not know", "Sysbox: docker does not know its runtime", func(v vm) vm {
			v.program(t, "docker", "")
			return v
		}},
		{"the machine id", "the machine id: ", func(v vm) vm {
			v.setUp.MachineIDPath += "-missing"
			return v
		}},
	} {
		t.Run(test.name, func(t *testing.T) {
			v := test.breaks(newVM(t))
			if err := v.setUp.Run(context.Background(), &bytes.Buffer{}); err == nil || !strings.Contains(err.Error(), test.want) {
				t.Fatalf("err = %v, want %q", err, test.want)
			}
		})
	}
}
