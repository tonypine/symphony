# Playbook partials

Symphony owns the generic orchestration playbook as a set of Solid partials. A
repo `WORKFLOW.md` pulls the blocks it wants into its own structure with the
Solid `{% render %}` tag, so the shared prose lives in one place
(`priv/playbook/*.liquid`) and stops drifting across repos. Repo-specific
structure — status map, step ordering, completion bar, conventions — stays
authored by the repo, either in its `WORKFLOW.md` or, with
[the whole playbook in one line](#the-whole-playbook-in-one-line), in instruction
files an agent may edit.

## How to use

Place a render tag wherever that block belongs in your flow:

```liquid
{% render "pr_feedback_sweep" %}
{% render "issue_context", issue: issue %}
{% render "dependency_guardrail", lockfile: "pnpm-lock.yaml" %}
```

`{% render %}` uses **isolated scope**: a partial only sees the variables you pass
to it, not the surrounding template's `issue` / `agent` / `pr`. Pass every
variable listed in the partial's `Vars` column explicitly. Because rendering runs
with `strict_variables`, a missing variable fails the prompt build loudly rather
than rendering blank, and an unknown partial name raises `template_render_error`.

### Naming a Symphony tool

A harness may call Symphony's tools by another name than the one Symphony defines them
under: Claude Code calls `run_tests` as `mcp__symphony__run_tests`, Codex as `run_tests`. A
`WORKFLOW.md` body, an instruction file and a partial name a tool with a filter, and the prompt
prints the name the run's own harness calls:

```liquid
Run the tests of what you changed with `{{ "run_tests" | tool_name }}`.
Use the scoped `{{ "github_" | tool_family }}` tools for the pull request.
```

| Filter | Takes | A Claude run reads | A Codex run reads |
| --- | --- | --- | --- |
| `tool_name` | a tool's name, as Symphony defines it | `mcp__symphony__run_tests` | `run_tests` |
| `tool_family` | the start the names of a family share (`github_`) | `mcp__symphony__github_*` | `github_*` |

The filters work inside a partial too, with nothing passed to it. A filter takes a quoted name
(`"run_tests"` or `'run_tests'`): the load reads each instruction file as the Liquid it is, and
refuses one whose filter is given a name that is no tool of Symphony's, or anything but a quoted
name (a variable, another filter's output), naming the file (`043-tests.md names \`run_tsts\`,
which is no tool of Symphony's`). The same mistake in a `WORKFLOW.md` body or a partial raises
`template_render_error` with its line. A harness's own tools (`Bash`, `Read`) and shell commands
are not Symphony's: write them as they are.

A file that writes a tool's name with no filter keeps working as before: the name is printed as
written, for every harness, so a Claude run reads a name it cannot call. The load does not refuse
it: it logs a warning that names each tool an instruction file writes in backticks with no filter,
by file and line (`Workflow instructions name Symphony tools without the tool_name filter ...
names=043-tests.md:12 run_tests`). `symphony workflow preview --agent claude` and `--agent codex`
show the prompt each harness's run reads.

What a tool itself tells the agent follows the same rule. A tool's description and its answer
(a refusal that says which tool to call next, a usage example) name a tool by its marker in
Symphony's code, and the session that serves the tool fills it as its harness calls it: Symphony's
MCP server for Claude Code and OpenCode sessions and for a host's runner, the dynamic-tool reply
for Codex. So does a machine step's output that the next turn reads (the plan's checks, the
end-to-end tests), and the `pull` skill Symphony writes into each run. A text kept on the ticket
for a person and for runs of any harness (a check's fault, a QA finding) names no tool.

OpenCode is given Symphony's tools through the same MCP server. The name its agent calls them by
is not established from a live session yet, so an OpenCode run's prompt prints the names as
Symphony defines them.

A QA playbook and a QA step's prompt (`phases.qa.playbooks.<kind>`) are not Liquid templates:
they name a tool with a marker, `{{tool:ui_look}}`, and a family with `{{tool_family:ui_}}`,
which the pass's session reads as its harness calls them (`mcp__symphony__ui_look`,
`mcp__symphony__ui_*` on Claude Code). Symphony's own QA prompts and the Conductor's are written
this way, and one of them that names no tool of Symphony's does not build. In a repository's own
playbook a name with no marker, or a marker of no tool, is printed as written. A QA pass sent to a
host leaves the Mac with its tools named for the harness of the run's agent; only its evidence
folder stays a marker (`{{evidence_folder}}`), which the runner fills.

This catalog is a menu, not a checklist: a repo renders only the blocks it wants.
Some partials are intentionally left unrendered by a given repo — for example,
symphony's own `WORKFLOW.md` authors a richer, repo-specific version of
`reproduce_and_blast_radius` inline in its Step 1 (with
coverage-gate and `pull`-evidence detail), so it skips that render while
leaner repos still use it. An unrendered partial is available, not dead.

This catalog is kept in sync with `priv/playbook/` by
`test/symphony_elixir/playbook_catalog_test.exs` — edit the partial's
`{% comment %}` header and this table together.

## The whole playbook in one line

A repo can also take every standard partial at once and keep its own instructions out
of `WORKFLOW.md`. Its body is then one line:

```liquid
{% render "playbook" %}
```

Symphony expands that line when it loads the workflow, before Solid parses it. It
becomes the partials below, each on its slot, with the repo's instruction files
between them by number.

The sections that read no ticket come first. The ones that read the ticket follow, after a
marker line: the partials that take `issue` or `attempt` (`continuation_context`,
`issue_context`, `ticket_types`), and any instruction file that names
`issue`, `attempt`, `pr`, `reviewer_comments`, `ci_failure` or `pr_conflict` in a Liquid tag.
Each group keeps its slot order. The text before the marker is the same for every ticket, so
the `claude` harness sends it as a system prompt, which the next ticket's session reads from
the prompt cache instead of paying for it again. Keep ticket variables out of an instruction
file that should stay in that shared part.

The slots:

| Slot | Partial |
| --- | --- |
| 10 | `continuation_context` |
| 20 | `issue_context` |
| 30 | `default_posture` |
| 40 | `scoped_tools` |
| 50 | `status_map` |
| 52 | `ticket_types` (left-trimmed; nothing for an untyped ticket) |
| 60 | `pr_feedback_sweep` |
| 70 | `ci_triage` |
| 80 | `escape_hatches` |
| 95 | `review_brief` |
| 100 | `completion_bar` |
| 110 | `guardrails` |
| 120 | `out_of_scope_backlog` |
| 130 | `dependency_guardrail` (only with `playbook.lockfile`) |
| 140 | `ci_conventions` |

The instruction files are the `NNN-name.md` files in `.symphony/instructions/`, next to
`WORKFLOW.md`. `NNN` places the file: `041-command-and-output-hygiene.md` comes after
`scoped_tools` (40) and before `status_map` (50), and a file on a partial's own number
comes right after that partial. Other files in the directory, such as a `README.md`,
are left out, and so are symlinks and directories with such a name: an instruction
file must be a regular file. Each file goes in as written, with a blank line between sections, so it
uses the same Liquid variables as a `WORKFLOW.md` body (`{{ issue.identifier }}`,
`{{ agent.display_name }}`) and may render a partial itself. A file must not hold
the `{% render "playbook" %}` line.

The front matter's `playbook` map shapes the rest. It stays in `WORKFLOW.md`, so a
change to it stays a person's call:

```yaml
playbook:
  instructions: .symphony/instructions   # the default; relative to WORKFLOW.md
  lockfile: mix.lock                     # the lock file dependency_guardrail cites
  partials:
    ci_triage: false                     # drop a partial
    status_map: 45                       # move one to another slot
    reproduce_and_blast_radius: 52       # add one the playbook leaves out
```

A partial Symphony adds to this list reaches every repo that uses the line, with no
`WORKFLOW.md` edit. A new partial takes a free slot, so the repo text around it stays
where it was. A repo that keeps its instructions inline in `WORKFLOW.md`, with its own
`{% render %}` lines, renders exactly as before.

Symphony reads the instruction files from the same place as `WORKFLOW.md`: the
fetched base branch, `origin/<base_branch>` (see `workflow_source` in
[configuration](configuration.md)). An agent may edit them, since they are not
write-protected, but its edits reach runs only once their pull request is merged.
The run's own branch and checkout never change its prompt. With `workflow_source: local`
they are read from disk next to `WORKFLOW.md`, and an edit to one reloads the workflow
like an edit to `WORKFLOW.md`. See [security](security.md#workflow-and-instruction-files).

`symphony workflow preview` shows the assembled prompt, instruction files included,
read from the disk next to the `WORKFLOW.md` it renders.

### One playbook, one state machine

Every repo runs the one ticket state machine (`docs/design/state-machine.md`), so every
partial renders the same for every repo. The `repositories[].state_machine` switch and the
`<name>.designed.liquid` partial variants are gone with the legacy machine; a `symphony.yml`
that still sets the key loads with a deprecation warning. Instruction files still get a
`state_machine` variable, always `designed`, so one that branches on it keeps rendering.

## Available partials

| Partial | Vars | Description |
| --- | --- | --- |
| `ci_conventions` | — | How to name a repository's GitHub Actions workflows and their required checks, so Symphony can watch every workflow on main. |
| `ci_triage` | — | Triage protocol for red CI checks at any push gate, and the CI Fix lane. |
| `completion_bar` | — | Baseline bar that must be satisfied before the handoff to Code Review; repos append their own criteria after the render. |
| `continuation_context` | `attempt` | Retry-attempt guidance shown when Symphony re-activates an issue that is still in an active state. |
| `default_posture` | — | General operating posture for an unattended issue run: autonomy, status-first routing, planning rigor, and when to stop. |
| `dependency_guardrail` | `lockfile` | Justify dependency changes and keep the lock file diff scoped to the current ticket. |
| `escape_hatches` | — | What goes to a person (decisions with options) and where a check an agent can't run goes (CI or a QA playbook), then the blocked-access and in-execution clarification escape hatches. A decision request holds the ticket in its phase, which never moves. |
| `guardrails` | — | Cross-cutting safety and process guardrails for an issue run; repos append repo-specific guardrails after the render. |
| `issue_context` | `issue` | Standard issue fields, description, linked issues, and sub-issues for the agent to act on. |
| `out_of_scope_backlog` | — | Split work and file out-of-scope improvements as sub-issues of the current issue with linear_create_subissue instead of expanding scope. |
| `pr_feedback_sweep` | — | Required sweep of all PR feedback channels; every actionable comment must be resolved or answered before the handoff to Code Review. |
| `reproduce_and_blast_radius` | — | Capture a reproduction/acceptance signal and a blast-radius analysis before the first code edit. |
| `review_brief` | — | One review brief per ticket, edited in place at every handoff: what to review, what changed, the decisions needed and the move that approves, changes or rejects. |
| `scoped_tools` | — | How to discover and use the scoped linear_* and github_* tools Symphony injects for the current issue. |
| `status_map` | — | Canonical Symphony issue state machine and what each state means for the agent. |
| `ticket_types` | `issue` | Per-type steps for a ticket labelled type:bug or type:feature, with a readiness check that sends a bug or feature missing a required section back to Backlog; renders nothing for an untyped ticket. |

Some partials name the list `What gets an automated test, and how`. It is no partial and needs no render
tag: it is `priv/playbook/what_gets_tested.md`, which Symphony puts in the managed context at the top of
every coding run's prompt, for every repo, and in the Conductor's and the code reviewer's prompts.

`escape_hatches`, `completion_bar` and `default_posture` ask for the
review brief at their handoffs, so render `review_brief` in any workflow that renders
them; `{% render "playbook" %}` already does. The brief is the one comment written for
the person reviewing.

`ticket_types` routes a ticket by its type label (`type:bug` or `type:feature`) and runs
the readiness check on bugs and features. The templates the operator writes those tickets from,
and the steps to create them in Linear, are in [`ticket-templates/`](ticket-templates/README.md).
It renders nothing for a ticket with no type label; render it with a left-trimming tag, so an
untyped ticket's prompt stays byte-identical. `{% render "playbook" %}` already does: it reads the
ticket, so it comes after the ticket's context, with the other sections that do:

```liquid
{%- render "ticket_types", issue: issue %}
```

## Recommended composition

A repo `WORKFLOW.md` owns the *structure* — the status routing, the numbered
steps, and their ordering — and pulls the shared *prose* blocks in around that
skeleton. A sensible default order, with the repo-authored parts called out:

```liquid
You are working on a Linear ticket `{{ issue.identifier }}`

{% render "continuation_context", attempt: attempt %}
{% render "issue_context", issue: issue %}

{% render "default_posture" %}
{% render "scoped_tools" %}

<!-- repo-authored: command/output hygiene, available skills -->

{% render "status_map" %}

## Step 0   <!-- repo-authored routing -->
{%- render "ticket_types", issue: issue %}

## Step 1 … Step 4   <!-- repo-authored execution skeleton -->
{% render "pr_feedback_sweep" %}
{% render "ci_triage" %}
{% render "escape_hatches" %}

{% render "completion_bar" %}
<!-- repo-authored: extra completion criteria, e.g. coverage gate -->

{% render "guardrails" %}
<!-- repo-authored: extra guardrails, e.g. lock-file rule -->

{% render "review_brief" %}
{% render "out_of_scope_backlog" %}
{% render "dependency_guardrail", lockfile: "<your-lock-file>" %}
```

Leaner repos can also render `reproduce_and_blast_radius`
instead of authoring that step inline; repos with richer, repo-specific Step 1
detail (pull/sync evidence, coverage planning) keep it inline and interleave the
repo-specific prose.

## Extending a block

Solid partials have no inheritance, so you *extend* a block by rendering it and
appending your own lines immediately after — the partial emits a clean baseline
list, and the repo adds repo-specific bullets below it:

```liquid
{% render "completion_bar" %}
- Coverage is at the repo threshold and the coverage CI job is green.
```

`completion_bar` and `guardrails` are designed for this render-then-append
pattern.

## Keep repo-authored routing in sync with `status_map`

`status_map` is the canonical state machine, but a repo's `WORKFLOW.md` authors its
own Step 0 routing table and execution steps around it. The two can drift: a fork
that hand-edits its routing table can silently omit a state (`Rework`, `Merging`)
that `status_map` still lists, leaving the agent with no route when it lands on
that state. When you author routing in a repo `WORKFLOW.md`:

- cover every state `status_map` renders, or state explicitly which ones the repo
  doesn't use and why;
- prefer "route per the Status map above" over restating each state's meaning, so
  the canonical text lives in one place;
- when repo prose names a protocol — e.g. "run the PR feedback sweep" — render the
  matching partial (`pr_feedback_sweep`) in the same workflow. `strict_variables`
  fails the build on an unknown *render*, but it cannot catch a prose reference to
  a block you forgot to render, so those dangling references slip through silently.
