package uisession

import (
	"context"
	"errors"
	"io"
	"net/http"
	"strings"
	"sync"
	"testing"
)

type fakeServices struct {
	mu      sync.Mutex
	started [][]Service
	added   [][]Service
	stops   int
	fail    error
}

func (f *fakeServices) Start(_ context.Context, services []Service) error {
	f.mu.Lock()
	defer f.mu.Unlock()
	if f.fail != nil {
		return f.fail
	}
	f.started = append(f.started, services)
	return nil
}

func (f *fakeServices) Add(_ context.Context, services []Service) error {
	f.mu.Lock()
	defer f.mu.Unlock()
	if f.fail != nil {
		return f.fail
	}
	f.added = append(f.added, services)
	return nil
}

func (f *fakeServices) Stop(context.Context) error {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.stops++
	return f.fail
}

func send(t *testing.T, socket, method, body string) (int, string) {
	t.Helper()
	request, err := http.NewRequest(method, "http://agent"+ServicesPath+"?pass=run-1", strings.NewReader(body))
	if err != nil {
		t.Fatal(err)
	}
	response, err := client(socket).Do(request)
	if err != nil {
		t.Fatal(err)
	}
	defer response.Body.Close()
	answer, _ := io.ReadAll(response.Body)
	return response.StatusCode, string(answer)
}

func TestAppServicesAreStartedAndRemovedThroughTheAgentSocket(t *testing.T) {
	services := &fakeServices{}
	socket := listen(t, &Server{Fetcher: &fakeFetcher{}, Launcher: &processTable{}, Services: services})

	status, body := send(t, socket, http.MethodPost, `{"pass_id":"run-1","services":[{"name":"postgres","image":"postgres:16","port":5432,"env":{"POSTGRES_HOST_AUTH_METHOD":"trust"}},{"name":"redis","image":"redis:latest","env":{}}]}`)
	if status != http.StatusOK {
		t.Fatalf("start %d %s", status, body)
	}
	if len(services.started) != 1 || len(services.started[0]) != 2 || services.started[0][0].Env["POSTGRES_HOST_AUTH_METHOD"] != "trust" || services.started[0][0].Port != 5432 {
		t.Fatalf("started %+v", services.started)
	}

	// A request with add starts its services beside the ones that run.
	if status, body := send(t, socket, http.MethodPost, `{"pass_id":"run-1","add":true,"services":[{"name":"nats","image":"nats:2"}]}`); status != http.StatusOK {
		t.Fatalf("add %d %s", status, body)
	}
	if len(services.started) != 1 || len(services.added) != 1 || services.added[0][0].Name != "nats" {
		t.Fatalf("started %+v added %+v", services.started, services.added)
	}

	if status, body := send(t, socket, http.MethodDelete, ""); status != http.StatusOK || services.stops != 1 {
		t.Fatalf("stop %d %s (%d stops)", status, body, services.stops)
	}
	if status, _ := send(t, socket, http.MethodGet, ""); status != http.StatusMethodNotAllowed {
		t.Fatalf("get %d", status)
	}
}

func TestARequestForServicesThatAreNotOnesStartsNone(t *testing.T) {
	services := &fakeServices{}
	socket := listen(t, &Server{Fetcher: &fakeFetcher{}, Launcher: &processTable{}, Services: services})

	for _, body := range []string{
		`not json`,
		`{"services":[]}`,
		`{"services":[{"name":"Postgres","image":"postgres:16"}]}`,
		`{"services":[{"name":"db","image":"--privileged"}]}`,
		`{"services":[{"name":"db","image":"postgres"},{"name":"db","image":"mysql"}]}`,
		`{"services":[{"name":"db","image":"postgres","env":{"A B":"x"}}]}`,
		`{"pass_id":"../x","services":[{"name":"db","image":"postgres"}]}`,
		`{"services":[{"name":"db","image":"postgres","port":70000}]}`,
		`{"services":[{"name":"db","image":"postgres","port":-1}]}`,
	} {
		if status, answer := send(t, socket, http.MethodPost, body); status != http.StatusBadRequest {
			t.Errorf("%s: %d %s", body, status, answer)
		}
	}
	if len(services.started) != 0 {
		t.Fatalf("started %+v", services.started)
	}
}

func TestServicesTheHostCannotStartAreABadGatewayAndAHostWithoutThemSaysSo(t *testing.T) {
	failing := &fakeServices{fail: errors.New("pull access denied for nosuch")}
	socket := listen(t, &Server{Fetcher: &fakeFetcher{}, Launcher: &processTable{}, Services: failing})
	if status, body := send(t, socket, http.MethodPost, `{"services":[{"name":"nosuch","image":"nosuch:latest"}]}`); status != http.StatusBadGateway || !strings.Contains(body, "pull access denied") {
		t.Fatalf("start %d %s", status, body)
	}
	if status, body := send(t, socket, http.MethodPost, `{"add":true,"services":[{"name":"nosuch","image":"nosuch:latest"}]}`); status != http.StatusBadGateway || !strings.Contains(body, "pull access denied") {
		t.Fatalf("add %d %s", status, body)
	}
	if status, _ := send(t, socket, http.MethodDelete, ""); status != http.StatusBadGateway {
		t.Fatalf("stop %d", status)
	}
	// A start that failed on its image is told apart from a service that did not run.
	failing.fail = ImageError{Err: errors.New("app service nosuch (nosuch:latest): pull access denied")}
	if status, body := send(t, socket, http.MethodPost, `{"add":true,"services":[{"name":"nosuch","image":"nosuch:latest"}]}`); status != http.StatusUnprocessableEntity || !strings.Contains(body, "pull access denied") {
		t.Fatalf("add %d %s", status, body)
	}

	none := listen(t, &Server{Fetcher: &fakeFetcher{}, Launcher: &processTable{}})
	if status, body := send(t, none, http.MethodPost, `{"services":[{"name":"db","image":"postgres"}]}`); status != http.StatusNotImplemented || !strings.Contains(body, "Linux host") {
		t.Fatalf("no services %d %s", status, body)
	}
}
