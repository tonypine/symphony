package setup

import (
	"context"
	"errors"
	"io"
	"net/http"
	"net/http/httptest"
	"net/url"
	"strings"
	"testing"

	"github.com/tonypine/symphony/host_agent/internal/channel"
)

// machine is an agent that keeps what the page asked of it; err is what it answers.
type machine struct {
	paired   bool
	settings *channel.VMSettings
	codes    []string
	changes  []channel.Settings
	err      error
	// pairCtxErr is the pairing context's error when Pair was called.
	pairCtxErr error
}

func (m *machine) Paired() bool                    { return m.paired }
func (m *machine) VMSettings() *channel.VMSettings { return m.settings }
func (m *machine) Pair(ctx context.Context, code string) error {
	m.pairCtxErr = ctx.Err()
	m.codes = append(m.codes, code)
	if m.err == nil {
		m.paired = true
	}
	return m.err
}
func (m *machine) ChangeVMSettings(_ context.Context, settings channel.Settings) error {
	m.changes = append(m.changes, settings)
	return m.err
}

// serve answers request as the page at address.
func serve(m *machine, request *http.Request) (*http.Response, string) {
	recorder := httptest.NewRecorder()
	Page{Machine: m, Address: "127.0.0.1:47100"}.Handler().ServeHTTP(recorder, request)
	response := recorder.Result()
	body, _ := io.ReadAll(response.Body)
	return response, string(body)
}

func get(path string) *http.Request {
	request := httptest.NewRequest(http.MethodGet, "http://127.0.0.1:47100"+path, nil)
	return request
}

func postForm(path string, form url.Values) *http.Request {
	request := httptest.NewRequest(http.MethodPost, "http://127.0.0.1:47100"+path, strings.NewReader(form.Encode()))
	request.Header.Set("Content-Type", "application/x-www-form-urlencoded")
	request.Header.Set("Origin", "http://127.0.0.1:47100")
	return request
}

func TestAnUnpairedMachineAsksForTheCodeAndPairsWithIt(t *testing.T) {
	m := &machine{}
	response, body := serve(m, get("/setup"))
	if response.StatusCode != http.StatusOK || !strings.Contains(body, `action="/setup/pair"`) || strings.Contains(body, "cpu_cores") {
		t.Fatalf("%d\n%s", response.StatusCode, body)
	}
	if response.Header.Get("Cache-Control") != "no-store" {
		t.Fatal("the page is not cached")
	}

	response, _ = serve(m, postForm("/setup/pair", url.Values{"code": {" k7mp-2xqd "}}))
	if response.StatusCode != http.StatusSeeOther || response.Header.Get("Location") != "/setup" || len(m.codes) != 1 || m.codes[0] != "k7mp-2xqd" {
		t.Fatalf("%d %s, codes %v", response.StatusCode, response.Header.Get("Location"), m.codes)
	}
}

// The code's trade goes on when whoever sent it stops waiting: Symphony may have taken it already.
func TestAPairingGoesOnWhenTheSenderStopsWaiting(t *testing.T) {
	m := &machine{}
	ctx, cancel := context.WithCancel(context.Background())
	cancel()
	serve(m, postForm("/setup/pair", url.Values{"code": {"K7MP-2XQD"}}).WithContext(ctx))
	if len(m.codes) != 1 || m.pairCtxErr != nil {
		t.Fatalf("codes %v, context %v", m.codes, m.pairCtxErr)
	}
}

