# Symphony infrastructure: design and MVP plan

Approved 2026-12-03 ("approve for now, this is the focus now"). This is the copy of the Notion design page
that runs can read; the Notion page is the record of the discussion. Decisions marked **Decided** were taken
in that conversation; **Open** items wait for a word. The prototype is at
[`prototypes/repos-infrastructure/`](prototypes/repos-infrastructure/README.md). What an environment is, how it is set up, rolled back and removed has
changed since (2026-12-17): the module's README (`lib/symphony_elixir/infrastructure/README.md`) says how it is now.

## 1. Intent

A repository added to Symphony gets its infrastructure the way it gets its Linear project: chosen, not
coded. The person picks a provider from a pool set up once in Settings, describes the environment the app
needs (which services, how big, which domain), and Symphony creates it, deploys to it when a person asks, and keeps
it healthy. Editing an environment is a page in the Director with big tiles and toggles, never a pull
request.

The MVP goes all the way: a repository with an environment is live at a URL, and a merge on it reaches that
URL without a person in the loop. The first live repository is **mayor-profile**, born empty inside Symphony
so its first ticket (the scaffold) is already watched as continuous deployment.

## 2. Decisions taken (2026-12-03)

| # | Decision | State |
| --- | --- | --- |
| D1 | Fixed service catalogue: the person composes from known services; no free-form resources | Decided |
| D2 | Drivers (the code that talks to one API family) live in Symphony's code; no plugin system | Decided |
| D3 | Mac app only at first; the engine stays platform-agnostic | Decided |
| D4 | The MVP ends at a live URL with deploys, not at "infra exists". A person presses Deploy; a merge deploys nothing by itself | Decided (deploys on merge dropped 2026-12-14) |
| D5 | First host provider: **Magalu Cloud** (Brazil, first-party OpenTofu provider). First domain provider: **Cloudflare** free tier | Decided |
| D6 | **Owned** is a host provider with no API: a machine the person booted from an Ubuntu cloud image with Symphony's cloud-init and enrolled. A test target, never production. Tony's Windows PC runs one in Hyper-V or VirtualBox | Decided |
| D7 | Hosts are **pull-based**: a Symphony host agent, installed by cloud-init, reconciles the host to the manifest Symphony publishes. No SSH-push deploys, no OpenTofu Docker provider. SSH is for a person's hand on a Mac's host VM (`symphony host ssh`), never for deploying or for changing what a host runs | Decided (SSH for diagnosis added 2026-12-15) |
| D8 | The host agent is written in **Go** (one static binary, cross-compiled, driving the `docker compose` CLI the host's packages install, so it needs no Docker SDK). Elixir stays the control plane; HTTP and JSON between them | Decided (the Docker SDK dropped 2026-12-05: Compose already does the convergence) |
| D9 | No confirmation gate on environment changes: the author (Tony in the UI, or an agent through the control API) is the authority. Only a step that loses data confirms, in the Save sheet, naming the data. The Inbox never enters | Decided |
| D10 | Edge protection and edge caching are properties of the domain and of the api service, not services. Redis is a real v1 service, absent by default, present when the app declares it | Decided |
| D11 | mayor-profile: monorepo, `packages/core` shared by `apps/site`, `apps/api`, `apps/worker`; Next.js with ISR; BullMQ on redis; environment site + api + worker + postgres + redis | Decided |
| D12 | **Providers are data.** A `providers` table holds each company's offering (name, credential fields, regions, sizes, dated prices) and names its `driver`; code knows only the schema and the drivers | Decided |
| D13 | A domain provider (Cloudflare) is a different entity from a host provider: it owns zones, tunnels and purges, never machines. Two lists on Settings › Infrastructure: Hosts and Domains | Decided |
| D14 | A host knows no repository. An environment references its host; "projects on this host" is a query | Decided |
| D15 | Names: **environment** (not "shape"), **host manifest** (what a host must run), **driver** (code) and **provider** (data). Every table carries `id`, `created_at`, `updated_at`; revisions and reports are append-only | Decided |
| D16 | The module ships a README at its boundary, not agent-protected: agents edit it as they change the module, and a Grooming check on every ticket touching the module keeps it true | Decided |
| D17 | Cost in the plan preview: the provider row's dated prices ("list price on 2026-12-03"). No known Magalu pricing API; verify when the Magalu driver ticket is written | Open |
| D19 | The agent channel reaches the Mac over the person's **tailnet**: Tailscale Serve publishes `/agent` to the tailnet only, never to the internet. Tailscale is a provider with `role` `network`, listed under Networks on Settings › Infrastructure; with its account (an OAuth client), each enrolment mints a single-use key the machine joins with. No domain is needed | Decided 2026-12-05 |
| D20 | Tailscale is no longer required. With no configured address (`SYMPHONY_AGENT_URL`) and no tailnet name, hosts reach Symphony's own HTTPS listener (`HostsListener`, port 4443) on the machine's network address; it serves `/agent`, `/join` and `/run-api` only, under a server certificate Symphony's own CA signs (kept in its state, `hosts-tls/`). An enrolment at that address carries the CA, which the installer writes to `/etc/symphony-agent/ca.pem`; a public name with a public certificate (behind Cloudflare) carries none: the CA goes only with an address the listener's certificate names, on its port. A Windows installer from `/join` carries the CA before its address (`SYMPHONY-CA` block) and writes it to the agent's `ca.pem`; `/join` shows its SHA-256 and serves it (`/join/ca.pem`) | Decided 2026-12-10 |
| D18 | Phase 7 of the roadmap: the host agent is the seed of the general daemon (option c there). Its "Elixir release in runner mode" line changes to Go for the host side | Open: confirm the roadmap edit |

## 3. The model

### 3.1 Entities

Code knows the schema and the drivers. Everything else is a row.

| Entity | Table | One sentence |
| --- | --- | --- |
| Provider | `providers` | one company's offering of hosts: name, `driver`, credential fields, regions, sizes with dated prices. Owned is a row with driver `none` |
| Provider account | `provider_accounts` | our credentials at one provider, and the last credential check |
| Domain provider | `domain_providers` | one company that owns DNS, tunnels and cache purges (Cloudflare) |
| Domain provider account | `domain_provider_accounts` | our credentials there, and the zones it sees |
| Host | `hosts` | a machine the agent runs on: who created it, region, size, ingress mode, the provider's resource ids, the agent's credential and last report |
| Environment | `environments` | where one repository runs: its host, its current and applied revision, its status (production, staging) |
| Environment revision | `environment_revisions` | immutable: the services with sizes, the domain with its domain account, the rollout rule |
| Host manifest | `host_manifests` | what one host must run, rendered from the revisions on it: compose file, Caddyfile, image digests, secret names, health URLs |
| Host report | `host_reports` | what the agent said on one loop: manifest applied, each service's health, the machine's use |
| Secret | `secrets` | the store's index (kind, owner); values live only in the encrypted store |

Drivers, the code: `magalu`, `cloudstack` (Locaweb and every CloudStack cloud), `cloudflare`, `none`. A
driver implements one behaviour: `check/1`, `sizes/0`, `resources/1` (an OpenTofu module and its
variables), `user_data/1` (cloud-init).

### 3.2 The scenario, as rows

Magalu and Locaweb accounts, a Cloudflare account, and the Windows VM enrolled under Owned. mayor-profile's
production runs on the Magalu host; its staging on the VM.

```json
"providers": [
  { "id": "prv_magalu",  "name": "Magalu Cloud",  "driver": "magalu",     "role": "host",
    "credential_fields": [{ "name": "api_key", "secret": true }],
    "regions": ["br-se1", "br-ne1"],
    "sizes": [{ "id": "cloud-bs1.small", "vcpu": 2, "ram_gb": 4, "disk_gb": 50, "price_brl_per_month": 103.0 }],
    "prices_as_of": "2026-12-03", "created_at": "…", "updated_at": "…" },
  { "id": "prv_locaweb", "name": "Locaweb Cloud", "driver": "cloudstack", "role": "host",
    "credential_fields": [{ "name": "api_key", "secret": true }, { "name": "secret_key", "secret": true }],
    "regions": ["sao-paulo"], "sizes": [ "…" ], "prices_as_of": "2026-12-03", "created_at": "…", "updated_at": "…" },
  { "id": "prv_owned",   "name": "Owned",         "driver": "none",       "role": "host",
    "credential_fields": [], "regions": [], "sizes": [], "created_at": "…", "updated_at": "…" }
],
"domain_providers": [
  { "id": "dpv_cloudflare", "name": "Cloudflare", "driver": "cloudflare",
    "credential_fields": [{ "name": "api_token", "secret": true }], "created_at": "…", "updated_at": "…" }
]
```

```json
"provider_accounts": [
  { "id": "pac_01M8X6A", "provider_id": "prv_magalu",  "name": "Magalu · main",      "default_region": "br-se1",
    "credential_secret_id": "sec_01M8X6B", "credential_check": "ok",
    "credential_checked_at": "2026-12-03T06:10:02Z", "created_at": "…", "updated_at": "…" },
  { "id": "pac_01M8X6C", "provider_id": "prv_locaweb", "name": "Locaweb · tonypine", "default_region": "sao-paulo",
    "credential_secret_id": "sec_01M8X6D", "credential_check": "refused",
    "credential_check_reason": "The API key was refused (401).", "credential_checked_at": "…", "created_at": "…", "updated_at": "…" },
  { "id": "pac_owned",   "provider_id": "prv_owned",   "name": "Owned", "credential_secret_id": null, "created_at": "…", "updated_at": "…" }
],
"domain_provider_accounts": [
  { "id": "dpa_01M8X6E", "domain_provider_id": "dpv_cloudflare", "name": "Cloudflare · tonypine",
    "credential_secret_id": "sec_01M8X6F", "credential_check": "ok", "credential_checked_at": "…",
    "zones": ["mayor.com.br", "cycle.app"], "created_at": "…", "updated_at": "…" }
]
```

```json
"hosts": [
  { "id": "hst_01M8X6G", "name": "br-se1-a", "provider_account_id": "pac_01M8X6A", "created_by": "symphony",
    "region": "br-se1", "size_id": "cloud-bs1.small", "ingress_mode": "public_ip", "public_ip": "201.23.4.5",
    "provider_resource_ids": { "instance": "inst-9f2a", "security_group": "sg-11c" },
    "opentofu_state_secret_id": "sec_01M8X6H",
    "agent_credential_id": "agc_01M8X6I", "agent_version": "0.1.4",
    "last_reported_at": "2026-12-03T06:14:30Z",
    "last_report": { "vcpu": 2, "ram_gb": 4, "disk_gb": 50, "cpu_percent": 12, "ram_used_mb": 1480, "disk_used_gb": 9.2 },
    "created_at": "…", "updated_at": "…" },
  { "id": "hst_01M8X6M", "name": "windows-vm", "provider_account_id": "pac_owned", "created_by": "person",
    "region": null, "size_id": null, "ingress_mode": "tunnel", "public_ip": null,
    "provider_resource_ids": null, "opentofu_state_secret_id": null,
    "enrolled_at": "2026-12-03T01:40:11Z", "agent_credential_id": "agc_01M8X6O", "agent_version": "0.1.4",
    "last_reported_at": "…", "last_report": { "vcpu": 4, "ram_gb": 8, "disk_gb": 80, "cpu_percent": 1, "ram_used_mb": 650, "disk_used_gb": 4.0 },
    "created_at": "…", "updated_at": "…" }
]
```

An Owned host carries no size: the agent reports what the machine is, where Magalu's was chosen. OpenTofu
resources hang off a host (machine resources) or off an environment's domain (DNS, tunnel), never both.

```json
"environments": [
  { "id": "env_01M8X6R", "repository_id": "rep_mayor", "name": "production", "host_id": "hst_01M8X6G",
    "current_revision_id": "enr_01M8X6S", "applied_revision_id": "enr_01M8X6S", "status": "live",
    "created_at": "…", "updated_at": "…" },
  { "id": "env_01M8X6T", "repository_id": "rep_mayor", "name": "staging",    "host_id": "hst_01M8X6M",
    "current_revision_id": "enr_01M8X6U", "applied_revision_id": "enr_01M8X6U", "status": "live",
    "created_at": "…", "updated_at": "…" }
],
"environment_revisions": [
  { "id": "enr_01M8X6S", "environment_id": "env_01M8X6R", "number": 3, "saved_by": "tony",
    "services": { "site": { "size": "s" }, "api": { "size": "s", "public_cache": true },
                  "worker": { "size": "s" }, "postgres": { "disk_gb": 20 }, "redis": {} },
    "domain": { "name": "mayor.com.br", "domain_provider_account_id": "dpa_01M8X6E", "proxied": true,
                "opentofu_state_secret_id": "sec_01M8X6Q" },
    "rollout": { "health_path": "/healthz", "drain_seconds": 15 },
    "created_at": "2026-12-03T06:12:40Z" }
]
```

A service that is absent is off; there is no `on` flag.

```json
"host_manifests": [
  { "id": "hmf_01M8X6V", "host_id": "hst_01M8X6G", "environment_revision_ids": ["enr_01M8X6S"],
    "deploy_tree_id": "8c1f…",
    "files": { "compose.yml": "…", "Caddyfile": "…" },
    "images": { "site": "ghcr.io/…/site@sha256:…", "api": "…", "worker": "…" },
    "secret_names": ["mayor-profile/DATABASE_URL", "mayor-profile/REDIS_URL"],
    "health_urls": { "site": "http://site:3000/healthz", "api": "http://api:4000/healthz" },
    "created_at": "…" }
],
"host_reports": [
  { "id": "hrp_…", "host_id": "hst_01M8X6G", "host_manifest_id": "hmf_01M8X6V", "status": "live",
    "services": { "site": "healthy", "api": "healthy", "worker": "running", "postgres": "healthy", "redis": "healthy" },
    "created_at": "2026-12-03T06:14:30Z" }
],
"secrets": [
  { "id": "sec_01M8X6B", "kind": "provider_credential", "owner_id": "pac_01M8X6A", "created_at": "…", "updated_at": "…" },
  { "id": "sec_01M8X6P", "kind": "application_secret",  "name": "mayor-profile/DATABASE_URL", "created_at": "…", "updated_at": "…" }
]
```

### 3.3 The catalogue (v1)

| Service | What it is | Built in, not a choice |
| --- | --- | --- |
| site | Next.js server, ISR cache on local disk | cluster mode (one process per core); Cloudflare caches HTML for a short time; a publish purges both layers |
| api | Node service | cluster mode; a DB pool; public responses cached at the edge (`Cache-Control: s-maxage`), on by default |
| worker | background jobs from the same codebase | no public port |
| postgres | one instance, a database per environment | nightly dump to the host's disk; retention 7 days |
| redis | one instance | absent by default; present when the app declares it |
| file-storage | one S3-compatible server (VersityGW), one bucket | absent by default; present when the app declares it; its disk is reserved up to its size limit |

Properties, not services: **domain** (the domain account, proxied by default, purge on deploy) and
**rollout** (health path, how long the old container drains).

**File storage: the server and its limits.** The server is VersityGW on plain files. It was chosen because it can sync a
write to the disk before it answers and keeps each object as an ordinary file. The others looked at: MinIO is archived and has no public image, Garage
can't promise that an acknowledged write survives a power cut on one node, and SeaweedFS syncs only once it is told to
after its start. What follows from it:

- **What was proved** (v1.12.0, a Linux VM on arm64, 2026-12-26): seven power cuts during uploads, with 1,296 of 1,296
  acknowledged objects present and none corrupt. With the sync switched off (`VGW_FSYNC`) every acknowledged object was lost.
  Not proved: a power cut of the physical host, and amd64 in that rehearsal. It takes about 12 MiB of memory idle.
- **Its disk is reserved.** The whole size limit (5 GB unless the environment says another) is taken from the host's
  disk at the first deploy, so a full host can't break a write that fits the limit. The VMs of GitHub jobs size
  their disks from what is free, so each file storage on their machine leaves them less.
- **A full store refuses writes and nothing else.** The app gets HTTP 507 `InsufficientStorage`; what is stored still
  reads, and the database beside it goes on writing.
- **An upload in parts that was cut short stays on the disk** and counts against the limit until the client aborts it.
  The server (1.12.0) never ends one by itself: it has no expiry setting and no lifecycle rules. The app aborts its
  own (`ListMultipartUploads`, `AbortMultipartUpload`).
- **While a site moves its storage refuses writes** with 403 `AccessDenied`, the server's read-only mode.
- **Its keys stay the same for the life of the environment**, also on a move: the bucket belongs to the access key's name.
- **A limit only grows.** A smaller one is refused at save: shrinking a disk in use risks the files.
- **Its keys are visible to root on the host.** The server takes them only from its environment, which its start fills
  from the secret files: they are in no compose file and not in `docker inspect`, but the host's root can read them from the
  process.
- **No presigned address for a browser.** The server is on the environment's own network only; the app serves the files.
- **255 parts in an upload.** Clients choose larger parts for large files: parts of 5 MB stop at about 1.2 GB, and the
  server's error then says, wrongly, "between 1 and 10000".
- **No way back to a release before it** once an environment uses it: that Symphony does not know the service.

### 3.4 Secrets

Four classes, none in a record and none in an environment variable. Records hold only a `*_secret_id`.

1. **Provider credentials** (Magalu key, Cloudflare token). Typed once in the app's add sheet, sent over
   the control API, kept in Symphony's own store: an encrypted file under Application Support, its key in
   the macOS Keychain, read at boot into memory. This is the per-machine store Phase 7 step 4 of the
   roadmap already asks for; this work builds its first version.
2. **Enrolment token**: single use, expires in an hour, the only secret cloud-init ever carries. The agent
   trades it for its own credential, kept on the host's disk (0600) and as a hash in Symphony.
3. **Application secrets**: the DB password, the redis password and the file storage's two keys, generated by Symphony
   at first provision, and the values a person sets for an environment (`<repo>/<environment>/variables/<NAME>`, write-only), kept in the store, fetched by the agent over its channel at every apply, never
   written to cloud-init, compose files or the ledger. Generated when the host's manifest first needs them;
   the agent fetches them when its manifest changes, or when a file is missing. The compose file references
   them by name; the agent writes each as the file Compose mounts, in a folder only root reads (0700).
4. **OpenTofu state**, which contains secrets (the tunnel token among them): one state per host and per
   domain, in the same store, never a file on disk.

Consequences: an environment revision is reproducible without any secret (secrets join only at apply), and
losing the Mac loses the store, so the store needs an export the person keeps elsewhere (a Settings-level
step in a later ticket).

### 3.5 The codebase

One context module with a public API, entity modules under it, drivers isolated, and the control API and
the agent tools as thin callers of the same functions.

```txt
lib/symphony_elixir/infrastructure.ex                 public API, the only module callers use
lib/symphony_elixir/infrastructure/
  README.md                     the boundary document (D16)
  provider.ex                   catalog row: name, driver, role, credential_fields, regions, sizes
  provider_account.ex           our credentials at a provider; check/1
  domain_provider.ex
  domain_provider_account.ex
  host.ex                       a machine; enrol/2, last_report
  environment.ex                a repository's environment: host, current and applied revision
  environment_revision.ex       services, domain, rollout; immutable
  host_manifest.ex              rendered from the revisions on a host; render/1
  host_report.ex                what the agent said
  secret.ex                     the store's index; the store itself in secrets/
  plan.ex                       desired vs known → steps; apply/1
  drivers/
    driver.ex                   the behaviour: check/1, sizes/0, resources/1, user_data/1
    magalu.ex  cloudstack.ex  cloudflare.ex  none.ex
  opentofu.ex                   runs tofu with a module and variables, state in the secret store
  cloud_init.ex                 renders user-data
  compose.ex                    renders compose.yml and the Caddyfile from an environment revision
  agent_channel.ex              enrolment, heartbeat, manifest fetch, secret fetch, reports
```

**Public API** (`SymphonyElixir.Infrastructure`), every write a ledger event:

| Area | Functions |
| --- | --- |
| providers | `list_providers/0`, `list_domain_providers/0` |
| accounts | `add_provider_account/2`, `check_provider_account/1`, `remove_provider_account/1`, the same for domain accounts |
| hosts | `list_hosts/0`, `create_host/2`, `mint_enrolment_token/1`, `enrol_host/2`, `report_host/2` |
| environments | `list_environments/1` (by repository), `EnvironmentDraft.check/1`, `EnvironmentDraft.save/2`, `EnvironmentRemoval.start/2` |
| deploy | `plan_deploy/3`, `start_deploy/2` (environment, commit); `Adoption.read/2`, `Adoption.adopt/3` |
| manifests | `manifest_for_host/1` (what the agent fetches) |
| secrets | `put_secret/3`, `secret_names_for_host/1`; values only over the agent channel |

**Control API**: `GET /api/v1/infrastructure/{providers,hosts,environments}` and
`POST /api/v1/control/infrastructure/{provider_accounts,hosts/enrol,environments,environments/:id/deploy,environments/:id/undo/end,environments/:id/remove,environments/:id/adoption}`,
each one function above. The Mac pages read the first and act through the second.

**Agent tools**, so a Conductor or any agent can do on its ticket what the person does in the UI:
`infrastructure_list_hosts`, `infrastructure_get_environment`, `infrastructure_save_environment`,
`infrastructure_status`. The same functions, scoped to the ticket's repository. No tool deploys: a deploy is a
person's.

**The host agent's endpoints**, apart from the control API because the caller is a machine:
`POST /agent/enrol`, `GET /agent/manifest`, `GET /agent/secrets?name=`, `POST /agent/report`, and the
host's command stream (`GET /agent/commands`, server-sent events of `run.start`, `run.stop`, `run.remove`, `run.steer`
and `answer`, a machine's `vm.restart`, `vm.recreate`, `vm.reconfigure`, `vm.stop` and `vm.start` for the VM each names, any agent's `agent.update`, each acked by `POST /agent/commands/:id/ack` or declined with a reason by `POST /agent/commands/:id/decline`), authenticated by the agent credential, and `GET /agent/binary/:arch`, the agent itself (`amd64`, `arm64`, `darwin-arm64`, `windows-amd64`); reachable only over the tailnet
(D19). A run's secrets are read as `GET /agent/secrets?name=&run_id=`. The report carries the host's
`capacity` (`slots_total`: the places tickets may take by the limits a person set on the host, else the configured maximum, no more than one per 2 CPUs and per 4 GB;
`slots_used`: tickets with a run going on the host, one its agent is starting or whose runner is not gone; `places_by_runs`: true from an agent that counts them so, and never a sandbox folder as a place held; `sandboxes`: every sandbox folder on the host, by name, which Symphony reads to remove the ones of tickets that ended (`RemoteRuns.SandboxRemoval`); `memory_available_mb`), and the agent's build (`agent_digest`, `agent_arch`): a
build that is not the one Symphony serves gets `agent.update` once the host holds no run going (a run waiting on a person's answer keeps its place, and does not hold an update back; nor do the runs of a machine's host VMs hold the machine's), and the agent
swaps its own program and exits for its service manager to start the new one
(`lib/symphony_elixir/infrastructure/README.md`, The agent's own build).

**A machine and its host VM.** A Windows PC joins as a machine (`kind` `machine`) from an onboarding page:
a person opens Symphony's `/join` on it (tailnet only), downloads the unsigned installer
(`GET /join/windows/installer.exe`, which carries Symphony's address and no secret), runs it, and types the
pairing code Settings › Infrastructure shows (Add a machine…: 8 characters, `XXXX-XXXX`, 10 minutes, one use,
never in a URL or a log line) into the agent's setup page on `127.0.0.1` (`POST /agent/pairing`). Five wrong
codes from one address refuse it for 10 minutes. The page then asks for the host VM's settings (cores, memory,
disk; 2 cores, 4 GB and 20 GB stay free for the machine, the disk only grows), changed later there or from
the Mac app through one write path (`change_host_vm_settings/3`, a `person.action` with `by` `mac_app` or
`machine_page`); Symphony sends `vm.reconfigure` once the host VM holds no run. Its agent is a Windows
service that owns its Hyper-V host VMs (one or several, each a host of its own), built from the pinned Ubuntu cloud image with the cloud-init of
`POST /agent/host_vm/enrolment`, on its own internal switch with a fixed /24 (`192.168.231.0/24`, guest `.10`)
and NAT, started with Windows. A second switch of the same name is removed, the one with the gateway address kept. A recreate
has the network, the image and the enrolment ready before it removes the old VM, trying for two minutes beyond the image's download; if it can't, the old
VM stays and the recreate says why. The VM's agent enrols the VM's own host row (`machine_id` set), which takes
runs; the machine takes none. The machine reports the VM's state; Symphony decides recovery from those reports:
a host VM silent past 180 s while its machine reports, counted from when Symphony could hear the machine, is restarted
(`vm.restart`: a guest that answers shuts down by itself first), still silent 480 s later
recreated once (`vm.recreate`, its sandboxes recorded lost), then left until it reports. One with more than runs on
it, an environment or any container or volume its agent reports, or of which Symphony can't tell, is never recreated by
Symphony: it reads `Silent after restart`, and a person's Recreate must confirm what it erases. The agent asks for
Symphony's yes right before it removes a VM, whoever asked for the recreate, and replaces by itself only a VM or a
disk it noted it was making. Each step is on the
host's ledger, a step the machine could not carry out comes back with its next report and is recorded there
too, and the host reads `Restarting host`, `Recreating host`, `Restart failed`, `Recreate failed` or
`Machine offline`. The Director's Restart and Recreate are Director moves (audit record and `person.action`).
The VM's folder is locked down to SYSTEM and administrators, and its cloud-init seed (enrolment token,
tailnet key) is deleted once the host has reported. A tray icon and a
read-only status page on 127.0.0.1 show the machine's own view, Symphony unreachable included.

The Mac Symphony runs on is a machine as well, without the pairing step: Symphony enrols it itself at start
and runs its agent as a launchd job of the person's session; the machine is found again by the Mac's
hardware UUID, so the Mac is never two machines, and `SYMPHONY_THIS_MAC=off` turns all of it off. Its host VM is a macOS guest in tart, cloned
from a macOS image and provisioned through tart's guest agent with the script `POST /agent/host_vm/enrolment`
answers for `platform` `macos`, with a screen that can be 2560x1440 (set when it is made, reconfigured or restarted; the provisioning removes the 1024x768 the image saved, so macOS takes that size from its first restart, and a desktop job or UI session on a smaller screen is refused, `macuser/screen.go`). It shows in Settings › Infrastructure with the same row, settings, status,
Restart and Recreate, and Symphony decides its recovery the same way.

**A person's way in, on a Mac's host VM** (`symphony host ssh <host> [-- command…]`). Symphony keeps one ed25519 key
(`<state root>/operator-ssh`, 0700, the key 0600), made the first time a macOS host VM is provisioned; only
its public half leaves, in the provisioning script. The script's `symphony-agent provision-operator` makes the
hidden user `symphony-operator` (no password, that key only, root through sudo), replaces, once, the SSH
host keys every VM of the image shares, has sshd take public keys only, from every user (the image's admin has
a known password), and turns Remote Login on; a failed step fails the provisioning. The VM's agent reports its SSH
host key, which Symphony pins, so a recreated VM needs no trust on first use. While a VM is replaced the old one's agent
still reports: its access counts for nothing until the agent the new script's token enrols reports its own, or until an
agent of the host's that started after the script was minted does (a recreate that failed kept the old VM, which started again).
No agent run on the Mac may read that key, or any credential in the state root that leads to it (`SymphonyElixir.StateSecrets`). Each session's start (who, the
command) is on the infrastructure ledger before ssh runs, and its exit status after; a launcher that is killed records no end, so a session without one may be open
or over. A VM made before this has
no such user: recreate it.

