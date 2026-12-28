# Infrastructure module

Start reading here. This file is the module's boundary document: it is not agent-protected, and every
ticket that changes the module keeps it true.

## What it is

A repository added to Symphony gets its infrastructure the way it gets its Linear project: chosen, not
coded. This module holds what that choice is made of: the providers a host can come from and the domain
providers that own DNS, tunnels and cache purges (both data), our accounts at them, the hosts the
Symphony agent runs on, and each repository's environments, saved as immutable revisions. One context,
`SymphonyElixir.Infrastructure` (`lib/symphony_elixir/infrastructure.ex`), is the only module callers use;
the control API, the agent tools and the Mac pages are thin callers of its functions.

Built so far: the entities and their tables, the seeded providers, the secret store, the five drivers with
their credential checks, and the context's functions over them. An account's credential is checked when the
account is added and on `check_provider_account/1` / `check_domain_provider_account/1`. A machine you own
enrols itself: cloud-init installs the host agent (`host_agent/`, Go), which trades its token for a credential
on the agent channel (`/agent/*`), fetches its manifest (`manifest_for_host/1`: what the deploys on the host
need, as Compose projects, `host_projects.ex`), reads its secrets, runs the projects with Docker Compose and
reports (`report_host/2`): every report is the host's heartbeat, and says where its deploys stand. With a
Tailscale account (a network provider), the machine joins the tailnet first, with a single-use key minted for it.
A person creates an environment, which starts nothing, deploys it at a commit, takes it back to a version that ran there
and removes it (see "An environment", "A deploy" and "Removing an environment" below); nothing is deployed by itself.

Not built yet: a driver's `sizes/0` (sizes and prices from a provider's API), `resources/1` (OpenTofu
modules) and `user_data/1` (cloud-init) answer `{:error, :not_yet}`, and so does `create_host/2`, which needs
OpenTofu. An environment can't move to another host once it is deployed, and a live site that goes down is said on its
page only, with no alert. The Mac app's Settings › Infrastructure lists the accounts and hosts and adds, checks and
removes accounts and mints enrolment tokens; the Repos page's Infrastructure section sets an environment up, shows its
versions, services and what went wrong, and deploys, rolls back and removes it, all through the control API. An adoption
is a control API call only. A new host
can't be saved (the section says so).

## Ways in

Each route and tool calls one function of the context and nothing more, and answers records as
`payload.ex` (`SymphonyElixir.Infrastructure.Payload`) shows them: each record from an explicit list of its
fields, so a record shows a secret's id (`*_secret_id`), never its value, and a host never shows its
agent-credential hash.

**Read API** (`lib/symphony_elixir_web/controllers/infrastructure_controller.ex`), no token:

| Route | Answer | Context |
| --- | --- | --- |
| `GET /api/v1/infrastructure/providers` | `providers` and `domain_providers`, each with its `accounts` | `list_providers/0`, `list_provider_accounts/0`, `list_domain_providers/0`, `list_domain_provider_accounts/0` |
| `GET /api/v1/infrastructure/hosts` | `hosts`, each with the `repositories` that have an environment on it and its `system` (`macos`, `windows`, `linux`, null while nothing says it: `host_system/2`); a host VM with `delete` (what Delete… shows, or `refused`), a Mac's machine with `ticket_vm`, `job_vm`, `macos_vms` and `macos_image`; `usage` (the last day of it and of each VM its Mac has) and `usage_warnings` (those that stand); `fewer_places_reason`, why a host takes fewer at once than `vm_limits` says, with the numbers, null when it doesn't | `list_hosts/0`, `repositories_on_host/1`, `delete_offer/1`, `MacosVms.views/1`, `VmUsage.last_day/2`, `VmUsage.warnings/1` |
| `GET /api/v1/infrastructure/hosts/:id/usage?vm=&hours=` | what the host, or `vm`, a VM its Mac made, used in the last `hours` (1 to 720, 24 when not said): `points` (a line each of `point_minutes`: average and highest of CPU, memory, swap and disk, whose use it was, the largest of everything else, and `work_items`, what each run and GitHub job at work used), the `highest`, `work_summary` (the runs and the GitHub jobs summed up, and what the VM used by how many went at once: `docs/control-api.md`, Hosts), the `warnings` of the last 30 days, the size it should have (`advice`, null until 300 minutes with work were seen), `readings_folder`, and the host's `vms` there is a line of | `VmUsage.page/4` |
| `GET /api/v1/infrastructure/environments` | `environments`, each with its `current_revision`, its running or failed deploy's `steps` and `cause`, the `health` of its services as its host last said it, the version that is `live`, the last `deploy` a person started, and the `adoption` its status is about (`running` or `failed`), each null for none, `host_silent`, when the `health` is an old one, and `address_unanswered`, when the live version has not answered at its address from outside for a minute, or at once while a failed deploy gives it back; `services`, those that are on, and `missing_variables`, the secrets nobody has set (null while the manifest can't be read) | `environments/1` (`:all`) |
| `GET /api/v1/infrastructure/runs` | `running` (each run or GitHub job on a VM, a person's live sessions not among them: owner, VM (a Mac's GitHub job names its job VM, with `job_vm` true: no agent of Symphony's is in it, so no Shell or Watch) and that VM's `system` (`run_system/2`), `step` with its seconds beside `usual_seconds` and `slow`, the run's total, its `steps`), `waiting` (with `why` and `behind`) | `RunRecords.read/1` |
| `GET /api/v1/infrastructure/runs/:run_id/picture` | `picture`: the newest picture the run's QA pass kept (`artifact_id`, `captured_at`), or null; a Linux VM's Watch window reads it every 2 s while open | `RunRecords.latest_picture/1` |
| `GET /api/v1/infrastructure/environments/:id` | `environment` (as above), `versions` (`problem`, `list`: newest first, each with its `state`, its `status` (what a deploy made of it here, else what GitHub built of it: `published`, `building`, `build_failed`, `build_cancelled`, `not_published`, `never_built`, `nothing_to_deploy`, `reading`, `unknown`), its `build` (`workflow`, the `checks` that failed, `url`, `started_at`, `finished_at`, and the `refusal` of the last request to run it again), whether it can be run again (`rerun`), its `migrations`, `images` (and `unpublished`, the services switched on since a version that ran here whose images are not published) and what can be done with it), `services` (each with its health, what it uses now, its last 24 hours, its limit and storage), `variables` (`set_by_person`: each secret with its services, `set_at` and which services restart when it is set again or are restarting; `given`: the rest, with where each comes from; never a secret's value) | `environment/1`, `Versions.list/4`, `ServiceUsage.of_services/4` |
| `GET /api/v1/infrastructure/image_pull_credential` | `set`: whether the image pull credential is set, `refused`: whether ghcr refused it (until it is replaced), never its value | `image_pull_credential_state/0` |
| `GET /api/v1/infrastructure/claude` | `connected`, `expired`, `set_at`, `expires_at`: where Symphony's Claude connection stands, never the token | `claude_connection/1` |
| `GET /api/v1/infrastructure/address` | `active`, `pending` (a switch under way, or the last one that failed), `retiring`, `choices` (each Tailscale network account with this Mac's name, each Cloudflare account with its zones), `funnel_ports` | `Address.view/1` |

**Control API**, behind the control token as every `/api/v1/control` route. `kind` is `host` (an account at a
host provider) or `domain` (at a domain provider). The router keeps Phoenix from logging these routes'
parameters (`log: false`), so an account's `credentials` reach the secret store through the context and no
log line, event or answer. A refusal is `404` (an id nothing has), `409` (an account still in use) or `422`,
as `{"error": {"code", "message"}}`. An add is kept with a refused check unless it says
`require_accepted_check: true` (the Mac app's add sheet does): then a refused check is `422` `credential_refused`
and nothing is written. A refusal the context words for a person (`refusal_message/1`: the driver's reason, what
still uses an account) is the message.

| Route | Body | Context |
| --- | --- | --- |
| `POST /api/v1/control/infrastructure/provider_accounts` | `kind`, `provider_id`, `name`, `default_region`, `credentials`, `zones`, `require_accepted_check` | `add_provider_account/2`, `add_domain_provider_account/2` |
| `POST …/provider_accounts/:id/check` | `kind` | `check_provider_account/1`, `check_domain_provider_account/1` |
| `POST …/provider_accounts/:id/remove` | `kind` | `remove_provider_account/1`, `remove_domain_provider_account/1` |
| `POST …/hosts/enrolment_tokens` | `owner_id`, `agent_url` | `mint_enrolment_token/2` (the token, answered once, with the cloud-init `user_data` that carries it: `enrolment_user_data/2`). The agent's address is `agent_url`, else `:host_agent` `url` (`SYMPHONY_AGENT_URL`), else this Mac's tailnet name, else Symphony's own HTTPS listener on the machine's network address (`agent_url.ex`, `hosts_listener.ex`); with none, `422` `no_agent_url`. An address on that listener answers its CA too (`ca_pem`, else null), and the `user_data` writes it to `/etc/symphony-agent/ca.pem`. With a Tailscale account, the `user_data` also carries a single-use auth key and joins the tailnet before it downloads the agent; a key Tailscale refuses is `422` `credential_refused` and no token is minted |
| `POST …/hosts/enrol` | `token`, `name`, `ingress_mode`, `agent_version` | `enrol_host/2` (the agent credential, answered once) |
| `POST …/hosts/:id/restart` | none | `recover_host_vm/3` (`:restart`, by `director`): a machine's host VM restarted, the step on the host's ledger; `422` `unknown_host` or `no_machine` for a host that is not a host VM |
| `POST …/hosts/:id/replace` | `confirmed` (the `digest` of the hosts read's `replace`), `by` | `replace_host_vm/4` (`HostVmReplace`): the VM drained, its tickets' work saved, then recreated from the saved copy, enrolled and checked, each stage on the host's `vm_replace`; `409` `replace_changed` when what it does changed, `422` `replace_refused` while a site or its data is on it |
| `POST …/hosts/:id/recreate` | `confirmed` (the `digest` of what the person was shown it erases) | `recover_host_vm/5` (`:recreate`, by `director`): the host VM recreated from its image; `409` `recreate_erases`, saying what it erases, when the VM holds something, or may, and `confirmed` is not that digest. A machine's id recreates the VM it holds that another pairing made |
| `PUT …/hosts/:id/name` | `name`, `by` (optional) | `rename_host/4`: the name a person gives a machine or a VM, 1 to 40 characters, that no other host has; `422` `host_name_refused` with why. A VM keeps its own on its machine (`vm_name`), which commands, reports and enrolment go by; a machine enrolled again keeps the name it has |
| `PUT …/hosts/:id/limits` | any of `places`, `tickets`, `github_jobs`, `kept_for_github`, `heavy_steps`, `place_reserve_mb`, `place_max_mb`, `free_memory_floor_mb` | `change_host_limits/2` (`VmLimits`): how much work the host takes at once, from now on; `422` `takes_no_runs` for a host that takes none, `invalid_settings` for limits that contradict each other or its memory, or a Mac VM asked for GitHub jobs |
| `PUT …/hosts/:id/job_vm` | any of `cpu`, `memory_mb`, `slots` | `change_job_vm/2` (`JobVmSettings`): what the Mac's job VM is made with: `slots` at once, cores and memory from the next job VM (see GitHub jobs); `422` `not_a_mac` for a host that is no Mac's machine, `invalid_settings` for more than 4 jobs at once, less than 4 GB of memory or a number that is not a whole number above zero |
| `PUT …/hosts/:id/ticket_vm` | any of `cpu`, `memory_mb` | `change_ticket_vm/2` (`TicketVmSettings`): what the Mac's next ticket VMs are made with; `422` `makes_no_ticket_vms` for a host that is no Mac's machine, `no_machine_facts`, `agent_updating` for an agent from before it, `invalid_settings` for a size the Mac can't give, alone or as many at once as it takes |
| `DELETE …/hosts/:id` | `confirmed` (the `digest` of the hosts read's `delete`), `by` | `delete_host_vm/4` (`HostVm.delete/5`): host VM `:id` deleted for good through its machine (see Deleting a host VM); `409` `delete_changed`, `422` `delete_refused` with why, `no_machine` |
| `DELETE …/hosts/:id/macos_vms/:name` | `confirmed` (the `digest` of its `macos_vms[].delete`), `by` | `delete_macos_vm/5` (`MacosVms.delete/6`): a ticket's VM or a job VM of the Mac deleted; `409` `delete_changed`, `422` `delete_refused` with why, `unknown_vm` |
| `POST …/hosts/:id/stop` | `by`, `why` (optional), `confirmed` (the `digest` of what the person was shown goes offline) | `stop_host_vm/5`: the host VM shut down, to stay so; `422` `runs_on_vm` while a run is on it, `move_running` while a site moves to or from it, `vm_being_replaced` while a replace saves its tickets' work or deletes it, `409` `stop_takes_offline`, saying what, unless `confirmed` is that digest |
| `POST …/hosts/:id/start` | `by` (optional) | `start_host_vm/3`: a host VM a person stopped runs again; `422` `vm_not_stopped` for any other |
| `POST …/hosts/:id/vms` | `name`, `size` (`cpu_cores`, `memory_gb`, `disk_gb`), `limits` (optional, as `…/limits`) | `create_vm/3` (`HostVm.create/4`): one more VM on machine `:id`, which makes it (`named_vm.create`, and every answer to its reports names it); the VM reads "Making VM" until its agent reports, "Making failed" with the reason when it could not be made; `422` for a name in use, a size that does not fit beside the other VMs, a third macOS VM |
| `POST …/hosts/:id/attach_vm` | none | `attach_host_vm/2` (by `director`): the VM machine `:id` holds, which its earlier pairing made, is its own, as a person says: its host is the machine's from then on; `422` `no_vm_to_attach` |
| `GET …/hosts/ssh_sessions` | none | `list_operator_sessions/0`: each session a person opened on a host, the latest first; `end_recorded` false when the ledger holds no end (open, or its launcher was killed) |
| `POST …/hosts/ssh_sessions` | `host` (id or name), `command` (optional), `person`, `time_limit_seconds` (optional, a Linux host's) | `start_operator_session/4`: recorded as started, then answered with a Mac's VM's address, its host key and the key's path, never the key; on a Linux host the command starts (`HostCommand`) and the answer says `carried`; `422` `operator_session_refused` with why |
| `POST …/hosts/ssh_sessions/:id/end` | `exit_status` | `finish_operator_session/2`, once; for a command Symphony carries, the CLI is gone: one still going is stopped |
| `POST …/hosts/ssh_sessions/:id/input` | `offset`, `data` (base64), `last` | `HostCommand.put_input/4`: a carried command's standard input; `503` `full` until the host read more, `409` once it ended |
| `GET …/hosts/ssh_sessions/:id/output?after=` | none | `HostCommand.read_output/2` → `pieces` (`number`, `stream`, `data`), `ending` (`exit_status`, `cause`) or null |
| `POST …/hosts/ssh_sessions/:id/keep_alive` | none | `HostCommand.keep_alive/1`: the CLI is still there; not heard for 15 s, the command is stopped |
| `GET …/environments/setup?repository_id=&environment_id=` | none | `EnvironmentDraft.setup/2` → `setup`: the manifest's `services` (`kind`, `stack`, `needs`, `memory_mb`, `on`), the `domains` of the Cloudflare accounts, the memory steps, and what an existing environment has |
| `POST …/sessions` | `vm` (id or name), `kind` (`shell` or `watch`), `cols`, `rows`, `person`, `run_id` (optional) | `VmSession.open/1`: a person's live session on the VM, sent to its agent as `session.open`; `422` `operator_session_refused` with why (no such VM, its agent not connected or too old to take sessions, busy) |
| `GET …/sessions/:id/output?after=` | none | `VmSession.follow/2`: NDJSON held open, each frame numbered (`output`, `picture`, `desktop`), `{}` every 10 s, `ended` (`exit_status`, `cause`) last; the last 1 MB is kept 15 s for a window that comes back; `404` once gone |
| `POST …/sessions/:id/input` | one of `input` (base64), `size` (`cols`, `rows`), `view` (`desktop`, `app`), `control` (`take` with `confirmed: true`, `release`), `event` (pointer, scroll, key, text; only while the person holds the desktop) | `VmSession.put_input/2`; `409` `ended` |
| `POST …/sessions/:id/end` | none | `VmSession.finish/1`: closing the window |
| `POST …/environments/check` | a draft: `repository_id`, `environment_id` (an existing one's), `name`, `host_id`, `services` (by name, `memory_mb`; a web app that is not in it is off), `addresses` (by web app: `subdomain`, `domain`, `account_id`) | `EnvironmentDraft.check/1` → `check`: what is wrong with the name and each address, and each host with what is there, what this adds and what is left; it changes nothing |
| `POST …/environments` | the draft, with `by`, and `takes_over` for a site put up by hand, whose address is not free | `EnvironmentDraft.save/2` → `environment`, `revision`: the same check, then a new environment or a new revision. `422` `cannot_save` with a sentence a line |
| `GET …/environments/:id/plan?commit=&undo_migrations=` | none | `plan_deploy/3` → `plan`: what a deploy of `commit` (its hash; when absent, the newest of the base branch whose images are published, else the newest) would do: its `kind` (`deploy`, or `rollback` to a version before the live one, which must have run there), `changes` (`what`, `from`, `to`), `live` (the deploy that is live: `id`, `commit`, `title`, `memory_mb`), `commits` (the newest `titles` between the two, neither one's own, and their `count`; null when not known), `migrations` (what the database does not have yet, or for a rollback what came after that version; null when not known), `undo` (whether these can be undone, and why not), `revision_id`, and `unread` when the newest commit could not be read (git's `error`, and `fetched_at`, when the one it is of came); it changes nothing. What stands in the way is `422` `cannot_deploy`, a sentence a line |
| `POST …/environments/:id/deploy` | `commit`, `by`, `undo_migrations`, and optionally the plan's `revision_id` and `live_id` (its `live`'s `id`, null for none) | `start_deploy/2` → `deploy`: a person's Deploy or Roll Back. `409` `plan_outdated` when one of those that was sent is another by now; a caller that sends only the commit is not asked. The same press again answers the one that runs; `409` `deploy_running` while another one runs on the host |
| `POST …/environments/:id/versions/:commit/rerun` | `by` | `VersionBuilds.rerun/3` → `ok`: GitHub runs again what failed of that version's workflow runs (those of the manifest's `deploy.workflow` when it names one), or the cancelled ones when none failed. `422` `rerun_refused` with GitHub's words, kept with the version until a run starts; `422` `nothing_to_rerun` |
| `POST …/environments/:id/variables` | `name`, `value` | `set_environment_variable/3` → `set`: the name. The value of a secret the newest manifest names for a service, kept or replaced, never answered (see An environment, Variables). `422` with why for a name the manifest has not or a value that does not fit, `409` while a deploy, an undo, a move or a removal runs |
| `POST …/environments/:id/undo/end` | `by` | `end_undo/2` → `environment`: ends as not undone the undo of migrations its host is late with (`undo_late`, said after 35 minutes as "<host> has not undone the migrations."), so that deploys and a removal go on. `409` `no_undo_to_end` when there is none |
| `POST …/environments/:id/remove` | `name` (the environment's, as the person typed it), `by` | `EnvironmentRemoval.start/2` → `environment`, whose `removal` has the steps. Asked again after a failure, it goes on from there; `422` `cannot_remove` with why |
| `GET …/environments/:id/adoption?project=` | none | `Adoption.read/2` → `adoption` (`adopts`, `changes`, `stays`, `blocked`, `digest`): what taking over the site a person put up in the Compose project `project` would do; it changes nothing |
| `POST …/environments/:id/adoption` | `project`, `confirmed` (the `digest` read), `by` | `Adoption.adopt/3` → `deploy`, `running`: the environment's `status` says when it is `live`, or `failed` with its `cause`. The same asked again answers it; `422` `cannot_adopt` with what is in the way, or when anything changed since it was read |
| `GET …/environments/:id/move?host_id=` | none | `EnvironmentMove.plan/2` → `move` (`from`, `to`, `steps`, `saving_off_seconds`, `data`, `blocked`, `digest`): what moving the site and its data to that host would do |
| `POST …/environments/:id/move` | `host_id`, `confirmed` (the `digest` read), `by` | `EnvironmentMove.start/3` → `ok`: the environment's `move` says where it is |
| `POST …/moves/:id/stop` | `by` | `EnvironmentMove.undo/2` → `ok`: the site stays on its old host; `422` once it is on the new one |
| `POST …/moves/:id/remove_old_copy` | `confirmed` (`<repository> <environment>`) | `EnvironmentMove.remove_old_copy/2` → `ok`: the old host removes the data left there, its volumes too |
| `POST …/image_pull_credential` | `username`, `token` | `put_image_pull_credential/2`: the GitHub token (`read:packages`) hosts pull the private run image with, kept as the application secret `@symphony/image-pull:ghcr.io`; write-only, `GET /api/v1/infrastructure/image_pull_credential` answers only `set` and `refused`; a put clears a refusal and runs a dispatch cycle at once |
| `POST …/claude/login` | none | `start_claude_login/0` → `login_id`, `url`: Connect Claude. `ClaudeLogin` starts Claude Code's own `claude setup-token` (`claude` on Symphony's `PATH`) in a pseudo-terminal it owns (`script`), with `BROWSER` set to `true` so it opens no browser and prints the sign-in address instead; the person opens `url` and signs in. One login at a time: a new one ends the one before it. Claude Code missing is `422` `claude_code_not_found` |
| `POST …/claude/login/:id/code` | `code` | `submit_claude_login_code/2`: the code the sign-in page showed is typed into the login; the long-lived token Claude Code prints is kept as the application secret `@symphony/CLAUDE_CODE_OAUTH_TOKEN` with `expires_at` a year after it is put (`put_claude_token/1`), and the answer is the connection; a dispatch cycle runs at once. A wrong code, Claude Code exiting, or no code for 10 minutes ends the login with its reason (`422`) and stores nothing; a login that ended or never was is `404` `unknown_login`. Reading Claude Code's output is confined to `ClaudeLogin.Output`; the token is in no log, event, answer or error |
| `POST …/claude/disconnect` | none | `disconnect_claude/0`: the token is deleted from the secret store and the index (`infrastructure.secret_removed`); answers the connection, not connected |
| `POST …/address` | `via` (`tailscale` or `cloudflare`), `account_id`, `zone`, `subdomain` | `Address.switch/2`: the choice is checked and kept, the answer is the view with the address coming up, and the switch goes on in a task (section Symphony's address). `409` `switch_running` while one runs; a choice it can't use is `422` with its sentence |

**Agent channel** (`lib/symphony_elixir_web/controllers/agent_channel_controller.ex`), the host agent's
routes, apart from the control API because the caller is a machine. Every route but the enrolment and the
binary needs `Authorization: Bearer <agent credential>` (`plugs/agent_credential.ex`: one `401` for a missing,
malformed or unknown credential). Phoenix logs none of their parameters (`log: false`). On the Mac, Tailscale
Serve publishes `/agent` to the tailnet only, never to the internet: Symphony has it publish `/agent`,
`/join` and `/run-api` at every start (`agent_url.ex`, `AgentUrl.publish/2`). A refusal is `{"error": {"code",
"message"}}`. The contract the Go agent and these routes share is a pair of fixtures,
`test/support/fixtures/host_agent/manifest.json` and `report.json`: the server's tests render the one and
accept the other, the agent's tests decode the one and emit the other (`deploy_manifest.json` is a host's with a deploy).

| Route | Body or answer | Context |
| --- | --- | --- |
| `POST /agent/enrol` | `token`, `name`, `agent_version`, `kind` (`machine` for a Windows PC's or a Mac's machine agent) → `host_id`, `agent_credential` (once) | `enrol_host/2` |
| `GET /agent/manifest` | → `id`, `projects` (each `name`, `services`, `files`, `secrets` as `{name, file}`, `volumes` when it has any with a size limit (each `name`, `service`, `size_limit_mb`: the agent makes them before the project starts, and grows them), and `keep_until_healthy` when the containers it no longer names stay until its own are healthy), `deploys` (each its `id`, its `state` (`running` for one the host is to start, `started` for one to keep up), its `project`, its `images` by digest, the `data` project it waits for and the `migration` service it runs once), `adopted` (a person's projects: `project`, `folder`, `services`, `joins`, `remove`), `networks` `reserved_memory_mb` (what the projects may use, kept from the slots for runs) and `pull_ahead` (images to pull when absent, ahead of a project that needs them) | `manifest_for_host/1` |
| `GET /agent/secrets?name=` | → `name`, `value`: only a secret the caller's last manifest names, else `404`; `…/DATABASE_URL` and `…/REDIS_URL` are made from the password when they are asked for | `agent_secret/2` |
| `GET /agent/secrets?name=&run_id=` | → `name`, `value`: a credential or manifest secret the spec of run `run_id`, placed on the caller's host, names; the value is the application secret `<repository>/<name>`, for a credential else Symphony's own `@symphony/<name>`; `CLAUDE_CODE_OAUTH_TOKEN`, which every run on a host names, is the token Connect Claude stored (`@symphony/CLAUDE_CODE_OAUTH_TOKEN`) when the repository has none of its own; a dispatch holds `Claude not connected` while there is none and `Claude connection expired` once it is past `expires_at`; else `404` | `run_secret/3` |
| `POST /agent/report` | `status` (`live`, `applying`, `failed`), `missed_reports` (after reports that got no answer: `count`, `since`, `error`), `host_manifest_id`, `services` (and `services_age_ms`, how many milliseconds before the report they were read; one that is `stopped`, `unhealthy` or `missing` makes the status `failed`, and a one-shot that ended with 0, whose restart policy is `no` and which the manifest does not name, is `finished`, and one a move keeps stopped while it holds its site is `paused`), `machine`, `agent_version`, `agent_digest` and `agent_arch` (the SHA-256 of the agent's program and the architecture it was built for: `AgentUpdate`), `host_commands` (true from an agent that runs a person's commands), `contents` (what lives on the host beside its runs: `projects`, each with its `name`, `containers` and `volumes`, and `age_seconds`, how long before the report the agent read it; `no_docker` from a Mac with none; or the `error` that kept it from reading it: `HostContents`), `data_bytes` (how much the Postgres and Redis of each Compose project hold, by project, measured every 10 minutes), `file_storage` (whether the host can hold a site's file storage: `ready`, and `room_gb`, the disk it has to give, or the `reason` it can't; absent from an agent before it), `error`, `agent_started_at`, a machine's `hardware_id`; a new host VM's `vm_check` (`state`, `failed`); a host with sandboxes also `runs` (each run being started, `starting`, and each sandbox's latest started run: `run_id`, `starting`, `runner_gone`, and `runner_end` when the host saw the runner's process end: its exit `status` and the end of its `output`, which become the lost run's reason, or `host_restarted` when the machine restarted since the runner was started, whose run was cut off and did not fail, or `out_of_memory_mb` and `guaranteed_memory_mb`, what a run stopped for memory used and was guaranteed; a starting run is never lost; a run whose runner is gone, or that the host does not list past its start's grace, ends `lost`: `RemoteRuns.RunnerLoss`) and, when there are any, `unclosed_passes` (the QA passes it ended for a runner that is gone, and what holds its desktop: `pass_id`, `state` (`still_running`, `not_checked`, `gone`), `holds_desktop`, `programs`, `detail`: `RemoteRuns.UnclosedPasses`), `desktop` on a Mac (whose turn it is there, `holder`, and who is `waiting`: `kind`, `sandbox`, `since`: `DesktopTurns`); a machine's also `host_vm` (`state`, `owner_machine_id` and `owner_host_id` for a VM another pairing made (`Foreign`), `heartbeat`, `guest_reachable`, `address`, the VM's `cpu_cores`, `memory_gb` and `disk_gb`, and on a Mac `image_disk_gb`, the least disk a VM made now has); a Mac's machine's `job_vm_fence` (where the network fence of its job VMs stands: see "GitHub jobs"), `macos_vms` and `macos_image` (see "A ticket's VM on a Mac"); `deletes_vms` and `first_vm_deleted` from a machine's agent that deletes VMs → `host_id`, `reported_at`, a host's `claude_code` (the Claude Code Symphony pins for its reported platform: `version`, `platform`, `sha256`, or null), a machine's `host_vm` (its host, `status`, `last_reported_at`, `slots_used`, `recreate`: what a recreate erases), a Mac's machine's `job_vm` (what its job VM is made with: `cpu`, `memory_mb`, `slots`) and `ticket_vm` (`cpu`, `memory_mb`), `first_vm_deleted`, `deleting` on each of `host_vms` a person deletes, and, for a Windows machine, `installer_sha256` (the program it keeps to uninstall with) | `report_host/2`, `claude_code_pin/1`, `host_vm_summary/1` |
| `GET /agent/runner/:tree/:platform` | the runner release tarball of runner tree `tree` for the platform `linux-amd64`, `linux-arm64` or `darwin-arm64`, with the agent credential: a host reports its `platform` in `capacity` (on Linux the Docker daemon's architecture), and `run.start` carries `runner`: `tree`, `platform`, `sha256` of that one tarball; the host checks it, caches it by tree and checks its cache against the digest again at each use; `run.start` also carries `claude_code`: `version`, `platform`, `sha256` of the Claude Code Symphony pins (`ClaudeCode.Release`), which the host fetches from Anthropic's native releases, checks and caches by version the same way; the host fetches the pinned version ahead of its runs (the report's answer names it, `claude_code`) and reports how it stands in `capacity.claude_code`, and a dispatch to it holds `No Claude Code` until that reads `ready` for the pinned version (`Claude Code checksum mismatch` on a mismatch); `404` when Symphony holds no such tarball, and a dispatch to a host whose platform has none holds: from a source checkout Symphony builds it itself (`scripts/build-runner.sh <platform>` into `_build/runner-dist`, one build per runner tree and platform, `RunnerBuild`), the hold reading `Building the runner` (since when) or `Runner build failed` (why in a plain sentence: uncommitted changes, Docker not running, past its 20-minute deadline, else "see the Symphony log", which has its output; tried again ten minutes later, at a restart, or once uncommitted changes are gone), and the build's end runs a dispatch cycle at once; a release builds none and holds `No runner in this build` ("Update Symphony") | `RunnerTarball.path/2`, `RunnerTarball.digest/2` |
| `GET /agent/image_pull_credential?deploy_id=`, `POST …/refused` with `deploy_id` | as for a run, below: only for a deploy the caller's host is carrying out | `deploy_pull_credential/2`, `refuse_deploy_pull_credential/3` |
| `POST /agent/readings/:id` | `projects`, `passwords` or `error` → `taken: true`: the answer to `host.read_projects` or `host.read_passwords` (`HostReading`), from the host that was asked, once | `HostReading.answer/3` |
| `GET /agent/image_pull_credential?run_id=` | → `username`, `token`: the credential a host pulls the private run image (`ghcr.io/tonypine/symphony-run`) with, only for run `run_id` placed on the caller's host with a run image, asked when the image is not on the host; `404` `not_found` for any other run, `404` `no_pull_credential` when none is set, `409` `pull_credential_refused` once ghcr refused it, `409` with the secret store's own sentence when it can't be read (`503` while it starts); `set_at` names this credential for a refusal | `image_pull_credential/2` |
| `POST /agent/image_pull_credential/refused` | `run_id`, `set_at` → `refused: true`: ghcr refused the credential set at `set_at` for run `run_id`'s pull; Symphony records it on the secret (`refused_at`, event `infrastructure.secret_refused`), hands it out no more and holds the runs that need a pull (`Image pull credential refused`) until a person replaces it; one replaced since is left as it is | `refuse_image_pull_credential/3` |
| `POST /agent/host_commands/:id/claim`, `GET …/input?offset=`, `POST …/output`, `GET …/stop`, `POST …/end` | a person's command on the caller's host, whose `host.command` gave its session id: taken once (`claim`; `409` after), its input by offset, its output in numbered pieces (`number`, `stream`, `data`; `503` with no room yet), whether to stop it, its end (`exit_status`, `cause`); `404` for another host's, or once Symphony gave it up | `HostCommand` |
| `GET /agent/sessions/:id/input`, `POST /agent/sessions/:id/output` | the caller's side of a person's session on it: the input as NDJSON held open (`{}` every 10 s), the output as short sequential posts of `frames` (`output`, `picture`, `desktop`, `exit`), never the command channel | `VmSession` |
| `POST /agent/data_copies/:id/pieces`, `GET …/pieces/:number`, `POST …/alive`, `POST …/end` | the caller's side of a copy of a site's data, whose `data.copy` gave its id: the old host puts numbered pieces (`number`, `service`, base64 `data`, and `end` with the `sha256` of all of a service's), `503` with no room; the new one takes them, `piece` null when none came in time; both say they go on and what they read or wrote (`services`: `sha256`, `bytes`, `counts`) or why not (`error`) | `DataCopy`; `409` with the reason once it failed, `404` once Symphony carries no such copy |
| `POST /agent/host_vm/enrolment` | `agent_url` (optional), `platform` (`macos` for a Mac's VM, else Linux), `making` (`create`, `replace`, `recreate`) the recreate's `step_id` and the VM's `host_id` and `name` (none for the first), a machine only → `host_id`, `allowed` (true: an agent erases nothing on an answer without it), `set_up`: what any VM of the platform is set up with first (`VmSetUp`), `user_data`: the host VM's host (made once) and the cloud-init it boots with (a Mac's: the shell script that provisions its macOS guest, `macos_enrolment_script/2`), a fresh token each time; `422` `not_a_machine`, `409` `keep_host_vm` when the VM the machine has may not be erased (below) | `enrol_host_vm/2` |
| `POST /agent/pairing` | `code`, `name`, `agent_version`, `cpu_cores`, `memory_gb`, `disk_free_gb`, no credential → `host_id`, `agent_credential` (once), `vm_settings`; `422` `expired`/`used`/`unknown`, `429` `too_many_attempts` | `Pairing.redeem/3` |
| `PUT /agent/vm_settings` | `cpu_cores`, `memory_gb`, `disk_gb`, `host_id` (the VM; none for the first), a machine only → `vm_settings` (`current`, `wanted`, `failed`, `limits`, `suggested`); `422` outside the limits or while a change is sent | `change_host_vm_settings/3` (`by` `machine_page`) |
| `GET /agent/binary/:arch` | the agent for Linux `amd64` or `arm64`, macOS `darwin-arm64` or Windows `windows-amd64`, no credential (`agent_binary.ex`) | none |
| `GET /agent/binary/:arch/sha256` | that binary's SHA-256 in lowercase hex, no credential: the Windows installer compares it with the running agent's (`AgentBinary.sha256/1`) | none |
| `GET /agent/commands` | `text/event-stream` held open: each command (`id`, `type` `run.start`/`run.stop`/`run.remove`/`answer` with its `run_id`, or a machine's `vm.restart`/`vm.recreate`/`vm.stop`/`vm.start` with its VM's `host_id` and `name`, its `step_id` and `reason`, or `vm.reconfigure` with the VM's `cpu_cores`, `memory_gb`, `disk_gb` (`named_vm.*` for any VM but the machine's first), or `agent.update` with its `host_id`, `arch` and `sha256`) as `id:` and `data:`, the unacked ones after `Last-Event-ID` first; `: ping` every 15 s (`agent_command_stream_controller.ex`) | `command_stream.ex`, `RemoteRuns.Control.connect/2` |
| `POST /agent/commands/:id/ack` | → `id`, once the agent's driver accepted the command; `404` for one not waiting | `RemoteRuns.Control.acknowledge/2` |
| `POST /agent/commands/:id/decline` | `reason`, `permanent`?, `agent_started_at`?, `step`? → `id`: no runner on the host will take the command; a `run.start` names the setup step that failed (`step`), recorded as a failed `run.setup_step` and read in the run's loss; a `run.start` declined with `permanent: true` (no try can succeed until a person acts) makes the host refuse runs until its agent restarts or Symphony runs another build (keyed on the declining agent's `agent_started_at`: `Infrastructure.refuse_run_starts/4`, `run_start_refusal/1`); the declined run's ticket is held, not retried; `404` for one not waiting, `422` without a reason | `RemoteRuns.Control.decline/5` |

**Agent tools** (`lib/symphony_elixir/agent_tools/infrastructure.ex`), offered to coding runs by Symphony's MCP
server and the codex harness (`SymphonyElixir.Codex.DynamicTool`), never to the reviewer, the Conductor or QA.
Each acts on the repository of the run's ticket, read from Symphony's record
(`SymphonyElixir.AgentTools.TicketRepo`): no tool takes a repository, so a run cannot read or save another
repository's environment. An environment's `repository_id` is the repository's key in Symphony.

| Tool | Does | Context |
| --- | --- | --- |
| `infrastructure_list_hosts` | the hosts the repository's environments run on (without the other repositories on them) | `hosts_for_repository/1` |
| `infrastructure_get_environment` | one environment by `name`, with its current revision and host | `get_environment/2` |
| `infrastructure_save_environment` | creates an environment or saves a new revision (`saved_by` `agent:<ticket>`), through the control API's draft and its checks | `EnvironmentDraft.save/2` |
| `infrastructure_status` | each environment's status, current and applied revision, host and its last report | `environments/1` |

**Fixtures.** The design's scenario (section 3.2: the Magalu, Locaweb and Cloudflare accounts, the Owned
Windows VM enrolled, storefront's production and staging) is the read API's answer in
`macos/Tests/Fixtures/director-app/_base/api/v1/infrastructure/` (so every Director fixture answers it) and in
`macos/Tests/Fixtures/gallery/api/v1/infrastructure/`. `test/symphony_elixir_web/infrastructure_api_test.exs`
builds the scenario through the control API and fails when the fixtures stop having the read API's fields and
types. The Repos page's fixtures (`repos-infrastructure`, `-provisioning`, `-failed` under
`macos/Tests/Fixtures/director-app/`) copy those reads and add an apply's steps, a failure's cause and the services'
health a host's last report carries. The live QA seed (`priv/qa_seed/symphony/seed.json`) holds, under
`infrastructure`, rows written as the providers are (`Infrastructure.seed/1`, `Seed.write/2`): a checked Magalu
account with a host, a Cloudflare account with a zone and two environments, one live and one never deployed, with no
secret and no provider call. The states of an environment's page are `macos/Tests/Fixtures/repo-infrastructure/`, which
`test/symphony_elixir_web/environment_fixtures_test.exs` holds to what the API answers.

## Entities

**Code knows the schema and the drivers. Everything else is a row.**

| Entity | Table (Mnesia name) | Module | Id prefix | One sentence |
| --- | --- | --- | --- | --- |
| Provider | `providers` (`:symphony_infrastructure_providers`) | `provider.ex` | `prv_` | one company's offering of hosts: name, `driver`, `role`, `api_url` (read by the `cloudstack` driver), credential fields, regions, sizes with dated prices. Owned is a row with driver `none` |
| Provider account | `provider_accounts` | `provider_account.ex` | `pac_` | our credentials at one provider (as `credential_secret_id`), and the last credential check: `credential_check` (`ok` or `refused`), `credential_check_reason` ("The API key was refused (401).") and `credential_checked_at` |
| Domain provider | `domain_providers` | `domain_provider.ex` | `dpv_` | one company that owns DNS, tunnels and cache purges (Cloudflare) |
| Domain provider account | `domain_provider_accounts` | `domain_provider_account.ex` | `dpa_` | our credentials there, the last credential check, and the zones it sees (set by a check that passes) |
| Host | `hosts` | `host.ex` | `hst_` | a machine the agent runs on: who created it, region, size, ingress mode, the provider's resource ids, the agent's credential (its id and SHA-256 only) and last report. `kind` `machine` is a computer whose agent owns VMs: a Windows PC takes no run itself, a Mac takes macOS runs, each ticket in a VM of its own; the host VM is a `host` row with that machine's `machine_id`, and its `recovery` (`step`, `at`, `by`, `reason`) while Symphony restarts or recreates it; `start_refusal` (`reason`, `runner_tree`, `agent_started_at`, `run_id`, `at`) once its agent declined a run's start permanently |
| Environment | `environments` | `environment.ex` | `env_` | where one repository runs: its host, its current and applied revision, its status, its running or failed deploy's `steps` and `cause`, the data project it was adopted with (`adopted_data`), and its `removal` while or after a person removes it |
| Environment revision | `environment_revisions` | `environment_revision.ex` | `enr_` | immutable: the memory limit of each service that is on, the address of each web app with its domain account, the rollout rule. `released_fields` is what a revision from before that held (`environment_records_migration.ex`) |
| Deploy | `deploys` | `deploy.ex` | `dep_` | one version of an environment's app on a host: its commit, who started it, its frozen plan (images by digest, projects, address), its `state` (`running`, `live`, `failed`, `replaced`), its steps, and why it failed with what the failed part printed. `kind` `adopted` is an app a person put up by hand |
| Move | `moves` | `move.ex` | `mov_` | a site going to another host with its data: its stage, what was copied, when the site was stopped for it and what the old host still holds |
| Published image | `published_images` | `published_image.ex` | `pim_` | whether the registry holds an image for a commit, and when that was read: once found it is never asked for again (`published_images.ex`) |
| Repository version | `repository_versions` | `repository_version.ex` | `rpv_` | what a commit of the base branch says of itself: its services with their images, its migrations; read from the clone once (`repository_versions.ex`) |
| Workflow run | `workflow_runs` | `workflow_run.ex` | `wfr_` | a GitHub workflow's run on such a commit: its state, the checks that failed, when it began and ended, and why GitHub did not run it again. Written from GitHub's `workflow_run` deliveries, and read from GitHub once for a commit nothing was heard of (`version_builds.ex`); `version_status.ex` decides from it and the images what a version came to |
| Service usage | `service_usage` | `service_usage.ex` | `sus_` | what the services of one environment used in one quarter of an hour, the highest kept; a day of them, 97 rows at most |
| VM usage | `usage_hours` | `usage_hour.ex` | `ush/<host>/<vm>/<hour>` | an hour of what a host, or a VM its Mac made, used, a line a minute, compressed; 30 days |
| VM usage warning | `usage_warnings` | `usage_warning.ex` | `usw_` | what of a VM's use a person should know, from `since` to `until`; 30 days once it ended |
| Host manifest | `host_manifests` | `host_manifest.ex` | `hmf_` | what one host must run, rendered from the deploys on it: its Compose projects, deploys, adopted projects and networks, and their digest. A new row only when the digest changes |
| Host report | `host_reports` | `host_report.ex` | `hrp_` | append-only: what the agent said when it said something new (another manifest, status, services or error); every report, new or not, is the host's heartbeat (`last_reported_at`, `last_report`, with the run slots its agent reported as `capacity`: `host_kind`, `slots_total`, `slots_used`, `sandboxes` (every sandbox folder on the host, by name: `<repository>-<issue id>` for a ticket's, `run-<run id>` for a pull request's own; the sandboxes of a ticket that ended are removed, an open ticket's never, `RemoteRuns.SandboxRemoval`), `places_by_runs` (true from an agent that counts a place as held by a run that is going, one it is starting or whose runner is not gone, and never by a sandbox folder: its `slots_used` is the tickets with such a run, and it declines a start as full only for the other tickets' going runs; without it Symphony counts each listed sandbox as a place held, as that agent does), `memory_available_mb`, `platform` (`linux-amd64`, `linux-arm64`, `darwin-arm64`), `run_images` (the run images it holds) and `claude_code` (how it stands with the pinned Claude Code: `version`, `state` (`fetching`, `ready`, `retrying`, `mismatch`), `error` and `next_attempt_at`), and the runs it reported as `runs`, which Symphony's startup checks again) |
| Secret | `secrets` | `secret.ex` | `sec_` | the store's index (kind, owner or name, and `refused_at` once the service it is for refused it, cleared by the next put); values live only in the encrypted store |

Every table's Mnesia name is `:symphony_infrastructure_<table>`, listed in `@infrastructure_tables` in
`lib/symphony_elixir/run_store.ex`. A row is `{table, id, record}`; a record is a map holding its entity's
fields (`SymphonyElixir.Infrastructure.Entity`) with `id`, `created_at` and `updated_at` always among them.
A map inside a field (sizes, services, the domain) keeps string keys: it is data.

Other pieces:

- `entity.ex`: the behaviour each entity implements (`table/0`, `prefix/0`, `fields/0`, `append_only?/0`)
  and `new/3`, which builds a record.
- `store.ex`: reads and writes of the tables; `write/1` keeps a write and its ledger events in one
  transaction.
- `seed.ex` and `priv/infrastructure/seed.json`: the rows the tables start with; `write/2` takes other rows of the
  same shape (the QA seed's accounts and hosts).
- `secrets/`: the secret store (`store.ex`) and the sources of its key (`key_source.ex`, `keychain.ex`,
  `key_file.ex`, `memory_key.ex`).
- `drivers/`: the driver behaviour (`driver.ex`) and the five drivers (see "Drivers" below).
- `compose.ex`: renders the Compose projects: an environment's data (postgres, redis and file-storage, each reading its
  secrets from files), a deploy of its app, and a host's connector to Cloudflare.
- `deploy_plan.ex`, `deploys.ex`, `deploy_runner.ex`, `registry.ex`, `host_projects.ex`, `host_tunnel.ex` (the
  tunnel's rules and the DNS records), `address_keeper.ex` (both kept once a deploy ended): a deploy; `adoption.ex`,
  `host_reading.ex`: taking over a site put up by hand (see "A deploy" below).
- `environment_services.ex` (the manifest's services, as a page shows them), `environment_draft.ex` (what is wrong with an
  environment, for its page, its save and the agent tool), `host_memory.ex` (who was promised what of a host, for the host's
  card, the save, the deploy's plan and the tickets' placement), `deploy_addresses.ex` (a deploy's several addresses).
- `repository_history.ex` (what git says of the commits), `versions.ex` (what an environment can be taken to),
  `database_migrations.ex` (what a database has, and how it is undone), `environment_removal.ex`: see below.
- `agent_url.ex`: the address cloud-init gives the agent; `agent_binary.ex`: where the agent's binary is.
- `host_vm.ex`: a machine's host VMs (see "A machine and its host VM" below); `host_vm_reports.ex`: what a
  machine's agent says of each; `vm_set_up.ex` and `vm_check.ex`: what a new one is set up with, and the checks it passes before it takes work; `vm_records_migration.ex`: the sizes a machine kept for its one VM, given to the VM; `host_vm_settings.ex`: the
  host VM's cores, memory and disk, and the limits that keep the machine usable; `pairing.ex`: the codes a
  machine joins with.
- `operator_key.ex`: the one SSH key a person reaches Mac host VMs with; `operator_session.ex`: a person's
  session on a host, what it is refused for and its two ledger events; `host_command.ex`: the command of one on a
  Linux host, between the person's CLI and the host's agent (`host_command/carriers.ex`: its processes).

## An environment

An environment is made from the repository's manifest at the newest commit of its base branch, as Symphony's clone has it.
The manifest says which services there are, each one's `stack` and what it `needs`; the environment says the rest: its name
(free text of lowercase letters, numbers and hyphens, its own in the repository; nothing depends on what it is), its host,
the memory limit of each service and the address of each web app that is on. Only a web app may be off, only when there is
another, and not the last one. A part of the manifest that another service `needs` can't be off either.

`EnvironmentDraft.check/1` is the one place that says what is wrong: the page asks it while a person types, the save and the
agent's tool go through it. The form's setup and the save ask the origin for the base branch's newest commit first, as a deploy's
plan does, so a service a merge just added to the manifest is there; the check asks nothing, and reads what the clone has. An address is refused when another environment has it, or a DNS record Symphony did not make.

**Memory.** `HostMemory.promises/1` lists who was promised what of a host: each environment the sum of its limits (or
what its live version was started with, while that is more), from the moment it is saved. The connector takes 256 MB and each ticket 4 GB. The
host's card, the save, the deploy's plan and the tickets' placement read that one list, so what a card says is what is
enforced. The limits are the containers' (`mem_limit`): 1 GB for postgres, 384 MB for redis and 512 MB for an app, 256 MB for file-storage, unless the environment
says otherwise. A changed limit of postgres or redis starts its container again with the next deploy.

**File storage.** `file-storage` is an S3 server (VersityGW) whose files are on a volume with a size limit
(`storage_limit_mb`): 5 GB unless the environment says another of the steps. The host reserves all of it, so the plan of a
deploy or a move refuses a host with less disk than the limit grows by, one that can't hold it, and one whose agent does
not say (`DeployPlan.file_storage_problem/2`). A limit never goes below the live version's. The compose file names the
volume as external and the manifest describes it in `volumes`; a project with none has no such key, so no other host's
manifest changes. The app gets its address, region and bucket in plain variables and its two keys as files
(`Compose.given_variables/1`). Why this server, and what it can't do: `docs/design/infrastructure.md`, 3.3.

**What it used.** The agent reads its containers every few seconds and reports quarters of an hour with the last and the
highest value of each. `ServiceUsage` keeps a day of them. What is used now is the last report's, and nothing once the
host is silent.

**Variables.** `EnvironmentVariables` answers what the services that are on are given: what a person sets, and what comes by
itself (the repository's plain `env`, the addresses of other services and of web apps, the database's and the cache's URLs, where the file storage is and its keys).
A service's `secrets` in the manifest are set by a person, one value for each environment, before a deploy: a deploy is refused
while one is missing. `set_environment_variable/3` keeps the value in the secret store as `<repo>/<environment>/variables/<NAME>`;
no answer, event, log line or plan carries it, and only its name and when it was set are read back. The host gets it as the
file `<NAME>_FILE` names. A service's containers carry `symphony.variables_set_at`, when the newest of its values was set, so
one set while a version is live starts again only the services that read it: the host's manifest is another, its agent reads the
secrets again, and Compose makes anew only the containers whose label changed. The page says a service restarts until its host
has that manifest and says it is healthy. No value is changed while a deploy, an undo of migrations, a move
or a removal of the environment runs. A secret that only the live version still reads can be set until another is live; a deploy
of an older version that needs one nobody can set any more is refused.

## A deploy

`Deploys.start/2` deploys one commit of an environment's repository. `DeployPlan.build/2` finds everything first
and refuses, with sentences and before anything changes, what it can know to fail: no `deploy` block in the
repository's manifest (`SymphonyElixir.RepoManifest.Deploy`) at that commit, a service that is on and not declared
or whose need is off, a secret nobody has set or that is shorter than its `min_length`, a variable that is the address of a web app that is off, an image the registry does not hold for the commit or for the host's platform, a missing or
refused credential, a DNS record someone else made, a host that is silent or whose agent is too old. The plan is
frozen in the deploy's row. `DeployRunner` then moves it on, a stage at a time, each of which can be done again, so
a restart of Symphony goes on from the row:

1. `tunnel`: the host has one Cloudflare tunnel, named by the host's id (`symphony-host-<id>`); one found by that
   name that Symphony has no record of making is refused. Its token is kept, and its connector (`symphony_edge`) runs on the host from then on.
   A release with another cloudflared starts it beside the one that runs, which goes once the new one is connected.
2. `host`: the agent pulls the images by digest with a credential handed to it for that deploy only, waits for the
   data to be healthy, runs the migration once in a container of its own (a rollback runs none), and starts the new version
   beside the old one, healthy. A host silent for 30 minutes fails it.
3. `address`: nothing is touched before the host's connector is connected to Cloudflare, by a reading the host
   made since this step began (and, for the address to count as answered, since the switch): a repeated reading or a
   silent host's counts for nothing. What the DNS record was is
   kept on the deploy, then the tunnel sends the address to the new version and the DNS record points at the tunnel. The deploy
   is live once the address, asked through public DNS, answered it three times in a row: a path only this deploy
   has, then the service's health path (`/health` unless the environment's `rollout` names another). After 10
   minutes without it the deploy has failed, and the address goes back to the old version (`undo`), its DNS record as
   it was before, or before an earlier failed deploy it took the address over from, and then the new one is taken down. Until Cloudflare takes that, the new one stays up and no other deploy waits for it.

4. `stop`: the new version is live, and its host removes the old one. The deploy has ended when the host says so; one that
   has not after two minutes is said, and the version is live all the same.
5. `undo_migrations`: only after a rollback a person asked that of (below).

A version with several web apps has an address for each: they are switched one after the other, the deploy is live once
every one answered, and a failure puts back all of them.

**Versions.** The versions an environment can be taken to are the newest 20 commits of the base branch and those that ran
there. A commit's images are the ones its own manifest names. The registry is asked for them once, by a process of its own:
what it holds is kept for good, what it lacks is asked for again when that commit's CI ends, and otherwise at a look, at
most once a minute in the commit's first day and once a day later. A look at a page never waits for it. What kept it
from answering is said, and never reads as "no images".

**Going back.** A deploy of a version before the live one is a rollback. Only a version that ran there can be gone back to,
and its images are the very ones it ran with, by digest, from its deploy's row. Nothing of the database changes unless the person also asks to undo
the migrations, which is offered when each one that came after that version has an undo script (`deploy.migrate.undo`
in the manifest): once the older version is live and the newer one is gone, the newest version's image, which holds the
scripts, runs the undo command with the names of the migrations, newest first. If that fails the older version stays live, and the environment says what was not undone.
Which migrations a database has is what its deploys did to it (`DatabaseMigrations.applied/2`), so one a failed deploy ran counts.

Cloudflare can do a write it never answered (a timeout, a closed connection, any error of its own, an answer that
can't be read), and do it after a later one it did answer. Such a write is `unanswered`, never refused
(`host_tunnel.ex`): the switch is read back and tried again for two minutes before the deploy fails, and the host keeps
when it last happened (`unanswered_write_at`, put there before each write, so that Symphony's own end in the middle
counts too). For two minutes after it no version on the host is taken down: a failed one stays in `undo`, where the
tunnel's rules and the DNS record are read and put right again and again, a deploy waits with the old version up before
it is live, and so does a changed address's old version. The address step's title says until when, and so does the
refusal of another deploy on the host, which names the one that runs.

Symphony's are the rules of its deploys' hostnames, and nothing else of the tunnel: any other rule, the last one for
every name and the tunnel's settings stay as they are found. Symphony's come first, so that no rule for `*` takes an
address. Rules are compared by hostname, path and service, as a request would meet them.

After a deploy, `address_keeper.ex` keeps each address on the host that no deploy is moving: at each report of the
host, at Symphony's start, and by `DeployRunner`'s timer when the host has said nothing for 45 seconds. It reads the
tunnel's rules (one request for a host) and each address's DNS record (one each), puts back what is not as the last
deploy left it, and asks the address from outside. What it put back is the environment's `cause` for a day, or until
the next deploy is live, and an `infrastructure.deploy_trouble` event; so is, after a minute of it, an address that
answers errors or that Cloudflare does not let it check. An address that someone else changed again within the hour is put back a minute
later, then each time twice as long after, up to 15 minutes, and from the third time on the environment says that
something else keeps changing it. With no rule or no record it reaches nobody, and never waits more than that minute, though it is said no more often. One found on a version or a record target Symphony itself had set, as a late write
leaves it, is put back at once and does not count. What the person who put a site up has at Cloudflare stays as it is until a deploy
first comes to the switch.

A site put up by hand is reached by its service's name on the network `symphony_edge`. The agent says whether the
container has that name there (`adopted[].aliases`). One without it is left as it is, since connecting it again cuts it
off: the environment says so, the connector is not started beside it, and no address is sent to it.

So a failure at any step leaves the live version serving. The old version is removed once the new one is live, and
a changed address's old record once the new address answers. What is refused after a deploy ended (the address back,
an old record or an app put up by hand removed) is its `trouble`: shown as the environment's `cause`, an
`infrastructure.deploy_trouble` event, and tried again until it is done: after 5 seconds, then each time after twice
as long, up to 5 minutes. When what was said is no more, an `infrastructure.deploy_trouble_over` event has the page read
again; it reads "Address put back" for a failed deploy's, and "Deploy put right" only when nothing else is wrong.
While a deploy gives the address back, the live version's is asked from outside every 30 seconds, and
`address_unanswered` is that answer. A question from outside takes 10 seconds at most, public DNS included
(`reachability.ex`): one process does the deploys of every host.

A live version that breaks is what a fix is deployed for, so the agent's report says how every service is (`services`)
whatever came of its pass, the connector's health first of all.

The manifest gives each deploy's `state` to the host's agent: only a `running` one is the agent's to start, and to
take down when that fails. Any other may be what the address reaches, so it is kept up whatever the agent's own files
say. Under a Symphony from before deploys, whose manifest has no `deploys`, the agent takes no project away and
declines the older agent that Symphony serves, which would; and any update while its manifest does not come. The migration must work for both versions: the old one
serves while it runs. One deploy runs on a host at a time.

The site is kept from the tickets' sandboxes: its containers are on networks no sandbox joins, no port is published
on the host, its memory limits are kept from the slots (`reserved_memory_mb`), and no cleanup of runs removes its
containers, images or volumes. A recreate of its VM is refused unless a person confirms what it erases.

**Moving a site to another host with its data** (`environment_move.ex`). `EnvironmentMove.plan/2` says what would
happen, about how long the site is down for it and what is in the way, and changes nothing; `start/3` does it as it was
read. The version that is live is started on the new host as a deploy with a `move_id`, which its agent holds (`hold` in
the manifest) once its images and its data services are there. Then the old host holds the site, in two steps of
`stop_writes`: it starts the site's maintenance page (`Compose.maintenance/3`, a project of the manifest like any other)
beside the site, and once it reads the page healthy the site stops (`saving_off_at`): every service of the live version
is `idle`, so its agent stops them, and its data, which runs on for the copy, is then said to take no write
(`site_data`). Visitors of the old host get the page from then until the address is on the new host. The data goes through Symphony's memory (`data_copy.ex`, `data.copy`; in no file, log or record): a `pg_dump` restored into
another database that takes the site's name only once all of it came, and Redis's own dump loaded with its container
stopped. Both sides say the SHA-256 they read or wrote, the rows of each table and the keys that do not expire, which
is kept on the move as the copy ends; any difference fails the move. Then the new host keeps the copy from being
written (`enforced` in `site_data`, below) and, once it says so, the version starts, the address goes to it (as for any deploy) and, once it answers,
one write makes it the live version, the new data writable and the old data stopped.

What each host's data may do is made from the move's row, so only one side ever takes writes, whenever Symphony or an
agent restarts. Until that one write every failure, or a person's stop (`undo/2`), gives the old site its writes back,
its address first when it was switched; after it there is no way back by itself. The old containers stay stopped with their
volumes (`old_copy: kept`) until a person has them removed (`remove_old_copy/2`, confirmed by the site's name), and the
site can't move back there before. A copy is never put over data that is not a copy's own. A Symphony from before moves
says nothing of `site_data`: go back to one only with no move running, as the old site would stay without its writes.

**The hold, and why it is enforced.** While the site is held nothing of it runs on the old host that could write:
its app and worker containers are stopped, whatever its database account may do, so a connection that asks for writes,
a Redis that restarts or a process that writes as it starts has nothing to write with. The maintenance page is nginx
(`nginx:1.30.9-alpine`, pinned in `compose.ex` and in `images/base/images.txt`) with one configuration file: it
answers every request with 503, a plain page (`Down for maintenance`) and `Retry-After: 120`. It joins only the edge
network, under the name and port the tunnel's rule reaches the public service by, so neither the tunnel nor Cloudflare
is written to; it joins no data network and reads no secret. Docker answers that name with the page's address and the
site's while both run: cloudflared dials each address in turn, so one that does not listen yet (the page as it starts,
the site as it comes back) is passed over. The site stops only once the page answers, and a page that does not answer
within five minutes ends the move with the site untouched. A host fails a stage for lateness only on what it said since Symphony started, so a
downtime of Symphony's longer than those five minutes fails nothing on a report from before it. The data is copied only once the old
host says it takes no write and has read every service of the site stopped since saving went off. The page's image is pulled ahead: the old host's manifest names it (`pull_ahead`) from `start_beside` on, and its
agent pulls it when absent, so the page starts with no pull when the site is to stop. A page that does not answer
ends the move with the host's own words of its project (a pull refused, say), from its report's `error`, where each
project the agent could not keep is a line: one project that fails keeps none of the others from being applied, and
holds only the deploy whose data it is. While the page is up, the check of the address from outside
(`AddressKeeper`) leaves the site's 503 unsaid: the site is held on purpose. The page is watched meanwhile: one its
host reads unhealthy, stopped or gone is started again (a label that counts the times makes the host create it anew),
at most once a minute, and the move's event says so. The page's project is `<project>-maintenance`, so an
environment whose own project would end so (one called `maintenance`, or `<anything>-maintenance`) is refused at save.

**The copy takes no write before the site is there for good.** The version has to run on the new host from `check` to
`check_public`: its health and its address are what is checked. Until then a write would be lost if the move failed. So
before it starts, the agent puts another Postgres account in the place of the site's, under its name and password, that
reads everything and has no right to write; the site's own, the server's first superuser, which Postgres lets no one
demote, is `symphony_owner` meanwhile. `BEGIN READ WRITE`, a changed setting or a migration is refused by the server.
`writable` gives the account back first; each change is one transaction, so an agent that stops between two goes on from
the roles it finds. The account that only read stays as `symphony_reader` until the connections opened with it have come
to rest and are ended, so a visitor whose page is being read then still gets it. Temporary tables still work. Redis refuses every write by its own setting; what is left is an app
that changes Redis's configuration itself, and a Redis that restarts in those minutes, until the agent's next pass.

What a failed move copied is stopped on the new host (`new_copy: stopping`): once the failed version is gone from it,
its manifest asks for the data `stopped` until the host says so, then `new_copy` is `stopped` and its volumes are kept.
The undo does not wait for it, as that host may be why the move failed, and a move to it again takes the data over.

When a held move fails or is stopped, the old site comes back as it was: its data takes writes first, then the agent
starts every service of the live version again, and the page goes only once the old host reads those services
running: visitors get the page, never an error. A site that does not run again within five minutes keeps its page,
and the move says so once (`not_back`: "The site did not come back on <host> within 5 minutes: <service> is
<health>, …"); from then a person may deploy it again, and the page goes once the site runs, or once a version
deployed meanwhile is live in its place. The data's
read-only setting (postgres by its role's setting and new connections, Redis by asking for more replicas than it can
have) stays under the hold as a second layer: it costs nothing, the new host's data needs it until `allow_writes`
anyway, and it holds a move a release before the hold had begun, whose site still ran.

What the hold does not cover is the new host between `check` and `allow_writes`: its data is read-only by that same
setting, which the site's `app` role, the Postgres image's superuser, can leave (`SET default_transaction_read_only =
off`), and a version that writes to its database as it starts (migrations its own process runs, rather than its
`migration` service) fails there, and so fails every move, the old site coming back. Visitors reach the new host only
once the address is switched, so what it takes in that time is lost only when the move fails after the switch.

**Taking over a site put up by hand** (`adoption.ex`). `Adoption.read/2` is the dry run: it reads the host (its
agent answers `host.read_projects` with facts, never a file's content) and Cloudflare, and says what it would adopt,
what it would change and what is in the way: an app whose project holds data, data a deploy could not connect to
(its health check, its network, what its password file opens as the user and the database `app`), a tunnel with
more than the address's one plain rule and the catch-all. `Adoption.adopt/3` does it only as it was read: it claims
the environment and the host in one write, as a deploy of kind `adopted` that runs, and `DeployRunner` carries it out.
Cut short it goes on from its row, and it waits up to 10 minutes for a host that is away; refused it has failed with nothing that serves changed, and can be asked for again.
A host that has a tunnel of its own keeps it, and the first deploy moves the address to it. The data project keeps
its containers, volumes and passwords, its memory limits are kept from the slots too, and no data service can be
added to it; the passwords are read from the files its containers mount, straight into the
secret store. The app keeps serving as a live deploy of kind `adopted`, and goes once the first deploy is live, only
while Symphony's own connector on the host is healthy: the app may hold the connector a person made.

## Removing an environment

A person removes an environment by typing its name (`EnvironmentRemoval`). `DeployRunner` does it a step at a time, each said on the page:

1. **Take the address down**: the tunnel's rules and the DNS records of its addresses, only those that are as Symphony set them.
2. **Remove it from a host**, for each host any of its deploys ran on: the host's manifest names its Compose projects under
   `removals`, and the agent takes their containers, networks, volumes and files away and reports it. Under `projects` are those
   Symphony started: one a person started under the same name (its containers are from another folder, or it has no folder under
   the agent's root) fails the step with its name, and keeps its volumes. Under `taken_over` are those a person started that
   Symphony took over, which go whoever started them. Another environment's taken-over project is never named, and a new
   environment can't take a name whose project is on its host already. A project that the manifest also runs is refused.
   Each try has its `attempt`, which the agent's report repeats: what it said of an earlier try is no answer.
3. **Forget it**: its secrets, then its deploys, revisions and usage, and the environment last.

A step that fails keeps the environment, with why, and the same request goes on from that step; each one can be done twice. While it goes on,
nothing of it is deployed, saved or put back. Its events stay.

## A machine and its host VM

A Windows PC joins as a **machine** from an onboarding page. With Tailscale it must be on the tailnet first: the person
installs Tailscale on it and signs in to the same tailnet as Symphony's Mac, since `/join` and `/agent`
are published to the tailnet only and nothing installs Tailscale on the PC. On the same network as a Symphony
that serves hosts at its own HTTPS listener (`hosts_listener.ex`), the PC opens `/join` there: the browser warns
(the certificate is Symphony's own authority's), the page shows that authority's SHA-256 and offers it
(`GET /join/ca.pem`), and the installer carries it before the address (the PEM, its size as 4 big-endian bytes,
`SYMPHONY-CA`): the installer's calls and its PowerShell trust it for themselves only (nothing goes into the
machine's certificate stores), and the install writes it to `C:\ProgramData\Symphony\agent\ca.pem`, which the
agent trusts from its first pairing on. An installer served for any other address carries none, and an install
removes a `ca.pem` an earlier one left. A person then opens Symphony's `/join` on it
(`SymphonyElixirWeb.OnboardingController`, tailnet only: Symphony publishes `/join` with Tailscale Serve at start) and downloads the unsigned installer (`GET /join/windows/installer.exe`): the
built `symphony-agent-installer` with Symphony's address appended after it (the exe, the address, its size as
4 big-endian bytes, `SYMPHONY-ADDRESS`), no secret. The installer is a native Win32 window
(`host_agent/internal/installui`, its window in `installui/gui`; a GUI-subsystem program, so no console ever
shows): it shows the address it joins, takes the pairing code (checked for its form before anything runs)
and, at Install, asks once for administrator rights (UAC) and runs the install hidden as administrator. The
install enables Hyper-V, installs `qemu-img`, downloads the agent, writes the address into
`C:\ProgramData\Symphony\agent` (SYSTEM and administrators only), installs the `symphony-agent` service
(automatic start, restarted on failure) and its tray icon at every login, copies the installer into
`C:\Program Files\Symphony\symphony-agent-setup.exe` behind a Start menu shortcut ("Symphony agent") and
adds an Add/Remove Programs entry (`HKLM\...\Uninstall\SymphonyAgent`); its progress and its error come
back to the window as event lines in a file the window reads. The window then sends the code through the
agent's setup page (`http://127.0.0.1:47100/setup/pair`, bound to localhost, a POST only with that Host and
Origin; asked for JSON it answers 204 or the refusal's `code` and message, which the window says in plain
words) and shows the agent's own progress from its status page (`/status.json`: paired, the VM's settings,
`vm_stage` while it makes the VM with the image's bytes as they download, `vm_error`, the VM's state, and
`host_vm_reported`: whether the host VM's agent has reported since the agent made the VM, or since the agent
started for a VM made before): agent installed, machine enrolled, VM size chosen ("Choose VM size in
Symphony" only once Symphony says none is chosen; "Asking Symphony" while a just-started agent has not heard
its settings), host VM image, VM created, VM booting, host agent reporting. It says "This PC is
joined" only once `host_vm_reported` is true, the VM runs and Symphony says nothing wrong of the host; it may
be closed earlier (not while the install or the code's trade runs), and the agent goes on. A window opened
while the service exists but does not answer (just after a restart) waits for it, keeping the agent's last
answer, and never offers the install again. The window asks Symphony which agent build it serves
(`GET /agent/binary/windows-amd64/sha256`) and compares it with the running agent's own (`agent_digest` on its
status page, the SHA-256 of its program file): an agent of another build, or one too old to name its build, is
shown "Agent out of date" and nothing more of it is read, and Update runs the same install (one UAC prompt),
"Updating" on the agent's step; no code is needed for it. Symphony's build is asked again at every read and
after each install (Symphony hashes a file once, until its size, time or inode change), and the install
script puts the downloaded agent in place only when its SHA-256 is Symphony's, else it fails on the step
and leaves the agent as it was. The server row shows Symphony's address without the channel's `/agent` path,
and the code row is shown only while a code is wanted. The uninstall (Add/Remove Programs) stops and deletes the
service, the tray icon and any window opened from the Start menu, and removes the agent's files, its
shortcut and its entry; the host VM, its disks and network stay unless the person ticks "Also remove the
host VM", and the window then says what that erases (`recreate` of the report's answer, below), on a
button that says Erase, unless the agent said there is no VM or Symphony that it holds nothing; until one does, it
says it can't tell. The elevated step asks Hyper-V itself when the person was shown no VM, and removes nothing when
there is one. The installed copy of the installer, which the entry runs, follows the one Symphony serves: the agent fetches
it from `/join/windows/installer.exe` when the report's answer names another program (`installer_sha256`), checks it as
its own update is checked, and tries again after a failure (`agent/setupprogram.go`). It is built (`scripts/build-agent-installer.sh`) and tested for its logic, never run here.

On the installer's window (or the setup page) the person types the **pairing code** Settings › Infrastructure shows (Add a machine…,
`POST /api/v1/control/infrastructure/pairing_codes`): `Pairing` keeps only its hash, in memory, 10 minutes,
one use; five wrong codes from one address refuse it for 10 minutes. The agent posts it to
`POST /agent/pairing` with the machine's cores, memory and free disk, and gets its credential (kept in a 0600
file) and the **host VM's settings** (`HostVmSettings`): the limits leave 2 cores, 4 GB and 20 GB to the
machine, and the VM's disk only grows. The setup page offers suggested settings; the VM is made once they are
chosen there or in the Mac app. A change later, from the page (`PUT /agent/vm_settings`, `by` `machine_page`) or from the Mac app's
VM settings… (`PUT /api/v1/control/infrastructure/hosts/:id/vm_settings`, `by` `mac_app`), goes through
`Infrastructure.change_host_vm_settings/3` (a `person.action` `change_host_vm_settings`): it waits on the
machine's row until the host VM holds no run, then goes as `vm.reconfigure`; the machine stops the VM, sets
its cores, memory and disk, starts it, and its next report clears the change or records it failed. The VM
drains until then, sent or not. A change whose outcome was lost (a restart of either side) settles from the
VM's cores, memory and disk the machine reports (`host_vm`); the command is sent again whenever the machine's
stream connects (an agent leaves a VM that has the settings running); a decline, or 15 minutes with no word
after the send, records it failed ("The machine never said how it went."), so recovery and later changes go on.

The machine's agent enrols with `kind: machine` and owns the **host VM**: Ubuntu's pinned cloud image with the
cloud-init of `POST /agent/host_vm/enrolment`, on its own internal switch with a fixed /24 (`192.168.231.0/24`,
the machine `.1`, the guest `.10` static) and NAT, never the Default Switch, started with Windows. The VM's
folder (`C:\ProgramData\Symphony\agent\vm` by default) is locked down to SYSTEM and administrators, the
switch, the NAT and the auto start are asserted again at every agent start. The VM's Hyper-V notes name the
enrolment it was made for (`symphony-machine=<the machine's host id> symphony-host=<the host VM's host id>`);
written last, so a VM that names its owner is whole; a VM of that name with any other notes or none, whatever its state, and a disk with no VM, are kept: what lives on
them is not known. The agent writes a note beside the VM's disk before it makes one (`hostvm.Making`,
`symphony-host.making`) and removes it once the VM is whole: it replaces only a VM or a disk that has that note, once
the settings are chosen and Symphony says nothing lives on it. A VM that isn't this pairing's is reported as `Foreign`,
with whose it is and none of its figures. When Symphony knows its host, that host's old machine is silent and both
are the same hardware (`hardware_id`), or a person says so (`attach_vm`), the host
becomes this machine's, with all that is on it (`infrastructure.host_vm_attached`), and the agent writes this pairing
into the VM's notes; else Recreate… on the machine's row erases it, confirmed as any other. A `vm.recreate` that arrived before the VM
was made leaves the new VM as it is. A machine whose identity names no host prepares no VM. The cloud-init seed carries the
host's enrolment token and tailnet key: its files are removed once the seed disk is built, and the seed disk
is detached and deleted once the host has reported after the VM was made. Each Hyper-V step is one
PowerShell script block that stops at its first failure, run with no window on the person's screen
(`CREATE_NO_WINDOW`, `-WindowStyle Hidden`), as is the install itself. Inside the VM the host agent enrols the
VM's own host row (`machine_id` set) and takes runs like any Linux host. The machine reports the VM's state
(Hyper-V's state, its heartbeat, whether the guest answers) and its own CPU and memory use, which Windows
answers (`GetSystemTimes`, `GlobalMemoryStatusEx`); the machine takes no run (no `capacity`).

**A new VM is set up once, and proves itself.** The enrolment's answer is in two parts. `set_up`
(`VmSetUp`) holds no token, key or id of a host: it downloads the host agent, whose `symphony-agent set-up` gives the VM
what every one of its platform has. On a Mac (`macuser.Driver.SetUpVM`): the Xcode `.xcode-version` names, at
`/Applications/Xcode_<version>.app`, from the `.xip` a person put in `~/Library/Application Support/Symphony/images`
(Apple gives it only to who signs in), which the guest reads while it is set up and not after; mise, shellcheck, minisign, socat, jq and
xcodegen; the agent's own Python, in `/opt/symphony/agent-tools` and on no PATH but the agent's shell's; the desktop user and what its sessions need; screen sharing off; the image's
administrator with a random password kept nowhere; and the tart guest agent's RPC service, which answers `tart exec`, run
as root from boot (`com.symphony.tart-guest-rpc`), with the image's job in a user's session left only the clipboard. The
image runs it in the session of its administrator, who logs in by itself; at a copy's first boot nobody does, and the
machine reaches the VM through `tart exec` to make it its host's. On Linux (`linuxsetup`): every update Ubuntu has, installed once, with its automatic updates
turned off (an update restarts containerd under whatever runs, so a VM has the updates of its copy and gets newer ones with a newer copy); Docker; Sysbox (a GitHub job's Docker runs under it); and no
machine id. No secret is left that two VMs made of the copy would share: the desktop user's password is removed, and the
certificates are not made. Each VM makes its own as it becomes a host's, with `desktop-user` and `provision-desktop`: the password, the
certificate WebDriverAgentMac is signed with and the grants that name it, and the one tests sign with, trusted for code signing in that VM
only (`/opt/symphony/test-signing`, which `test/support/macos_release/signing.py` reads). A set-up that fails is known
at once, with its step and what it printed: on a Mac the command in the VM ends; a Linux VM writes it on its seed disk (`set-up.txt`) and turns
itself off, and the machine reads it there. The 90 and 30 minutes are only for one that hangs. The VM is then shut down and the
machine keeps a **copy** of it: the tart VM `symphony.set-up.<image>.<version>`, or
`set-up-<image>-<version>.vhdx` beside the cloud image. `user_data` then makes the VM its host's, with the token. The next VM,
and a recreate, start from the copy and need `user_data` only. The version is a digest of the set-up's own source and the Xcode's version
(`hostvm.SetUpVersion`, `host_agent/sources.go`), so any change of what it installs or how is another one: a copy of another one is not used, and is deleted when a new one is kept. A Mac VM made of a copy, or of the set-up that kept it, whose guest never answers at its first boot takes the copy with it: the error says so, with what `tart run` said, and the next VM is set up again. A copy a VM made of it answered from, since the agent started, stays: the silence is that VM's. One of the Mac's VMs at a time clones, keeps or deletes the copy, so none is deleted in the middle of a sibling's clone. Before anything is
asked or erased the machine checks for the Xcode's file and for free disk (45 GB on a Mac and 30 GB on a PC without a copy, 20 GB
with one), and says the file's name and folder, or the GB needed. While the machine makes a VM its report says so (`host_vms`' `making`):
Symphony does not count it as silent, and the VM's first boot is counted from the last such report (`vm_making_at`). The
token is valid for 3 hours.

A VM set up this way (its mark is `/etc/symphony-agent/set-up`) runs its **checks** at its first start as a host
(`host_agent/internal/vmcheck`): a Mac opens a small app through WebDriverAgentMac, finds its window in a picture of the
screen, clicks it and finds the click in another; a Linux VM runs a container of the agent's own program; both
see that nobody can open the screen over the network (port 5900), and a Mac that the image's password opens nothing. Its report's
`vm_check` says how it stands (`running`, `passed`, or `failed` with which one). Until they pass it takes no run
(`run_start_refusal/1`), no deploy and no moved site (`DeployPlan`), and its row says "Checking VM" or "Check failed: " and
which (`VmCheck`). Failed ones run again every 5 minutes; once passed they never do. A VM made before all this has no mark, reports no
`vm_check` and works as it did.

**The Mac Symphony runs on is a machine too**, with no pairing: at every start Symphony enrols it itself
(`ThisMac`, `kind` `machine`, `created_by` `symphony`, under Owned, with the Mac's hardware UUID as its
`machine_identity`) when the credential it keeps in `<state root>/machine-agent/state/credential.json` no
longer authenticates one; a machine Symphony already made for that hardware gets a new credential instead, under the name it has
(`infrastructure.machine_credential_reissued`), so the Mac is never two machines. `SYMPHONY_THIS_MAC=off` in
Symphony's environment turns all of it off (`Config.this_mac_enabled?/1`): nothing touches launchd or tart.
It writes the channel's loopback
address beside it, copies the `darwin-arm64` agent there and loads its launchd job (kept alive; started again
when its identity, address or program changed). It needs tart and the agent built; without either it is
skipped. Its agent runs the same machine mode with tart in place of Hyper-V (`host_agent/internal/tart`): the
VM `symphony-host` is cloned from the copy of one set up before, or from a macOS image (`ghcr.io/cirruslabs/macos-tahoe-xcode`, pinned by its digest, pulled before the
enrolment so the first boot window does not time the download), given its cores, memory and disk with
`tart set` (the disk only grows), run headless by a launchd job of its own (`tart run --no-graphics --no-audio`: no VM of Symphony's
passes its sound to the Mac, where one sound played in a guest can hold its audio daemon for minutes), and
provisioned through the guest agent (`tart exec`) with the script of `POST /agent/host_vm/enrolment`
(`platform` `macos`): it writes the token and address, installs mise at `/opt/homebrew/bin/mise` when
missing, joins the tailnet, downloads the agent, has it make the desktop user (`symphony-desktop`, a
standard hidden user macOS logs in at boot, which desktop jobs and UI sessions run as), then has it
provision, once, what the macOS UI adapter's sessions and desktop jobs need beyond that user
(`symphony-agent provision-desktop`, `macuser.Driver.ProvisionDesktop`: Node 22 in mise's shared installs,
Automation Mode without authentication, WebDriverAgentMac built from the adapter's pinned Mac2 driver at
`/opt/symphony/wda-mac/<version>` and signed with the VM's own certificate, its Accessibility and Screen
Recording grants in the system TCC database, `/var/db/symphony-desktop-grants.json`, and the desktop user's pf
anchor), and installs it as a launchd daemon. A step that fails ends the script (`set -eu`) with the step,
the command, its exit status and the tail of its stderr and stdout as the last lines of its output, which
the machine's `tart exec` error keeps (its last 8000 bytes) and reports as the step's error
(`host_vm.last_command` for a recreate, the report's `error` for a first creation). A creation that fails
before the script's writes are synced (its settings, its start, the script) removes the VM and its launchd
job, so the machine prepares it again by itself, as it does a VM that is missing; one whose restart fails
after that keeps the VM, whose agent starts at its next boot. The owner file is written only once the
script's writes are synced: a creation cut short (the agent ended, the Mac lost power) leaves a VM with the
making's note, which the next prepare replaces; until then the agent reports the VM it is creating as its own.
Creations that fail in a row are tried again after 5 minutes, then twice as long after each failure, at
most 6 hours (`PrepareRetry`, `MaxCreationRetry`), the error saying which try in the row it was; one that
works starts the count again, and new settings (in a report's answer or a `vm.reconfigure`) while the VM
is not made start one at once, the count forgotten. A creation runs beside the machine's reports, which go
on all the while, so the machine never reads as offline while it makes its VM. A script that worked has
its output (what it installed and skipped) in the machine's log. No timeout bounds the
script but the agent's own (`provision-desktop` stops itself after 45 minutes); WebDriverAgentMac's build
takes several minutes; the machine then restarts the VM, so the desktop user logs in and the daemon starts at
that boot. The agent keeps the desktop user and its auto-login at every start too. The VM's owner is kept in a
file beside it in place of Hyper-V's notes, once it is provisioned. The disk setting never goes below the image's disk nor the disk
the VM reports (the report's `host_vm` `image_disk_gb` and `disk_gb`, `HostVmSettings.limits/1`): tart only
grows a disk, so a Reconfigure never asks it to shrink one. The same row, settings, status, Restart and Recreate show in
Settings › Infrastructure, and the same recovery decisions apply.

**Symphony decides recovery**, on each machine report (`HostVm.after_machine_report/3`, one transaction with
the step's event), never the agent:

- the machine reports but its host VM has been silent past the staleness window (Placement's 180 s; 900 s for
  a VM that never reported, its first boot) → `vm.restart` on the machine's command stream. Silence counts from when the
  machine's reports came without a gap of 90 s (`heard_since`): back from an update, or from its Mac's sleep, Symphony
  waits a whole window before it decides. The machine has a guest that still answers shut down by itself, and turns it
  off only when it doesn't within 180 s (a Mac's guest within a minute, and 10 s for each thing it is asked);
- still silent 480 s after the restart → `vm.recreate` once, only when nothing but runs lives on it;
- something else lives on it, or Symphony can't tell → the VM is kept
  (`infrastructure.host_vm_kept`, once, with what it holds) and reads `Silent after restart`;
- then nothing more until the host reports from an agent started after the step (`agent_started_at`), which
  ends the episode (`infrastructure.host_recovered`); any report ends a step Symphony decided (a recreate until it said
  yes to it), but not a replace's recreate (`replace_id`), whose VM reports until it is deleted, and a VM kept.

Each step is an `infrastructure.host_vm_recovery` event on the host's ledger (`by` `symphony` or `director`,
with the reason). The machine's agent acks a command when it takes it and reports how it ended with its next
report (`host_vm.last_command`: `type`, `ok`, `error`). A failure that another command came after before a report
carried it goes beside it (`earlier_failures`, oldest first), and is recorded for its own step or settings change; only
`last_command` says whether a stop was taken or overtaken. A step it could not carry out is recorded on the host
(`recovery.failed`) and its ledger (`infrastructure.host_vm_step_failed`). A failed restart is still followed by
the recreate; after a failed recreate Symphony waits, and the machine prepares the VM again by itself. A failed
start is followed by nothing (`Start failed`) until a person acts or the VM's agent reports. The
host's `status` in the hosts read is `Restarting host`, `Recreating host`, `Restart failed`, `Recreate failed`, `Silent after restart`,
`Desktop held: …`, naming it, while something a QA pass left holds a macOS host's desktop, or `Machine offline` when the machine itself is silent. The Director's Restart and Recreate… on the host VM's
row are Director moves (`DirectorMoves.recover_host/3`): the same step, with a `director_move` audit record and
a `person.action` (`restart_host`, `recreate_host`) on the infrastructure stream in the step's transaction.

**What a recreate erases** (`HostContents.erasure/2`, `HostVm.erasure/1`): the environments Symphony has on the
host, and every container and volume its agent reports (`contents`), whoever started them, a volume without a name
counted with the container that has it; a ticket's sandbox is named apart. It holds `nothing`, `something` or
`unknown`. Nothing is said, never assumed: by the agent within the last 15 minutes, or because no agent ever ran on
the VM as it is now; any report since it was made ends that. A Mac's VM with no docker, on PATH or in the usual places,
holds nothing as long as it never reported a container or a volume; docker that doesn't answer leaves it `unknown`,
and so does one the agent won't run: as root it runs only a docker that root alone can write, or an administrator in
Homebrew's folder, never one in a user's home, where a ticket's run could have put it. What was
last known of an unknown one is listed, with its time. The hosts read gives it
as `recreate` (`holds`, `title`, `message`, `digest`), on the machine's row too when it holds another pairing's VM, as
does a machine's report answer. The Mac app's dialog and the uninstaller show its words, and the API's refusal says
them.

**Symphony's yes** (`HostVm.enrol/2`): an existing VM is erased only on Symphony's answer to
`POST /agent/host_vm/enrolment`, which the agent asks as the last thing before it removes the VM, with the step its
command named (`step_id`). Yes when that recreate is still the host's current step and the VM holds nothing, or exactly
what the person confirmed (its digest: every project, container count and volume name); else `409` `keep_host_vm` with why, which is the step's outcome. What such a step left half made may be replaced until the step ends.
Symphony's own recreate is judged by what is known when the machine asks. A newer step withdraws the earlier ones. At the yes the runs whose sandboxes go end with a `run.finished` of outcome `lost`
(`infrastructure.host_vm_erase_allowed`, `lost_run_ids`). An agent from before the question asks with neither field and is
answered by the same rule; a new agent whose command names no step keeps the VM. Every place that can erase is listed,
with why it can't take an environment's data, in `host_agent/internal/hostvm/erasing_test.go` and
`test/symphony_elixir/infrastructure/host_vm_test.exs`: a new one fails there.
The agent's apply removes only containers started from its own project folders: a project whose name someone
else's containers have is not brought up, and the report names them. `vm.reconfigure` keeps the disk, so it erases nothing.

### Several host VMs on one machine

A machine holds its first VM, `symphony-host`, and others beside it. Each is a host row of its own with the machine's
`machine_id`: its name there (`vm_name`), its size and a waiting change (`vm_size`, `vm_size_change`), its fixed
address on a PC's switch (`vm_address`, nil for the first), its `recovery` and who stopped it (`stopped_by`). What one
does or has done to it never touches another:

- **A command names its VM** by `host_id` and `name`. The first takes `vm.*`, any other `named_vm.*`: an agent from
  before several VMs does any `vm.*` to the one it has, and refuses the rest as unknown. Symphony also sends such an
  agent (its report has no `host_vms`) nothing for another VM. The agent declines a command for a VM it does not have,
  or that is another host's; one that names none is for a machine's only VM.
- **The report** lists every VM (`host_vms`: `host_id`, `name`, `state`, `stopped`, its size, its `last_command` and
  `earlier_failures`) and
  repeats the first as `host_vm`; the answer does the same with each VM's host, address and settings.
- **On the machine** the first VM keeps its files, its launchd label and its address; another's are in
  `vms/<name>` beside them (its disk, seed, owner and address), under the label `com.tonypine.symphony.host-vm.<name>`
  on a Mac. The switch, the NAT and the image are made once. A VM a person made by hand is none of the agent's.
- **Memory is shared**: a VM's limit is what the machine has for VMs less what its others have, and a Mac has two
  macOS VMs at most.
- **Stop** shuts a VM down, and it stays so whatever restarts: nothing recovers it, no run is placed on it, and no
  deploy goes there until **Start**. It is refused while a run, a deploy or a site's move is there, or a replace saves its tickets'
  work or deletes it (`vm_being_replaced`), and asks first when an environment goes offline.
- **Add a VM…** on the machine's row (`POST …/hosts/:id/vms`) gives the VM its row at once, with its size, its fixed address
  (a Windows machine's, the first free one from .11) and what it takes. The machine makes it on `named_vm.create`, or from
  the answer to its next report, which names every VM. Its `recovery` is the step `create` until its agent first reports:
  "Making VM", or "Making failed" and why; the agent tries a failed making again by itself, and at once when the size
  changes. Nothing can be restarted, recreated or stopped before the machine asked to make it. Refused: a name in use, a
  size that does not fit beside the others, a third macOS VM, a machine with no first VM yet (one whose first VM was deleted
  takes them).

The machine's row keeps its first VM's size too (`vm_settings`, `vm_settings_change`), so a Symphony from before several
VMs reads it. `VmRecordsMigration` runs at every start and writes only where the two differ: the machine's stands.

### Deleting a host VM

Delete… (`DELETE …/hosts/:id`, `HostVm.delete/5`) is a `recovery` of step `delete` on the VM's row, asked of its machine as
`vm.delete` or `named_vm.delete`. The row stays, "Deleting VM", and takes nothing else, until the machine says the VM is gone:
by how the command of that step ended, or by the VM's own entry in the report (`deleted`). A report that lacks the VM says
nothing. Then `HostVmRemoval` takes its Cloudflare tunnel, its secrets, reports and manifests and its row, whose credential
goes with it. What fails is `failed` on the row ("Delete failed"), in the machine's or Cloudflare's words; asked again, only
what is left is done.

A deleted VM never comes back by itself, which both sides hold as state:

- **The machine** notes the deletion in its state folder before it touches the VM, and goes on with one cut short at its next
  pass. While the note is there it makes, starts, adopts and recovers nothing under that host, whatever Symphony it talks to.
- **Symphony** keeps `first_vm_deleted_at` on the machine's row, written with the row's removal, or when the machine first
  reports `first_vm_deleted`. It then answers no enrolment for a first VM (`409` `keep_host_vm`), and every answer says
  `first_vm_deleted`, from which an agent that lost its notes takes it again.
- **A command lost** with a restart is sent again when the machine's stream connects, and each answer names the VM as `deleting`.
- **An agent from before deletions** (its report has no `deletes_vms`) is never sent one: Delete is refused as "is being updated".

`HostContents` decides what holds a VM. For one that is off, and whose agent never said or no longer can, Symphony's own records
of its sites decide, and the confirmation says what is not known.

### What a VM takes at once

`VmLimits` (`vm_limits` on the host's row, set with `PUT …/hosts/:id/limits` or Limits… in the app): `places`, which tickets
and GitHub jobs share; `tickets` and `github_jobs`, the most of each; `kept_for_github`, the places tickets never take;
`heavy_steps`, how many run at the same time; and the memory of a place (`place_reserve_mb`) with what
stays free (`free_memory_floor_mb`). They hold at once and restart nothing: Symphony places by them (`RemoteRuns.Places`,
the one count of a host's places), and the agent hears them in the answer to its report (`vm_limits`) and with each
`run.start` and `github_runner.start`, so it declines a run its VM has no place for (`full`) whatever Symphony counted.

A host nobody set them on works as it did before there were any: its agent's `slots_total` places, all of them for tickets, no
check of free memory, no reservation. The first change of any number stores them all.

A macOS VM takes tickets only: the Mac runs GitHub's macOS jobs in a job VM of their own (see GitHub jobs below), as macOS
can't keep a job's network apart from a ticket's app under test on the VM's loopback. `VmLimits.check/3` refuses GitHub jobs
on a Mac VM in one sentence, and every Mac VM starts with tickets only (`VmLimits.default/2`). `VmLimitsMigration` runs at
every start: a Mac VM whose saved limits take GitHub jobs keeps the tickets it really took, the fewer of its `tickets` and
the places `kept_for_github` left them: `places` and `tickets` become that number, and `github_jobs` and `kept_for_github`
go to 0, with the reason on `infrastructure.host_limits_changed`. One that took GitHub jobs alone (no ticket had a place on
it) takes no work at all (`places` 0). A Mac's VM whose limits have `places` 0 says so on its row, from its limits and not
from that event (`HostVm.status/1`, the host's `status`): "Takes no work: Stop it so this Mac can make a job VM.", while
nothing is deployed to it, another VM of its Mac is not stopped, and it has no other status. The app leaves it out of the
Runs tab's VMs that take work. A Linux VM takes both.

On a Linux VM with limits the container of a run or of a GitHub job may use every core of the VM, which the kernel shares
among the containers that compete, and the memory the VM has for its runs and jobs together (`HostMemory.work_room_mb/3`:
what the VM has, less what its environments are promised, 1 GB for the system and `free_memory_floor_mb`), with no swap.
Symphony counts it and sends it with the limits, as `work_room_mb`; no person sets it. The agent holds back
`place_reserve_mb` of it for each place kept for GitHub (`kept_for_github`) that no job uses now, so a run never takes what a
kept job needs. `place_reserve_mb` is guaranteed to each run and job; the rest is anyone's (`sandbox.WorkMemory`, `host_agent/internal/agent/memory.go`, `host_agent/internal/sandbox/docker/memory.go`):

- a run or a job may use all of the room the others leave, what they do not use of their guarantees included. A VM that has
  9,943 MB, keeps 1,024 MB free and no place for GitHub has 7,895 MB for them: any may use all of it while the others are
  idle, and with 2,048 MB reserved each has 2,048 MB whatever the others do. One starts only on a VM that has its reserve and
  `free_memory_floor_mb` free, so its arrival alone ends none;
- the runs, their services and the GitHub jobs are in one control group, `symphonyruns.slice`, which the system holds to the room, so they
  never take from the sites or the system. While several run it slows them down 256 MB short of that. Should
  the whole VM run out all the same, the system ends a process of a run or a job before any other (`--oom-score-adj`);
- the agent reads nothing while they are inside the room. The system wakes it as it slows them down (a change of the
  group's `memory.events`); it then reads what the group uses, less the files the system can drop, and once more 250 ms
  later. If they left none both times, it stops the one furthest above its guarantee. A run it takes back to that guarantee, and the system ends the run's container whole: its
  runner, its commands and then its services. A run that gave the memory back meanwhile goes on. A GitHub job it ends as one
  that broke, with why and the numbers, and Symphony has it run again (`GitHubRunners.Reruns`). When the reserves fill
  the room, each is guaranteed an even part of what is under those 256 MB, so there is always one above;
- a job that ends gives its kept place's reserve back. Runs that use some of it by then keep it until they gave it back, as
  the system would end one of them at once for it: the room goes down at the first reading of the runs that finds it fits;
- a ticket's sandbox or a job's container made before its host held them together stays as it is. It can't join the group, so until it is
  next made (a new run image; nothing its runs left is lost by it) it has an even part of the room of its own, which it can neither lend nor go over, and the
  others share the rest with their guarantees kept. Alone on its host it has the whole room;
- a run alone that uses the whole room loses only the process that asked for more: no other run would leave it more, and
  its step says so.

Of what it may use, a run's sandbox leaves its services what they use and 512 MB to grow in together, never more than their
limits (512 MB each at most) and never leaving out more than 512 MB of those limits. `place_max_mb` limits neither runs nor
GitHub jobs there. It is what one gets on a VM whose memory its agent has not said, and the fixed limit of a job under an
agent from before the jobs shared the memory. Such an agent holds its runs to what their spec says, `work_room_mb` less the
reserves kept for GitHub (`HostMemory.sandboxes_room_mb/3`).

A stop for memory is told on the ticket. When it ended the run, as why it ended (`ended_because: out_of_memory`,
`memory_used_mb`, `memory_guaranteed_mb`): "Host linux-vm ran out of memory for its runs and stopped run run-1, which used
5,210 MB and is guaranteed 2,048 MB." That run was cut off, it did not fail: the ticket's next run starts once a host has a
place and memory for it, and goes on at the step, in its session (`RemoteRuns.HostRun`). The second in a row counts as a
failed try. When it ended a process of a step's command, in the step's reason (`SymphonyElixir.Runner.MemoryKills`), from
the sandbox's own count of such kills and never from an exit status, with what the agent says at `GET /run/memory` on the
sandbox's socket: "`typecheck` was stopped for memory: this host ran out of memory for its runs: this one, alone there, used
7,895 MB and is guaranteed 2,048 MB".

A ticket with no sandbox to go back to goes to the VM with the most memory for it, of those with a free place for it
(`Places.even_memory_part_mb/2`: an even part of the VM's room with the tickets there, less the reserve of each GitHub job beyond
the kept places), and of equal ones to the one with the most free places.

A heavy step (the build, tests and end-to-end steps, `run_tests`, `run_e2e_tests`, a failed check run again, an Android
session) waits for its turn on the agent (`POST /run/heavy-step` on the socket of the run's sandbox,
`host_agent/internal/heavy`, `SymphonyElixir.Runner.HeavySteps`): first come first served, the steps of one ticket
sharing a turn, given back when the connection closes. The ticket says what it waits for, and the wait counts against no
time limit. A build an agent starts itself in its shell takes no turn: only its memory and its cores hold it.

### A ticket's VM on a Mac

A Mac's own agent takes macOS runs, and reports a `capacity` for them. A ticket's sandbox there is a tart VM of its own
(`host_agent/internal/sandbox/ticketvm`), so placement, saved work, sandbox removal and the run commands are those of any host:
the host is the Mac, the sandbox is the VM. It is cloned from the job copy at the ticket's first run, runs only while a run of it
goes on, keeps its disk between runs and is deleted by `run.remove`. Its one account, the desktop user, owns the files, runs the
runner and holds the screen. It reaches one port of the Mac, the agent's egress proxy, which holds the ticket's allow list and
serves the Mac's package cache: the wall is outside the VM. The agent's own program serves in it over `tart exec` (`internal/sandbox/guest`) and holds no credential.
A Shell or a Watch opens in the VM from its run (`session.open` carries `run_id`), and from no other place on the Mac.

macOS runs two macOS VMs at once per Mac. The VMs that run hold those places: the tickets', GitHub's job VMs, the making of a copy
and any host VM the Mac still keeps. Of a ticket and a GitHub job that wait for the last place, the one first in the queue takes
it: a pull request's jobs stand at its ticket's place, any other branch's before every ticket (`SymphonyElixir.RemoteRuns.MacQueue`).

What the next ones are made with is `ticket_vm` on the Mac's row (`TicketVmSettings`: `cpu`, `memory_mb`), how many at once
`vm_limits.tickets`. While nobody set it the engine works it out from what the Mac has, so the page and the agent read the same
numbers; the agent's own reckoning serves only a Symphony that sends none. It reads null while the Mac's agent is from before
it. A VM keeps the size it was made with.

The agent reports each ticket and job VM it has (`macos_vms`: `name`, `kind`, `key`, `state`, `since`, `made_at`, its size) and
the image they come from (`macos_image`), in a report of its own the moment one changes. `MacosVms` reads them for the hosts read
and carries out a person's Delete: a ticket's VM through `SandboxRemoval.remove_from_host/2`, a repository's job VM as
`job_vm.delete`, which names when the VM was made so that a later one of the same name is never taken for it. What was asked is
`macos_vm_deletes` on the Mac's row until a report no longer has that VM.

### GitHub jobs

A workflow's job whose `runs-on` is `symphony-linux` runs on a Linux VM that takes GitHub jobs (`vm_limits`), and one whose `runs-on`
is `symphony-macos` in a Mac's job VM (below), in GitHub's own runner program, registered for that one job
(`SymphonyElixir.GitHubRunners` and its modules say the rules). Two tables hold it:
`symphony_infrastructure_github_jobs`, what GitHub said of each job, and `symphony_infrastructure_runners`, the runners started.

- A runner is missing when a repository has more queued jobs with the same labels than runners waiting with them. GitHub hands a runner
  any job its labels fit, so none is ever started for one job. Releases go first. Runners that end without a job one after the other wait longer each time.
- A job with no runner says why (`why` in the runs read, and a log line, `docs/logging.md`): each host that could have taken it, with
  what kept it from it (its agent updates, it is full, its free memory is low, it refuses jobs). While runners are on their way for some
  of a repository's jobs with the same labels and not for all, every one of those jobs says so, since GitHub picks which of them runs.
- The host, or for a macOS job the Mac's machine, gets `github_runner.start`, fetches the configuration from `GET /agent/github_runners/:id/configuration`, where GitHub makes it at
  that moment, and lists its runners in every report. One it no longer lists is gone. The configuration works once, and is
  never stored, logged or on a command line.
- On Linux (`host_agent/internal/githubrunner/`) a job is a container under Sysbox with a Docker of its own, on a network that
  reaches the internet and neither the VM nor any private network. It shares the VM's memory with the tickets' runs (above, "What a VM takes at once") and is held to 8192
  processes, as tickets run beside it, and to no part of the VM's CPUs: a job may use every core, and the kernel shares them
  among the containers that compete. Its Docker and caches are each an ext4 file system in a sparse file
  of the VM's (`/var/lib/symphony/github-disks`, three quarters and one quarter of the job's disk), on a loop device a volume
  of the runner's mounts (`githubrunner/disks.go`). A job's disk is its place's share of the VM's less a reserve for the rest
  of the VM, 20 GB or a quarter of a larger disk: 60 GB of 80 with one place, 30 GB with two. The files stay for the
  repository's next job in the place, and the job's environment points its tools at the cache one (`cacheVariables` in
  `disks.go`: GitHub's tool cache, `XDG_CACHE_HOME`, npm's cache, pnpm's store, turbo's cache, `symphony-build`'s builds).
  A kept disk is used again only while it has room for the next job, for bytes and for files (inodes): 40% free of the Docker
  one, 20% of the cache one (`diskParts`). The agent reads that from the file before anyone mounts it (`dumpe2fs -h`), and makes
  the disk again when it has less or can't be read; nothing on it is needed, as the job's tools fetch or make it again. While the job runs, the
  disk watch's look, every two seconds, reads how full each is (`diskuse.go`). The runner's end reports each disk's `size_bytes`,
  `reused` or `made_why`, use at the `start`, `peak` and `end`, and `full` (less than 5% of its bytes or files left at any time:
  a docker build that fails for want of room gives it back at once, so the end alone would not show it). They stay on the runner's row as `disks`
  (`GitHubRunners.Disks`), its `ended_why` names a full one, and the log has them. A disk its job filled goes with the runner.
  A process of the job the system killed for memory is told too: the same look reads the count of the container's control group
  and what it uses, and the end reports `memory_kill` (`processes`, `used_mb` the most it was seen to use, `guaranteed_mb`),
  kept on the runner's row (`GitHubRunners.MemoryKill`) and in its `ended_why`. GitHub shows only a step that ended with status
  137. A failed job with one is treated as one that filled a disk.
  The disks count: all of them full may not pass the disk less the reserve, nor leave less
  free than half of it. A start first removes the files of jobs that ended, those unused longest first, then gives the job
  less, and under 5 GB it is refused and the runner says why. The volumes and loop devices go with the runner, and the
  agent's start removes those a crash left. What a job writes elsewhere in its container, its work folder and `/tmp` among
  it, is on the VM's own disk, as is what it writes to the folders Sysbox mounts in it (`/var/lib/kubelet`,
  `/var/lib/containerd` and the like, kept under `/var/lib/sysbox`), and watched (`diskwatch.go`): once less than that half is free, the job that wrote most there
  since the VM last had room, and at least 1 GB, is ended, and its runner says why; when none did, the agent's log says so.
  Known limit: the tickets' sandboxes and their images have no disk limit, and neither the caps nor the watch holds them. A VM without Sysbox, made before this, says so and takes none.
- On macOS (`host_agent/internal/jobvm`) a job runs in the job VM of its repository, a tart VM (`symphony-job-<repository>`)
  that the Mac's own machine agent makes when a runner of the repository starts and there is none. No Mac VM takes one.
  Placement (`Placement.place_github_job/2`) takes a Mac whose agent reports `github_runner` and in whose job VM no runner of
  another repository goes on, while a slot is free. It tries first the Mac that has the repository's job VM, with a runner in
  it or kept idle for a job that waits (`Runners.list_kept_job_vms/1`), and last a Mac that keeps another repository's idle
  job VM. A Mac holds one job VM at a time (macOS runs two macOS VMs, and the tickets' VM is one), so another repository's
  jobs wait while a runner of the first goes on, and the job says why. Once the last one ended, the Mac takes another
  repository's start: it waits for the ended runner's removal, deletes the idle job VM and makes the new one.
- Symphony's state decides when a job VM goes. It names the repositories whose job VM a Mac keeps
  (`Runners.list_kept_job_vms/1`): those of its runners that have not ended, else the repository of its runner that ended
  last while a macOS job of that repository's own code waits or runs. The Mac is told the moment that changes: `job_vm.keep`
  on its command stream, sent at the look that follows GitHub's word of a job or a report of a runner
  (`GitHubRunners`), so a job cancelled while it waits takes its idle job VM with it at once. The answer to each report says
  the same (`job_vm_keep`), for a Mac whose stream was down. A job VM with no runner left is deleted when the Mac is told a
  list that does not name its repository, never before it was told once since the agent's start, and after ten minutes of
  hearing nothing.
- A job VM that can't be trusted or cleaned is deleted. One whose guest stays silent for the whole wait (10 minutes), or that
  stopped, is lost: its runners are reported ended, with why, and it is deleted. A runner's removal that failed, or that found
  a process of its job it could not end, spends it, and so does a stop that says the runner ran a fork's code (`untrusted`,
  below, which takes the repository's cache disk with the VM): it takes no new runner, is deleted once none of its runners is left, and the next start clones a fresh one. What a
  removal cannot see spends nothing and is not ended: a process that runs as root, and one that dropped the job's mark and
  left its process group. That is inside the trust model below. After an agent
  restart only a job VM the Mac recorded as having passed its checks is taken on, when its guest answers within 30 seconds, and
  in it only the runners the Mac recorded; any other is deleted, and its runners reported ended, with why.
- A job VM is cloned from the job copy and nothing is set in it at its start. The job copy (`jobcopy.go`) is made in the
  background from the set-up copy, this agent's or an earlier one's: this agent's own set-up is run on it, whose steps skip what
  is done, so a release that changes the set-up needs no new tickets VM for the jobs to go on. Then the desktop user logged in at boot and an administrator with passwordless sudo, the desktop
  provisioned as a tickets VM's (WebDriverAgentMac signed, its grants and their record), the desktop user's pf rules taken away, the job starter (the agent's own program at `/opt/symphony/job-starter`) granted the screen,
  GitHub's runner program and a pinned tart guest agent. Its name holds the set-up copy's and a digest of that recipe, the job
  starter's SHA-256 among it, so a new agent build or a change of any of them makes another, and the older ones are deleted.
  Its making counts a running job VM toward macOS's two VMs. While it is made, or its making failed, a start into the job VM
  that is there goes on.
  A job that starts while no other runs there finds nothing an earlier one left: neither its processes nor a question macOS
  still asks over the screen (`launchScript`).
- A job VM runs behind softnet's fence: it reaches the internet and the Mac's DNS and DHCP, and not the Mac, so no port the Mac
  serves, Symphony's and the host VMs' among them. At every start, before any runner, the agent checks it from inside: the jobs'
  user reaches github.com on port 443, neither that user nor root reaches the Mac at the VM's gateway, and that user reaches it
  at none of the IPv4 addresses of the Mac's own interfaces, on a port the Mac opens for the check. A VM that fails it is
  deleted. tart runs softnet from `/Library/Application Support/Symphony/bin`, root's with its set-user-ID bit, which the
  agent can't put there: it fetches the pinned version, checks its SHA-256 and reports it (`job_vm_fence` in the machine's
  `last_report`: `state` `installed`, `ready_to_install` with its `source`, `fetching` or `failed` with its `problem`, and the
  `version` and `sha256`). Install the network fence… on this Mac's machine in the app copies it there in one administrator
  prompt (`InfrastructureFenceInstall.swift`): it refuses, before it copies anything, a folder on the way that is a link or
  no folder and a program in place that is a link or no file, makes the folders root's without following a link, checks the
  copy against the digest and only then sets the bit. Until then the
  machine's `github_runner` says why it takes no job, and its row reads "Fence not installed".
- In the VM the desktop user runs up to `slots` runners at once, each a launchd job of its desktop session that the job starter
  runs, in the lowest free slot. A start ends once launchd has started that job, which it holds back for some seconds after the
  login. A job's files get the mode they get on GitHub's runners (umask 022). A start waits for a removal of the same VM that goes on, or for that of a runner that ended,
  and takes the slot it frees; it is refused only when it asks for more runners than slots. A job gets `SYMPHONY_RUNNER_SLOT`,
  `RUNNER_TOOL_CACHE` and `MISE_DATA_DIR` (its slot's own, so two
  jobs never install a tool in one folder), on the repository's cache disk: a raw image on the Mac
  (`job-caches/<repository>.img`, 80 GB, formatted on the Mac), mounted at `/Volumes/SymphonyCache` and kept when the VM goes,
  with GitHub's tool cache. `symphony-build`
  (`host_agent/internal/buildstore`) is on a job's PATH, its builds the repository's (`SYMPHONY_BUILD_STORE`) and the compilers'
  folders it keeps per branch the slot's (`SYMPHONY_BUILD_KEPT`), both on that disk; a Linux job has it too, on its place's. A slot's copy of GitHub's
  program is fresh for each job, and the desktop user's processes that still carry the slot's mark (`SYMPHONY_RUNNER_SLOT`)
  are ended first. A runner's removal ends the desktop user's processes that carry the job's mark (`SYMPHONY_JOB`) or are in
  its process group; one it can't end spends the VM. No other process is ended: not one that runs as root, nor one that
  dropped both marks and left the group.
- The job VM is the wall between repositories, and between a job and the Mac; the jobs of one repository trust each other. They
  run as one user, an administrator, in slots side by side and one after the other for as long as the VM lives, so a job can
  read or change what another job of the repository has there: another slot's files and processes, and the tools in the VM.
  What a job leaves running that a removal can't see, and what it writes to the cache disk, outlive it: the process until
  the VM goes, the cache disk past the VM. A fork's job is kept out by GitHub's approval, not by the job VM: no runner starts
  for a repository whose outside contributors' workflows run without a person's approval on GitHub, and a job a person
  approved on GitHub runs as the repository's own (below).
- Nothing in a job VM talks to Symphony, and no credential of Symphony's goes into it: the one secret that enters is a runner's
  one-job configuration, on `tart exec`'s standard input, into a file of the desktop user's alone that the job reads and deletes.
  Nothing the VM says is trusted as more than it is: the Mac reads the end of each runner's log (64 KiB) and at most 1 MiB of a
  command's output, and checks each value it reads (the desktop user's uid, the gateway's address) as the small value it must
  be.
- What a Mac's job VM is made with is `job_vm` on its machine's row (`JobVmSettings`, `PUT …/hosts/:id/job_vm`, Edit… on the
  machine's "CI jobs VM" row in the app; Job VM… in its More menu only while the Mac's agent is from before that row): `cpu` (8 when nobody set it), `memory_mb` (6144; 4096 at least) and `slots` (1; 4 at most). A change records
  `infrastructure.job_vm_changed`, and the agent hears it in the answer to each report (`job_vm`). `slots` holds at once, for
  placement and for the agent's next start; cores and memory hold from the next job VM. A job VM larger than the Mac (more
  cores than it has, or more memory than it has less 4 GB) is refused at its start, with a sentence that says so; the app's
  sheet offers no more than that.
- On Linux what the tools fetched stays for the repository's next job in the same place; the work folder and the processes do not.
- A running job holds an update of the agent, a stop, a recreate and a change of size.
- The agent says whether a runner took a job, from what GitHub's program prints (`Running job: `), and reports a runner's end at
  once. Symphony then asks GitHub for the repository's jobs, unless a delivery said it already, and starts the next one's runner in the
  same look. A runner that took a job is no failed start.
- A job whose runner broke, or that filled a disk of its runner's, runs again once. Several of one workflow run run
  again by one request once that run is over, as GitHub reruns only the jobs of its last attempt. One that fails for its runner on a
  later attempt too is recorded, once, as `infrastructure.github_job_not_rerun`, with why and the attempt. So is a rerun GitHub refuses,
  with its words and its HTTP status, once while GitHub says the same. For a check of a ticket's pull request the ticket then asks a person (rule
  R19c), whose "Run it again" goes through the same rerun (`GitHubRunners.Reruns.request/1`); for any other job no one is asked. No fix
  ticket is filed on the repository for either attempt (`MainWorkflows`, `ReleaseBuild`), and a pull request's check that failed so
  is no failed check of its (`PrWatch.RunnerFailures`): all ask `GitHubRunners.JobFailures`. A job of `release.yml` never does by itself: a question asks a person. A job whose
  workflow run GitHub answers 404 for, or could not be read three times (counted on the job), is not run again and no one is
  asked: `infrastructure.github_job_not_rerun` records it, with the cause.
- The third runner in a row that fails on a VM for the same reason with no job yet is recorded, once, as
  `infrastructure.github_runners_failing`, with the cause; no one is asked, and starts go on being tried.
- An outside contributor's code reaches one of Symphony's runners only when a person approved its run on GitHub. That
  approval is the protection: Symphony starts no runner for a repository whose settings on GitHub let outside contributors'
  workflows run without one (`OutsideCode.approval/2`, read at Symphony's start and every five minutes; the job's wait names
  the setting to change). A job a person approved on GitHub runs as the repository's own: on a Mac as the administrator
  user of the repository's job VM, with its cache disk, beside and before the repository's other jobs.
- Two more things are done on top of the approval, and neither is a wall. First, while a queued job's code is not known to
  be the repository's own (a fork's, or not read yet), that job gets no runner, nor do the jobs beside it whose runner would
  have all its labels, and the runners that have those labels and no job yet are taken away from GitHub. GitHub gives a job
  to any runner that has each of its labels, so a fork's job that asks for fewer, `self-hosted` alone, holds them too. While
  Symphony can't read its runners, a report stops none of them, and the withdrawal goes by GitHub's own list.
- Second, GitHub may hand an approved fork's job to a runner that already waits, in the moment before Symphony hears of
  the job: then the code runs. When a look finds such a job still running, with its code read and its runner not ended
  (`Runners.stop_outside_job/3`), the job is marked so that it is not run again, the repository's runners on the same host
  that have no job yet are taken away from GitHub, and the runner is stopped with `untrusted`. On a Mac that job VM then
  gets no new runner, its runners that took no job are stopped, and it is deleted with the repository's cache disk once
  none of its runners is left; the next job VM gets a new disk. A job of the repository that already runs in another slot
  of that job VM runs to its end there. A fork's job that ended, or whose runner ended, before a look had read whose code
  it ran gets no such stop: its job VM and cache disk stay in use for the repository's next jobs.

## The agent's own build

An agent is its program: the SHA-256 of its bytes. `make host-agent` makes the same bytes from the same source in every
release and on every machine (one exact Go, `HOST_AGENT_GO` in the `Makefile`; no build number, commit, time or path in them),
and the Mac app's bundle signs its Mac agent without the time of signing. So a release that did not change the agent asks no
host to update and holds none. `scripts/ci/host-agent-build-test.sh` proves it. What the agent calls its version
(`agent_version`, its status page, `-version`, Windows' Installed apps) is the first 12 digits of that SHA-256, which differ per platform.

An agent's reports wait on nothing else. Reports and the command stream have connections of their own, a request that fails is
followed by one over a new connection (`host_agent/internal/reconnect`), and a command stream that brings nothing for a minute
is opened again (Symphony writes to it every 15 seconds). A host or machine that sent no report for two intervals, because its
pass waits on its hypervisor, its VMs or Docker, is reported beside the pass: what the last pass saw, without its runs, which
Symphony then judges nothing about, and what this one waits on as its `error`. The hypervisor and Docker have a minute for each
answer; one that does not come is named in the report's `error` and the report goes on without it. Reports Symphony did not
take are told in the next one it takes (`missed_reports`). The download of the VM's image has no limit on its whole time: it
ends, naming the stall, when no byte comes for a minute, and the next try starts it over.

Symphony keeps every agent on the build it serves (`agent_update.ex`). Each report carries the agent's
`agent_digest` (the SHA-256 of its program, read at its start) and `agent_arch`; when the digest is not the
one `AgentBinary.sha256/1` gives for that architecture (`amd64`, `arm64`, `windows-amd64`; `darwin-arm64` only
for the Mac's own machine and a machine's host VM, whose agents launchd keeps alive under Symphony's job: any
other macOS host has no supervisor in this repository to start it again, and is left alone) and the host holds no run (no run spec
placed on it, and no reported run starting or with its runner alive; a run whose
runner waits on a person's answer is paused, not going, and holds none; the runs of a machine's host VMs do not
hold the machine's own update, which stops no VM), Symphony
sends `agent.update` on the host's command stream, naming those waiting runs (`waiting_runs`), deciding and recording it in one transaction, so a host
has one update in flight (`agent_update` on the host: `to`, `from`, `sent_at`, `attempts`). It decides after
each report and after each run's end on the host. While it is in flight placement drains the host.

Placement drains it too, from the moment Symphony serves another build than the one the host reports
(`AgentUpdate.behind?/1`), before any update is sent: no ticket's run, nor GitHub job, lands on a host whose
agent is behind, since a run going there would keep the update from going until it ended. Its runs end, it goes
idle, and its next report (30 s at most) or its last run's end sends the update. A run no other host takes
meanwhile waits with "Host updating", naming the host (`{:updating, name}` from placement,
`{:host_updating, name}` in the dispatcher, the `host_updating` gate): never a failure, nor a retry. A host VM that
takes a new size is waited for in the same way ("Host resizing", `{:resizing, name}`, `host_resizing`). A ticket
whose last host is behind waits for it as for a full one, unless the latest work there is saved (it goes on
elsewhere) or the host no longer lists the sandbox (it is placed anew). A host that reports no build, or that
Symphony does not update, is placed as before. After a failed or refused try at the served build the host takes
runs on its old build until the retry's backoff ends (`AgentUpdate.on_old_build/2`): its status reads "Agent
update failed: " with why and until when, and a ticket whose run goes there gets a `run.placed_on_old_agent`
event. Once the backoff ends it is drained again until the retry is sent and settled, so one refusal never
keeps a host on its old build, nor off runs, for ever.

A GitHub runner whose container is being removed has ended: the agent counts it as no job, and waits for that removal
before it answers the update.

The agent declines it while a run is starting or a sandbox's runner is running, one of `waiting_runs`
aside (Symphony tries again at the next report), else holds its runs, downloads `GET /agent/binary/:arch`, checks it against the command's
`sha256`, puts it in place of its program keeping the old one aside (`host_agent/internal/selfupdate`), acks,
and exits with code 75: systemd (`Restart=always`) or the Windows service manager (its recovery actions, for a
service process that ends without stopping) starts the new build. The new build is on trial until Symphony
has taken one of its reports and its command stream has heard from Symphony, the only way a later
`agent.update` reaches it. A build still on trial after 10 minutes exits for its supervisor to start it
again, and one that starts three times without ending its trial is rolled back to the old program.

The update ends `updated` at the first report carrying the served digest; `failed` when the agent reports
again from a start after the send on its old build, or after 10 minutes with no report on the new one; and
`refused` when the agent declines it. A failed or refused update is retried after a backoff (60 s, doubled
per attempt, at most an hour); a newer served build is sent at once. Each outcome is an
`infrastructure.agent_update` event on the host's ledger (`from`, `to`, `outcome`, `error`) and an
`agent_update` log line.

## Symphony's address

Symphony's own public address, where GitHub's and Linear's webhooks arrive and hosts enrol, is state
Symphony keeps (`PublicAddress`, table `symphony_infrastructure_public_addresses`), never a symphony.yml key.
`Address` owns it; every step is an event on the infrastructure stream (`address_chosen`, `address_step`,
`address_checked`, `address_activated`, `address_consumers_moved`, `address_failed`, `address_retired`), and
the Mac app reads the view again on each notice. Nothing polls.

- **Tailscale:** the name is this Mac's tailnet name, fixed. `Funnel` publishes only the public paths
  (`Address.public_paths/0`: the two webhooks, health, `/agent`, `/join`, `/run-api`) to `127.0.0.1:<port>`
  on the first of 443, 8443 and 10000 (the only ports Funnel serves) where Serve has no route Symphony
  didn't add, since Funnel makes every route on its port public: a tailnet-only `/` to another server
  keeps Funnel off 443. With no such port, the choice is refused, naming the routes (`Funnel.free_port/3`),
  and `Funnel.up/4` refuses the same way. Tailscale must run on the Mac. A Funnel turned
  on by hand while Symphony keeps no address is adopted at start as the active address over every port it
  uses: the address is the first port serving the webhook paths (`machine.ts.net:8443` when it isn't 443),
  and the port each other public path is on is kept in its `paths` (`/agent` on 10000), so a switch takes
  every one of them down. Taking a Funnel down never leaves a wider mount to Symphony public: a `/` turned
  on by hand and adopted is published again on the tailnet only.
- **Cloudflare:** a domain of the account (Cloudflare's zone) and a subdomain. One named tunnel per Symphony
  (`symphony-<instance id>`, the id kept in the state folder, `config_src: cloudflare`), its ingress put
  through the API (each live name, the public paths only, then `http_status:404`), a proxied CNAME to
  `<tunnel>.cfargotunnel.com` found and updated, never duplicated (a record of another type is refused with
  a sentence). The tunnel token is a secret (`provider_credential`, owned by the address) and reaches
  `cloudflared tunnel run` in `TUNNEL_TOKEN` only, with `--config` naming Symphony's own empty file
  (`<state>/tunnels/cloudflared.yml`), so a `~/.cloudflared/config.yml` left from a setup by hand is
  never read; a new token for the tunnel starts it again; `Tunnels` supervises it, restarting with backoff, keeps
  its last output lines, and tells `Address` when it stops, with its last error line, so the address says
  so at once. Each connector's process id is kept in `<state>/tunnels/<tunnel>.pid`; one left running by a
  Symphony that stopped hard is stopped when `Tunnels` starts, and one waiting out its restart backoff
  is started at once on a network change, and only then (one failing for another reason keeps backing off), before any connector runs again (a pid
  whose process is no longer a `cloudflared tunnel` is left alone). `cloudflared` is Symphony's own: a pinned version per platform (`Cloudflared`: macOS and
  Linux, arm64 and amd64) downloaded from Cloudflare's GitHub releases, checked against its SHA-256, kept
  in `<state>/tools/cloudflared-<version>/`. A tunnel is deleted after its connections are cleared. Adding
  a Cloudflare account checks the token may edit tunnels on each account and DNS on each zone (a write
  Cloudflare refuses as invalid; its authentication error, by status or code, is a lack), naming what it
  lacks. A token can't read its own permissions without API Tokens Read, one more permission to grant,
  and a read proves only Read: the empty write is the one question that changes nothing.
- **End to end:** `scripts/ci/linux-host-e2e.sh` switches the address through Cloudflare with its API,
  DNS and edge stood in (`test/support/stubs/cloudflare.py`) and the real pinned `cloudflared`, kept off
  Cloudflare by `TUNNEL_EDGE`. The stand-in reaches Symphony only as app configuration at start
  (`:cloudflare` `api_url`; the outside check's `nameserver` and CA file), never through the API or the
  app. cloudflared's tunnel protocol is not stood in: the stand-in's edge passes requests to Symphony
  itself, so the scenario proves cloudflared runs, dials and is run again after a restart, not that a
  request crosses it; the API's size and time limits are the driver's tests'.
- **The switch:** bring the new address up, each step named on its row (`step`), then check it from
  outside (`Reachability`: the name resolved at 1.1.1.1, `GET https://<ip>/api/v1/health` with SNI, 36
  tries 5 s apart; a `degraded` tunnel passes when this does). A name whose CNAME pointed elsewhere
  unproxied then waits out that record's TTL (300 s for Cloudflare's automatic one), so a resolver that
  cached it (GitHub's, a host's) no longer answers the old target once consumers move. Only then: it becomes active, GitHub's
  hooks move (`WebhookSetup.move_to/2`), Linear's webhooks move (`Linear.WebhookAddress.move_to/2`: only
  those at one of Symphony's addresses or moved by it before, their ids kept), new hosts enrol at its
  `/agent` (`:host_agent` `url`, unless the operator set one, which keeps the hosts where the operator put
  them), and the enrolled hosts move: each host whose command stream came through another of Symphony's
  public names (name and port) is sent `agent.address` with the new `/agent`; a host on Symphony's own
  listener on its network stays there, and so does one on the tailnet: it reaches the same name and
  port as the Funnel address, but through Serve, which `Tailscale-Funnel-Request` tells apart (Tailscale
  sets it on every Funnel request and strips one a client sent: `addTailscaleIdentityHeaders`, ipn/ipnlocal/serve.go); it is kept as `tailnet:<name>`. The name each host last connected at is kept on the host
  (`reached_at`, first the name and port it enrolled at, known to `Address` at once), so after a restart a host not heard from since
  is moved by it; a host Symphony keeps none of (enrolled before names were kept; but this Mac's own
  machine) is waited for and told nothing until it connects: at an old public name it is moved, anywhere
  else (the tailnet, the listener) it stays. The agent stores it as its `config/url`, acks, and reconnects there
  at once (`host_agent/internal/agent/address.go`); the `Host` header its stream comes with
  (`Address.host_reached/3`) confirms it. No host is left on a dead address, and none needs a hand: the
  old address stays up for every host still waiting. A host offline during the switch reconnects at the
  old name when it comes back, and is sent `agent.address` again then. A host whose agent declines it (an
  agent too old to know the command) is brought up to date at once through the agent update path
  (`AgentUpdate.after_report/1`, the same `agent.update` as any build change, sent when it holds no run);
  the updated agent reconnects at the old name and is sent it again. Only a host silent for 7 days no
  longer holds the old address up: it is named (`skipped`, `gone`) and enrols again. The hosts are
  `moving` until every other one has connected at the new name; those that haven't within 3 minutes are
  named on the address, looked at again every 3 minutes, and still move when they connect.
  Then the old address is taken down, unless a consumer didn't move: it stays `retiring` and choosing the
  new address again retries. A failure moves nothing: the record is `failed` with the cause (`No DNS
  record yet`, `DNS points elsewhere`, `TLS refused`, `Health answered 502`, `Tunnel not connected`,
  `Funnel off`), and what the switch made (`created`: the tunnel, the DNS record, or the content a CNAME
  it changed, as found: content, proxied, comment and TTL) is deleted or put back; what couldn't be is
  named in `left_behind` with Cloudflare's answer (`cleanup_error`) and deleted later. Something already
  gone (a 404, a deleted zone, a domain account removed from Symphony) counts as deleted; after 5 refused
  tries Symphony stops (`cleanup_stopped`) and the row says what to delete in Cloudflare.
- **DNS caches:** a consumer that resolved a name keeps its answer for the record's TTL. The old address
  is never one of those: it stays up until every consumer is seen at the new one (each host connecting
  there), or was moved by its API (GitHub's and Linear's hooks), so a cached answer for the old name still
  reaches Symphony. The new name was cached by no one when it is new to DNS, answers with Cloudflare's own
  addresses (which route by name) when it was already proxied, and is waited on for its TTL when it
  pointed elsewhere unproxied, the one case a cached answer would send a consumer to the old target. That
  wait (the TTL, at most 5 minutes) is a timer of `Address`, not a sleeping task: the live address is
  looked after meanwhile (a connector that stops, a network change), and no other switch starts. When
  it ends, the new address is checked from outside again before anyone moves.
- **A network change is a trigger:** when this machine's network changes, Symphony looks at every live
  address at once: one that reports no failure and answers from outside is left as it is, any other is
  brought back, a failed switch's leftovers are deleted (as the retry it replaces would have), and the
  retry's wait starts over. Changes within 2 s are one, and one look follows
  another no sooner than 30 s after it, so a busy network never becomes a stream of Cloudflare writes.
  `NetworkWatch` reads the OS's monitor (`route -n monitor` on a Mac, so a Mac running Symphony without
  the app has it, `ip monitor address route` on Linux) and counts only an address of the machine's own
  interfaces coming or going and the default route changing. Left out on a Mac: `awdl`, `llw`, `utun`, `ipsec`,
  `bridge`, `anpi`, `ap`, `gif`, `stf`, `lo` (AirDrop, Continuity, VPNs, the VMs' bridge) and every IPv6 address
  (`route` can't tell a daily-rotating privacy address from a lasting one; a new IPv6 network changes the IPv6
  default route, which counts). Left out on Linux: `docker`, `br-`, `veth`, `virbr`, `tailscale`, `wg`, `tun`,
  `cni`, `flannel`, `vxlan`, `lo` (containers, VMs, VPNs), link-local and `temporary` addresses; the loss of an
  address or route there before Symphony started counts. The app compares only the Mac's physical interfaces
  (Wi-Fi, wired, cellular, not the peer or virtual ones above) and the path's status: the Mac's routing socket also prints several `RTM_MISS` a
  second, which would make the trigger a poll. The monitor is killed when Symphony stops; on a Mac the app's `NWPathMonitor`
  (`NetworkChangeNotifier`) also sends `POST /api/v1/control/infrastructure/network_changed`, the same
  change, taken as one. The doubling wait below is only for a failure no new event follows.
- **At start, and until up:** a switch cut short is `failed`; the active and retiring addresses come up
  again on the port Symphony listens on (Funnel again, or the connector run from the stored token and then
  the ingress put again), and the hosts the active address waits for are sent `agent.address` again.
  Whatever didn't come back, and every failed switch's leftovers (a switch from before ids were kept is
  found by its DNS record's comment), is tried again after 1 s, doubling up to 5 minutes. A restart of
  the `Tunnels` process runs every connector again.
- **Cloudflare's limits:** a host reaching Symphony through a tunnel passes Cloudflare, which refuses a
  request body over 100 MB and ends a request whose answer hasn't started within 100 s. Every transfer
  between a host and Symphony (command stream, agent posts, binary and runner downloads, reports with
  artifacts and transcripts, forwarded tools and their files, questions, git fetch and push) stays under
  both, whatever the address: the list and each one's limit is `RemoteRuns.TransferLimits`.
- **Runs in progress:** a remote run reports to the Run API address it was dispatched with (`api_url`):
  the address its host's command stream reached Symphony at when it isn't a public one
  (`Address.run_api_base/3`), so a host on the same network, this Mac's own VM among them, never goes out
  through Cloudflare.
  The runs going on another of Symphony's names are `moving` and keep that address up until each one
  ends (`Dispatcher.finish/1` tells `Address.run_ended/2`; a run that ended while Symphony was down is
  dropped at start). No timer: the old address goes down at the last run's end.

## Invariants

- **A record never holds a secret.** It holds a `*_secret_id`; the value lives in the encrypted store. No
  secret reaches a record, a ledger event, a log line or a process environment, a run's included
  (`SymphonyElixir.AgentEnv` passes a run an allowlist only).
- **A host knows no repository.** An environment references its host; "projects on a host" is a query over
  environments (`Infrastructure.repositories_on_host/1`).
- **A revision is immutable.** Environment revisions and host reports are append-only: `Store.insert/2`
  refuses an id the table holds, and `Store.update/4` and `Store.delete/2` refuse them.
- **A secret reaches a host only over the agent channel, and only its own.** The `user_data` carries the
  enrolment token and, with a tailnet, a single-use key, nothing else; the agent reads an application secret
  by name, and only one of an environment on its host.
- **OpenTofu creates provider resources only, and the agent applies manifests only.** OpenTofu never logs
  into a machine and never deploys; the agent never creates provider resources.
- **A deploy is a person's**, and so are a rollback and a removal. Nothing in Symphony starts one, and an agent has no tool for one.
- **No confirmation gate.** The author (a person in the app, or an agent through the control API) is the
  authority. What loses data confirms: an environment is removed by typing its name, which Symphony checks, and
  a rollback undoes migrations only when asked to. A save changes nothing that runs, and no deploy removes a
  volume. A save refuses another host once the environment is deployed: its data is there.
- **A credential check never leaks the credential.** The check reads it from the secret store, hands it to
  the driver, and keeps only the result, its reason and its time on the account and in its
  `infrastructure.*_account_checked` event.
- **Every write is a ledger event.** Each write through the context records a typed `infrastructure.*`
  event (`SymphonyElixir.TicketEvents.Types`) in the same transaction, on the infrastructure stream: the
  ticket events table, under its own key (`{:subject, :infrastructure}`, events carrying `issue_id`
  `infrastructure`), on no ticket. The Journal shows two of its types, `infrastructure.github_runners_failing`
  and `infrastructure.github_job_not_rerun`, and no other. `Infrastructure.events/0` reads it. Events
  carry ids and names, never a value. Nothing is written to a log file in its place.
- **A GitHub job's or runner's row that changes is a notice, not a ledger event.** Those rows move on several times
  per job, so their writes (`Store.write_with_notices/1`) keep no event: each job or runner row added or changed,
  and each queued job whose wait a look changed, sends `infrastructure.github_job_changed` (`github_job_id`,
  `repository_id`, `state`) or `infrastructure.github_runner_changed` (`runner_id`, `host_id`, `repository_id`,
  `state`) on the live channel only (`TicketEvents.notify/1`, issue id `infrastructure`), once the write committed, so
  an open Runs tab (`GET /api/v1/infrastructure/runs`) reads again at once. A write that changes nothing sends none.

## Secrets

Four kinds, one store: `provider_credential`, `enrolment_token`, `application_secret`, `opentofu_state`.

- The store is one AES-256-GCM file, `<state root>/infrastructure/secrets.enc` (the state root is
  `~/Library/Application Support/symphony`), written whole and renamed into place, mode 0600.
- Its key is a generic password in the macOS Keychain (service `Symphony infrastructure secrets`) on a
  Mac, and a file, `<state root>/infrastructure/secrets.key` (mode 0600, the key in hex), on any other
  machine (`Secrets.KeyFile`). The boot environment variable `SYMPHONY_SECRETS_KEY_SOURCE` (`keychain`
  or `file`) overrides that choice, read before the application starts in every environment but test
  (`SymphonyElixir.CLI`, and `config/runtime.exs` in a release); any other value stops the boot, saying so. The key is read once at
  boot by `Secrets.Store` and held only in that process's memory (redacted from its status), never
  logged.
- A key is made, at random, only while no store file exists. When the store file is there and its key is
  not (the Keychain item or the key file deleted), the store makes no new key and writes nothing: every
  call answers `:key_missing` ("Symphony's saved secrets were locked with a key it can no longer
  find."), and the file stays as it was. The new key reaches `security` on its standard input (`security -i`), never on a
  command line. A key source that fails or raises leaves the store unavailable (every call answers why)
  and the engine running. Tests configure `Secrets.MemoryKey` (`config/config.exs`) and never touch the
  Keychain.
- A secret's value and the rows that name it are kept together or not at all: when the row write fails,
  the value is taken back out of the store (or the id gets its previous value back).
- An enrolment token is single use and expires in an hour; it is the only secret cloud-init will carry. The
  agent trades it for its own credential, which Symphony keeps as a SHA-256 only.
- An application secret is named `<repository>/<environment>/<NAME>` (`storefront/staging/POSTGRES_PASSWORD`).
  The first deploy that needs one makes it (32 random bytes; for file storage two, `FILE_STORAGE_ACCESS_KEY_ID` and `FILE_STORAGE_SECRET_ACCESS_KEY`), once; a database taken over keeps its own. Only a
  host whose manifest names it reads it, over the agent channel (`agent_secret/2`); the agent writes it to the
  project's `secrets/` folder (its root's alone, 0700) as the file Compose mounts.
- Losing the Mac loses the store: an export the person keeps elsewhere is a later ticket.

## How to add a provider

A provider is a row, not code. Add it to `priv/infrastructure/seed.json` under `providers` (a host
provider) or `domain_providers`: its `id` (`prv_…`, `dpv_…`), `name`, `driver` (one that exists),
`role`, `credential_fields` (each `{"name", "secret"}`), `regions`, `sizes` with prices, and
`prices_as_of`. The seed writes rows whose id the table lacks, at every start, so a new row reaches an
existing store. Nothing in the context names a provider or branches on a driver.

## Drivers

A driver is the code that talks to one API family. A provider row names its driver (`driver`);
`Drivers.Driver.module/1` finds the module from that name out of a closed map (a name it lacks is an error,
never an atom made from the row). Each implements one behaviour (`drivers/driver.ex`): `check/1` (an
account's credential), `sizes/0`, `resources/1` (an OpenTofu module and its variables) and `user_data/1`
(cloud-init). Only `check/1` is built; the other three answer `{:error, :not_yet}`. The `tailscale`
driver adds `auth_key/1`, the key a machine joins the tailnet with.

What each check calls:

| Driver | Providers | Its check |
| --- | --- | --- |
| `magalu` | Magalu Cloud | `GET <api_url>/<first region>/compute/v1/availability-zones` with header `x-api-key` (`api_url` defaults to `https://api.magalu.cloud`) |
| `cloudstack` | Locaweb Cloud and every CloudStack cloud | `GET <api_url>?command=listZones&response=json&apikey=…&signature=…`, signed with the account's `secret_key` as CloudStack's developer guide says. The address is the provider row's `api_url`: a row without one is refused before any request. Locaweb's row has none yet; set it when its CloudStack address is known |
| `cloudflare` | Cloudflare | `GET <api_url>/user/tokens/verify` with `Authorization: Bearer`; a token that is `active` then lists `GET <api_url>/zones` (50 a page, at most 20 pages) and the check answers the zones' names (`api_url` defaults to `https://api.cloudflare.com/client/v4`) |
| `tailscale` | Tailscale (a network provider: `role` `network`) | `POST <api_url>/api/v2/oauth/token` with the account's OAuth client id and secret (`api_url` defaults to `https://api.tailscale.com`). A mint also calls `POST …/api/v2/tailnet/-/keys` for a single-use, pre-authorized key tagged `tag:symphony-host` (`auth_key/1`), which only the `user_data` carries |
| `none` | Owned | nothing to call: always ok |

The Magalu and Cloudflare paths follow the providers' public documentation; the first check with a real
account confirms them.

A check answers `{:ok, found}` or `{:refused, reason}`. The reason is a sentence built from the answer's
status only ("The API key was refused (401).", "The provider answered with an error (500).", "The
provider's answer could not be read."), or, with no answer, from how it failed and what was asked ("Cloudflare gave no
answer in 15 seconds when asked to check the API token."). A provider that cannot be
reached is a refusal, never a crash. Every request goes through `Driver.request/1` (Req, no retry, a
15-second timeout), which never returns, logs or inspects Req's exception or request: their headers hold
the credential.

## How to add a driver

1. Add `drivers/<name>.ex` implementing `Drivers.Driver`, and its name to the map in `driver.ex`.
2. Reach the provider only through `Driver.request/1`, and build a refusal with `Driver.refusal/2`,
   `Driver.unreachable/3` or `Driver.unreadable/0`, never from the request or the credentials.
3. Ship the fixture its tests read: its API's answers to its check (accepted, refused, and any page it
   follows) under `test/support/fixtures/infrastructure/drivers/<name>/`, with no real key, token or
   account id in them.
4. Test it under `test/symphony_elixir/infrastructure/drivers/` against `Req.Test` stubs answering from
   that fixture. Tests never call a real provider and never use a real key: in tests every driver
   request goes to the `Req.Test` plug named `SymphonyElixir.Infrastructure.Drivers.Driver`
   (`config/config.exs`), and a request with no stub is a refusal.

## Where things run

- **This module:** in the engine, on the Director's Mac. Its tables are in the main store (Mnesia); its
  secrets in the encrypted file under Application Support.
- **OpenTofu (later):** run by the engine with a module and variables; its state lives in the secret store,
  never in a file on disk.
- **The host agent:** a Go binary (`host_agent/`) on every host, installed by cloud-init as a systemd
  service. Every 30 seconds it pulls its manifest, writes each project under `/var/lib/symphony-agent/projects/`,
  runs `docker compose up -d --remove-orphans` and reports. A file the project no longer names (the secret
  of a service the environment dropped) is deleted once the project is up. A project the manifest dropped is taken down
  without `-v`: its volumes, an environment's data, stay. Only one named under the manifest's `removals` goes with them. `make host-agent` cross-compiles it into
  `host_agent/dist/`; `make release` copies it into the release's `priv/host_agent/`, which the engine serves.
- **A machine's agent:** the same binary, built for `windows/amd64`, as the `symphony-agent` Windows service
  with its tray icon (`fyne.io/systray`) and a read-only status page on `127.0.0.1:47100` only, which answers
  while Symphony doesn't. It drives Hyper-V through PowerShell (`host_agent/internal/hyperv`).
- **The Mac's machine agent:** the same binary, built for `darwin/arm64`, run in machine mode as the launchd
  job `com.tonypine.symphony.machine-agent` of the person's session, which Symphony writes and loads itself
  (`this_mac.ex`); it drives tart (`host_agent/internal/tart`) and runs the Mac's GitHub jobs in job VMs
  (`host_agent/internal/jobvm`).
- **The Mac app:** Settings › Infrastructure (`macos/Sources/SymphonyBarCore/InfrastructurePage.swift`) and the Repos page's Infrastructure section (`macos/Sources/SymphonyBarCore/RepoInfrastructure.swift`), reading
  through the read API and acting through the control API (see "Ways in").

## Pointers

- Design: [`docs/design/infrastructure.md`](../../../docs/design/infrastructure.md) (sections 3.1 entities,
  3.2 the scenario as rows, 3.4 secrets, 3.5 the codebase).
- Prototype: [`docs/design/prototypes/repos-infrastructure`](../../../docs/design/prototypes/repos-infrastructure/README.md).
- The host agent's code: [`host_agent/`](../../../host_agent) (`cmd/symphony-agent`, and `internal/` by
  concern: channel, manifest, apply, machine, state, agent; a machine's hyperv, status, tray, service).