func TestWhatSymphonySaidIsOnThePage(t *testing.T) {
	cases := []struct {
		err  error
		want string
	}{
		{&channel.RefusedError{Status: 422, Code: "pairing_code_invalid", Message: "That code is not valid. Ask Symphony for a new one."}, "That code is not valid. Ask Symphony for a new one."},
		{&channel.RefusedError{Method: "POST", Path: "/pairing", Status: 429, Body: "slow down"}, "POST /pairing: 429 slow down"},
		{&channel.RefusedError{Method: "POST", Path: "/pairing", Status: 502}, Unreachable},
		{&url.Error{Op: "Post", URL: "http://symphony", Err: errors.New("connection refused")}, Unreachable},
		{errors.New("this machine is paired already"), "This machine is paired already."},
	}
	for _, c := range cases {
		m := &machine{err: c.err}
		response, body := serve(m, postForm("/setup/pair", url.Values{"code": {"K7MP-2XQD"}}))
		if response.StatusCode != http.StatusUnprocessableEntity || !strings.Contains(body, `class="problem">`+c.want) || m.paired {
			t.Fatalf("%v: %d\n%s", c.err, response.StatusCode, body)
		}
	}
	m := &machine{}
	if _, body := serve(m, postForm("/setup/pair", url.Values{"code": {"  "}})); !strings.Contains(body, "Type the code Symphony shows.") || len(m.codes) != 0 {
		t.Fatalf("an empty code is not sent:\n%s", body)
	}
}

// The installer's window pairs through the same form, asking for JSON: 204, or the refusal's code
// and words.
func TestAFormAskedForJSONAnswersTheRefusalAsJSON(t *testing.T) {
	asJSON := func(form url.Values) *http.Request {
		request := postForm("/setup/pair", form)
		request.Header.Set("Accept", "application/json")
		return request
	}
	cases := []struct {
		m    *machine
		code string
		want string
	}{
		{&machine{err: &channel.RefusedError{Status: 422, Code: "expired", Message: "This code has expired: mint another in Symphony."}}, "", `{"code":"expired","message":"This code has expired: mint another in Symphony."}`},
		{&machine{err: &channel.RefusedError{Status: 429, Code: "too_many_attempts", Message: "Too many wrong codes: try again in 10 minutes."}}, "", `{"code":"too_many_attempts","message":"Too many wrong codes: try again in 10 minutes."}`},
		{&machine{err: &url.Error{Op: "Post", URL: "http://symphony", Err: errors.New("connection refused")}}, "", `{"code":"unreachable","message":"Symphony unreachable"}`},
		{&machine{err: errors.New("disk full")}, "", `{"code":"other","message":"Disk full."}`},
		{&machine{paired: true}, "", `{"code":"already_paired","message":"This machine is paired already."}`},
		{&machine{}, " ", `{"code":"no_code","message":"Type the code Symphony shows."}`},
	}
	for _, c := range cases {
		code := "K7MP-2XQD"
		if c.code != "" {
			code = c.code
		}
		response, body := serve(c.m, asJSON(url.Values{"code": {code}}))
		if response.StatusCode != http.StatusUnprocessableEntity || response.Header.Get("Content-Type") != "application/json" || strings.TrimSpace(body) != c.want {
			t.Fatalf("%v: %d %s", c.m.err, response.StatusCode, body)
		}
	}
	m := &machine{}
	if response, body := serve(m, asJSON(url.Values{"code": {"K7MP-2XQD"}})); response.StatusCode != http.StatusNoContent || body != "" || !m.paired {
		t.Fatalf("paired: %d %q", response.StatusCode, body)
	}
}

