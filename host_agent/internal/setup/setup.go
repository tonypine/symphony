// Package setup is a machine's setup page, served by its agent beside the status page on
// 127.0.0.1 only: before the machine is paired, a person types the code Symphony's Add a machine…
// showed; after, they choose the host VM's cores, memory and disk within what the machine allows.
// Both go to Symphony through the agent, which keeps nothing Symphony has not taken: an unreachable
// Symphony changes nothing. A request whose Host is not the page's own address, or a form posted
// from another origin, is refused, so no other page the person opens can pair or change the machine.
// The page has the Mac app's look (webui).
package setup

import (
	"context"
	"errors"
	"html/template"
	"net/http"
	"net/url"
	"strconv"
	"strings"

	"github.com/tonypine/symphony/host_agent/internal/channel"
	"github.com/tonypine/symphony/host_agent/internal/webui"
)

// Machine is the agent the page acts through (agent.Agent).
type Machine interface {
	Paired() bool
	Pair(ctx context.Context, code string) error
	VMSettings() *channel.VMSettings
	ChangeVMSettings(ctx context.Context, settings channel.Settings) error
}

// Page is the setup page of Machine, served at Address (status.Address in the agent).
type Page struct {
	Machine Machine
	Address string
}

// Unreachable is what the page says when Symphony does not answer.
const Unreachable = "Symphony unreachable"

// Handler serves GET /setup, POST /setup/pair and POST /setup/settings.
func (p Page) Handler() http.Handler {
	mux := http.NewServeMux()
	mux.HandleFunc("/setup", func(w http.ResponseWriter, r *http.Request) {
		if r.Method != http.MethodGet && r.Method != http.MethodHead {
			w.Header().Set("Allow", "GET, HEAD")
			http.Error(w, "GET only", http.StatusMethodNotAllowed)
			return
		}
		p.render(w, http.StatusOK, "")
	})
	mux.HandleFunc("/setup/pair", p.post(func(r *http.Request) string {
		code := strings.TrimSpace(r.PostFormValue("code"))
		if code == "" {
			return "Type the code Symphony shows."
		}
		return problem(p.Machine.Pair(r.Context(), code))
	}))
	mux.HandleFunc("/setup/settings", p.post(func(r *http.Request) string {
		settings, ok := formSettings(r)
		if !ok {
			return "Cores, memory and disk are whole numbers."
		}
		return problem(p.Machine.ChangeVMSettings(r.Context(), settings))
	}))
	return p.sameMachineOnly(mux)
}

// post is a form's action: done, back to the page; refused, the page again with why.
func (p Page) post(act func(r *http.Request) string) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		if r.Method != http.MethodPost {
			w.Header().Set("Allow", "POST")
			http.Error(w, "POST only", http.StatusMethodNotAllowed)
			return
		}
		if origin := r.Header.Get("Origin"); origin != "http://"+p.Address {
			http.Error(w, "a form from another page", http.StatusForbidden)
			return
		}
		if why := act(r); why != "" {
			p.render(w, http.StatusUnprocessableEntity, why)
			return
		}
		http.Redirect(w, r, "/setup", http.StatusSeeOther)
	}
}

// sameMachineOnly refuses a request addressed to another name than the page's own: a page of
// another site that points its name at the loopback reaches nothing.
func (p Page) sameMachineOnly(next http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Host != p.Address {
			http.Error(w, "not this machine's page", http.StatusForbidden)
			return
		}
		next.ServeHTTP(w, r)
	})
}

// problem is what the page says of err: nothing when it is nil, Symphony's own words when it
// refused, Unreachable when it did not answer (or a proxy in front of it answered for it).
func problem(err error) string {
	var refused *channel.RefusedError
	var unanswered *url.Error
	switch {
	case err == nil:
		return ""
	case errors.As(err, &refused) && refused.Message != "":
		return refused.Message
	case errors.As(err, &refused) && refused.Status < http.StatusInternalServerError:
		return refused.Error()
	case errors.As(err, &refused), errors.As(err, &unanswered):
		return Unreachable
	}
	text := err.Error()
	return strings.ToUpper(text[:1]) + text[1:] + "."
}

