# symphony

<!-- describes: d8932c201 (main, 2026-12-02) -->

Symphony is a software factory. It takes tickets filed in Linear, runs coding agents on each one in its own
workspace, reviews and tests the change, and merges the pull request. One person, the Director,
steers it from a Mac app. It manages several repositories, its own included.

## Where it runs

- **Devices:** computer (Mac). No phone, tablet, watch or TV.
- **Platforms:** macOS app, CLI. No web app, iOS or Android app of its own.
- **Backend:** the engine. Elixir 1.19 on OTP 28, Phoenix on Bandit, JSON over HTTP on loopback.
- **Infrastructure:** the Director's Mac. The engine runs as a release inside the app. QA runs on a macOS VM over SSH. CI is GitHub Actions with self-hosted Mac runners.
- **Database:** Mnesia on disk. No SQL database.

## Pieces

One line per piece: yes, no or unused (in the code, never used), what it is here, where to start reading.

### Engine: ways in and out

- **Control API:** yes. Every move a person makes, `POST /api/v1/control/*`, bearer token. `lib/symphony_elixir_web/router.ex`
- **Read API:** yes. `GET /api/v1/*`, JSON, no token. `lib/symphony_elixir_web/controllers/`
- **Server-Sent Events (SSE):** yes. One notice per ticket event; the ticket page reads from it. `lib/symphony_elixir_web/controllers/stream_controller.ex`
- **Webhooks in:** yes, the primary way to learn of a change outside. GitHub for pull requests and CI; Linear only for newly filed tickets. `lib/symphony_elixir/github/webhook.ex`, `lib/symphony_elixir/linear/webhook.ex`
- **Webhook relay:** yes. The engine listens on loopback, so GitHub's deliveries arrive through a relay: a public URL (Tailscale Funnel) or `gh webhook forward`. `lib/symphony_elixir/github/webhook_setup.ex`
- **Polling:** fallback only, every 90 s, for Linear and pull requests. Never build on it. `lib/symphony_elixir/pr_watch.ex`
- **Tools for agents:** yes. An MCP server gives runs their tools: tests, checks, the tracker, the push and pull request a run cannot do itself, and a coding run's infrastructure tools (`infrastructure_list_hosts`, `infrastructure_get_environment`, `infrastructure_save_environment`, `infrastructure_status`), scoped to its ticket's repository. `lib/symphony_elixir/agent_tools/`
- **Notifications out:** yes, optional. Slack and a generic webhook, off unless configured. `lib/symphony_elixir/notifications/notifier.ex`
- **GraphQL API:** no. GraphQL is used only as Linear's client.
- **WebSockets:** no.
- **Web pages:** no. The engine serves JSON only.

### Engine: work it does on its own