func TestAPairedMachineChoosesItsSettingsWithinItsLimits(t *testing.T) {
	m := &machine{paired: true, settings: &channel.VMSettings{
		Limits:    map[string]channel.Limit{"cpu_cores": {Min: 1, Max: 14}, "memory_gb": {Min: 4, Max: 28}, "disk_gb": {Min: 100, Max: 480}},
		Suggested: channel.Settings{CPUCores: 8, MemoryGB: 16, DiskGB: 100},
	}}
	_, body := serve(m, get("/setup"))
	for _, want := range []string{`name="cpu_cores" type="number" value="8" min="1" max="14"`, `name="memory_gb" type="number" value="16" min="4" max="28"`, `name="disk_gb" type="number" value="100" min="100" max="480"`, "1–14 cores"} {
		if !strings.Contains(body, want) {
			t.Fatalf("missing %q in\n%s", want, body)
		}
	}
	if strings.Contains(body, "Applying") || strings.Contains(body, `class="dot red"`) {
		t.Fatalf("nothing pending or failed:\n%s", body)
	}

	response, _ := serve(m, postForm("/setup/settings", url.Values{"cpu_cores": {"6"}, "memory_gb": {"12"}, "disk_gb": {"120"}}))
	if response.StatusCode != http.StatusSeeOther || len(m.changes) != 1 || m.changes[0] != (channel.Settings{CPUCores: 6, MemoryGB: 12, DiskGB: 120}) {
		t.Fatalf("%d, changes %v", response.StatusCode, m.changes)
	}
	if _, body := serve(m, postForm("/setup/settings", url.Values{"cpu_cores": {"six"}, "memory_gb": {"12"}, "disk_gb": {"120"}})); !strings.Contains(body, "Cores, memory and disk are whole numbers.") || len(m.changes) != 1 {
		t.Fatalf("not a number:\n%s", body)
	}

	m.settings.Current = &channel.Settings{CPUCores: 6, MemoryGB: 12, DiskGB: 120}
	m.settings.Wanted = &channel.Settings{CPUCores: 4, MemoryGB: 12, DiskGB: 120}
	m.settings.Failed = "Resize-VHD failed"
	_, body = serve(m, get("/setup"))
	for _, want := range []string{`name="cpu_cores" type="number" value="4"`, "Applying once the host VM holds no run", `class="label problem">Resize-VHD failed`} {
		if !strings.Contains(body, want) {
			t.Fatalf("missing %q in\n%s", want, body)
		}
	}
	m.settings.Wanted = nil
	if _, body = serve(m, get("/setup")); !strings.Contains(body, `name="cpu_cores" type="number" value="6"`) {
		t.Fatalf("the current settings:\n%s", body)
	}

	// Paired, before Symphony said anything of the settings: no form.
	m.settings = nil
	if _, body = serve(m, get("/setup")); strings.Contains(body, "<form") {
		t.Fatalf("no form without settings:\n%s", body)
	}
}

func TestOnlyThisMachinesOwnPageActs(t *testing.T) {
	m := &machine{}
	rebound := postForm("/setup/pair", url.Values{"code": {"K7MP-2XQD"}})
	rebound.Host = "evil.example:47100"
	if response, _ := serve(m, rebound); response.StatusCode != http.StatusForbidden {
		t.Fatalf("another name = %d", response.StatusCode)
	}
	for _, origin := range []string{"", "http://evil.example", "http://localhost:47100"} {
		request := postForm("/setup/pair", url.Values{"code": {"K7MP-2XQD"}})
		request.Header.Set("Origin", origin)
		if response, _ := serve(m, request); response.StatusCode != http.StatusForbidden {
			t.Fatalf("origin %q = %d", origin, response.StatusCode)
		}
	}
	if len(m.codes) != 0 {
		t.Fatalf("a refused request reached the agent: %v", m.codes)
	}
	if response, _ := serve(m, get("/setup/pair")); response.StatusCode != http.StatusMethodNotAllowed {
		t.Fatalf("GET /setup/pair = %d", response.StatusCode)
	}
	if response, _ := serve(m, postForm("/setup", nil)); response.StatusCode != http.StatusMethodNotAllowed {
		t.Fatalf("POST /setup = %d", response.StatusCode)
	}
}

func TestThePageHoldsNoStyleOfItsOwn(t *testing.T) {
	for _, m := range []*machine{{}, {paired: true, settings: &channel.VMSettings{Suggested: channel.Settings{CPUCores: 2}}}} {
		_, body := serve(m, get("/setup"))
		if strings.Contains(body, "style=") || !strings.Contains(body, "var(--surface-window)") {
			t.Fatalf("the page takes the shared look only:\n%s", body)
		}
	}
}