**On a Linux host** the same words run one command, as root, in the host itself and not in a sandbox:
`symphony host ssh <host> [--timeout 45m] -- <command>`. The host sits behind its machine's NAT and takes no
connection, so nothing is opened to it: the command goes down the agent's own command stream (`host.command`) and its
standard input, output and errors go over the agent channel, through Symphony, to the person's terminal, with the
command's exit status as the CLI's (`HostCommand`, `host_agent/internal/hostcommand`; the terminal's end is the agent's
`carry-host-command`, `host_agent/internal/hostcommandcli`, which the launcher runs). Only the control token starts
one; no run, tool or Conductor has a way to. Requests are short and can be sent again, so a dropped connection loses and repeats nothing,
and each side waits for the other to have room. A command is claimed once by the agent, so it never runs twice. Its
process group is ended (SIGTERM, SIGKILL 5 s later) at its time limit (30 minutes unless given, a day at most; one that
ended by itself before it keeps its status and all its output, however slowly the person reads), when the
CLI is interrupted or not heard for 15 s, when the agent can't reach Symphony for a minute, and when the agent stops; the
person then reads why, and that part of the work may be done. On a host with systemd each command runs in a
scope of its own, beside the agent's service and described in the journal by its session id, never its text: one the kernel kills for memory leaves the agent up, and what a command left in the
background outlives the agent's restarts (not the host's: what must survive that is a container or a unit). An agent that died with a
command running ends it when it starts; should it never start, the command's own parent on the host
(`symphony-agent bound-host-command`) kills the group 10 s past the limit, and leaves alone what a command that ended left
running. Killed itself, as when the host runs out of memory, it takes the command with it: the agent ends the group. A command Symphony can't start is refused and its session ended on the ledger, as one that did not run. An update of the agent waits for the
commands going. The ledger holds who, when, the command's text, its exit status and why it was ended, and nothing of its input or
output: a secret goes in on standard input, never in the command. There is no shell: asking for one is refused, as is an agent from before this.