- **Orchestrator:** yes. One process picks the next ticket and starts its run. `lib/symphony_elixir/orchestrator.ex`
- **Dispatch queue:** yes. One stored order of open tickets across all repositories, set by the Director. It orders tickets, not jobs. `lib/symphony_elixir/dispatch/queue.ex`
- **Slots:** yes. How many tickets are worked at once (`execution.concurrency.max_total`). A ticket holds its slot until it is done, also while it waits on a person or on another ticket. `lib/symphony_elixir/dispatch/slots.ex`
- **Job queue:** no. Work owed is a mark on the ticket's record, tried again at the next event, poll or start.
- **Event ledger:** yes. One append-only, typed event stream per ticket. `lib/symphony_elixir/ticket_events.ex`
- **Pub/sub:** yes, in-process and best-effort. A notice follows each stored event. `lib/symphony_elixir_web/observability_pubsub.ex`
- **Scheduler:** reports only, on a clock cadence and on some ticket events. No general cron. `lib/symphony_elixir/reports/scheduler.ex`
- **Agent runs:** yes. One OS process per run, through a harness (claude, codex, opencode), in a sandbox. A coding run (implementation, rework, CI fix, review feedback) goes to a host's sandbox with its first-turn prompt and the ticket's plan, while its agent task here waits for the run's end, and the ticket is not dispatched again while the run lives or its end waits on GitHub (`lib/symphony_elixir/dispatch/host_run_hold.ex`); a QA pass whose repository's manifest has a product with an app environment runs its guards here on Symphony's clone at the PR head, with no workspace (PR and CI, carried pass, `QaPolicy`, `EmptyChange`, the `QaState` gate, pre-checks, `QaVerification.run_on_host/2`) and then goes to a host the same way, and Symphony applies the verdict its `run.finished` carries, or holds a usage limit it carries as on the Mac (`lib/symphony_elixir/remote_runs/qa_pass.ex`); its prompt ends with the products it drives, their adapters' gaps and catalogs (`lib/symphony_elixir/remote_runs/qa_products.ex`); an epic review's pass goes to a host the same way, its prompt in a host form that lists the CI runs Symphony read in place of `gh`, and its end is handed back to the waiting review (`QaPass.review_epic/3`); every other kind runs on the Mac, and no code path starts a coding run here. A pull request's run goes to a host the same way, with the pull request as its subject and a sandbox of its own; its end is a comment on the pull request and the sandbox's removal (`lib/symphony_elixir/remote_runs/finished_pull_request_run.ex`). One rule set decides how a ticket's coding run ends (`lib/symphony_elixir/remote_runs/finished_run.ex`). A run whose runner its host reports gone, that its host does not have, whose start its host declined, or whose host stays silent, or whose reports Symphony keeps refusing, past ten minutes, ends lost, at the host's report, the decline, each poll and once at startup, and a stop its silent host cannot hear ends it stopped; a run on a host goes on through Symphony's restart and an update never waits on it; a run lost while its question waited resumes at that step with the answer (`lib/symphony_elixir/remote_runs/runner_loss.ex`, `RunSpec.resume/3`). `lib/symphony_elixir/agent_runner.ex`, `lib/symphony_elixir/remote_runs/host_run.ex`, `lib/symphony_elixir/first_turn_prompt.ex`, `lib/symphony_elixir/run_end.ex`
- **Step runner:** yes. Machine steps run between agent turns, with no model. `lib/symphony_elixir/phase_steps.ex`
- **Repository manifest:** yes, v6. Each repository's `.symphony/manifest.yml`: toolchains and their checks, and products with how their app runs, how QA drives it, their catalog and one end-to-end suite each; a v5 file is upgraded in memory. The coding step list comes from it, the End-to-end tests step among them. `lib/symphony_elixir/repo_manifest.ex`, `lib/symphony_elixir/step_list.ex`
- **Conductor:** yes. A short model turn at each junction of a ticket's life: before the first run, between runs, on a person's message. It reads this map, and the code through two tools, at most 5 lookups a turn. `lib/symphony_elixir/conductor.ex`, `lib/symphony_elixir/agent_tools/code_lookup.ex`
- **PR and CI watcher:** yes. A decision table picks one action per pull request, such as CI Fix for a red head. `lib/symphony_elixir/pr_decision.ex`
- **QA:** yes. Builds a managed repository's app and drives it on the QA VM; its Android app on an emulator. A web pass never runs on the Mac: it runs on a host through the `ui_*` tools, and on the Mac it is blocked for a person to declare the manifest `app` (the Playwright MCP server and the Mac's QA dev server are gone). `lib/symphony_elixir/qa_driver.ex`
- **UI driver protocol:** yes. The one interface QA tools will drive every platform through: JSON-RPC over a stream to one adapter process (`adapters/<platform>-<tool>/`), a normalized element model, per-adapter capabilities with declared gaps, and a conformance suite every adapter must pass (`mix ui_adapters.conformance <adapter>`). `priv/ui_driver/tool_mapping.json` lists which old QA tool each `ui_*` tool replaces. `lib/symphony_elixir/ui_driver/session.ex`, `priv/ui_driver/protocol.schema.json`
- **QA tools in the runner:** yes. A QA run's agent drives the product through the `ui_*` tools, which the runner answers itself: it starts the app environment (`app.needs` order, `app.env` and secrets only), opens each product's adapter session locally or through the host agent's relay, answers a declared gap or a missing grant without failing, keeps pictures, trees and the gap list as the run's artifacts, and holds the agent's `qa_verdict` until the run ends. The products' `app.services` run as containers beside the sandbox on its network, each at its name, started by the host agent before the walk (image pulled first, half the slot between them with a floor each, the sandbox's whole slot given back after, waited on until running, healthy and answering on their container ports) and removed after it (`POST`/`DELETE /run/app-services`, `lib/symphony_elixir/runner/app_services.ex`, `host_agent/internal/sandbox/docker/services.go`); a macOS host starts none, and the products that need them get an environment fault. What the host could not give a product is reported in `run.finished` by kind, and Symphony self-heals it as a Mac QA tool failure; a change that did not build there (a `build` fault) goes to Rework with its build output instead (`lib/symphony_elixir/remote_runs/host_faults.ex`). `lib/symphony_elixir/runner/ui_tools.ex`, `lib/symphony_elixir/runner/ui_sessions.ex`, `lib/symphony_elixir/runner/app_environment.ex`
- **UI adapters:** yes, three: `web-playwright` (Chromium through the Playwright library, Node), `android-appium` (an Android app on an emulator the adapter boots in the run's sandbox and keeps warm, through Appium's UiAutomator2 driver, WebdriverIO, Node; the emulator needs `android-emulator`, `kvm` on a Linux host or `hvf` on a Mac, a Mac runs one Android session at a time, and an Android run is placed Windows Hyper-V VM, then OrbStack VM, then Mac: `RepoManifest.placement/2`, `RemoteRuns.Placement.pick_in_order/3`) and `macos-appium` (a macOS app through Appium's Mac2 driver, WebDriverAgentMac prebuilt on the host, WebdriverIO, Node; run on a macOS host as `symphony-desktop` in a desktop session holding the desktop lock per QA pass, `host_agent/internal/desktop/session.go`, its evidence read back through the relay). Each is a folder under `adapters/`, named in `adapters/registry.yml` (`SymphonyElixir.UiDriver.Registry`), proven by `ui-adapters-ci` against a fixture app (`test/ui_adapters/fixtures/`), packed per tree by `scripts/build-adapter.sh` and published as `ghcr.io/tonypine/symphony-ui-adapter-<adapter>:<tree>` by the release. A run names the adapters it needs (`RemoteRuns.RunSpec` `adapters`), and placement skips hosts lacking what they require (`RemoteRuns.Placement`, `requires:`). In a sandbox, the runner can open a session on the host agent's socket (`POST /run/ui-session`, `host_agent/internal/uisession`), which fetches the adapter, runs it as the sandbox's user and relays its stdio. `adapters/README.md`
- **Self-heal:** yes. A block caused by tooling files its own fix ticket. `lib/symphony_elixir/self_heal.ex`
- **Run profiles:** yes. Each kind of run has its harness, provider and model, with fallbacks, set under `runs:` in `symphony.yml`. `lib/symphony_elixir/config/runs.ex`
- **Provider limits:** yes. A provider at its usage limit is held until it resets; the run's next start takes its next free fallback. `lib/symphony_elixir/usage_limit.ex`
- **Provider usage reads:** yes. One process reads Anthropic's and OpenCode Go's usage from the provider whenever the state is asked for or a run is about to start on a provider with a reserve; calls in flight share one read. `lib/symphony_elixir/provider_usage.ex`
- **Pauses:** yes. On a ticket, a repository or all of Symphony, each with its reasons. A pause stops dispatch only. `lib/symphony_elixir/pauses.ex`
- **Questions to the Director:** yes. Stored on the ticket's record, shown in the Inbox, answered through the control API. `lib/symphony_elixir/questions.ex`
- **Workspaces:** yes. One git worktree per ticket, under the workspace root. `lib/symphony_elixir/workspace.ex`
- **Infrastructure module:** yes, its foundation and its drivers' credential checks. Where a repository's hosting is described: providers and domain providers as data (seeded rows), accounts at them whose credential the provider's driver (magalu, cloudstack, cloudflare, none) checks on add and on demand, hosts enrolled with a one-hour token, environments saved as immutable revisions, every write an event on a stream of its own. A host's manifest (its environments as Compose projects, postgres and redis so far), its secrets and its reports go over the agent channel (`/agent/*`, `lib/symphony_elixir_web/controllers/agent_channel_controller.ex`), which Tailscale Serve publishes to the tailnet only; Tailscale is a network provider whose account mints each machine a single-use key. Read through `GET /api/v1/infrastructure/{providers,hosts,environments}`, written through `POST /api/v1/control/infrastructure/*` (accounts added, checked and removed, hosts enrolled, environments saved) and the infrastructure agent tools; the Mac fixtures hold the design's scenario. Settings › Infrastructure in the Mac app reads and writes it (`macos/Sources/SymphonyBarCore/InfrastructurePage.swift`), and the Repos page's Infrastructure section saves a repository's environments as revisions (`macos/Sources/SymphonyBarCore/RepoInfrastructure.swift`). No OpenTofu, plan or deploy yet. Start with its README. `lib/symphony_elixir/infrastructure/README.md`, `lib/symphony_elixir/infrastructure.ex`
- **Remote workers:** unused. Code for runs on other hosts over SSH; never configured. `lib/symphony_elixir/ssh.ex`

### Engine: who gets in

- **Control token:** yes. One bearer token, read from a local file. `lib/symphony_elixir/control_token.ex`
- **Webhook signatures:** yes. `lib/symphony_elixir/github/webhook_secret.ex`
- **Accounts and sign-in:** no. One person.
- **Roles:** no.
- **Agent sandbox:** yes. A run writes only its workspace and `/tmp`, reads no credential store, and cannot push; it asks Symphony to push through a tool. Review and Conductor runs are read-only. `lib/symphony_elixir/agent_sandbox_config.ex`
- **Secrets:** yes. The app keeps keys in a file only the user can read and hands them to the engine. A run's environment is stripped of them; a harness signs in to its provider with its own login files. `lib/symphony_elixir/agent_env.ex`
- **Host agent:** yes. A Go binary on each host, installed by cloud-init as a systemd service: enrols with its token, then every 30 seconds fetches its manifest, runs it with `docker compose` and reports health and the machine's figures; beside that loop it holds the host's command stream open (`GET /agent/commands`, `SymphonyElixir.Infrastructure.CommandStream`: `run.start`, `run.stop`, `run.remove`, `run.steer`, `answer`, pushed and acked or declined; answers and steers stored until answered, `SymphonyElixir.RemoteRuns.Control`) and carries each out on the host's sandboxes, one per ticket and one per pull request's run (`host_agent/internal/agent/runs.go`, the driver interface in `host_agent/internal/sandbox`, Docker on Linux in `sandbox/docker`, a user per sandbox under Seatbelt on macOS in `sandbox/macuser` with desktop jobs under the host's desktop lock in `internal/desktop`, the egress proxy in `internal/egress`), starting each run's runner from the runner release of the run's tree, fetched from Symphony (`GET /agent/runner/<tree>/<platform>`, served from the release's `priv/runner/` or `_build/runner-dist`, built by `scripts/build-runner.sh`), checked against the digest `run.start` carries and cached by tree (`internal/runnerrelease`), and Claude Code the same way: the version Symphony pins (`lib/symphony_elixir/claude_code/release.ex`), Anthropic's native binary checked against its published SHA-256 and cached by version, fetched ahead of runs and retried with backoff (`internal/agent/claudecode.go`), every download and image pull stopped after 60 s without progress (`internal/download`); a Linux sandbox runs the run image, base tools only, no runner and no Claude Code (`images/run`, tagged by its own tree, a private ghcr package published by `.github/workflows/run-image.yml` on any branch push when new, pulled with the credential set in the Mac app), with that cache mounted read-only; old trees, Claude Code versions and images are pruned; reporting its slots (`internal/capacity`), what its sandboxes offer runs (`capabilities`, such as `node`) and the runs it is starting and the runs it started with whether each one's runner is gone (`runs`). Runs no environments on macOS. Cross-compiled by `make host-agent` (Linux amd64 and arm64, darwin arm64, windows amd64), served by the engine at `/agent/binary/:arch`. Shares its contract with the engine through `test/support/fixtures/host_agent/`. `host_agent/`
- **Runtime cache:** yes. Each Linux host installs a repository's runtimes (the manifest's toolchain `runtimes`) once, before a sandbox starts, with `mise install` in a short-lived helper container from the run image on Docker's default network (the sandbox's egress proxy reaches no runtime download host); every sandbox mounts the cache read-only as mise's shared installs with `prefer_offline`, so prepare's `mise install` and `mise exec` need no network; a failed fill fails the run's start. macOS hosts fill the same cache into mise's system folders (`/usr/local/share/mise`, `/etc/mise`) as the `symphony-runtimes` account under a Seatbelt profile where only the mise binary reaches the network, keeping each fill's folder and linking it. `host_agent/internal/sandbox/runtimecache` (shared), `docker/runtimes.go`, `macuser/runtimes.go`
- **Machine and its host VM:** yes. A Windows PC joins from the `/join` onboarding page (`onboarding_controller.ex`): an unsigned installer carrying Symphony's address (`host_agent/cmd/symphony-agent-installer`, built by `scripts/build-agent-installer.sh`): a native Win32 window (`host_agent/internal/installui`, `installui/gui`) that takes the pairing code from Add a machine…, installs hidden as administrator after one UAC prompt, sends the code through the agent's setup page on 127.0.0.1 (`host_agent/internal/setup`, `lib/symphony_elixir/infrastructure/pairing.ex`) and shows the agent's own progress from its status page until the host VM reports; it adds a Start menu shortcut and an Add/Remove Programs entry whose uninstall keeps the host VM unless asked; the host VM's cores, memory and disk are chosen on the setup page and changed there or from the Mac app (`host_vm_settings.ex`, one write path `change_host_vm_settings/3`, applied as `vm.reconfigure` once the VM holds no run); the same agent, built for windows/amd64, runs as a Windows service, enrols with `kind` `machine` and owns a Hyper-V host VM (`host_agent/internal/hyperv`: pinned Ubuntu image, cloud-init from `POST /agent/host_vm/enrolment`, own switch with a fixed /24 and NAT, auto start, the enrolment it was made for in its notes: one made for another is replaced at start), reports its state, and restarts or recreates it on `vm.restart`/`vm.recreate`. Symphony decides recovery on the machine's reports (`lib/symphony_elixir/infrastructure/host_vm.ex`: restart once, recreate once, each on the host's ledger); the Director can do either from Settings › Infrastructure. A tray icon (`internal/tray`, fyne.io/systray) and a status page on 127.0.0.1 (`internal/status`, styled from `internal/webui`'s copy of tokens.css) show the machine's view. `host_agent/internal/agent/machine_mode.go`
- **Runner build:** yes. From a source checkout, Symphony builds the runner a host's run needs and it does not hold, itself: the dispatch gate asks, `scripts/build-runner.sh <platform>` runs in a task in Symphony's source checkout, one build per runner tree and platform, into `_build/runner-dist`, killed with its process group after 20 minutes; the hold reads "Building the runner" or "Runner build failed" in a plain sentence (retried ten minutes later, or once uncommitted changes are gone), and the build's end runs a dispatch cycle at once. A release builds none: its hold reads as a defect of the install. `lib/symphony_elixir/infrastructure/runner_build.ex`
- **Connect Claude:** yes. Symphony's own Claude token for runs on hosts: Claude Code's `claude setup-token` run in a pseudo-terminal Symphony owns (no browser; the Mac app opens the sign-in address and sends back the code), its token kept as the secret `@symphony/CLAUDE_CODE_OAUTH_TOKEN` with a one-year expiry; Factory › Providers › Anthropic's Claude block connects, reconnects and disconnects it. `macos/Sources/SymphonyBarCore/ClaudeConnection.swift`, `lib/symphony_elixir/infrastructure/claude_login.ex`, `lib/symphony_elixir/infrastructure/claude_login/output.ex`
- **Infrastructure secrets:** yes. Provider credentials, enrolment tokens, application secrets and OpenTofu state, in one encrypted file under Application Support whose key is in the macOS Keychain (a 0600 key file on other machines, `SYMPHONY_SECRETS_KEY_SOURCE` overrides), read once at boot into memory. Records hold only a secret's id. `lib/symphony_elixir/infrastructure/secrets/store.ex`

### Store

- **Main store:** Mnesia. Runs, ticket records, ticket events, pull requests, pauses, saved views of the Tickets page, the history of usage readings (90 days, `lib/symphony_elixir/usage_readings.ex`), the infrastructure tables. New tables are added here. `lib/symphony_elixir/run_store.ex`
- **Ticket record:** yes. One record per ticket is the truth. A ticket is created in Linear and read once; after that no Linear edit changes the record. A Linear issue a Symphony ticket references is that ticket, never a new one: it is neither listed nor dispatched on its own. `lib/symphony_elixir/ticket_state.ex`
- **Audit log:** yes. What agents and Symphony did to outside systems, in daily hash-chained NDJSON files. `lib/symphony_elixir/audit_log.ex`
- **Artifacts:** yes. Screenshots and transcripts in a content-addressed folder. `lib/symphony_elixir/artifacts.ex`
- **Config:** `symphony.yml` for the operator: the managed repositories, run profiles, slots. `WORKFLOW.md` and `.symphony/instructions/` per repository: what a run is told. `lib/symphony_elixir/config/schema.ex`
- **Config migrations:** yes. They rewrite an older `symphony.yml`, not the store. `lib/symphony_elixir/config/migration.ex`
- **Postgres or SQLite:** no.
- **Search index:** no.

### macOS app

- **Main window:** yes. Home, Inbox, Tickets, ticket page, Initiatives, Insights, Repos, Settings: every page is in it, no second window. `macos/Sources/SymphonyBar/SymphonyWindowView.swift`
- **Menu bar icon and menu:** yes. `macos/Sources/SymphonyBar/AppDelegate.swift`
- **Notifications:** yes. For what waits on the Director. `macos/Sources/SymphonyBar/InboxNotificationCenter.swift`
- **Open at login:** yes. `macos/Sources/SymphonyBarCore/LoginItem.swift`
- **Self-update:** yes. Reads GitHub Releases and verifies a minisign signature. `macos/Sources/SymphonyBarCore/Updates.swift`
- **Runs the engine:** yes. The app starts the bundled engine as a child process. `macos/Sources/SymphonyBar/SymphonyRunner.swift`
- **Talks to the engine:** HTTP and SSE. `macos/Sources/SymphonyBarCore/EventStream.swift`
- **Design system:** yes. Tokens, shared components and a Gallery app. `macos/Sources/SymphonyBarCore/DesignTokens.swift`
- **Desktop widgets:** no.
- **Shortcuts:** no.
- **Companion apps:** no.

### CLI

- **`symphony`:** yes. `run`, `pr`, `check`, `init`, `dashboard` (a terminal view), `report`, `workflow preview`, `config migrate`. `lib/symphony_elixir/cli.ex`

### Outside services

- **Linear:** where tickets are created, and a copy of each ticket for people to read. `lib/symphony_elixir/tracker.ex`
- **GitHub:** pull requests, CI, auto-merge, releases. `lib/symphony_elixir/github/`
- **Model providers:** Anthropic, OpenRouter, OpenCode Go. `lib/symphony_elixir/agent_providers.ex`

### Build and delivery

- **CI:** GitHub Actions. `backend-ci` (format, lint, tests at 100% line coverage, Dialyzer), `macos-ci` and `ui-adapters-ci` (each UI adapter's conformance). `.github/workflows/`
- **Release:** every merge to main builds, checks, signs and publishes the app. `.github/workflows/release.yml`
- **Tests:** ExUnit; Swift unit and snapshot tests.

## Flows

- **A ticket's life:** Coding → Code Review → QA → Merging → Done. Rework and CI Fix are phases, not stages: Rework returns it to Coding; CI Fix repairs the stage it interrupted. The Conductor plans before Coding and briefs between stages.
- **A ticket event:** recorded → stored in Mnesia → announced on pub/sub → the Conductor's watch, the reports scheduler and SSE react.
- **A person's move:** Mac app → control API → the ticket's record → the Linear copy.
- **A change outside:** webhook → the ticket's record → the decision table picks one action → applied.
- **A run:** the queue's head → workspace → harness process in the sandbox → the agent calls tools → handoff → next phase.
- **An update:** merge to main → release published → the app sees it → waits until no agent run is active → swaps and restarts.
