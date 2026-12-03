# Repos page and Infrastructure (prototype, 2026-12-02)

A working bench, not an approved design. Open `index.html` in a browser. The strip over the window jumps
between states; inside the window the flow is clickable: Set Up Infrastructure → provider → host → shape →
Provision Staging, and in Settings, Add Provider… → Check and Add.

Shape and behaviour live here. Colours, type and spacing come from the catalog tokens (held equal to the
Swift `DesignTokens`); when a screen is kept it moves to the Gallery.

## What it shows

- **Factory › Repos as a page.** A list of repos on the left (list cards; the card's own status line says where it stands), the repo's title and situation over a section menu (Source, Linear, Workflow, Review,
  Infrastructure) and the section's settings rows.
- **Infrastructure** for a repo, in seven states: none; choosing a provider from the pool (big cards with a
  capability sheet); choosing a host on that provider or sizing a new one; the shape (service tiles, domain,
  environments, rollout, a cost line); provisioning; healthy; a failed deploy rolled back.
- **Settings › Infrastructure**, the pool: empty; adding a provider (kind, name, key, region); the check
  running; three providers with one key rejected, and a provider's detail (access, what it can do, hosts).

## Model under it

Provider account (global, in Settings) → Host (on a provider, shared by projects) → a repo's shape (which
host, which services, domain, environments, rollout). Everything compiles to one deterministic pipeline.