`symphony host screenshot <host> [file.png]` keeps a picture of a Mac's host VM's desktop: the agent's own command
(`symphony-agent screenshot`) over the same session, recorded the same way. It raises no prompt: macOS asks once more, beyond the
Screen Recording grant, before a capture without its window picker, and the provisioning writes its record of having asked
(`ScreenCaptureApprovals.plist`, `macuser/desktopprovisioning.go`) before the desktop user's first login. A VM made before
this is refused (recreate it). The provisioning also gives the desktop user a plain dark grey wallpaper, so a picture of the screen
holds the app and nothing else: 0.3 MB, against 19 MB with macOS's own.

**What a VM uses** (`host_agent/internal/vmusage`, `SymphonyElixir.Infrastructure.VmUsage`). Every agent reads the whole of its
system each second (CPU, memory less the file cache, swap, disk) and its processes each five, for as long as it runs. A process
is the work's (a run's, a GitHub job's or a site's own), what serves it (the agent, the runner, the build tools: the list in
`attribution.go`) or everything else, of which the five that use most CPU and the five that hold most memory are named. Processes
are read with `powermetrics` in a macOS VM, whose agent is root, with `top` on a physical Mac, whose agent is not, and from
`/proc` and the cgroups on Linux; Windows gives the machine's figures alone. On Linux each run's and each GitHub job's use is
read apart (`work_items`), from the same cgroups the work's sum is: the agent knows whose a container is by its labels
(`symphony.ticket`, a run's sandbox and its app services, and `symphony.github-runner`), and asks Docker only when a container is
new. All the work of a ticket's VM is its run's, and that of a job VM its GitHub job's while it has one; two in one job VM, and
the runs of a macOS host VM, are not told apart. What the items leave of the work is a site's, or a sandbox's kept with no run. A Mac's agent reads each VM it made with its own
program inside it (`symphony-agent read-usage`, through `tart exec`), so a ticket's and a job's VM need no agent. A report every
30 s carries the minutes that are over, and the agent keeps two hours of them while Symphony is away. The limits are fixed: a
warning begins at 5 minutes of over a core of everything else, or with no work, or of swapping, and at 10 of a full CPU, and
ends after 5 that are not so; a physical machine has none, since its owner works on it. A size is advised from the 30 days its
kind of VM had the size it has now, once 300 minutes of work were seen. Before a job VM is deleted the agent takes the
diagnostics macOS wrote in it (`/Library/Logs/DiagnosticReports/*.diag`), waiting 10 s for them at most.

**Sandboxes on a host** (`host_agent/internal/sandbox`): one per ticket (`<repo_key>-<issue_id>`), kept
across its runs, one runner per run. `run.start` (`spec`, `run_token`) makes the sandbox or finds it and
starts the runner with only the run token and the secrets the spec and the manifest name in its
environment; `run.stop` stops the runner and keeps the sandbox; `run.remove` deletes it; an `answer` goes
to the runner's control socket once per question. The runner is the release of the run's runner tree
(`BuildInfo.runner_tree/0`), the same way on every host kind: `run.start` carries `runner` (`tree`,
`platform`, and the SHA-256 of the one tarball of the host's reported `platform`), the agent downloads it
from Symphony (`GET /agent/runner/<tree>/<platform>`, its own credential), checks it, and unpacks it once
per tree into its runner cache (`host_agent/internal/runnerrelease`), checking the cache against the
digest again at each use. Claude Code is fetched the same way, by the same code path: Symphony pins one
version (`SymphonyElixir.ClaudeCode.Release`), `run.start` carries `claude_code` (`version`, `platform`,
`sha256`), and the agent downloads Anthropic's native binary for its platform
(`downloads.claude.ai/claude-code-releases/<version>/<platform>/claude`, the SHA-256 Anthropic publishes
in that version's `manifest.json`), checks it and caches it by version beside the runners
(`claude-code-<version>`), on the runner's `PATH` after the runner's own `bin`. Every download stops after
60 s without a byte, and so does an image pull without progress (`host_agent/internal/download`). A version the host could not fetch is reported in
The agent fetches the pinned version ahead of its runs, at startup and whenever a report's answer
names another pin (`claude_code`), and reports how it stands at once (`capacity.claude_code`:
`fetching`, `ready`, `retrying` with the error and `next_attempt_at`, or `mismatch`); a failed fetch is
retried from 30 s, doubling up to 10 min, and a checksum mismatch is not retried until another version
is pinned. Symphony holds a run until its host reports the pinned version `ready` (`No Claude Code`,
with what the host said; `Claude Code checksum mismatch`), and the hold lifts at the report that says
it is. After each start the agent drops the trees, Claude Code versions and
run images no sandbox's latest run names. Symphony holds a dispatch while it has no tarball of its build
for the host's platform: a release carries all three (one that lacks it holds `No runner in this build`,
"Update Symphony"), and a build from a source checkout builds the one it lacks itself
(`SymphonyElixir.Infrastructure.RunnerBuild`: `scripts/build-runner.sh <platform>` into `_build/runner-dist`,
one build per runner tree and platform), holding `Building the runner` while it runs and `Runner build
failed` once it fails, in a plain sentence (uncommitted changes in the checkout, Docker not running, past
its 20-minute deadline, when its whole process group is killed, or "see the Symphony log", where its
output goes), tried again ten minutes later or at a restart, and after uncommitted changes once the
checkout has none or holds another tree; the build's end runs a dispatch cycle at once. On Linux a sandbox is a Docker container
`symphony-sbx-<ticket>` of the run image, base tools only, with neither the runner nor Claude Code in it
(`images/run`, tagged by that folder's own git tree, `BuildInfo.run_image/0`, published for linux/amd64
and linux/arm64 by `.github/workflows/run-image.yml` on any branch push whose tree is not published
yet). The package `ghcr.io/tonypine/symphony-run` is private: the person sets one pull credential in the
Mac app (Settings › Infrastructure › Run image, write-only), Symphony keeps it in its secret store, and a
host without the image asks for it only for the run that needs the pull
(`GET /agent/image_pull_credential?run_id=`), and pulls through the Docker Engine API
(`POST /images/create` on the daemon's socket) with the credential in the `X-Registry-Auth` header
only, nothing written to disk. Without a credential every Linux run's dispatch holds (`No image pull credential`, "Symphony can't
pull the run image"), whatever images its host reported (it prunes them, so a report can be stale), and
so does a credential whose value the secret store cannot hand over; saving one runs a dispatch cycle at
once. When ghcr refuses the credential (unauthorized, denied) the agent tells Symphony
(`POST /agent/image_pull_credential/refused`), which marks it refused, hands it out no more and holds
the runs that need a pull (`Image pull credential refused`, shown as Refused in the Mac app) until a
person replaces it; the replacement runs a dispatch cycle at once. The repository's runtimes (the manifest's toolchain `runtimes`) are installed once per host into its runtime cache before a sandbox starts, since the egress proxy reaches no runtime download host: a short-lived helper container from the run image, on Docker's default network with only the cache mounted, runs `mise install`, one fill per tool at a time, merged into the cache only when it succeeds; a runtime whose install runs another of the run's runtimes (elixir checks itself with erlang's `erl`) is filled after it, and mise is told that one's version (`MISE_ERLANG_VERSION`), so it finds it in the cache and puts it on the PATH of its install check (`runtimecache.InstallDependencies`); erlang is unpacked from a published build (builds.hex.pm's Ubuntu 22.04 build on the run image's Debian), never compiled, and a fill is online whatever `prefer_offline` says; only backends that download and unpack a published artifact (core, aqua, ubi, github), with names and versions held to an allow list of characters (no tool options), are filled, a registry name such as pnpm by the first backend mise's registry gives it (asked with no network), and any other backend refuses the run's start; a failed fill fails the run's start (`could not install <name> <version> for runs: …`). Every sandbox mounts the cache read-only as mise's shared installs at `/usr/local/share/mise` and a mise system config at `/etc/mise` (`prefer_offline`), and the runner's start copies the cache's version lists into mise's cache, so `mise install` and `mise exec` find the versions offline (`host_agent/internal/sandbox/docker/runtimes.go`; what both kinds of host share, the allow lists, the fill's lock, the merge and the version lists, is `host_agent/internal/sandbox/runtimecache`). A macOS host fills the same cache, with the same rules, for the same `runtime_add` request on its desktop socket (below). The runner cache is mounted read-only at `/opt/symphony/runners`, the
spec's limits, its own volumes for `/work`, the home folder and `/tmp`, which outlive the container when a newer run image
has it made again (`host_agent/internal/sandbox/docker/folders.go`), and its own internal network,
whose only way out is the agent's egress proxy (CONNECT to the run's allowlist, and the package cache below: Anthropic, the
Symphony host of `api_url`, the runtimes' registries, the spec's `egress` and the manifest's `network`;
with the spec's `internet_access` `open`, the repository's `internet_access`, any public host besides,
resolved by the proxy and refused when it resolves to a loopback, private, link-local or tailnet address). An
iptables fence (INPUT, commented with the sandbox's name) lets the network reach the host only at the
proxy; a host without iptables makes no sandbox. A ticket runs one runner at a time: a `run.start` sent
again is done once started, a new run waits while another runner of its ticket is up, and a `run.stop` or
`run.remove` for a run its ticket moved on from leaves the sandbox alone. A host without a sandbox
driver reports no slots.

The package cache (`host_agent/internal/packagecache`) is served by the egress proxy at its own address, which the
sandbox names in `SYMPHONY_PACKAGE_CACHE` (`http://<proxy>/packages`). `npm/` reads through to registry.npmjs.org,
`hex/` to repo.hex.pm and `playwright/` to cdn.playwright.dev, over HTTPS from the host. There is no other source, and a
sandbox gets only those its allowlist has. The agent makes each request to a registry itself and takes only the path from
the sandbox, so no token or cookie reaches a registry or the cache, and a private package is never in it. A package file
is stored once with its SHA-256, checked each time before it is served, and read again when it does not match. A list of
versions is asked for again each time, and the stored one answers only while the registry does not. Requests for one file
at the same time share one download. A full disk only means the answer is passed on and not kept. Past 10 GiB the files
unused longest go; when a file was last used is its time on the disk, so a restart forgets nothing. The folder is
`/var/cache/symphony-packages` on a Linux host and `packages` in the agent's state folder on a Mac, whose macOS sandboxes
and tickets' VMs use it the same way.

The runner (`SymphonyElixir.Runner.PackageCache`) gives the cache to the manifest's `install` commands and to no other
command: npm's registry unless the repository names a default registry or an npm credential of its own, and Hex's unless
a `mix.lock` holds a private organization's package. It asks first whether the cache answers. An install that fails with
the cache, or leaves a lockfile changed, has its lockfiles put back and runs again without it, so the cache can make an
install slower and never make it fail. The folder per lockfile hash that hosts kept before in `/var/cache/symphony`, which
no package manager used, is removed when the agent starts.

On macOS the runtime cache (`host_agent/internal/sandbox/macuser/runtimes.go`) is mise's own system
folders, which mise reads with no variable set: `/usr/local/share/mise` (installs and version lists)
and `/etc/mise/config.toml` (`prefer_offline`; a config there Symphony did not write refuses the fill
rather than being replaced). With no containers and no mounts, a fill's `mise install` runs as
`symphony-runtimes`, a hidden account with no password, no admin, no shell and a group of its own,
started as the runner is (`launchctl asuser`, `as-user`) under a Seatbelt profile of its own
(`macuser/fill.sb.tmpl`): it reads the system's tools and the cache, writes only the fill's fresh
folder under `/opt/symphony/runtimes/store`, and only the host's mise binary itself, matched by its
resolved path (`process-path`), may open connections (HTTPS, the system resolver, the keychains'
certificates). Whatever mise starts at install (a runtime's own `node -v`, a build) runs with no
network at all, as an account that holds nothing. Once mise ends, the account's processes are killed
and the folder is made root's and read-only; it is kept where it was installed and the shared installs
link to its runtimes, so a path mise wrote into a runtime stays true, and every sandbox's profile reads
the store. The fill's own installs come first in its `MISE_SHARED_INSTALL_DIRS`, so mise makes a
tool's links (`latest`, `28 -> ./28.5`) there and they are published with it: mise repairs the links in
every shared install folder it reads, and one missing in the read-only cache failed every later fill. A registry name is looked up the same way with no network. The runner's start copies the
version lists into the sandbox user's mise cache (`~/Library/Caches/mise` on a Mac), as `runtime_add`
does after its fill. Isolation's limit: a program the install starts could run the mise binary itself,
which has the network; it holds nothing to send, since the fill account reads only the system, the
cache and its own folder.

On macOS (`sandbox/macuser`) a sandbox is a user, `symphony-run-<ticket>`: hidden, not an admin, no
password and no shell, with a primary group of its own (its uid's number; never `staff`, and a number
another group holds makes no sandbox); its home (0700) is the workspace. The desktop user, `symphony-desktop` (a standard user, hidden, in
`_developer`, holding no secrets, logged in by macOS at boot with a random password kept only in
`/etc/kcpassword`; the agent makes it and its auto-login at every start and before any sandbox, and the
host VM's provisioning has it made before the VM's first restart). A new password, and the removal of
the login keychain the old one locked, happen only to a user the agent made (dscl `Comment` "made by
symphony-agent", set as it makes the user; one made before that is known by its full name "Symphony
desktop"): a person's user of that name is left as it is. The agent's `-desktop-user <name>` option
(or `/etc/symphony-agent/desktop-user`) names instead a user already at the desktop, a CI VM's runner
user say, used as it is: never made, its password, keychains and the auto-login never changed; the
agent only checks it is there, in `_developer`, and at the desktop. A QA pass ends the desktop user's
leftover processes (those outside system folders) when it takes the desktop and gives it back only for a
user the agent made: an existing user's other processes (a person's apps, the CI VM's GitHub runners)
are never ended, and a pass ends only what it started, its adapter's process group, whose servers and
app the adapter stops. At every start, and before each sandbox, the agent also
readies the desktop of a user it made, with two scripts every Mac VM runs alike (CI and QA VMs through
`scripts/qa/vm-hygiene.sh`): `desktop-root.sh` as root removes loginwindow's `autoLoginUserScreenLocked`
(which logs the user in behind the lock screen) and the user's Notification Center, and on a VM turns
off sleep, macOS's own update installs and Spotlight indexing and sets the clock (a VM's stops while its
host sleeps); `desktop-user.sh` as the user turns off Setup Assistant's first-login window
(`MiniBuddyLaunch` false, its panes marked seen for the host's macOS version and build), the screen
saver and its password, crash dialogs, windows restored at login, App Nap, widgets and the Dock. A step
that fails at a start is logged, with what it said, and stops nothing (only a lock at login left in place does); at the host
VM's provisioning (`symphony-agent desktop-user`) it fails the provisioning, since a setting missing at
the first login opens Setup Assistant, which macOS then reopens at every login. Whatever
the user, a desktop behind the lock screen (ioreg's `CGSSessionScreenIsLocked`) is not offered, and a
desktop job is refused while the desktop is locked or covered: the screen script finds the lock
screen, Setup Assistant or a system dialog over a quarter of the screen or in front. The desktop user has an
inherit-only ACL entry on it (what is made in the home carries its rights, the home itself gives it
nothing, so nothing in the home is reached) and the home's own search right only while one of the
sandbox's desktop jobs holds the desktop lock: the agent adds it when the job starts and takes it back
when the job ends, and at its own start takes it back from every sandbox's home. The runner starts as that user in its launchd domain (`launchctl asuser`, then the agent's own
`as-user` helper drops to the user), under `taskpolicy -c utility` and a Seatbelt profile
(`sandbox-exec -f`, `macuser/seatbelt.sb.tmpl`, root's, beside the control folders). The profile
denies by default: it starts processes only from what it reads, reaches a short list of Mach services
(directory, logging, preferences read, certificate trust, the temporary folder, the process list
pgrep and pkill read), so no launchd job
(`launchctl submit`), no LaunchServices (`open`), no Apple Events (`osascript`) and no securityd (the
keychains), and it reads
nothing outside the home, the system and developer tools (`/usr`, `/System`, `/Library/Apple`,
`/Library/Developer`, the Xcode bundle `xcode-select` points into, Homebrew), the runner's release,
mise's shared installs and the runtime cache's store, writes nothing outside the home, the user's own temporary folders under
`/var/folders` (0700 each, xcrun's cache) and its own short temporary folder, `/private/tmp/sy/<8 hex>` (the
user's, 0700, in a folder of root's; its `TMPDIR`, short so the unix sockets made in it fit `sun_path`'s
104 bytes; the rest of `/tmp` is neither read nor written), binds and connects to unix sockets only
under its home and that folder, reaches nothing off the machine but through its own
egress proxy listener on `127.0.0.1` (one listener per sandbox, with the sandbox's allowlist: every
sandbox connects from the loopback), and listens in its control folder and on the loopback, where its
own servers run (Mix's build lock, test and dev servers). It does not reach the host's own services on
the loopback: the other sandboxes' proxies (their ports come from a range of the agent's,
47200-47455, every one of which but its own the profile refuses), the agent's status page and the
system's (ssh, Kerberos, screen sharing, adb). Seatbelt checks a listener's address only at bind, so
a server of the sandbox may bind `0.0.0.0` too, and the profile cannot refuse another service a host
runs on its loopback without naming its port. Limits of the kind: the
CPU limit is a scheduling clamp, not a count of cores, and memory is left to macOS. Credentials reach
the runner only through the environment the agent starts `launchctl` with, never a command line or a
file. `run.remove` deletes the user (`sysadminctl -deleteUser`, only ever a `symphony-run-*` user), its
group and its home. A command that needs the desktop is a **desktop job**: the runner posts
`{argv, cwd, timeout}` to `POST /run/desktop` on `desktop.sock` beside its control socket
(`SymphonyElixir.Runner.DesktopJobs`: the runner does this in the End-to-end tests step for each
product suite the manifest marks `needs: [desktop]`, when the socket exists, and for the agent's
`run_e2e_tests` tool, which runs some of a suite's tests during the turn with `-only-testing` added
to the suite's line; its jobs build in the same `.symphony-desktop` folders, so one after a small
change builds incrementally). A desktop suite is
XCUITest, and the agent runs only that: `/usr/bin/xcodebuild test -project <project>` with the options an XCUITest suite passes
(`-scheme`, `-destination`, `-configuration`, `-testPlan`, `-only-testing`, `-skip-testing`, `-quiet`),
the project in the sandbox's repo (relative to the job's folder, links followed). No shell, no
interpreter, no other xcodebuild action, workspace, test bundle, result bundle or build setting:
anything else is refused, 422, and the step stops on its question. The agent runs the line in two
parts, because `xcodebuild test` cannot run under sandbox-exec (xcodebuild launches the test runner
through LaunchServices, suspended, and resumes it, and a runner started from a sandboxed process does
not load XCTest). First `xcodebuild build-for-testing` (the line's `-project`, `-scheme`,
`-destination`, `-configuration`, `-testPlan`, `-quiet`), which runs the repo's build scripts, as the
sandbox's own user under a deny-default profile (the sandbox's home, `/var/folders`, the simulators,
the test manager, the power assertion, pseudo terminals and its own proxy port only;
`<ticket>@desktop-build.sb`), before the job waits for the desktop lock. Then, holding the lock,
`xcodebuild test-without-building -xctestrun <the run file the build made>` (the line's
`-destination`, `-only-testing`, `-skip-testing`, `-quiet`; the run file of its scheme and test plan,
the newest, in the build's derived data) as `symphony-desktop`, the host's desktop user (a standard
user, hidden, logged in automatically, with no keychain items), outside any profile, as the test
bundle (the repo's code) always ran, and only while that user is the console user: with anyone else
at the desktop, or no one, the job is refused. The job's folder is in the sandbox's home
(links followed first). The agent adds the build's folders itself, all in the sandbox's home (`.symphony-desktop/`, made with the
home): xcodebuild's `-derivedDataPath`, `-clonedSourcePackagesDirPath` and `-packageCachePath`,
`CFFIXED_USER_HOME` and `HOME` (`.symphony-desktop/home`), the home Foundation gives the job, where
xcodebuild keeps SwiftPM's manifest cache, which no flag moves, and `TMPDIR`
(`.symphony-desktop/tmp`); a job that sets one of the flags is refused. Nothing of the console user's
home is used. The tests, and what the test manager and the simulators start (a UI test runner, the
app under test), reach the job's sandbox's home and no other (above), and their network is held by
pf (an anchor `scripts/qa-vm/provision.sh` installs, keyed on the user: TCP and UDP out only on the
loopback, where the egress proxy listens). Limits: a process it left running outlives the job's grant
but keeps what it already opened, and pf filters ICMP by no user. A build that fails, or that leaves
no run file, is the job's result; build and tests share the job's timeout (the wait for the lock
aside). Tests
run one at a time under the host's desktop lock, a flock(2) on `/var/run/symphony-desktop.lock` (the
agent creates it, 0644, at start) that `scripts/ci/desktop-lock.sh` takes too (`DESKTOP_LOCK_FILE`):
a QA pass on that host holds it for its whole pass: the runner asks its sandbox's socket for a UI
session (`/run/ui-session`), and the agent starts the product's UI adapter (`macos-appium`) as
`symphony-desktop` in a desktop session that holds the lock until the pass ends
(`host_agent/internal/desktop/session.go`). The pass ends when the runner, its sessions closed and its
result not yet told, asks `POST /run/ui-session/end {pass_id}`: the agent answers once each adapter's
processes are gone and the desktop was swept and checked (`closed`, and `checked` when it looked
itself), or names what still runs. A lost runner's connections drop, which ends its sessions the same
way. A process that outlives its SIGKILL keeps the desktop: the agent tries again every 10 seconds,
and the next pass or desktop job is refused by that process's name until it is gone. Desktop suites run only as desktop jobs. The agent answers the job's output and status. A macOS host runs no environments: a
manifest that holds one is reported failed.

**The README** holds: what the module is in one paragraph; the entity table with the code/data line stated
once; the invariants (a record never holds a secret; a host knows no repository; a revision is immutable;
OpenTofu creates provider resources only and the agent applies manifests only; no gate,
`confirm_data_loss` for a data-losing step; every write is a ledger event); how to add a provider (a row)
and a driver (the behaviour and the fixture it must ship); where things run; pointers to this page, the
prototype and the agent's code. `.symphony/architecture.md` names it as the place to start reading.

## 4. Layers, bottom to top

| # | Layer | What it is | MVP cut |
| --- | --- | --- | --- |
| 1 | Provider registry | Settings › Infrastructure: the Hosts list (provider accounts and their hosts) and the Domains list; an add sheet drawn from the provider row's credential fields, with a credential check. Tables, control API, Mac page, README | providers: Magalu, Locaweb, Owned; domain provider: Cloudflare |
| 2 | Environments | Per-repository environments with revisions; the Infrastructure section of the Repos page edits them; a host picker offering existing hosts or a new one | catalogue of 3.3, no destroy |
| 3 | Plan preview | Desired vs known → steps and cost shown on Save; applies on click; a data-losing step confirms in the sheet | provision and change; cost per D17 |
| 4a | Drivers | OpenTofu modules per driver for provider resources (VM, firewall, DNS record, tunnel); cloud-init user-data that installs and enrols the agent; the same user-data for Owned through NoCloud | magalu, cloudflare, none |
| 4b | Host agent | Go daemon on every host: enrols with a one-time token over the tunnel, fetches its manifest, applies it with `compose up`, reports health and what runs | fetch, apply, report, self-update (`agent.update`) |
| 5 | Health and drift | The agent's reports are the host's state in Symphony; the repo card shows it; drift is a situation on the card, not a poll | no separate poller |
| 6 | Secrets | The store and the four classes of 3.4 | zero host exposure, as Phase 7 step 4 |
| 7 | Deploy path | A merge builds one image per service per tree (Phase 5, ghcr); Symphony publishes a manifest with the new digests; the agent pulls, starts, waits for health, stops the old; Symphony purges Cloudflare | compose pull + restart with a health wait; no blue-green |

Order: 1 → 2 (UI only, nothing runs) → 4a Magalu and Cloudflare → 4b → 3 → 5 → 6 → 7 → Owned through
NoCloud → the `cloudstack` driver and prices. Owned comes right after the agent so QA can run the whole
provision-and-deploy path against a tart VM without spending.

## 5. How a host is born and kept

1. Save on an environment with a new host. The plan preview lists: create VM br-se1 (size), create tunnel,
   create DNS record, install agent, start 5 services. Click.
2. **OpenTofu** creates the provider resources. For Magalu that includes the VM, with cloud-init user-data
   attached. For Owned the VM already exists (booted from an Ubuntu cloud image with the same user-data on
   a NoCloud seed); OpenTofu creates only the domain's resources.
3. **cloud-init**, first boot only: installs Docker, Caddy, cloudflared and the Symphony agent; gives the
   agent its one-time enrolment token; enables unattended upgrades. Nothing else, ever again.
4. The **agent** enrols over the tunnel, receives its own credential, and starts its loop: fetch the
   manifest, `docker compose up -d`, probe health, report. The host appears in the Hosts list with a
   heartbeat.
   When Symphony serves hosts with its own certificate authority (no Tailscale Serve, no public
   certificate), whatever installs the agent writes that CA's PEM to `/etc/symphony-agent/ca.pem`
   beside `url`: every call the agent makes to Symphony (enrolment, pairing, the channel, the command
   stream, the runner and agent downloads) then trusts the system's roots and that CA
   (`host_agent/internal/trust`), and at start the agent writes the system's bundle followed by the CA
   to `/etc/symphony-agent/ca-bundle.pem`, which every sandbox's runner trusts: `SSL_CERT_FILE`,
   `HEX_CACERTS_PATH` and `NODE_EXTRA_CA_CERTS` name it (a Mac sandbox reads it under `/private/etc`;
   a Linux one has it mounted read-only at `/opt/symphony/ca-bundle.pem`). With no `ca.pem` nothing
   changes: the system's roots, and a Mac sandbox's `/etc/ssl/cert.pem`.
5. An **environment change** is a new revision, and starts nothing. A **deploy** puts the current revision at a
   commit on the host: a manifest with the new version, by its images' digests, beside the one it replaces. The
   agent converges, and Symphony moves the address once the new version is healthy (the module's README, "A deploy").
6. Where OpenTofu stops: it never logs into a machine and never deploys. Where the agent stops: it never
   creates provider resources. Ansible is not in v1; cloud-init covers first boot and Compose covers the
   services.

## 6. mayor-profile: the first live environment

A public site about São Paulo's mayor, with bursts from social media expected. Pages are content, so they
are rendered by Next.js with ISR and cached at Cloudflare; visitors do not reach the box during a burst. The
engine (scrapers, government APIs, aggregation, later social posting) is the worker, on BullMQ. The api
serves what pages cannot. Production on one small Magalu host, Cloudflare in front, public-IP ingress;
staging on the Owned VM through a tunnel.

Its first ticket, after the infrastructure chain: the monorepo scaffold with a health route, the cache
headers, and the purge-on-deploy hook, watched as the first deploy.

What Tony provides, not Symphony: a Magalu account with an API key, a domain on Cloudflare, and the Windows
VM for the Owned host (power settings so it never sleeps).

## 7. Out of the MVP

Destroying a host or a service with data; more than one host per environment; blue-green rollouts; backups
off the host; a secret manager; Ansible; AWS, GCP, Hetzner drivers; app-store distribution (fastlane, its
own design later); the web dashboard.

## 8. The ticket chain

Strictly linear, each blocked by the previous. Filed 2026-12-03 as SY-7 (layer 1), SY-8 (Settings ›
Infrastructure page and its flows) and SY-9 (the Repos page's Infrastructure section); the rest follow.
Working titles:

1. Settings › Infrastructure lists the host providers and domain providers and adds an account after
   checking its credential (layer 1: tables, control API, page, README)
2. The Repos page's Infrastructure section edits a repository's environments from the catalogue, as
   revisions, nothing runs yet (layer 2)
3. The Magalu and Cloudflare drivers create a host, a tunnel and a DNS record from an environment through
   OpenTofu, with cloud-init that installs the agent (4a)
4. The host agent enrols, applies its manifest with Compose and reports health (4b, Go). Built 2026-12-05
   (`feat/host-agent`), with the application-secret part of 7 and the enrolment of 9
5. Save on an environment shows the plan and applies it; a data-losing step confirms in the sheet (3)
6. The repo card and the Infrastructure section show the host's reported state and drift (5)
7. Secrets reach the host only through the agent's channel (6)
8. A merge deploys its images to the environment and purges the edge (7)
9. The Owned provider: a VM booted with the same cloud-init enrols as a host, for QA and dev
10. mayor-profile: monorepo scaffold deployed through its production environment
