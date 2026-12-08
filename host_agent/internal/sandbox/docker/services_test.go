package docker

import (
	"context"
	"net"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/tonypine/symphony/host_agent/internal/uisession"
)

func (f fixture) runningServices(t *testing.T) []string {
	t.Helper()
	data, err := os.ReadFile(filepath.Join(f.state, "services"))
	if err != nil && !os.IsNotExist(err) {
		t.Fatal(err)
	}
	return strings.Fields(string(data))
}

func TestAppServicesRunOnTheSandboxsNetworkAtTheirNamesAndGoWithIt(t *testing.T) {
	f := setup(t)
	ctx := context.Background()
	box, err := f.driver.Create(ctx, parsedSpec(t))
	if err != nil {
		t.Fatal(err)
	}
	socket := filepath.Join(f.control, box.Key, "agent.sock")
	httpClient := &http.Client{Transport: &http.Transport{DialContext: func(ctx context.Context, _, _ string) (net.Conn, error) {
		return (&net.Dialer{}).DialContext(ctx, "unix", socket)
	}}}
	body := `{"pass_id":"run-1","services":[{"name":"postgres","image":"postgres:16","env":{"POSTGRES_HOST_AUTH_METHOD":"trust"}},{"name":"redis","image":"redis:latest"}]}`
	response, err := httpClient.Post("http://agent"+uisession.ServicesPath, "application/json", strings.NewReader(body))
	if err != nil || response.StatusCode != http.StatusOK {
		t.Fatalf("start %v %v", response, err)
	}
	response.Body.Close()

	started := f.linesStarting(t, "run -d ")
	want := "run -d --name symphony-svc-formbricks-SY-1-postgres --label symphony.ticket=formbricks-SY-1 --label symphony.service=postgres " +
		"--network symphony-sbx-formbricks-SY-1-net --network-alias postgres --security-opt no-new-privileges -e POSTGRES_HOST_AUTH_METHOD=trust postgres:16"
	if len(started) != 2 || started[0] != want || !strings.HasSuffix(started[1], "--network-alias redis --security-opt no-new-privileges redis:latest") {
		t.Fatalf("started %q", started)
	}
	if got := f.runningServices(t); len(got) != 2 {
		t.Fatalf("running %v", got)
	}

	// The next pass starts from fresh services.
	if err := (appServices{ticket: box.Key}).Start(ctx, []uisession.Service{{Name: "redis", Image: "redis:7"}}); err != nil {
		t.Fatal(err)
	}
	if got := f.runningServices(t); len(got) != 1 || got[0] != "symphony-svc-formbricks-SY-1-redis" {
		t.Fatalf("running %v", got)
	}

	if err := f.driver.Remove(ctx, box); err != nil {
		t.Fatal(err)
	}
	if got := f.runningServices(t); len(got) != 0 {
		t.Fatalf("services outlive their sandbox: %v", got)
	}
}

func TestAServiceThatDoesNotStartIsNamedAndStopWithNoneIsDone(t *testing.T) {
	f := setup(t)
	ctx := context.Background()
	services := appServices{ticket: "formbricks-SY-1"}
	if err := services.Stop(ctx); err != nil {
		t.Fatal(err)
	}
	if len(f.linesStarting(t, "rm -f")) != 0 {
		t.Fatalf("removed with none running: %v", f.commandLines(t))
	}

	t.Setenv("FAKE_REFUSED_IMAGE", "nosuch:latest")
	err := services.Start(ctx, []uisession.Service{{Name: "nosuch", Image: "nosuch:latest"}})
	if err == nil || !strings.Contains(err.Error(), "app service nosuch (nosuch:latest)") || !strings.Contains(err.Error(), "pull access denied") {
		t.Fatalf("error %v", err)
	}
	if err := services.Start(ctx, []uisession.Service{{Name: "x", Image: "-x"}}); err == nil {
		t.Fatal("a flag ran as an image")
	}
}
