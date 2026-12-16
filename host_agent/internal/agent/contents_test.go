package agent

import (
	"context"
	"encoding/json"
	"errors"
	"strings"
	"testing"
)

func TestTheHostSaysWhatLivesOnItBesideItsRuns(t *testing.T) {
	containers := "quatro-anos-app-site-1|quatro-anos-app|\nquatro-anos-app-api-1|quatro-anos-app|\nby-hand||\nsymphony-sbx-sy-1||SY-1\n"
	volumes := "data_postgres_data|data|\ndata_redis_data|data|\nalone||\n0eeefb|| anonymous\nsymphony-sbx-sy-1-work||SY-1\n"
	docker := func(answers map[string]string, fail string) func(context.Context, string, ...string) ([]byte, error) {
		return func(_ context.Context, _ string, args ...string) ([]byte, error) {
			if args[0] == fail {
				return []byte("Cannot connect to the Docker daemon"), errors.New("exit status 1")
			}
			return []byte(answers[args[0]]), nil
		}
	}
	for _, c := range []struct{ containers, volumes, fail, want string }{
		{containers, volumes, "", `{"projects":[{"name":"alone","containers":0,"volumes":["alone"]},{"name":"by-hand","containers":1},{"name":"data","containers":0,"volumes":["data_postgres_data","data_redis_data"]},{"name":"quatro-anos-app","containers":2}]}`},
		{"", "\n", "", `{"projects":[]}`},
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

// Every report of a host says it, the heartbeat's too, whatever the pass is doing; a host that runs no
// containers says it holds nothing.
func TestEveryReportSaysWhatTheHostHolds(t *testing.T) {
	fake := &symphony{manifest: oneProject}
	d := &docker{ps: "", containers: "site|quatro-anos-app|\n"}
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
	a.EnvironmentsOff = true
	a.Pass(context.Background())
	if last := fake.reports[len(fake.reports)-1]; last.Contents == nil || len(last.Contents.Projects) != 0 || last.Contents.Error != "" {
		t.Fatalf("a host without containers: %+v", last.Contents)
	}
}
