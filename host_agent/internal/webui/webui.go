// Package webui is the look of every page the agent serves on the machine (the status page, the
// setup page): the Mac app's design system, as docs/design/design-system.md describes it. Every
// colour, type, radius and space comes from the catalog's tokens.css, embedded here byte for byte
// (a test fails when the copy differs from docs/design/catalog/tokens.css); the rules below copy the
// catalog's Settings group and row, Button, Text field and status dot with those tokens only, and
// hold no colour or size of their own. Light and dark follow the system.
package webui

import (
	_ "embed"
	"html/template"
	"io"
)

// Tokens is the catalog's tokens.css, as it is.
//
//go:embed tokens.css
var Tokens string

// Style is the pages' shared rules: the catalog's shapes, in its tokens only.
const Style = `
body { margin: 0; background: var(--surface-window); background-image: var(--backdrop-glow); color: var(--text-primary); font: var(--type-body); }
main { max-width: var(--measure-narrow); margin: 0 auto; padding: var(--space-8) var(--space-6); display: grid; gap: var(--space-6); }
h1 { margin: 0; display: flex; align-items: center; gap: var(--space-3); font: var(--type-title); letter-spacing: var(--tracking-display); }
.group { display: grid; gap: var(--space-2); }
.group > h2 { margin: 0 var(--space-4); font: var(--type-caption); font-variant: all-small-caps; letter-spacing: var(--tracking-label); color: var(--text-secondary); }
.card { background: var(--surface-content); border-radius: var(--radius-card); box-shadow: var(--elevation-1); overflow: hidden; }
.row { display: flex; align-items: center; gap: var(--space-3); min-height: var(--control-lg); padding: var(--space-2) var(--space-4); }
.row + .row { border-top: thin solid var(--stroke-separator); }
.row .label { flex: 1 1 auto; font: var(--type-row-title); white-space: nowrap; overflow: hidden; text-overflow: ellipsis; }
.row .value { font: var(--type-secondary); color: var(--text-secondary); font-variant-numeric: tabular-nums; white-space: nowrap; }
.row .mono { font: var(--type-mono); color: var(--text-secondary); white-space: nowrap; overflow: hidden; text-overflow: ellipsis; }
.dot { flex: none; display: inline-block; width: var(--space-2); height: var(--space-2); border-radius: var(--radius-capsule); background: var(--status-idle); }
.dot.green { background: var(--status-done); }
.dot.amber { background: var(--status-you); }
.dot.red { background: var(--status-problem); }
.problem, .row .value.problem { color: var(--status-problem-text); }
.input { display: flex; align-items: center; height: var(--control-md); padding: 0 var(--space-2); border-radius: var(--radius-control-md); background: var(--surface-content); box-shadow: var(--elevation-1); }
.input:focus-within { outline: var(--focus-ring-width) solid var(--focus-ring-color); outline-offset: var(--focus-ring-offset); }
.input input { border: 0; padding: 0; width: var(--space-10); font: var(--type-row-title); font-variant-numeric: tabular-nums; color: var(--text-primary); background: transparent; outline: none; text-align: end; }
.input.code input { width: auto; font: var(--type-mono); letter-spacing: var(--tracking-label); text-transform: uppercase; text-align: start; }
.btn { display: inline-flex; align-items: center; height: var(--control-md); padding: 0 var(--space-3); border: 0; border-radius: var(--radius-control-md); font: var(--type-row-title); color: var(--text-primary); background: var(--surface-raised); box-shadow: var(--elevation-1); text-decoration: none; white-space: nowrap; cursor: pointer; }
.btn-primary { color: var(--text-on-accent); background: var(--accent-fill); box-shadow: var(--accent-glow); }
.btn-primary:hover { background: var(--accent-fill-hover); }
.btn-quiet { color: var(--accent-text); background: transparent; box-shadow: none; }
.btn:focus-visible { outline: var(--focus-ring-width) solid var(--focus-ring-color); outline-offset: var(--focus-ring-offset); }
.log { margin: 0; padding: var(--space-3) var(--space-4); font: var(--type-mono); color: var(--text-secondary); white-space: pre-wrap; overflow-wrap: anywhere; }
.actions { display: flex; justify-content: flex-end; gap: var(--space-2); }
`

var frame = template.Must(template.New("frame").Parse(`<!doctype html>
<html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1">{{if .Refresh}}<meta http-equiv="refresh" content="5">{{end}}
<title>{{.Title}}</title>
<style>{{.CSS}}</style></head>
<body><main>{{.Body}}</main></body></html>
`))

// Page is one page in the shared frame: its title, its body (already safe HTML) and whether it
// reloads itself every few seconds.
type Page struct {
	Title   string
	Body    template.HTML
	Refresh bool
}

// Render writes page in the frame, with the tokens and the shared rules.
func Render(w io.Writer, page Page) error {
	return frame.Execute(w, struct {
		Page
		CSS template.CSS
	}{page, template.CSS(Tokens + Style)})
}
