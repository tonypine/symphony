# Instant GitHub updates

Turn on instant GitHub updates from Setup in the app. Symphony then hears from GitHub the moment a
pull request's checks finish, its head moves, it closes or its base branch moves, instead of
asking GitHub every `pull_requests.poll_interval_ms`. The steps below are the app's; the
[appendix](#appendix-headless-setup) sets the same thing up by hand on a Mac without the app.

## Turn them on

Open the Symphony window's **Setup** page. The **GitHub updates** card reads **Polling only**.
Click **Turn On Instant Updates…**: a sheet walks you through five steps, "Step 1 of 5" to "Step 5
of 5". Each step checks itself when you reach it and shows **Done**, **Checking…**, **Waiting**,
**To do** or **Failed** with what fixes it; **Continue** turns on once the step is done.

1. **Turn on instant updates** (Start). The page says how GitHub's updates will reach Symphony (see
   [Where GitHub delivers](#where-github-delivers)); **Continue** turns them on.
2. **Check the GitHub CLI** (GitHub CLI). The first row reads **Symphony's address** with its host,
   or, without an address, the GitHub CLI's forwarding extension, which Symphony installs. Symphony
   needs `gh` signed in with permission to manage webhooks (`admin:repo_hook`). **Grant Permission…** (or **Sign In…**) opens Terminal on the right `gh`
   command; the row checks again every 3 seconds and when the app comes back to the front.
3. **Secret and port** (Secret and port). Symphony makes the webhook secret and the app keeps it in
   your Keychain (item `symphony-github-webhook`), never showing or logging it. Symphony's port is
   pinned so GitHub's updates reach it there; **Restart Symphony** shows only when the pinned port differs
   from the one Symphony listens on.
4. **Connect your repos** (Repos). Symphony adds a webhook to each repository at its address, or
   starts forwarding the repository's updates, which needs admin access to the repository. A repository that fails has
   **Retry** and **Leave on Polling**.
5. **Send a test update** (Test). Symphony asks GitHub for one update from each connected
   repository and checks that it arrives and passes the secret check ("Received and verified").
   **Done** works with some repositories left on polling.

The card then reads **Instant** and lists each repository with its last update. **Finish Setup…**
opens the same sheet with the done steps ticked, when a step is still to do. A `symphony.yml`
brought from another Mac with instant updates on reads **Needs setup on this Mac** until the sheet
runs here.

With instant updates on, **Add Repo** gains a last step, **Instant updates for <repo>**: it connects
the new repository and sends it a test update. **Skip** leaves that repository on polling.

## Where GitHub delivers

Symphony listens on `127.0.0.1`, which GitHub can't reach, and nobody picks how GitHub's updates get
to it: Symphony decides from its address.

- **Symphony's address.** With a public address set in Settings › Symphony (a Tailscale Funnel name
  or a Cloudflare tunnel name, such as `https://symphony.example.com`), Symphony adds a webhook to
  each repository at `https://symphony.example.com/api/v1/github/webhook`. When the address
  changes, Symphony moves every webhook it added to the new one once it answers there
  (`SymphonyElixir.GitHub.WebhookSetup.move_to/2`), and a repository forwarded before gets a
  webhook in place of its forwarding.
- **GitHub CLI forwarding.** Without an address, Symphony runs `gh webhook forward` for each
  repository with your GitHub CLI and restarts it when it stops. GitHub lets one person forward a
  repository at a time, and the secret shows in the forwarding's command line (see
  [The secret](#the-secret)).

A public URL pasted in an earlier release (a Cloudflare Tunnel or Tailscale Funnel relay) stays
Symphony's address for GitHub until an address is chosen in Settings, which moves its webhooks.

## What changes once they are on

Symphony's PR and CI watcher reads each watched pull request about once per
`pull_requests.poll_interval_ms`. With `github.webhooks` on, GitHub also tells Symphony when a check
suite, check run or workflow run finishes, when a pull request's head moves or the PR closes, and
when a branch moves. The watcher patches what it knows of that PR (its state API shows
`watch.source: webhook`) and reads it 3 seconds later, so a green head lands, or a red one goes to
the fix run, within seconds. A pull request that closed by merging is read at once, so its ticket is
closed out as soon as Symphony learns of the merge. Only that read decides, as the timed poll does: one passing check
never makes a head green by itself.

A push to a base branch (or a pull request that closes by merging into it) can make every other PR
on it fall behind or conflict. The watcher marks each open watched PR on that base as of unknown
mergeability and reads them one by one, 1 second apart, while GitHub computes it again: a PR that
now conflicts goes to CI Fix in seconds, or waits on the PR ahead of it that changes the same files,
and a PR that is now `BEHIND`, in any phase, gets its update-branch from the branch upkeep (U1 in
the [decision table](pr-ci-decisions.md#upkeep)) unless a run is working on it or a PR ahead of it
changes the same files; a PR whose run is working is updated on the read that sees the run end. A
read that finds a conflict, a PR waiting on its competitors, or a `BEHIND` PR that last waited on a
PR ahead of it, reads every watched PR and the repository's open PRs too, as the timed poll does, so
the landing of the PR ahead clears the wait in seconds as well: the conflict gets its CI Fix run,
and the `BEHIND` PR its update-branch, on its own read.

A `release` published on `tonypine/symphony`, the repository the macOS app updates from, records its
newest release in Symphony. `/api/v1/state` reports it under `app_update.latest_release`, and the app
checks for that release, by its tag, on its next status poll instead of waiting for its own timer. A
`workflow_run` that finished on a commit a held ticket waits on checks that commit's release build at
once (`docs/pr-ci-decisions.md`, "Release builds"), as the poll otherwise does on its next cycle.

A `workflow_job` says that a job was queued, started or ended, on any runner: its check on the pull request it runs for reads so
at once (`SymphonyElixir.PrWatch.Snapshot`), with no read of GitHub unless it may change more than that check. It is also the moment
a job asks for a runner: one that names `symphony-linux` gets a runner on a Linux VM that takes GitHub
jobs, and one that names `symphony-macos` a runner in a Mac's job VM (`lib/symphony_elixir/infrastructure/README.md`, "GitHub jobs"). Symphony always listens to it, whatever `events` says;
a hook Symphony made is given it at the next start, and one made by hand needs "Workflow jobs" ticked. Without it a job waits for the
read of GitHub's jobs every five minutes, and a pull request's checks change only when it is read.

A push to a configured repository's base branch (or a pull request merged into it) also fetches
that base into Symphony's clone of the repository, the one runs on hosts start from, and runs a
dispatch cycle on the repository at once (`SymphonyElixir.RemoteRuns.BasePush`). The dispatch gate
reads the base and its `.symphony/manifest.yml` in that clone and never fetches, so this is how a
ticket held because "its repository has no .symphony/manifest.yml" moves the moment the manifest is
pushed. No poll fetches the clone for the gate: with the delivery lost, the hold stays until the
next push to the base.

Webhooks change how soon Symphony acts, never what it does. The timed poll keeps running and
catches up on any delivery lost while the Mac sleeps, Symphony restarts or forwarding drops. While
deliveries are healthy it is only a safety net, every `github.webhooks.fallback_poll_interval_ms`
(5 minutes). When a read finds a change no delivery reported, the deliveries count as unhealthy and
the watcher polls every `pull_requests.poll_interval_ms` again until the next one arrives. It
polls at that interval too while the repository's `gh webhook forward` keeps stopping (below).

Every delivery is checked against the hook's secret (`X-Hub-Signature-256`). One that does not
verify gets `401` and a log line naming its delivery id, event and reason, never the payload.

## Health

The **GitHub updates** card says in a word what reaches Symphony now:

| Card reads | What it means | What to do |
| --- | --- | --- |
| **Polling only** | Instant updates are off; Symphony checks GitHub every poll interval. | **Turn On Instant Updates…** |
| **Needs setup on this Mac** | `symphony.yml` turns them on, but this Mac never ran the setup. | **Finish Setup…** |
| **Setting up** | Some steps are still to do; Symphony polls until they are. | **Finish Setup…** |
| **Instant** | GitHub's updates arrive at once; Symphony still polls every `fallback_poll_interval_ms` as a safety net. | Nothing. |
| **Polling while the relay is down** / **Polling while GitHub is quiet** | A relay can't restart or keeps stopping, or a repository heard nothing for `silence_alert_minutes` after a read found a change no delivery reported. Symphony polls every poll interval until updates arrive again. | **Restart Relay** (GitHub CLI forwarding). |
| **Secret check failing** | Deliveries fail the secret check, or this Mac has no secret. Symphony refuses them and polls. | **Re-create Secret…** |

A row also shows when GitHub's request limit runs low or is used up. The Overview page lists a
Needs attention row while the relay is down or the secret check fails. Under **Details**: how
updates arrive (**Delivery**), the secret, **Safety-net check every** (`fallback_poll_interval_ms`), **Warn me after no
updates for** (`silence_alert_minutes`), the events received and the address. The two intervals
are also in Settings, under **GitHub updates**.

In the API, `GET /api/v1/setup` → `github_updates` has `mode` (`off`, `needs_setup`, `setting_up`, `on`,
`degraded`), each step and each repository, with why a repository is degraded
(`degraded_reason`) and how often its watcher polls now (`poll_interval_ms`).

Symphony restarts a `gh webhook forward` that stops: when its connection to GitHub drops, the
extension retries three times, 5 seconds apart, then exits ("unable to connect to webhooks server,
forwarding stopped"). Symphony starts it again after 1 second, doubling the wait up to 5 minutes
while it keeps failing, and the section counts the restarts and shows the last error. `gh` prints
its usage text after the error that stopped it, so the error shown is the first of its last 20
output lines that reads as one (`error`, `failed`, `unable to`), else the line before the usage
text, else its exit status, or the signal that killed it (`gh webhook forward was killed by signal
9`); the log has all 20 lines, once per stop. A relay that stopped more than twice in ten
minutes reads `stable: false` until it has run ten minutes without a stop: meanwhile its
repository is `degraded` and its watcher polls every `pull_requests.poll_interval_ms`. A second
`gh webhook forward` on the same repository fails with `Hook already exists`.

## Turning them off

**Turn Off…** asks first ("Turn off instant GitHub updates?"): Symphony stops the relays it runs,
removes only the webhooks it added and goes on checking GitHub every poll interval, so tickets react
within a minute instead of seconds. The secret stays in your Keychain and webhooks you added
yourself stay on GitHub; **Turn On Instant Updates…** sets them up again. It writes
`github.webhooks.enabled: false`.

**Re-create Secret…** makes a new secret, saves it in your Keychain and connects every repository
again with it; updates signed with the old secret are refused from then on.

## The secret

`gh webhook forward` takes the secret only as its `--secret` argument: it reads no environment
variable and no standard input for it. So while a relay runs, any process on this Mac can read
the secret in its command line (`ps`). Symphony keeps it out of its own logs, its API and
`symphony.yml`, and the webhooks at its address get it from a file only Symphony can read. When
other people sign in to this Mac, give Symphony an address, or re-create the secret after they
could have seen it.

## Appendix: headless setup

### The setup API

Symphony runs every step of the app's sheet itself, behind its API, so `curl` can drive it too:

```sh
curl -s localhost:4040/api/v1/setup | jq .github_updates          # mode, steps, repos
curl -X POST localhost:4040/api/v1/setup/github_updates/turn_on
curl -X POST localhost:4040/api/v1/setup/github_updates/run_step -d '{"step":"secret"}'
curl -X POST localhost:4040/api/v1/setup/github_updates/test
curl -X POST localhost:4040/api/v1/setup/github_updates/turn_off
```

The other actions are the card's and the sheet's buttons: `leave_on_polling` (a repository's
**Leave on Polling**), `restart_relay` and `recreate_secret`.

| Step | Done when | What running it does |
| --- | --- | --- |
| `relay` | Symphony has an address, or `gh`'s webhook extension is installed | installs `cli/gh-webhook` |
| `gh_ready` | `gh` is signed in with the `admin:repo_hook` scope | checks again (signing in is yours: `gh auth refresh -h github.com -s admin:repo_hook`) |
| `secret` | a webhook secret is set | makes one, hands it to the app (secret `symphony-github-webhook`, passed as `SYMPHONY_GITHUB_WEBHOOK_SECRET`) and writes `secret: $SYMPHONY_GITHUB_WEBHOOK_SECRET` |
| `port` | `dashboard.port` is pinned to the port Symphony listens on | pins it |
| `repo:<key>` | its hook exists, or the repository's forwarding runs | checks admin access, then adds the hook with `gh api repos/:repo/hooks` or starts `gh webhook forward` |
| `test:<key>` | a delivery from the repository verified after the test | starts the relay again (GitHub pings the new hook) or pings the hook; it fails after 30 s |

A failed step says what is wrong and how to fix it, and a repository whose step fails (no admin
access, say) stays on polling while the others connect. `mode` is `on` once every connected
repository's test verified, and `degraded` while a relay can't restart or keeps stopping, or a
repository heard nothing for `silence_alert_minutes` after a read found a change no delivery
reported. Each repository says why it is degraded (`degraded_reason`) and how often its watcher
polls now (`poll_interval_ms`). A
`symphony.yml` brought from another Mac with webhooks on reads `needs_setup` until the setup runs
on this Mac. Turning off stops the relays, deletes only the hooks Symphony created and keeps the
secret.

### By hand

On a Mac where Symphony can't run the steps either, set instant updates up step by step.

### 1. Pin the dashboard port

GitHub's updates need Symphony on a fixed port. In `symphony.yml`:

```yaml
dashboard:
  port: 4040
```

### 2. Create the secret

Keep it in the Keychain and pass it to Symphony in an environment variable:

```sh
security add-generic-password -a "$USER" -s symphony-github-webhook -w "$(openssl rand -hex 32)"
export GITHUB_WEBHOOK_SECRET="$(security find-generic-password -a "$USER" -s symphony-github-webhook -w)"
```

Or write it to the state folder, where Symphony reads it when `github.webhooks.secret` is unset:

```sh
STATE_ROOT="$HOME/Library/Application Support/symphony"   # or $SYMPHONY_STATE_ROOT; ~/.local/share/symphony on Linux
openssl rand -hex 32 > "$STATE_ROOT/github_webhook_secret"
chmod 600 "$STATE_ROOT/github_webhook_secret"
```

A release build keeps its state one level down, in `.../symphony/release`.

### 3. Turn webhooks on

```yaml
github:
  webhooks:
    enabled: true
    secret: $GITHUB_WEBHOOK_SECRET   # leave out to use <state-root>/github_webhook_secret
    # events: [check_suite, check_run, workflow_run, pull_request, push, release, workflow_job]
    # fallback_poll_interval_ms: 300000   # the safety-net poll while deliveries are healthy
    # silence_alert_minutes: 10           # warn after this long without a delivery
```

The app's Settings page has both intervals under **GitHub updates**, in its **GitHub and Linear** section.

Restart Symphony. The app's **GitHub updates** card in Setup reads **Instant** once a delivery verified.

### 4. Let GitHub reach Symphony

#### Cloudflare Tunnel

Add the Cloudflare account in Settings › Infrastructure (its API token needs Cloudflare Tunnel Edit
on the account and DNS Edit on the zone), then choose Cloudflare, a zone and a name in Settings ›
Symphony › Address. Symphony gets `cloudflared` itself (a pinned, checksummed download kept in its
state folder), creates the tunnel and its DNS record, runs the connector and points GitHub's
webhooks at `https://<name>/api/v1/github/webhook`. Nothing is installed by hand. Add a Cloudflare
Access bypass rule for that one path if the hostname is behind Access.

#### `gh webhook forward`

```sh
gh extension install cli/gh-webhook
gh webhook forward --repo <owner>/<repo> \
  --events check_suite,check_run,workflow_run,workflow_job,pull_request,push,release \
  --secret "$GITHUB_WEBHOOK_SECRET" \
  --url http://127.0.0.1:4040/api/v1/github/webhook
```

This creates the hook itself, so skip step 5. The hook lasts only while the command runs.

### 5. Add the webhook on GitHub

In the repository's **Settings → Webhooks → Add webhook**:

- **Payload URL**: the tunnel URL above.
- **Content type**: `application/json`.
- **Secret**: the value from step 2.
- **Events**: "Let me select individual events", then **Check suites**, **Check runs**,
  **Workflow runs**, **Pull requests**, **Pushes** and **Releases**.

GitHub sends a `ping` when the hook is saved. Symphony answers it by reading every watched PR at once,
which also catches up on anything missed. `gh webhook forward` creates the hook, and so sends a
`ping`, every time it starts.

### Checking it works

- The **GitHub updates** card lists each repository with its last update, and `curl -s
  localhost:4040/api/v1/setup | jq .github_updates` shows each repository's last delivery.
- A log line `PR watch found a change no GitHub delivery reported` names the PR and the change a
  read found that no delivery did; the watcher then polls at the poll interval until the next
  delivery arrives.
- GitHub's **Recent Deliveries** tab shows Symphony's answer: `202` when accepted, `401` for a bad
  signature, `404` while `github.webhooks.enabled` is off, `503` while the PR watcher isn't running
  (`pull_requests` polling off).