func formSettings(r *http.Request) (channel.Settings, bool) {
	var values [3]int
	for i, name := range []string{"cpu_cores", "memory_gb", "disk_gb"} {
		value, err := strconv.Atoi(strings.TrimSpace(r.PostFormValue(name)))
		if err != nil {
			return channel.Settings{}, false
		}
		values[i] = value
	}
	return channel.Settings{CPUCores: values[0], MemoryGB: values[1], DiskGB: values[2]}, true
}

// field is one setting's row: its label, the form's name, its unit, its value and its limits.
type field struct {
	Label, Name, Unit string
	Value             int
	Limit             channel.Limit
	HasLimit          bool
}

func (p Page) render(w http.ResponseWriter, code int, why string) {
	view := struct {
		Paired  bool
		Problem string
		Fields  []field
		Pending string
		Failed  string
	}{Paired: p.Machine.Paired(), Problem: why}
	if settings := p.Machine.VMSettings(); settings != nil {
		chosen := settings.Suggested
		switch {
		case settings.Wanted != nil:
			chosen = *settings.Wanted
			view.Pending = "Applying once the host VM holds no run"
		case settings.Current != nil:
			chosen = *settings.Current
		}
		view.Failed = settings.Failed
		for _, f := range []field{
			{Label: "CPU", Name: "cpu_cores", Unit: "cores", Value: chosen.CPUCores},
			{Label: "Memory", Name: "memory_gb", Unit: "GB", Value: chosen.MemoryGB},
			{Label: "Disk", Name: "disk_gb", Unit: "GB", Value: chosen.DiskGB},
		} {
			f.Limit, f.HasLimit = settings.Limits[f.Name]
			view.Fields = append(view.Fields, f)
		}
	}
	var body strings.Builder
	_ = page.Execute(&body, view)
	w.Header().Set("Content-Type", "text/html; charset=utf-8")
	w.Header().Set("Cache-Control", "no-store")
	w.WriteHeader(code)
	_ = webui.Render(w, webui.Page{Title: "Set up this machine", Body: template.HTML(body.String())})
}

var page = template.Must(template.New("setup").Parse(`{{if not .Paired}}<h1>Pair this machine</h1>
<form class="group" method="post" action="/setup/pair"><h2>Code from Symphony</h2><div class="card">
<div class="row"><label class="label" for="code">Code</label><span class="input code"><input id="code" name="code" autocomplete="off" autocapitalize="characters" spellcheck="false" maxlength="9" placeholder="XXXX-XXXX" required autofocus></span></div>
</div>{{if .Problem}}<p class="problem">{{.Problem}}</p>{{end}}
<div class="actions"><button class="btn btn-primary" type="submit">Pair</button></div></form>
{{else}}<h1>Host VM settings</h1>
{{if .Fields}}<form class="group" method="post" action="/setup/settings"><h2>Resources</h2><div class="card">
{{range .Fields}}<div class="row"><label class="label" for="{{.Name}}">{{.Label}}</label>{{if .HasLimit}}<span class="value">{{.Limit.Min}}–{{.Limit.Max}} {{.Unit}}</span>{{end}}<span class="input"><input id="{{.Name}}" name="{{.Name}}" type="number" value="{{.Value}}"{{if .HasLimit}} min="{{.Limit.Min}}" max="{{.Limit.Max}}"{{end}} required></span><span class="value">{{.Unit}}</span></div>
{{end}}{{if .Pending}}<div class="row"><span class="dot amber"></span><span class="label">{{.Pending}}</span></div>{{end}}
{{if .Failed}}<div class="row"><span class="dot red"></span><span class="label problem">{{.Failed}}</span></div>{{end}}
</div>{{if .Problem}}<p class="problem">{{.Problem}}</p>{{end}}
<div class="actions"><a class="btn btn-quiet" href="/">Status</a><button class="btn btn-primary" type="submit">Save</button></div></form>
{{else}}{{if .Problem}}<p class="problem">{{.Problem}}</p>{{end}}<div class="actions"><a class="btn btn-quiet" href="/">Status</a></div>{{end}}{{end}}
`))
