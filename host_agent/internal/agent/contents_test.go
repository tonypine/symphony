package agent

import (
	"context"
	"encoding/json"
	"errors"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/tonypine/symphony/host_agent/internal/manifest"
)

func TestTheHostSaysWhatLivesOnItBesideItsRuns(t *testing.T) {
	containers := "quatro-anos-app-site-1|quatro-anos-app||\nquatro-anos-app-api-1|quatro-anos-app||0eeefb,/opt/x\nby-hand|||\nsymphony-sbx-sy-1||SY-1|symphony-sbx-sy-1-work,bbbbbb\n"
	volumes := "data_postgres_data|data||\ndata_redis_data|data||\nalone|||\n0eeefb|||unnamed\nbbbbbb|||unnamed\ncccccc|||unnamed\nsymphony-sbx-sy-1-work||SY-1|\n"
	docker := func(answers map[string]string, fail string) func(context.Context, string, ...string) ([]byte, error) {
		return func(_ context.Context, _ string, args ...string) ([]byte, error) {
			if args[0] == fail {
				return []byte("Cannot connect to the Docker daemon"), errors.New("exit status 1")
			}
			return []byte(answers[args[0]]), nil
		}
	}
	for _, c := range []struct{ containers, volumes, fail, want string }{
		{containers, volumes, "", `{"projects":[{"name":"alone","containers":0,"volumes":["alone"]},{"name":"by-hand","containers":1},{"name":"data","containers":0,"volumes":["data_postgres_data","data_redis_data"]},{"name":"quatro-anos-app","containers":2,"volumes":["0eeefb"]},{"name":"unnamed volumes","containers":0,"volumes":["cccccc"]}],`},
		{"", "\n", "", `{"projects":[],`},
		{containers, volumes, "ps", `"error":"docker ps: exit status 1: Cannot connect to the Docker daemon"`},
		{containers, volumes, "volume", `"error":"docker volume: exit status 1`},
		{"WARNING: something\n", "", "", `"error":"docker ps answered \"WARNING: something\""`},
	} {
		contents := hostContents(context.Background(), docker(map[string]string{"ps": c.containers, "volume": c.volumes}, c.fail))
		got, _ := json.Marshal(contents)
		if !strings.Contains(string(got), c.want) {
			t.Fatalf("got  %s\nwant %s", got, c.want)
		}
	}
}

// Every report of a host says it, the heartbeat's too, whatever the pass is doing, and how old its word is; a host
// with no docker does not know what it holds.
func TestEveryReportSaysWhatTheHostHolds(t *testing.T) {
	fake := &symphony{manifest: oneProject}
	d := &docker{ps: "", containers: "site|quatro-anos-app||\n"}
	a, _ := setup(t, fake, d)
	if err := a.Start(context.Background()); err != nil {
		t.Fatal(err)
	}
	a.Pass(context.Background())
	for i, report := range fake.reports {
		if report.Contents == nil || len(report.Contents.Projects) != 1 || report.Contents.Projects[0].Name != "quatro-anos-app" {
			t.Fatalf("report %d: %+v", i, report.Contents)
		}
	}
	if len(fake.reports) < 2 {
		t.Fatalf("%d reports", len(fake.reports))
	}
	a.heartbeat.contentsAt = time.Now().Add(-time.Minute)
	a.send(context.Background(), a.heartbeat.last)
	if aged := fake.reports[len(fake.reports)-1].Contents.AgeSeconds; aged < 60 || aged > 70 {
		t.Fatalf("a minute old: %d", aged)
	}
	a.EnvironmentsOff = true
	a.Docker = func(context.Context, string, ...string) ([]byte, error) {
		return nil, errors.New(`exec: "docker": executable file not found in $PATH`)
	}
	a.Pass(context.Background())
	if last := fake.reports[len(fake.reports)-1]; last.Contents == nil || !strings.Contains(last.Contents.Error, "executable file not found") {
		t.Fatalf("a host with no docker: %+v", last.Contents)
	}
}

// Each report says how much the sites' data holds, measured anew only when the last measure is old.
func TestTheReportSaysHowMuchTheSitesDataHolds(t *testing.T) {
	fake := &symphony{manifest: oneProject}
	a, _ := setup(t, fake, &docker{})
	if err := a.Start(context.Background()); err != nil {
		t.Fatal(err)
	}
	a.heartbeat.dataBytes, a.heartbeat.dataBytesAt = nil, time.Time{}
	measured, held := 0, "4096\n"
	a.Docker = func(_ context.Context, _ string, args ...string) ([]byte, error) {
		if args[0] == "exec" {
			measured++
			return []byte(held), nil
		}
		return []byte("d1|shop|postgres|\nw1|shop|api|\nr1|a-run|postgres|SY-1\n"), nil
	}
	said := func() map[string]int64 {
		a.report(context.Background(), manifest.Report{})
		return fake.reports[len(fake.reports)-1].DataBytes
	}
	if got := said(); len(got) != 1 || got["shop"] != 4096 || measured != 1 {
		t.Fatalf("%v, measured %d times", got, measured)
	}
	held = "8192\n"
	if got := said(); got["shop"] != 4096 || measured != 1 {
		t.Fatalf("a fresh measure: %v, measured %d times", got, measured)
	}
	a.heartbeat.dataBytesAt = time.Now().Add(-dataMeasuredEvery)
	if got := said(); got["shop"] != 8192 || measured != 2 {
		t.Fatalf("an old measure: %v, measured %d times", got, measured)
	}
}

// A Mac with no docker anywhere says so; one whose docker does not answer does not know what it holds.
func TestAMacWithNoDockerSaysSo(t *testing.T) {
	found, refused := "", error(nil)
	a := &Agent{FindDocker: func() (string, error) { return found, refused }}
	if got := a.contents(context.Background()); !got.NoDocker || got.Error != "" || got.Projects == nil {
		t.Fatalf("contents = %+v", got)
	}
	found = filepath.Join(t.TempDir(), "docker")
	if err := os.WriteFile(found, []byte("#!/bin/sh\necho 'Cannot connect to the Docker daemon' >&2\nexit 1\n"), 0o755); err != nil {
		t.Fatal(err)
	}
	if got := a.contents(context.Background()); got.NoDocker || !strings.Contains(got.Error, "Cannot connect") {
		t.Fatalf("contents = %+v", got)
	}
	// One the agent may not run is there: what it holds is not known.
	found, refused = "", errors.New("docker is at /Users/x/docker")
	if got := a.contents(context.Background()); got.NoDocker || got.Error != refused.Error() {
		t.Fatalf("contents = %+v", got)
	}
}
