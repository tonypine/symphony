# Repos page and Infrastructure (prototype, v2, 2026-12-03)

A working bench, not an approved design. Open `index.html` in a browser. The strip over the window jumps
between states; inside the window the flow is clickable: Add an Environment → provider → host → environment
→ Save (the plan) → Apply; in Settings, Add a Host Provider… → Check and Add, and Owned → Add a machine….

Shape and behaviour live here. Colours, type and spacing come from the catalog tokens (held equal to the
Swift `DesignTokens`); when a screen is kept it moves to the Gallery. The model it draws is the one in
[`docs/design/infrastructure.md`](../../infrastructure.md).

## What it shows

- **Factory › Repos as a page.** A list of repos on the left (list cards; the card's own status line says
  where it stands), the repo's title and situation over a section menu (Source, Linear, Workflow, Review,
  Infrastructure) and the section's settings rows.
- **Infrastructure** for a repo, in eight states: no environment; choosing a provider account from the
  pool (Owned shows its enrolled machines; a refused account cannot be chosen); choosing a host on that
  account, or sizing a new one with the provider row's dated price; describing the environment (name,
  service tiles, domain with its domain provider and Proxied switch, rollout, a cost line); the plan on
  Save (steps and cost, Apply); applying; live (the environments table, where production runs, cost);
  a failed deploy with its cause.
- **Settings › Infrastructure**, two lists: Hosts (provider accounts, Owned among them with its enrolled
  machines) and Domains (domain provider accounts with their zones). Sheets: add a host provider (drawn
  from the provider row's credential fields; Check and Add runs the checks), add a domain provider, and
  Owned's Add a machine… (enrolment token and the cloud-init user-data to boot a VM with).

## Model under it

Provider (data: driver, credential fields, regions, sizes, dated prices) → provider account (our
credentials, last check) → host (a machine with an agent; knows no repository) ← environment (a repo's;
host, revisions, status); domain provider → domain provider account (zones). Owned is a provider with
driver `none`. Nothing points from a host to a repo: "projects on a host" is a query over environments.
