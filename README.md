# Symphony

## This Fork at a Glance

`tonypine/symphony` is my fork of Symphony and the base of a personal AI software
factory — Linear tickets in, reviewed pull requests out — used for personal projects and
professional work.

**Lineage:** [openai/symphony](https://github.com/openai/symphony) →
[Automattic/symphony](https://github.com/Automattic/symphony) →
[tonypine/symphony](https://github.com/tonypine/symphony).

**Direction:** run agents on more than one harness and model provider (claude first, with codex and
opencode supported),
bring in improvements from community forks, and shape the workflow to fit how I work.

**Changes so far:** once an issue reaches `Merging`, Symphony lands its PR with GitHub auto-merge, without an agent. When auto-merge can't be used, an agent merges it through the scoped
`github_merge_pull_request` tool.

Symphony runs coding-agent harnesses (claude first; codex and opencode are supported) on your
Linear issues and GitHub pull requests, so
your team manages the work instead of babysitting the agents.

It watches Linear for issues to pick up, sends each one's runs to a sandbox on a host (a VM it
keeps for runs), runs the agent there against a workflow prompt you define per repo, and keeps the run moving — retrying failures and
recovering stalled sessions — until there is a pull request to review. You can also point it at an
existing PR from the CLI to address review comments, fix failing CI, or resolve conflicts.

[Demo video](.github/media/symphony-demo.mp4)

> [!WARNING]
> Symphony is an engineering preview for operator-controlled, trusted environments. It includes
> operational guardrails, but it is not a hardened multi-tenant service and should run behind trusted
> network and authentication boundaries.

![Symphony dashboard screenshot](.github/media/elixir-screenshot.png)

## How It Works

```text
Linear issue or PR -> Symphony -> host -> sandbox -> runner -> agent -> pull request
```

1. **Pick up work.** Symphony polls Linear and claims eligible issues (or you hand it a PR directly).
   An issue it sees for the first time becomes a ticket under Symphony's own identifier, the repo's
   prefix and next number (`SY-12`); the Linear key (`TP-1800`) stays on the ticket as its Linear
   reference and still finds it. Tickets filed before keep the identifier they have. A ticket can
   also start in Symphony (`POST /api/v1/control/tickets`): it is in Symphony's record, queued and
   dispatchable before the call answers, and its Linear issue is created from it afterwards. Every
   ticket Symphony files itself (the Conductor's sub-tickets, a run's sub-tickets, an epic review's
   follow-ups, self-heal fix tickets) starts the same way, so a Linear that is down never stops it.
2. **Send it to a host.** A coding run (implementation, rework, CI fix, review feedback) and a QA
   pass go to a sandbox on a host: a container on a Linux host VM, or a user account under Seatbelt
   on a macOS host VM. The ticket's sandbox clones the repository from Symphony, never from your
   source repo, and holds no GitHub credential. Symphony sends the run spec down the host's command
   stream, so the run starts at once.
3. **Run the agent.** The runner in the sandbox walks Symphony's step list, the same for every
   repository, with the commands of the repository's manifest (`.symphony/manifest.yml`), runs
   the agent against that repo's `WORKFLOW.md` prompt, and reports each step to Symphony's Run
   API. It pushes through Symphony, which opens the pull request. Code Review, the Conductor and
   landing run on the Mac.
4. **Keep it moving.** Failed runs retry with backoff, stalled agents are detected and recovered, and
   results are reported back to Linear — so a long queue does not need constant supervision.

Issue runs end with a pull request and validation evidence. PR runs push back to the existing PR head
branch instead of opening a second one. If a claimed issue moves to a terminal state (`Done`,
`Closed`, `Cancelled`, `Duplicate`), Symphony stops its agent and cleans up the workspace.

Symphony keeps its own record of each ticket's pull request. A PR you open by hand on a ticket is
found within one poll when its branch is the ticket's Symphony branch (`auto/<identifier>`) or the
branch name Linear suggests for the ticket; a PR on a branch with any other name is not found.

<details>
<summary>Glossary</summary>

- **Workflow**: the repo-owned policy and prompt that tells Symphony what to run.
- **Run**: one attempt to make progress on a Linear issue.
- **Workspace**: the isolated checkout of a ticket: its sandbox's clone on a host, or a worktree
  on the Mac for the kinds that run there.
- **Host**: a machine that takes runs, with a host agent that keeps its sandboxes; one per kind
  (`linux` or `macos`) is enough.
- **Sandbox**: where a ticket's runs happen on a host, kept across its runs.
- **Runner**: the program in a sandbox that walks one run's steps and reports to Symphony.
- **Manifest**: a repository's `.symphony/manifest.yml`, the commands Symphony's steps run there
  and the products QA drives.
- **Tracker**: the system Symphony polls for work, currently Linear.
- **Repo route**: an entry under `repositories:` in `symphony.yml` that pairs a repo (a local checkout,
  or a GitHub repo Symphony clones itself) with its `WORKFLOW.md` and optional Linear selectors. One
  Symphony process can supervise many repo routes.
- **Quality gate**: the optional pre-dispatch check that decides whether an issue is clear enough
  for an agent.
- **Harness engineering**: the practice of preparing a codebase with scripts, tests, docs, and
  guardrails so coding agents can work safely.

</details>

## Features

- **Multi-repo orchestration** — one process supervises several repositories from a single
  `symphony.yml`, with per-repo Linear selectors and conflict detection.
- **Observability and control API** — active runs, watched issues, the retry queue, quality-gate
  state, per-issue transcripts and the audit log as JSON under `/api/v1`, which the Mac app and
  `symphony dashboard` read. Each ticket's event stream is served, oldest first and paged, at
  `GET /api/v1/repos/<repo>/tickets/<ticket>/events?since=&types=&run_id=&limit=`, and grouped by
  run, each run with its status and verdict, with `&group=run`. A ticket's signals, verdicts and
  dispatched runs are only events, which the ticket's record reads as views; history from before the
  stream existed is backfilled from the ticket's snapshot once, at startup, even on a store upgraded
  straight from a release before it. The files
  its events name (screenshots, transcripts) open at `GET /api/v1/artifacts/<id>`, with their
  metadata at `GET /api/v1/artifacts/<id>/meta`; an expired one answers 410 with its metadata.
- **Operator controls** — pause, resume, and stop, persisted across restarts.
- **PR-driven runs** — work an existing pull request from the CLI for review comments, failing CI, and
  conflict fixes.
- **Recovery** — a watchdog and retry queue handle stalled or failed sessions.
- **Durable run store** — run history, retry backoff, captured learnings, token totals, and
  notification dedupe.
- **Workspace guardrails** — age-based cleanup, startup orphan removal, and disk free-space pauses.
- **Shared-host CPU priority** — local agents and everything they start run at a lower CPU priority
  (`nice -n 10`) than Symphony, so one run's busy loop can't starve Symphony, QA passes, or other runs.
- **Scoped agent tools** — current-issue Linear updates, GitHub PR evidence, and attachment handling.
- **Quality gate** — optionally scores issue clarity before dispatch so unclear work is held back.
- **Ticket state machine** — every repo runs one ticket flow: `In Progress` → `Code Review` (a
  reviewer agent, as soon as the PR is open) → `QA` (a journey-driven QA agent) → `Merging` → `Done`, with
  `Rework` continuing the same PR, `CI Fix` repairing red heads and conflicts, and epic parents
  going `Waiting on sub-tickets` → `Epic Review`. `Blocked` and `Needs Decision`
  are labels that pause a ticket in place; a person only decides, and `Restart` from the Director
  app is the full reset. The `Auto Review`, `In Review`, `Human Review` and `Plan Review` states are retired: the
  transition guard refuses every move into them, and Symphony logs any ticket still found in one at
  startup, at error level, and lists it in the dashboard's Drain report. The acceptance gate is
  retired too: its QA moved to the `QA` state, its judgment to `Code Review`, and its escalation
  rules to a Needs Decision hold or a deeper Code Review. Supervisor checks and
  `Final verification:` tickets are retired as well: an epic closes in its epic review. See
  [docs/design/state-machine.md](docs/design/state-machine.md) and SPEC §7.6.
- **Parent tickets** — a parent labelled `plan` (`breakdown`, the label's older name, still works)
  waits without being re-dispatched until every
  sub-ticket is closed, then Symphony moves it to `Epic Review`, which checks the epic against what
  shipped. Any other ticket whose PR merges with a sub-ticket still open outside
  `Backlog` waits in `Waiting on sub-tickets` too instead of closing, and Symphony moves it to `Done`
  once every such sub-ticket is `Done`, `Canceled` or `Duplicate`, with a comment listing how each
  ended. Its `Backlog` sub-tickets (ones an agent filed) stay
  there for a person to promote and never hold it: with only those open it goes to `Done` on merge.
  The order between sub-tickets is Symphony's own: a sub-ticket that comes after another (a split's
  `after`, one a run files to do after its ticket, a blocker you add on the ticket page or an agent's
  `blocked_by`) gets a dependency stored on its record, and Symphony holds it, shows it as
  "Blocked by" that ticket until that ticket is done; a ticket that holds a slot keeps it meanwhile. Symphony neither reads nor
  writes Linear's blocker links: a ticket's dependencies are the ones Symphony stores, and a
  blocker link someone adds in Linear has no effect on it. The parent and sub-ticket link is still
  read from Linear.
  The design this flow
  is moving to (bug, feature and `plan` ticket types, artifacts in
  Linear documents) is recorded in
  [ADR 0001: the Director workflow](docs/adr/0001-director-workflow.md).

  To move a workspace from `breakdown` to `plan`, rename the `breakdown` label to `plan` in Linear
  (Settings → Labels). Linear renames it on every ticket, so parents already in flight keep their
  state and Symphony starts no new run for them.
- **Actions for a human** — when work waits on something only a person can decide (a missing
  secret, a product call), the ticket stays in its phase on a `Needs Decision` hold, and Symphony
  posts a Linear project update listing each one, and posts again only when that list changes.
  Agents add requests with `linear_request_human_action` and withdraw them with
  `linear_withdraw_human_action`; see `human_actions` in
  [docs/configuration.md](docs/configuration.md).
- **Code Review** — a read-only reviewer agent (`code_review` in `symphony.yml`) judges each pull
  request's diff against the ticket as soon as the PR is open, whatever CI says; see
  [`code_review`](docs/configuration.md#code_review).
- **QA** — the `QA` state's agent uses each PR the way a user would, with
  built-in playbooks for CLIs (`cli`), web apps (`web`), macOS apps (`macos_app`) and Android apps
  (`android_app`). Every pass runs on a host: the runner starts the products' app environment the
  manifest describes, and the agent drives them through the `ui_*` tools, each product through its
  UI adapter (a browser through Playwright, a Mac app through Appium's Mac2 driver on the macOS
  host's desktop, an Android app on an emulator in the sandbox). See
  [`auto_review`](docs/configuration.md#auto_review), which keeps the QA settings. The `Auto Review`
  state and the acceptance gate are retired; the gate's escalation rules now act in Code Review
  (see [docs/acceptance_gate.md](docs/acceptance_gate.md)).
  A pass may start the app in the settings its manifest allows (`ui.launch_settings`), such as
  Symphony.app on its committed state fixtures or against a live, seeded Symphony server; a
  `qa:live` or `qa:fixture` label overrides the plan's choice. See
  [Two environments](docs/configuration.md#two-environments-fixtures-and-a-live-server).
- **macOS menu bar app** — start, stop, pause, and resume Symphony from the menu bar, with its status in
  the icon, the Linear key in a file only you can read, optional launch at login, and updates from the menu. See
  [macos/README.md](macos/README.md).

## Quickstart

Symphony works best in codebases that have adopted
[harness engineering](https://openai.com/index/harness-engineering/): scripts, tests, docs, and
workflow prompts that let coding agents work safely.

### On macOS: the menu bar app

On a Mac with Apple silicon, Symphony is an app you download: `Symphony.app` carries a self-contained
Symphony, so you need no checkout, `mise` or Elixir.

1. **Install the app** to `~/Applications` and open it:

   ```bash
   curl -fsSL https://raw.githubusercontent.com/tonypine/symphony/main/scripts/install-macos.sh | bash
   ```

   The script verifies the release before installing it. To download it by hand instead, see
   [Install](macos/README.md#install).
2. **Scaffold operator config.** From your operator repo, run
   `~/Applications/Symphony.app/Contents/Resources/symphony init` to create `symphony.yml`, then edit the
   issue scope, harness command (`execution.harnesses`), what each run starts with (`runs`),
   workspace root, and `repositories:`.
3. **Write a workflow per repo.** Connect each repo with **Add Repo…** on the app's Repos page (Factory › Repos): for a
   repo without a `WORKFLOW.md`, it drafts one from the repo's files for you to edit, then opens a pull
   request that adds it (or writes it into a local checkout). For a more tailored file, invoke the
   `symphony-init-workflow` skill from Claude or Codex in the target repo; the agent inspects the repo and
   writes one.
4. **Start Symphony.** On the app's Settings page (⌘,), choose your `symphony.yml` and paste a Linear
   personal API key (Settings → Security & access → Personal API keys); the app keeps it in a file
   only you can read. Click Save, then choose **Start Symphony** from the menu.

The app updates itself from the menu and keeps the version it replaced for rollback. See
[macos/README.md](macos/README.md) for first run, Restart, Update, Rollback, and Development mode.

### From a checkout (development and Linux)

Run Symphony from a checkout to work on Symphony itself, or on a platform without the app.

1. **Get a Linear token** from Settings → Security & access → Personal API keys, and export it as
   `LINEAR_API_KEY`. Symphony reads all secrets from the environment — to avoid plaintext `.env`
   files on disk, load them through a secrets manager such as
   [1Password Environments](https://1password.com/blog/1password-environments-env-files-public-beta),
   `op run`, or `direnv` (see [docs/security.md](docs/security.md)).
2. **Install the toolchain and build:**

   ```bash
   cd symphony
   mise trust && mise install
   mise exec -- mix setup
   mise exec -- mix build
   ```

3. **Scaffold operator config.** Run `mise exec -- ./bin/symphony init` from your operator repo to
   create `symphony.yml`, then edit the issue scope, harness command (`execution.harnesses`), what
   each run starts with (`runs`), workspace root, and `repositories:`.
4. **Write a workflow per repo**, as above.
5. **Start Symphony:**

   ```bash
   mise exec -- ./bin/symphony
   ```

   The menu bar app can run a checkout too: turn on Development mode in its Settings. See
   [Development mode](macos/README.md#development-mode).

Symphony serves its JSON API at `http://127.0.0.1:4000` by default; the Mac app is its UI (there is
no web dashboard). The read endpoints have no built-in authentication and the server binds to
loopback only — to expose it remotely, front it with a reverse proxy that handles auth (Tailscale,
Cloudflare Access, nginx). See [docs/security.md](docs/security.md) for details.

Coding runs and QA passes run on hosts, not on this Mac: see [Hosts and remote runs](#hosts-and-remote-runs)
before a ticket can start.

## Configuration

Symphony reads two files:

- **`symphony.yml`** — operator config: issue source, workspaces, agents, pollers, gates,
  notifications, and the `repositories:` list. Plain YAML.
- **`WORKFLOW.md`** — repo-local prompt and per-repo hooks. YAML front matter, then the prompt
  template. Each repo under `repositories:` has its own. Symphony reads the version committed on
  the repo's fetched base branch (`origin/<base_branch>`), so edit it by pushing. Set
  `workflow_source: local` on the repo to read the file on disk while you develop a workflow.
- **No local checkout needed.** Set `workspace.source: owner/repo` (or a github.com URL) on a repo
  and Symphony keeps its own clone under `~/.local/share/symphony/repos`, fetches it before each
  dispatch, and makes agent worktrees from it. Your own checkout, if you have one, is never touched.
  See [docs/configuration.md](docs/configuration.md#a-repo-symphony-clones-itself).

Minimal `symphony.yml`:

```yaml
issues:
  provider: linear
  linear:
    scope:
      project_slug: "..."
workspaces:
  root: ~/code/workspaces
execution:
  harnesses:
    claude:
      command: claude --dangerously-skip-permissions --verbose
      small_model:
        anthropic: claude-haiku-4-5
runs:
  default:
    harness: claude
    provider: anthropic
    model: claude-opus-5-5
repositories:
  - key: my-repo
    workflow: ./WORKFLOW.md
# issue_gate is omitted here, so issues are dispatched without LLM scoring.
```

Minimal `WORKFLOW.md`:

```md
---
hooks:
  after_create: |
    git clone git@github.com:your-org/your-repo.git .
prompts:
  pr: |
    You are working on PR {{ pr.url }}.
    Intent: {{ pr.intent }}
---

You are working on a Linear issue {{ issue.identifier }}.

Follow this repository's conventions and validation commands before handoff.

Title: {{ issue.title }}
Body: {{ issue.description }}
```

The Markdown body is the issue prompt; `prompts.pr` is the optional PR-mode template. Symphony
prepends a managed runtime context (workspace isolation, untrusted-input handling, scoped tools,
secret handling, response shape) before either, so keep `WORKFLOW.md` focused on repo-specific
commands, conventions, and validation gates.

`runs` says what each kind of run starts with: its harness (`claude`, `codex` or `opencode`), the
provider that serves its model, and the model. `runs.default` covers every kind, and `runs.<kind>`
overrides it field by field. Nothing is built in: a run kind that resolves no harness, provider or
model stops `symphony.yml` from loading. See [docs/configuration.md](docs/configuration.md#runs).

To run a kind of run's model through OpenRouter, set `provider: openrouter` and an OpenRouter
model id in `runs.default` or `runs.<kind>` (claude harness, local host only), name the small model
for it in `execution.harnesses.claude.small_model.openrouter`, and export
`OPENROUTER_API_KEY` in Symphony's environment (the macOS app sets it from OpenRouter's page in
Factory › Providers while the provider is enabled). The key reaches `claude` only through its process env. The model must support tool
use: `symphony check` asks OpenRouter's models API and rejects an unknown model id or one without
`tools`.

For the full reference — every supported key, defaults, prompt variables, CLI flags, and the issue
gate — see [docs/configuration.md](docs/configuration.md).

## Running

Start the service from a directory containing `symphony.yml` (or pass `--config` to point elsewhere):

```bash
./bin/symphony                       # start the service
./bin/symphony --config ./other.yml  # use a different operator config
```

Validate `symphony.yml` and every repo `WORKFLOW.md` it points at without starting the service
(exit 0 with `Config OK: <path>`, or exit 1 with the error on stderr). It first prints the build it
runs on stderr, `Symphony <version> (<commit>)`. It checks the same
`WORKFLOW.md` startup reads: with `workflow_source: ref`, the committed copy on the last fetched
base branch, not uncommitted edits. A `strategy: worktree` repo
fails when its `workspaces.repo` is missing or isn't a git repository. A `workspace.source` repo
Symphony hasn't cloned yet passes with a warning, as Symphony clones it when it starts:

```bash
./bin/symphony check                       # checks ./symphony.yml
./bin/symphony check --config ./other.yml
./bin/symphony check --migrate             # checks the file as it reads once migrated, leaving it alone
./bin/symphony config migrate              # rewrites renamed keys in place, with a backup beside the file
```

Watch a running Symphony's terminal dashboard from another terminal. It polls the control API at
`<state-root>/control_url` (or `--url`) with the token in `<state-root>/control_token`, reading the URL
again on every poll so it finds a restarted Symphony on its new port; press `q` or Ctrl-C to quit:

```bash
./bin/symphony dashboard
./bin/symphony dashboard --url http://127.0.0.1:4000
```

Symphony draws the terminal dashboard itself only when its output is a terminal, so a Symphony whose
output goes to a file (as under the menu bar app) logs no dashboard frames.

Run a single issue Symphony already holds a record of synchronously, without the poll loop or dashboard:

```bash
./bin/symphony run ACME-123 --timeout 30m --no-retry
```

Work an existing PR:

```bash
./bin/symphony pr 123 --intent "address review comments"
```

Open a shell on a Mac's host VM, or run a command there, to diagnose it. It runs from the installed
app's `symphony` (or a release's `bin/symphony-app`), not from the `./bin/symphony` escript, on the
machine Symphony runs on. The user it opens as becomes root with `sudo`; the exit status is the command's.
A VM made before this command existed must be recreated first. Symphony records who opened each session, when, the command's
text and its exit status: **put no secret in the command**. A session
whose terminal process was killed has no recorded end:

```bash
symphony=~/Applications/Symphony.app/Contents/Resources/symphony
"$symphony" host ssh symphony-host                      # a shell
"$symphony" host ssh symphony-host -- sudo -n id -u     # one command, as ssh takes it
"$symphony" host ssh "symphony-host (my-mac)"           # when two machines have a VM of that name
"$symphony" host screenshot symphony-host desktop.png    # a picture of its desktop, with no prompt on it
```

Test OpenRouter flows without a real key: `symphony openrouter-stub` serves a stub OpenRouter on
`127.0.0.1` with a made-up valid key and three models, prints its URL and the variables that point a
QA-mode Symphony or app at it, and runs until stopped (see
[OpenRouter in QA](docs/configuration.md#qa-passes)):

```bash
./bin/symphony openrouter-stub --port 4100
```

Open a shell on any VM, or run one command there, through its agent. The shell has a connection of its
own for the session, sized as your terminal and resized with it; `vm run` uses the agent's command
channel as `host ssh <vm> -- <command>` does. Both run from the installed app's `symphony`. The app opens
the same shell in a window (Settings › Infrastructure › Runs, a run's Shell), and Watch shows a macOS
VM's desktop while its window is open, or a Linux VM's newest QA picture; Control it yourself hands a
macOS VM's pointer and keys to you until you give them back or close the window, and a run that needs
the desktop waits meanwhile. A macOS VM made before this needs a recreate for Control it yourself:

```bash
"$symphony" vm shell symphony-host            # a login shell, as root on Linux, the operator on macOS
"$symphony" vm shell SY-97                    # the same, in the VM the ticket's run is in
"$symphony" vm run symphony-host -- uptime    # one command
```

### Hosts and remote runs

An Implementation, Rework, CI Fix or Review Feedback run, and every QA pass, runs on a host: a VM a
machine keeps for runs, with a sandbox per ticket (a container on a Linux host), or a Mac, where each
ticket has a macOS VM of its own. Code Review, landing and the Conductor run on this Mac. A run goes to a
host of its repository's kind: `macos` when a toolchain of its manifest, or a check in one, targets
macOS, else `linux`. Until one can take it, the ticket's status says why (for example "No manifest", "No host
for linux", "Host full", "Claude not connected").

Before a ticket can run:

1. **Let hosts reach Symphony.** Hosts reach Symphony on `/agent/*` (and a run's runner on
   `/run-api/*` at the same address), and a Windows PC opens its onboarding page at `/join`, always
   over `https`. The address is, in this order (`SymphonyElixir.Infrastructure.AgentUrl`):

   - `SYMPHONY_AGENT_URL`, when set: a public name with a public certificate (say, behind
     Cloudflare), or this machine's own listener at an address you choose.
   - Tailscale's, when this machine is on a tailnet (below).
   - Symphony's own HTTPS listener, on this machine's network address: `https://<address>:4443/agent`
     (`SymphonyElixir.Infrastructure.HostsListener`; `SYMPHONY_HOSTS_PORT` sets the port, `off`
     turns it off). It serves those three paths and nothing else, under a certificate Symphony's
     own certificate authority signs. The authority is made once and kept in Symphony's state
     (`<state root>/hosts-tls`); an enrolment at this address carries it, and the user-data or
     provisioning script writes it to the host's `/etc/symphony-agent/ca.pem`, which the host agent
     and every sandbox's runner then trust. A host on the same network (a CI runner, a VM on this
     machine) needs nothing else: Tailscale is not required.

   With Tailscale, at every start Symphony has Tailscale Serve publish the three paths to your
   tailnet only, the same as:

   ```bash
   tailscale serve --bg --set-path /agent http://127.0.0.1:4000/agent
   tailscale serve --bg --set-path /run-api http://127.0.0.1:4000/run-api
   tailscale serve --bg --set-path /join http://127.0.0.1:4000/join
   ```

   A path already published there is left alone; when Serve can't publish one, Symphony's log says
   `agent_url.publish_failed` and which.

   A Mac set up before runners moved to `/run-api` also publishes `/api/v1/runs`, which holds
   Symphony's own unauthenticated reads: take it off with `tailscale serve --set-path /api/v1/runs off`.

2. **Build the agent and the runner** (from a checkout; a release carries both). `make host-agent`
   cross-compiles the host agent and the Windows installer (Go, from `mise install`). Symphony
   builds the runner a host needs itself, once per runner tree and platform
   (`scripts/build-runner.sh`); the ticket reads "Building the runner" meanwhile.
3. **Connect Claude** on the Providers page: every Claude run, on a host or on this Mac, signs in
   with Symphony's own Claude Code token, never with a Claude Code login of the machine.
   A Symphony started without the Mac app (a Linux server, CI) takes that token at start from
   `SYMPHONY_CLAUDE_TOKEN` (what `claude setup-token` prints) and stores it as Connect Claude
   would; the variable is removed from Symphony's environment once read.
4. **Add the run image's pull credential** under Run image in Settings › Infrastructure, for Linux
   hosts (the image is a private ghcr package).
5. **Give each repository a manifest**, `.symphony/manifest.yml`: the commands Symphony's step list
   runs there and the products QA drives. See [Repository manifest](docs/configuration.md#repository-manifest).
6. **Add a host.** Join a machine, or let Symphony use this Mac (below).

**Joining a machine.** Machines are listed in Settings › Infrastructure. With a Tailscale account
added under Networks (an OAuth client allowed to create auth keys tagged `tag:symphony-host`), each
host's cloud-init joins the tailnet with a single-use key. A Windows PC must be on the tailnet
first: `/join` and `/agent` are published to the tailnet only, and nothing installs Tailscale on the
PC for you. Install Tailscale for Windows on the PC (tailscale.com/download) and sign in to the
same tailnet as this Mac; `https://<this-mac>.<tailnet>.ts.net/join` then opens on it. The PC then joins from `/join`: it
downloads the installer (unsigned, so Windows asks before running it), a small window where the person
types the pairing code Add a machine… shows and presses Install (one administrator prompt; no console
window). The window follows setup until the host VM reports, and the Start menu's "Symphony agent" opens
it again; Add/Remove Programs uninstalls the agent, and the host VM only when asked. Its agent runs as
a Windows service and keeps a Hyper-V Linux host VM that takes the runs; the VM's cores, memory and disk
are set from VM settings… in Settings › Infrastructure or on the agent's setup page. Symphony keeps
every agent on the build it serves, updating an idle host by itself. See the
[infrastructure module's README](lib/symphony_elixir/infrastructure/README.md).

**The Mac's own machine.** On a Mac with tart and the agent built, Symphony keeps the Mac it runs on
as a machine too, with no pairing: it enrols it at start (found again by its hardware UUID) and loads
its agent's launchd job, which owns a macOS host VM in tart, `symphony-host`, where macOS runs go. To
run a Symphony that touches neither launchd nor tart, start it with `SYMPHONY_THIS_MAC` set to `off`
(or `false`, `0`):

```bash
SYMPHONY_THIS_MAC=off ./bin/symphony
```

The Mac itself takes macOS runs too: each ticket gets a VM of its own, on while a run of it goes on, kept
between runs and deleted when the ticket ends. macOS runs two macOS VMs at once, and tickets and GitHub's
macOS jobs share those two places in the queue's order; a kept VM that is off holds disk alone.

**Internet access.** A run's sandbox reaches only its allow list: Anthropic's API, GitHub's
downloads (where mise fetches runtimes), Symphony, the package registries of its manifest's runtimes
and the hosts its manifest's `toolchain.network` names. A repository whose runs need any host sets
`internet_access: open` (Repos › Source in the Mac app: "Let runs reach any host on the internet");
see [`repositories`](docs/configuration.md#repositories).

### Slots: one ticket per slot until it is done

`execution.concurrency.max_total` is the number of slots: how many tickets Symphony works at once.
A slot belongs to a ticket, not to one agent turn. A ticket takes a slot when its first run starts
and keeps it until it is done, whatever it is doing: coding, review, QA, CI, waiting for a build,
`Merging`, a machine step between its agent turns, a question waiting on you, or no run at all. With
one slot, one ticket moves at a time and nothing new starts until it lands. A ticket that holds a
slot is the one in progress; the dispatch order and Home reads name the ticket that holds each slot
and how many are free.

A ticket gives its slot up only when it is done, or when you stop it, move it to `Backlog` or
cancel it. Waiting keeps it: on you, on its own sub-tickets, or on another ticket (a dependency
Symphony stores, a run's block report, a fix ticket, a competing pull request, an app update that
carries a dependency's fix).

A ticket's sub-tickets run through its slot, whether or not it has work of its own: an epic's
sub-tickets, and a fix ticket filed for a ticket in the middle of its work, which is filed as its
sub-ticket, runs through its slot, and then lets it continue where it stopped. Between two
sub-tickets the slot idles; with one slot nothing else starts until the parent is done. With more
slots, a parent can use more than one: a free slot goes, in queue order, to the first ticket that
can start, which for the parent at the top is its next sub-ticket whose dependencies are met, so
sub-tickets that don't depend on each other run at the same time. Such an extra slot comes back when
that sub-ticket is done; the parent keeps one through its waits. When the parent has nothing ready,
the free slot goes to the next ticket down the queue. A parent and the one sub-ticket running
through its slot count as one used slot. This holds at any depth: a sub-ticket of a sub-ticket runs
through the slot of the ticket at the top of its tree, and a parent in the middle that waits on its
own sub-tickets takes no slot of its own.

A ticket that holds a slot and waits on a ticket outside its own tree (one a run's block report
names, a fix ticket reused from another ticket, a dependency added mid-work, a competing pull
request) lends its slot to it: that ticket runs through the holder's slot as a sub-ticket would, so
with one slot the holder never waits on a ticket that can't get a slot.

A ticket that can't start because a dependency is unmet takes the slot when its turn comes (it is
the first of the queue) and waits there; its run starts once the dependency is met.

Nothing else limits the slots: a ticket keeps its slot through `Merging`, no phase has a limit of
its own, and no slot is reserved for epics.

### Dispatch order and priority

Symphony keeps one queue of the open top-level tickets, across all repositories, and stores each
ticket's place in it with the ticket's record as a sort key, so the order survives a restart and a
move rewrites only the ticket moved. A ticket's sub-tickets sit inside its place, in their own order;
a finished sub-ticket keeps its link to its parent. A new ticket joins at the end of the queue, or of
its parent's sub-tickets. When a slot frees, it goes to the first ticket in the queue that can start;
a ticket that cannot start yet (blocked, in `Backlog`, below the priority filter) keeps its place and
is passed over until it can. A slot a parent holds is not free until the parent is done, so with one
slot a ticket you move to the top starts after the sub-tickets of the parent in progress; `next` in
the dispatch order, and the waiting ticket's own status, say so. A ticket that is done or removed
leaves the queue, and joins at the end again if it is reopened. The numbers the queue shows (1, 2, 3)
are counted when it is read, never stored.

A ticket's Linear priority means how important it is, not its place in the queue: changing it moves
no ticket. Priority acts only through the `tickets.priorities` filter, which decides which tickets
may start at all. Raising a ticket to Urgent does not get it a slot any sooner, and a board full of
Urgents stops saying which work matters.

These transitions stay with a person:

| Transition | Who |
| --- | --- |
| `Backlog` → `Todo` | a person promotes the ticket |
| a `Needs Decision` hold | a person records the decision |
| any state → `Restart` | a person resets the approach |

The Code Review and QA verdicts are required for every ticket.

### Preview the assembled prompt

`symphony workflow preview` renders the exact base-issue prompt the agent would receive for the
repo-local `WORKFLOW.md`, using deterministic sample issue data — no Linear access, network, or
running orchestrator required. When the body is `{% render "playbook" %}`, the preview includes the
instruction files next to that `WORKFLOW.md` (`.symphony/instructions/` by default; see
[playbook](docs/playbook.md#the-whole-playbook-in-one-line)). Use it to confirm your template and
`{% render %}` partials resolve correctly before a real run:

```bash
./bin/symphony workflow preview                       # renders ./WORKFLOW.md
./bin/symphony workflow preview --file path/to/WORKFLOW.md
./bin/symphony workflow preview --agent claude        # default: codex; each tool is named as that harness calls it
./bin/symphony workflow preview --repo my-repo        # that repo's settings
./bin/symphony workflow preview --kind rework         # default: implementation
```

The preview opens with the step list the run kind follows (`phases.<kind>.steps` in `symphony.yml`,
else the kind's default list; see [`phases`](docs/configuration.md#phases)): each step's id, title,
mode, commands or prompt, and the step a failure returns to. A list `symphony.yml` gets wrong is
reported as it is at load, naming the step.

With `--repo`, the preview renders the prompt with that configured repo's settings.

An unknown `{% render %}` partial or undefined variable is reported as an error, so the command
doubles as a quick workflow lint.

### Operator controls

The dashboard exposes **Pause**, **Resume**, and per-issue **Stop** at `/`. The same controls are
available from the CLI over a loopback HTTP control plane on the dashboard port — no distributed
Erlang setup required:

```bash
mise exec -- mix symphony.pause "deploy window"
mise exec -- mix symphony.resume
mise exec -- mix symphony.stop ACME-123
mise exec -- mix symphony.pr 123 --intent "fix failing CI"
```

`Pause` stops new dispatches while in-flight agents continue; `Stop` ends one issue's session and
records it as `stopped` without changing the Linear issue state. The stopped ticket is not started
again: it waits in the Inbox as "Stopped by you" until you Unblock or Restart it, or move it on the
board, and it is let go once a poll finds it closed or out of the workflow.

**Waiting on you.** The Mac app's Inbox (`/api/v1/inbox`), the dashboard's `Waiting on you`
section, `/api/v1/state`'s `waiting_on_you` list and the menu bar app list everything only you can
move on, oldest first: a ticket with an open
`linear_request_human_action` decision (and, with manual review on, a merge to confirm), and a
ticket the quality gate holds or skipped. The Inbox also lists, apart and asking nothing, a `CI Fix`
ticket waiting on its checks. Each entry shows its kind, its one-line ask and how long it has waited; the Inbox also shows
the PR's checks and size, the request's steps or what the quality gate found. The
menu bar icon shows a dot while the list is not empty, and the app notifies each new entry once.
Symphony builds the list on each read from its own records of the tickets, with no Linear request,
so an answer, an Unblock or a Stop shows on the very next read, and the list is there while Linear
is down.

**Initiatives.** The Mac app's Initiatives (`/api/v1/initiatives`) follow each parent Symphony split
into sub-tickets to done (from Symphony's own record of the split, not a Linear label): the active ones, those in review and those done in the last 7 days, each
with its sub-tickets in landing order (the order of their stored dependencies, then creation order),
what each waits on (you, a ticket it depends on, CI, a slot), when each landed and its pull request, counts by stage, the plan's
start and its tokens. Symphony builds the list from its own ticket records on each read, so a GET
makes no Linear request, and a done sub-ticket stays under its parent.

You answer from the Inbox too. An action that asks a decision
offers **Send Decision…**: the option you pick is recorded as a reply under the request and the
ticket continues in its phase, with **Send to Rework…** under ⋯ answering it as a redirect. Every
action opens a sheet that says what happens in Linear before anything changes; the move goes through
Symphony's control API
(`POST /api/v1/control/restart`, `backlog`, `decide`, `undo`), which checks the ticket's state,
makes the Linear move and writes a `director_move` audit record. A banner offers **Undo** for 10
seconds after a move.

Every ticket row opens the ticket's page: what runs now, a timeline of its runs and of your moves, its
facts and the agent's last message, with **View Transcript** (the run's events, grouped by turn, in their
own window) and **Stop Run…**. Stop Run says what a stop does before it does it, and can also move the
ticket to Backlog with a note; a stopped ticket stays stopped until you Unblock or Restart it from the
Inbox, or move it on the board; a stop writes a `run_stopped` audit record, so the timeline says "Stopped by
you".

A run that reports an external block leaves its ticket in place with the `Blocked` machine label and
what it waits on recorded. The machine lifts a dependency hold on its own; an access hold is a
person's to lift, and `POST /api/v1/control/unblock` clears it by hand: no Linear state moves and
the ticket continues where it stopped.

A run that needs a person's call asks for it as a decision — one question, 2 to 4 options, one
recommended — and the ticket keeps its phase with the `Needs Decision` machine label: no state
moves, and Symphony dispatches it again the moment the decision is recorded. Answer it in the Inbox
(**Send Decision…**) or with a reply under the request in Linear; either clears the label and the
run continues from where it stopped, and **Send to Rework…** answers it as a redirect that moves the
ticket through the guard.

Away from the Mac, keep the same list as a saved Linear view, **Waiting on me**: in Linear, open
**Views → New view**, filter **Labels** include `Needs Decision`,
and **Assignee** is `Me`, order it by **Updated**, and save it as `Waiting on me`. It shows on the phone app
too.

When a run hits the Claude or Codex usage limit, Symphony holds new runs of that agent on its own
and resumes them when the limit resets (plus `execution.usage_limit.resume_margin_seconds`), keeping each held issue's
attempt. One held run goes first; the rest follow only once it is accepted, and the hold starts
again if the limit is still in force. Runs on other providers keep going, and an operator pause is never cleared by it.
A QA run that hits the limit is held the same way: it records no verdict, the issue stays where it
is, and the run goes again after the hold. Set
`execution.usage_limit.auto_pause: false` to fail and retry such runs as before.

While Claude runs are held, the web and terminal dashboards show a banner such as
`Paused: Claude 5-hour limit, resumes ~14:05` (local time, with the date when it isn't today), and
`/api/v1/state` lists each hold under `usage_limits` with its window, reset and resume times, next to
a `usage_limit` entry in `dispatch_state.blockers`. `dispatch_state.active?` turns false only when
every provider in use is held. Slack and webhook channels get one `usage_limit_paused` message when
the hold starts and one `usage_limit_resumed` message when it clears, which is once Claude accepts
the first run, not when it starts.

When Claude or Codex can't reach its API at all (the network or DNS is down, so a Claude turn ends
on `API Error: Can't reach the API server … (ENOTFOUND)` or Codex gives up on
`error sending request … dns error`), Symphony holds that provider's runs the same way,
`auto_pause` or not, instead of reading the turn as finished: no idle turn is counted and no issue
is parked. Code Review's reviewer and QA hold too, so no verdict is recorded. One held run probes
the API after a minute, then after twice as long each time it still fails (up to
`unknown_reset_retry_seconds`). The log says
`Model API unreachable (ENOTFOUND); holding dispatch` once, and the dashboards show
`Paused: Claude API unreachable (ENOTFOUND), retries ~14:05`; `/api/v1/state` lists the hold
under `usage_limits` with `reason: model_api_unreachable`.

To leave part of the Claude limit for your own sessions, set Anthropic's reserve: "Stop new runs at" on
Factory › Providers, or `execution.providers.anthropic.reserve` (for example `0.9`; off by default). Once
Claude reports that share of a window used, Anthropic is at its reserve until the window resets: new runs
start on their fallbacks or wait, while runs in flight finish and landing runs still start. The dashboards
show `Holding new runs: Anthropic at its 90% reserve, resets ~14:05`. Claude only reports utilization from
about 75%, so a lower reserve acts as if set there. Only a provider whose usage Symphony reads takes a
reserve. Changing the reserve decides the hold again at once from the usage last read, and Lift hold
on Home lifts it for the rest of its window.

## Writing tickets

Give each ticket a short description of the problem, a scope, and acceptance criteria. A ticket that
changes something a user sees or does (a screen, a menu, a CLI command, a dashboard page) also needs a
`## User walkthrough` section: numbered steps a user takes, each with the result they should see. The
agent copies these steps into its acceptance criteria, and the issue gate scores user-facing tickets
lower when the section is missing. For example, for a fix to the menu bar app's Settings window:

```markdown
## User walkthrough

1. Start the menu bar app. Its icon appears in the menu bar.
2. Click the icon and choose **Settings…** (or press ⌘,). The Settings window opens, and every field
   is visible: checkout folder, `symphony.yml`, command prefix, and `LINEAR_API_KEY`.
3. Leave the window open for a few seconds. It stays the same size and the fields stay visible.
4. Change the command prefix and click **Save**. The window closes; reopen Settings and the new
   prefix is shown.
```

Write each result as something a person can check on screen or in the terminal, not as an
implementation detail, and name no test and no check: facts a user never sees (keys, counters, error
tuples) go under the acceptance criteria. Tickets with no user-facing change can leave the section
out.

Proving the walkthrough is split three ways. You write the flows. The agent that implements the
ticket writes the tests and records, on the ticket, the test that proves each step it covers. A
recorded test proof is complete: CI runs the test on the pull request and gates the merge, so QA
walks only the steps no test covers.

## Documentation

- [docs/configuration.md](docs/configuration.md) — full config reference for `symphony.yml`,
  `WORKFLOW.md`, CLI flags, and defaults.
- [docs/security.md](docs/security.md) — threat model, built-in protections, and best practices.
- [docs/development.md](docs/development.md) — toolchain, testing, packaging, and fork notes.
- [docs/releasing.md](docs/releasing.md) — how to version and publish a release.
- [docs/github-webhooks.md](docs/github-webhooks.md) — instant GitHub updates, at Symphony's address
  or forwarded with the GitHub CLI, so CI results land in seconds.
- [macos/README.md](macos/README.md) — the macOS menu bar app: install, first run, controls, update,
  rollback, development mode, and troubleshooting.
- [docs/logging.md](docs/logging.md),
  [docs/quality_gate_security.md](docs/quality_gate_security.md), and
  [docs/token_accounting.md](docs/token_accounting.md) — operational deep-dives.
- [WORKFLOW.md](WORKFLOW.md) — the example in-repo workflow contract and agent prompt.
- [docs/adr/](docs/adr/README.md) — architecture decision records, starting with
  [0001: the Director workflow](docs/adr/0001-director-workflow.md) for ticket types, plan review
  and artifacts.

## About This Fork

This repository is a fork of [Automattic/symphony](https://github.com/Automattic/symphony), which
is itself a fork of OpenAI's [openai/symphony](https://github.com/openai/symphony), introduced in
OpenAI's [open-source Codex orchestration Symphony post](https://openai.com/index/open-source-codex-orchestration-symphony/).
This fork keeps Symphony as the Elixir/OTP service at the repository root and includes local
operational changes. `SPEC.md` is retained as a behavior reference for this service, not as
instructions for building a separate implementation from scratch.

## License

This project is licensed under the [Apache License 2.0](LICENSE).
