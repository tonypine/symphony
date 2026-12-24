package packagecache

import (
	"fmt"
	"net"
	"os/exec"
	"strings"
	"testing"
	"time"
)

const testImage = "alpine:3"

// An integration test with Docker: a container of one ticket reads a package, the registry goes, and a container of another
// ticket gets the same one. Each is known to the proxy by its address on the bridge, as a sandbox is.
func TestContainersOfTwoTicketsShareAPackage(t *testing.T) {
	if exec.Command("docker", "version").Run() != nil {
		t.Skip("no Docker daemon answers")
	}
	if exec.Command("docker", "image", "inspect", testImage).Run() != nil {
		if output, err := exec.Command("docker", "pull", "-q", testImage).CombinedOutput(); err != nil {
			t.Skipf("no %s: %s", testImage, output)
		}
	}
	docker := func(args ...string) string {
		t.Helper()
		output, err := exec.Command("docker", args...).CombinedOutput()
		if err != nil {
			t.Fatalf("docker %s: %v\n%s", strings.Join(args, " "), err, output)
		}
		return strings.TrimSpace(string(output))
	}
	gateway := docker("network", "inspect", "bridge", "--format", "{{(index .IPAM.Config 0).Gateway}}")
	listener, err := net.Listen("tcp", net.JoinHostPort(gateway, "0"))
	if err != nil {
		t.Skipf("the bridge is not this machine's, as with Docker Desktop: %v", err)
	}
	defer listener.Close()

	registries := newRegistries(t, map[string]string{alphaURL: "alpha's bytes"})
	cache, _ := newCache(t, registries)
	proxy := hostProxy(cache)
	go func() { _ = proxy.Serve(listener) }()

	read := func(ticket string) string {
		t.Helper()
		name := fmt.Sprintf("symphony-test-packages-%s-%d", ticket, time.Now().UnixNano())
		t.Cleanup(func() { _ = exec.Command("docker", "rm", "-f", name).Run() })
		docker("run", "-d", "--name", name, testImage, "sleep", "120")
		proxy.Allow(docker("inspect", name, "--format", "{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}"), []string{"registry.npmjs.org:443"})
		return docker("exec", name, "wget", "-q", "-T", "10", "-O", "-", "http://"+listener.Addr().String()+"/packages"+alphaFile)
	}
	if body := read("one"); body != "alpha's bytes" {
		t.Fatalf("the first ticket's container: %q", body)
	}
	registries.server.Close()
	if body := read("two"); body != "alpha's bytes" {
		t.Fatalf("the second ticket's container, with the registry closed: %q", body)
	}
}
