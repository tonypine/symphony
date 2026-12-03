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

Built so far: the entities and their tables, the seeded providers, the secret store, and the context's
functions that need no driver. A function of the design that needs a driver, OpenTofu, the host agent, a
plan, an apply, a deploy or a rendered manifest answers `{:error, :not_yet}`.

## Entities

**Code knows the schema and the drivers. Everything else is a row.**

| Entity | Table (Mnesia name) | Module | Id prefix | One sentence |
| --- | --- | --- | --- | --- |
| Provider | `providers` (`:symphony_infrastructure_providers`) | `provider.ex` | `prv_` | one company's offering of hosts: name, `driver`, `role`, credential fields, regions, sizes with dated prices. Owned is a row with driver `none` |
| Provider account | `provider_accounts` | `provider_account.ex` | `pac_` | our credentials at one provider (as `credential_secret_id`), and the last credential check |
| Domain provider | `domain_providers` | `domain_provider.ex` | `dpv_` | one company that owns DNS, tunnels and cache purges (Cloudflare) |
| Domain provider account | `domain_provider_accounts` | `domain_provider_account.ex` | `dpa_` | our credentials there, and the zones it sees |
| Host | `hosts` | `host.ex` | `hst_` | a machine the agent runs on: who created it, region, size, ingress mode, the provider's resource ids, the agent's credential (its id and SHA-256 only) and last report |
| Environment | `environments` | `environment.ex` | `env_` | where one repository runs: its host, its current and applied revision, its status |
| Environment revision | `environment_revisions` | `environment_revision.ex` | `enr_` | immutable: the services with sizes, the domain with its domain account, the rollout rule |
| Host manifest | `host_manifests` | `host_manifest.ex` | `hmf_` | what one host must run, rendered from the revisions on it (rendering comes later) |
| Host report | `host_reports` | `host_report.ex` | `hrp_` | append-only: what the agent said on one loop |
| Secret | `secrets` | `secret.ex` | `sec_` | the store's index (kind, owner or name); values live only in the encrypted store |

Every table's Mnesia name is `:symphony_infrastructure_<table>`, listed in `@infrastructure_tables` in
`lib/symphony_elixir/run_store.ex`. A row is `{table, id, record}`; a record is a map holding its entity's
fields (`SymphonyElixir.Infrastructure.Entity`) with `id`, `created_at` and `updated_at` always among them.
A map inside a field (sizes, services, the domain) keeps string keys: it is data.

Other pieces:

- `entity.ex`: the behaviour each entity implements (`table/0`, `prefix/0`, `fields/0`, `append_only?/0`)
  and `new/3`, which builds a record.
- `store.ex`: reads and writes of the tables; `write/1` keeps a write and its ledger events in one
  transaction.
- `seed.ex` and `priv/infrastructure/seed.json`: the rows the tables start with.
- `secrets/`: the secret store (`store.ex`) and the sources of its key (`key_source.ex`, `keychain.ex`,
  `memory_key.ex`).

## Invariants

- **A record never holds a secret.** It holds a `*_secret_id`; the value lives in the encrypted store. No
  secret reaches a record, a ledger event, a log line or a process environment, a run's included
  (`SymphonyElixir.AgentEnv` passes a run an allowlist only).
- **A host knows no repository.** An environment references its host; "projects on a host" is a query over
  environments (`Infrastructure.repositories_on_host/1`).
- **A revision is immutable.** Environment revisions and host reports are append-only: `Store.insert/2`
  refuses an id the table holds, and `Store.update/4` and `Store.delete/2` refuse them.
- **OpenTofu creates provider resources only, and the agent applies manifests only.** OpenTofu never logs
  into a machine and never deploys; the agent never creates provider resources.
- **No confirmation gate.** The author (a person in the app, or an agent through the control API) is the
  authority. Only a data-losing step confirms, and an agent's call must say `confirm_data_loss: true`.
- **Every write is a ledger event.** Each write through the context records a typed `infrastructure.*`
  event (`SymphonyElixir.TicketEvents.Types`) in the same transaction, on the infrastructure stream: the
  ticket events table, under its own key (`{:subject, :infrastructure}`, events carrying `issue_id`
  `infrastructure`), on no ticket and outside the Journal. `Infrastructure.events/0` reads it. Events
  carry ids and names, never a value. Nothing is written to a log file in its place.

## Secrets

Four kinds, one store: `provider_credential`, `enrolment_token`, `application_secret`, `opentofu_state`.

- The store is one AES-256-GCM file, `<state root>/infrastructure/secrets.enc` (the state root is
  `~/Library/Application Support/symphony`), written whole and renamed into place, mode 0600.
- Its key is a generic password in the macOS Keychain (service `Symphony infrastructure secrets`), made on
  the first start, read once at boot by `Secrets.Store` and held only in that process's memory (redacted
  from its status). The new key reaches `security` on its standard input (`security -i`), never on a
  command line. A key source that fails or raises leaves the store unavailable (every call answers why)
  and the engine running. Tests configure `Secrets.MemoryKey` (`config/config.exs`) and never touch the
  Keychain.
- A secret's value and the rows that name it are kept together or not at all: when the row write fails,
  the value is taken back out of the store (or the id gets its previous value back).
- An enrolment token is single use and expires in an hour; it is the only secret cloud-init will carry. The
  agent trades it for its own credential, which Symphony keeps as a SHA-256 only.
- An application secret is named `<repository>/<NAME>`; `secret_names_for_host/1` answers the names of the
  repositories with an environment on that host.
- Losing the Mac loses the store: an export the person keeps elsewhere is a later ticket.

## How to add a provider

A provider is a row, not code. Add it to `priv/infrastructure/seed.json` under `providers` (a host
provider) or `domain_providers`: its `id` (`prv_…`, `dpv_…`), `name`, `driver` (one that exists),
`role`, `credential_fields` (each `{"name", "secret"}`), `regions`, `sizes` with prices, and
`prices_as_of`. The seed writes rows whose id the table lacks, at every start, so a new row reaches an
existing store. Nothing in the context names a provider or branches on a driver.

## How to add a driver

A driver is the code that talks to one API family: `magalu`, `cloudstack` (Locaweb and every CloudStack
cloud), `cloudflare`, `none`. Drivers come with the next ticket, under `drivers/`. Each implements one
behaviour (`drivers/driver.ex`): `check/1` (an account's credential), `sizes/0`, `resources/1` (an
OpenTofu module and its variables) and `user_data/1` (cloud-init). Each ships a fixture of its API's
answers, so its tests and QA run without a real account or any spending.

## Where things run

- **This module:** in the engine, on the Director's Mac. Its tables are in the main store (Mnesia); its
  secrets in the encrypted file under Application Support.
- **OpenTofu (later):** run by the engine with a module and variables; its state lives in the secret store,
  never in a file on disk.
- **The host agent (later):** a Go binary on every host, installed by cloud-init. It pulls its manifest,
  applies it with Docker Compose and reports, over a tunnel to the engine.
- **The Mac app (later):** Settings › Infrastructure and the Repos page's Infrastructure section, reading
  and acting through the control API.

## Pointers

- Design: [`docs/design/infrastructure.md`](../../../docs/design/infrastructure.md) (sections 3.1 entities,
  3.2 the scenario as rows, 3.4 secrets, 3.5 the codebase).
- Prototype: [`docs/design/prototypes/repos-infrastructure`](../../../docs/design/prototypes/repos-infrastructure/README.md).
- The host agent's code: not written yet (a later ticket, in Go).
